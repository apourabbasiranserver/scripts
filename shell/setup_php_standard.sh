#!/usr/bin/env bash
# ==========================================================
# Script      : setup_php_standard.sh
# Description : Applies the TSL3 standard PHP profile (sonic, wp or linux)
#               to CloudLinux PHP Selector: merges the profile into
#               /etc/cl.selector/global_php.ini, aligns the selectable value
#               lists in /etc/cl.selector/php.conf and applies the result to
#               every alt-php version. Safe to run repeatedly (install,
#               setup and repair), existing files are backed up first.
# Team        : Tech Support L3
# Author      : sh.rahimpour
# Version     : 1.0.0
# Usage       : setup_php_standard.sh [--type sonic|wp|linux] [--check]
#                                     [--no-apply] [--dry-run] [-v]
# Options     : --type TYPE    Server type; detected from the hostname when
#                              omitted (sonic*, wh<digits>, lh<digits>)
#               --check        Only report drift from the standard, change nothing
#               --no-apply     Update the config files but do not apply them
#               -n, --dry-run  Show what would be done, change nothing
#               -v, --verbose  Enable trace output
#               -h, --help     Show this help
#               -V, --version  Show the script version
# Requires    : root (not for --check), CloudLinux PHP Selector (/etc/cl.selector,
#               cagefsctl or selectorctl; any base distro, e.g. AlmaLinux),
#               curl, awk, diff, cmp, mktemp
# Exit codes  : 0 OK, 1 error or drift, 2 usage, 3 dependency, 4 permission
# Files       : php_global_sonic.ini, php_global_wp.ini, php_global_linux.ini
# ==========================================================

# Set this to the script filename without the .sh suffix.
TSL3_SCRIPT_NAME="setup_php_standard"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

SCRIPT_VERSION="1.0.0"

readonly GLOBAL_INI="/etc/cl.selector/global_php.ini"
readonly SELECTOR_CONF="/etc/cl.selector/php.conf"
readonly ALT_PHP_ROOT="/opt/alt"
readonly INI_SECTION="Global PHP Settings"

# Selectable values (MB) offered to users in PHP Selector; only the ones up to
# the profile value are kept, so a user cannot pick more than the plan allows.
readonly MEMORY_LADDER=(128 192 256 368 512 1024 1536)
readonly SIZE_LADDER=(2 4 8 16 32 64 128 256 400)

# One line of a profile: empty, comment, section header or "key = value".
readonly RE_PROFILE_LINE='^(;.*|\[[A-Za-z ]+\]|[a-z_][a-z0-9_.]*[[:space:]]*=[[:space:]]*("[^"]*"|[A-Za-z0-9._-]+)[[:space:]]*)?$'

PROFILE_TYPE=""
OPT_CHECK="false"
OPT_NO_APPLY="false"
WORK_DIR=""
BACKUP_DIR=""
VERIFY_MISMATCHES=0
PROFILE_KEYS=()
declare -A PROFILE_VALS=()

# Function    : usage
# Description : Prints usage and options.
# Arguments   : none
# Returns     : 0
usage() {
    cat <<'EOF'
Usage: setup_php_standard.sh [--type sonic|wp|linux] [--check]
                             [--no-apply] [--dry-run] [-v]

Options:
  --type TYPE    Server type; detected from the hostname when omitted
  --check        Only report drift from the standard, change nothing
  --no-apply     Update the config files but do not apply them
  -n, --dry-run  Show what would be done, change nothing
  -v, --verbose  Enable trace output
  -h, --help     Show this help
  -V, --version  Show version

Example:
  bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/setup_php_standard.sh) --type wp --dry-run
EOF
}

# Function    : cleanup
# Description : Removes the working directory created by this script.
# Arguments   : none
# Returns     : 0
cleanup() {
    # Only delete a directory that lives under the loader temp dir.
    if [[ -n "$WORK_DIR" && -n "${TSL3_TMP_DIR:-}" && "$WORK_DIR" == "${TSL3_TMP_DIR}/"* ]]; then
        rm -rf -- "$WORK_DIR"
    fi
    return 0
}

# Function    : on_exit
# Description : EXIT handler: removes temp files, then runs the loader's log_end
#               so the log summary and the run report still happen.
# Arguments   : $1 - exit code of the script
# Returns     : 0
on_exit() {
    cleanup
    log_end "$1"
}
trap 'on_exit $?' EXIT

# Function    : die
# Description : Logs an error and exits.
# Arguments   : $1 - exit code, $2 - message
# Returns     : does not return
die() {
    echo_error "$2"
    exit "$1"
}

# Function    : trace
# Description : Logs a trace message only when --verbose is set.
# Arguments   : $* - message
# Returns     : 0
trace() {
    [[ "${TSL3_VERBOSE:-false}" == "true" ]] && echo_trace "$@"
    return 0
}

# Function    : parse_args
# Description : Parses and validates command line options.
# Arguments   : "$@"
# Returns     : 0, exits on usage errors
# TSL3_SKIP_REPORT is read by the loader's report_run (no report for -h / -V).
# shellcheck disable=SC2034
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --type)
                [[ $# -ge 2 ]] || { usage >&2; exit "$TSL3_EXIT_USAGE"; }
                PROFILE_TYPE="${2,,}"
                shift
                ;;
            --check) OPT_CHECK="true" ;;
            --no-apply) OPT_NO_APPLY="true" ;;
            -n|--dry-run) TSL3_DRY_RUN=true ;;
            -v|--verbose) TSL3_VERBOSE=true ;;
            -h|--help) TSL3_SKIP_REPORT=true; usage; exit "$TSL3_EXIT_OK" ;;
            -V|--version) TSL3_SKIP_REPORT=true; echo "$SCRIPT_VERSION"; exit "$TSL3_EXIT_OK" ;;
            *) usage >&2; exit "$TSL3_EXIT_USAGE" ;;
        esac
        shift
    done

    case "$PROFILE_TYPE" in
        ""|sonic|wp|linux) ;;
        *) echo_error "Invalid --type [${PROFILE_TYPE}], use sonic, wp or linux"; exit "$TSL3_EXIT_USAGE" ;;
    esac
    if [[ "$OPT_CHECK" == "true" && ( "$OPT_NO_APPLY" == "true" || "$TSL3_DRY_RUN" == "true" ) ]]; then
        echo_error "--check cannot be combined with --no-apply or --dry-run"
        exit "$TSL3_EXIT_USAGE"
    fi
}

# Function    : check_environment
# Description : Verifies privileges, binaries and the PHP Selector files.
# Arguments   : none
# Returns     : 0, exits with the proper code otherwise
check_environment() {
    local bin
    for bin in curl awk cmp diff mktemp cp hostname; do
        check_binary "$bin" || die "$TSL3_EXIT_DEPENDENCY" "Required binary [${bin}] not found"
    done
    [[ "$OPT_CHECK" == "true" ]] || require_root || exit "$TSL3_EXIT_PERMISSION"

    # No distro check on purpose: CloudLinux also runs on top of AlmaLinux (os-release says almalinux),
    # so the presence of PHP Selector itself is the only reliable requirement.
    [[ -f "$GLOBAL_INI" ]] || die "$TSL3_EXIT_DEPENDENCY" "${GLOBAL_INI} not found, is CloudLinux PHP Selector installed?"
    [[ -r "$GLOBAL_INI" ]] || die "$TSL3_EXIT_PERMISSION" "Cannot read ${GLOBAL_INI}"
    if [[ "$OPT_CHECK" != "true" && "$OPT_NO_APPLY" != "true" ]]; then
        check_binary cagefsctl || check_binary selectorctl \
            || die "$TSL3_EXIT_DEPENDENCY" "Neither cagefsctl nor selectorctl found"
    fi
}

# Function    : resolve_profile_type
# Description : Uses --type, or derives the type from the short hostname.
# Arguments   : none
# Returns     : 0, exits when the type cannot be determined
resolve_profile_type() {
    local host
    [[ -n "$PROFILE_TYPE" ]] && { echo_info "Profile: ${PROFILE_TYPE} (from --type)"; return 0; }
    host=$(hostname -s 2>/dev/null | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9-')
    case "$host" in
        sonic*) PROFILE_TYPE="sonic" ;;
        wh[0-9]*) PROFILE_TYPE="wp" ;;
        lh[0-9]*) PROFILE_TYPE="linux" ;;
        *) die "$TSL3_EXIT_USAGE" "Cannot detect the server type from hostname [${host}], use --type" ;;
    esac
    echo_info "Profile: ${PROFILE_TYPE} (detected from hostname ${host})"
}

# Function    : load_profile
# Description : Downloads the profile, validates every line and loads the
#               directives of [Global PHP Settings] into PROFILE_KEYS/PROFILE_VALS.
#               Also writes them as "key<TAB>value" to ${WORK_DIR}/profile.tsv.
# Arguments   : none
# Returns     : 0, exits on failure
load_profile() {
    local name="php_global_${PROFILE_TYPE}.ini" file line key val in_section="false"
    file="${WORK_DIR}/${name}"
    fetch_file "$name" "$file" || die "$TSL3_EXIT_ERROR" "Download failed for ${name}"

    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ "$line" =~ $RE_PROFILE_LINE ]] || die "$TSL3_EXIT_ERROR" "Invalid line in ${name}: ${line}"
        if [[ "$line" =~ ^\[(.*)\]$ ]]; then
            in_section="false"
            [[ "${BASH_REMATCH[1]}" == "$INI_SECTION" ]] && in_section="true"
            continue
        fi
        [[ "$in_section" == "true" && "$line" =~ ^([a-z_][a-z0-9_.]*)[[:space:]]*=[[:space:]]*(.+)$ ]] || continue
        key="${BASH_REMATCH[1]}"
        val="${BASH_REMATCH[2]}"
        val="${val%"${val##*[![:space:]]}"}"
        [[ -z "${PROFILE_VALS[$key]+x}" ]] || die "$TSL3_EXIT_ERROR" "Duplicate directive [${key}] in ${name}"
        PROFILE_KEYS+=("$key")
        PROFILE_VALS["$key"]="$val"
    done < "$file"

    [[ ${#PROFILE_KEYS[@]} -gt 0 ]] || die "$TSL3_EXIT_ERROR" "${name} has no directives in [${INI_SECTION}]"
    for key in "${PROFILE_KEYS[@]}"; do
        printf '%s\t%s\n' "$key" "${PROFILE_VALS[$key]}"
        trace "profile: ${key} = ${PROFILE_VALS[$key]}"
    done > "${WORK_DIR}/profile.tsv"
    echo_info "Loaded ${#PROFILE_KEYS[@]} directives from ${name}"
}

# Function    : merge_global_ini
# Description : Writes a copy of global_php.ini where every profile directive
#               is set to the profile value. Other lines are kept untouched;
#               missing directives are added at the end of the section.
# Arguments   : $1 - output file
# Returns     : awk exit status
merge_global_ini() {
    awk -F'\t' -v section="[${INI_SECTION}]" '
        function flush(   i) {
            for (i = 1; i <= n; i++)
                if (!(order[i] in seen)) { print order[i] " = " val[order[i]]; seen[order[i]] = 1 }
        }
        NR == FNR { n++; order[n] = $1; val[$1] = $2; next }
        /^\[.*\]/ {
            if (insec) flush()
            sub(/\r$/, "")
            insec = ($0 == section)
            if (insec) found = 1
            print; next
        }
        insec && match($0, /^[[:space:]]*[A-Za-z_][A-Za-z0-9_.]*[[:space:]]*=/) {
            k = substr($0, RSTART, RLENGTH)
            sub(/^[[:space:]]*/, "", k); sub(/[[:space:]]*=$/, "", k)
            if (k in val) {
                # A repeated directive is dropped so the value stays unique.
                if (!(k in seen)) { print k " = " val[k]; seen[k] = 1 }
                next
            }
        }
        { print }
        END {
            if (insec) flush()
            else if (!found) { print ""; print section; flush() }
        }
    ' "${WORK_DIR}/profile.tsv" "$GLOBAL_INI" > "$1"
}

# Function    : build_range
# Description : Builds a Range list for php.conf from a ladder, keeping the
#               steps up to the profile value (the value itself is always included).
# Arguments   : $1 - profile value in MB (e.g. 1536M), $2.. - ladder in MB
# Returns     : prints the list, status 1 when the value is not "<digits>M"
build_range() {
    local value="$1" limit step out=""
    shift
    [[ "$value" =~ ^([0-9]+)M$ ]] || return 1
    limit="${BASH_REMATCH[1]}"
    for step in "$@"; do
        (( step < limit )) && out+="${step}M,"
    done
    printf '%s%sM\n' "$out" "$limit"
}

# Function    : merge_selector_conf
# Description : Writes a copy of php.conf where the Range of memory_limit,
#               post_max_size and upload_max_filesize matches the profile.
# Arguments   : $1 - output file
# Returns     : 0 on success, 1 on awk failure, 3 when a Range line was not found
merge_selector_conf() {
    local out="$1" key range
    : > "${WORK_DIR}/ranges.tsv"
    for key in memory_limit post_max_size upload_max_filesize; do
        [[ -n "${PROFILE_VALS[$key]+x}" ]] || continue
        if [[ "$key" == "memory_limit" ]]; then
            range=$(build_range "${PROFILE_VALS[$key]}" "${MEMORY_LADDER[@]}")
        else
            range=$(build_range "${PROFILE_VALS[$key]}" "${SIZE_LADDER[@]}")
        fi || { echo_warning "Skipping Range of ${key}: value [${PROFILE_VALS[$key]}] is not in <digits>M form"; continue; }
        printf '%s\t%s\n' "$key" "$range" >> "${WORK_DIR}/ranges.tsv"
        trace "php.conf Range ${key} = ${range}"
    done
    # An empty ranges file would make awk read php.conf as the ranges (NR == FNR).
    if [[ ! -s "${WORK_DIR}/ranges.tsv" ]]; then
        cp -- "$SELECTOR_CONF" "$out"
        return 0
    fi
    awk -F'\t' '
        NR == FNR { rng[$1] = $2; next }
        /^[[:space:]]*$/ { cur = "" }
        /^Directive[[:space:]]*=/ { cur = $0; sub(/^Directive[[:space:]]*=[[:space:]]*/, "", cur); sub(/[[:space:]]+$/, "", cur) }
        /^Range[[:space:]]*=/ && (cur in rng) { print "Range     = " rng[cur]; done[cur] = 1; next }
        { print }
        END { for (d in rng) if (!(d in done)) missing = 1; exit (missing ? 3 : 0) }
    ' "${WORK_DIR}/ranges.tsv" "$SELECTOR_CONF" > "$out"
}

# Function    : normalize_value
# Description : Normalizes an ini value for comparison (quotes, spaces, case, booleans).
# Arguments   : $1 - value
# Returns     : prints the normalized value
normalize_value() {
    local v="${1//\"/}"
    v="${v//[[:space:]]/}"
    v="${v,,}"
    case "$v" in
        on|1|true|yes) v="on" ;;
        off|0|false|no|none) v="off" ;;
    esac
    printf '%s' "$v"
}

# Function    : verify_effective
# Description : Compares the active directives of every /opt/alt/phpXX/etc/php.ini
#               with the profile. Sets VERIFY_MISMATCHES.
# Arguments   : none
# Returns     : 0
verify_effective() {
    local ini key k v checked=0
    local -A current=()
    VERIFY_MISMATCHES=0
    for ini in "${ALT_PHP_ROOT}"/php[0-9]*/etc/php.ini; do
        [[ -f "$ini" ]] || continue
        checked=$((checked + 1))
        current=()
        # Last active "key = value" wins in PHP, so later lines overwrite earlier ones here.
        while IFS=$'\t' read -r k v; do
            current["$k"]="$v"
        done < <(awk '
            match($0, /^[[:space:]]*[A-Za-z_][A-Za-z0-9_.]*[[:space:]]*=/) {
                len = RLENGTH; k = substr($0, RSTART, len)
                sub(/^[[:space:]]*/, "", k); sub(/[[:space:]]*=$/, "", k)
                v = substr($0, RSTART + len)
                sub(/^[[:space:]]+/, "", v); sub(/[[:space:]]+$/, "", v)
                print k "\t" v
            }' "$ini")
        for key in "${PROFILE_KEYS[@]}"; do
            if [[ "$(normalize_value "${current[$key]:-}")" != "$(normalize_value "${PROFILE_VALS[$key]}")" ]]; then
                echo_warning "${ini}: ${key} is [${current[$key]:-not set}], expected [${PROFILE_VALS[$key]}]"
                VERIFY_MISMATCHES=$((VERIFY_MISMATCHES + 1))
            fi
        done
    done
    if (( checked == 0 )); then
        echo_warning "No ${ALT_PHP_ROOT}/phpXX/etc/php.ini found, effective values were not verified"
    else
        echo_info "Checked ${checked} alt-php version(s), ${VERIFY_MISMATCHES} mismatch(es)"
    fi
}

# Function    : show_diff
# Description : Logs the differences between the current and the new file.
# Arguments   : $1 - current file, $2 - new file
# Returns     : 0
show_diff() {
    local line
    while IFS= read -r line; do
        if [[ "$TSL3_DRY_RUN" == "true" || "$OPT_CHECK" == "true" ]]; then
            echo_message "$line"
        else
            echo_log_only "$line"
        fi
    done < <(diff -u "$1" "$2" | tail -n +3)
}

# Function    : backup_files
# Description : Copies the files that are about to change to /root.
# Arguments   : $@ - files to back up
# Returns     : 0, exits on failure
backup_files() {
    local file
    BACKUP_DIR="/root/tsl3_php_standard_backup_$(date +%Y%m%d_%H%M%S)"
    run_or_dry mkdir -p -- "$BACKUP_DIR" || die "$TSL3_EXIT_ERROR" "Cannot create ${BACKUP_DIR}"
    for file in "$@"; do
        run_or_dry cp -p -- "$file" "${BACKUP_DIR}/" || die "$TSL3_EXIT_ERROR" "Backup of ${file} failed"
    done
    echo_info "Backup saved in ${BACKUP_DIR}"
}

# Function    : apply_settings
# Description : Applies global_php.ini and php.conf to all alt-php versions.
#               cagefsctl --setup-cl-selector leaves date.timezone and error_log alone.
# Arguments   : none
# Returns     : status of the apply command
apply_settings() {
    echo_info "Applying PHP Selector settings"
    if check_binary cagefsctl; then
        run_or_dry cagefsctl --setup-cl-selector
    else
        run_or_dry selectorctl --apply-global-php-ini
    fi
}

# Function    : restore_backup
# Description : Puts the backed up files back and applies them again (best effort).
# Arguments   : none
# Returns     : 0
restore_backup() {
    local name
    echo_warning "Restoring the previous files from ${BACKUP_DIR}"
    for name in global_php.ini php.conf; do
        [[ -f "${BACKUP_DIR}/${name}" ]] || continue
        cp -p -- "${BACKUP_DIR}/${name}" "/etc/cl.selector/${name}" || echo_error "Restore of ${name} failed"
    done
    apply_settings || echo_error "Apply after restore failed, review PHP Selector manually"
    return 0
}

# Function    : main
# Description : Entry point.
# Arguments   : "$@"
# Returns     : exit code of the run
main() {
    local new_global new_conf changed="false" conf_rc=0 conf_present="false" drift="false"
    echo_info "Version ${SCRIPT_VERSION}"
    parse_args "$@"
    check_environment
    WORK_DIR=$(mktemp -d "${TSL3_TMP_DIR}/${TSL3_SCRIPT_NAME}.XXXXXX") \
        || die "$TSL3_EXIT_ERROR" "Cannot create temp directory"
    resolve_profile_type
    load_profile

    new_global="${WORK_DIR}/global_php.ini.new"
    new_conf="${WORK_DIR}/php.conf.new"
    merge_global_ini "$new_global" || die "$TSL3_EXIT_ERROR" "Merging ${GLOBAL_INI} failed"
    if cmp -s "$GLOBAL_INI" "$new_global"; then
        echo_success "${GLOBAL_INI} already matches the ${PROFILE_TYPE} profile"
    else
        echo_warning "${GLOBAL_INI} differs from the ${PROFILE_TYPE} profile"
        show_diff "$GLOBAL_INI" "$new_global"
        changed="true"; drift="true"
    fi

    if [[ -f "$SELECTOR_CONF" ]]; then
        conf_present="true"
        merge_selector_conf "$new_conf" || conf_rc=$?
        (( conf_rc == 0 || conf_rc == 3 )) || die "$TSL3_EXIT_ERROR" "Merging ${SELECTOR_CONF} failed"
        (( conf_rc != 3 )) || echo_warning "A directive has no Range line in ${SELECTOR_CONF}, it was left as is"
        if cmp -s "$SELECTOR_CONF" "$new_conf"; then
            echo_success "${SELECTOR_CONF} already matches the ${PROFILE_TYPE} profile"
        else
            echo_warning "${SELECTOR_CONF} differs from the ${PROFILE_TYPE} profile"
            show_diff "$SELECTOR_CONF" "$new_conf"
            changed="true"; drift="true"
        fi
    else
        echo_warning "${SELECTOR_CONF} not found, selectable value lists were not checked"
    fi

    if [[ "$OPT_CHECK" == "true" ]]; then
        verify_effective
        if [[ "$drift" == "true" || "$VERIFY_MISMATCHES" -gt 0 ]]; then
            die "$TSL3_EXIT_ERROR" "Drift found: this server does not match the ${PROFILE_TYPE} profile"
        fi
        echo_success "Server matches the ${PROFILE_TYPE} profile"
        return "$TSL3_EXIT_OK"
    fi

    if [[ "$changed" == "true" ]]; then
        if [[ "$conf_present" == "true" ]]; then backup_files "$GLOBAL_INI" "$SELECTOR_CONF"; else backup_files "$GLOBAL_INI"; fi
        cmp -s "$GLOBAL_INI" "$new_global" || run_or_dry cp -- "$new_global" "$GLOBAL_INI" \
            || die "$TSL3_EXIT_ERROR" "Writing ${GLOBAL_INI} failed"
        if [[ "$conf_present" == "true" ]] && ! cmp -s "$SELECTOR_CONF" "$new_conf"; then
            run_or_dry cp -- "$new_conf" "$SELECTOR_CONF" || { restore_backup; die "$TSL3_EXIT_ERROR" "Writing ${SELECTOR_CONF} failed"; }
        fi
        echo_success "Configuration files updated"
    fi

    # Files can be right while the alt-php versions are not (repair case), so check them too.
    [[ "$TSL3_DRY_RUN" == "true" ]] || verify_effective
    if [[ "$OPT_NO_APPLY" == "true" ]]; then
        echo_notice "--no-apply used, run 'cagefsctl --setup-cl-selector' to apply the changes"
        return "$TSL3_EXIT_OK"
    fi
    if [[ "$changed" == "true" || "$VERIFY_MISMATCHES" -gt 0 || "$TSL3_DRY_RUN" == "true" ]]; then
        if ! apply_settings; then
            [[ "$changed" == "true" && "$TSL3_DRY_RUN" != "true" ]] && restore_backup
            die "$TSL3_EXIT_ERROR" "Applying the PHP Selector settings failed"
        fi
        if [[ "$TSL3_DRY_RUN" != "true" ]]; then
            verify_effective
            (( VERIFY_MISMATCHES == 0 )) || die "$TSL3_EXIT_ERROR" "alt-php versions still differ from the profile after apply"
        fi
    fi
    echo_success "PHP standard profile [${PROFILE_TYPE}] is in place"
    return "$TSL3_EXIT_OK"
}

main "$@"
