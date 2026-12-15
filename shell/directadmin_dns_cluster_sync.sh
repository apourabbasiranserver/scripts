#!/usr/bin/env bash

# Set this to the script filename without the .sh suffix.
TSL3_SCRIPT_NAME="directadmin_dns_cluster_sync"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : directadmin_dns_cluster_sync.sh
# Description : Adds temporary TXT records directly to BIND zone files under
#               /var/named and removes only records tracked in its manifest.
# Team        : Tech Support L3
# Author      : Ar.hosseini
# Version     : 2.0.0
# Usage       : directadmin_dns_cluster_sync.sh [OPTIONS] --add|--delete
# Options     : -f FILE       Optional domain list; default is all *.db zones
#               --add         Add one unique TXT record per selected zone
#               --delete      Delete only records tracked in the manifest
#               --manifest    Manifest path
#               --dry-run     Show planned changes without modifying files
#               --yes         Skip interactive confirmation
#               -v            Enable verbose trace logging
#               -h, --help    Show this help
#               -V, --version Show the script version
# ==========================================================

SCRIPT_VERSION="2.0.0"
ZONE_DIR="/var/named"
NAMED_CONF="/etc/named.conf"
DEFAULT_MANIFEST="/var/lib/tsl3/directadmin_dns_cluster_sync/manifest.tsv"
BACKUP_ROOT="/var/backups/tsl3_dns_zone_sync"
MANIFEST_FILE="$DEFAULT_MANIFEST"
INPUT_FILE=""
MODE=""
CONFIRM_ENABLED=false
VERBOSE_ENABLED=false
DOMAIN_REGEX='^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z0-9][a-zA-Z0-9-]{0,61}[a-zA-Z0-9]$'
DOMAINS=()
LOCK_FD=9
BACKUP_DIR="${BACKUP_ROOT}/${RUN_TIME}_$$"
PREPARED_FILE=""

# Function    : show_help
# Description : Prints usage information and supported options.
# Arguments   : None
# Returns     : 0
show_help() {
    cat <<'HELP'
Usage: directadmin_dns_cluster_sync.sh [OPTIONS] --add|--delete

Modes (choose exactly one):
  --add         Add one unique TXT record to each selected BIND zone file
  --delete      Delete only TXT records previously saved in the manifest

Options:
  -f FILE       Optional file with one domain per line; without it, all /var/named/*.db zones are selected
  --manifest    Manifest path (default: /var/lib/tsl3/directadmin_dns_cluster_sync/manifest.tsv)
  --dry-run     Show planned operations without changing zone files or manifest
  --yes         Skip interactive confirmation
  -v, --verbose Enable verbose trace logging
  -h, --help    Show this help
  -V, --version Show the script version

Examples:
  directadmin_dns_cluster_sync.sh --add --dry-run
  directadmin_dns_cluster_sync.sh --add --yes
  directadmin_dns_cluster_sync.sh -f /root/test-domains.txt --add --yes
  directadmin_dns_cluster_sync.sh --delete --dry-run
  directadmin_dns_cluster_sync.sh --delete --yes

The manifest stores domain, TXT owner name and TXT value. Deletion never
removes records that are not present in the manifest.
Backups are stored under /var/backups/tsl3_dns_zone_sync/.
HELP
}

# Function    : parse_arguments
# Description : Parses command-line options and validates required mode selection.
# Arguments   : $@ - command-line arguments
# Returns     : 0 on success, TSL3 usage code otherwise
parse_arguments() {
    while (($#)); do
        case "$1" in
            -f)
                (($# >= 2)) || { echo_error "Option -f requires a file path."; return "$TSL3_EXIT_USAGE"; }
                INPUT_FILE="$2"
                shift 2
                ;;
            --add|--delete)
                [[ -z "$MODE" ]] || { echo_error "Choose only one operation: --add or --delete."; return "$TSL3_EXIT_USAGE"; }
                MODE="${1#--}"
                shift
                ;;
            --manifest)
                (($# >= 2)) || { echo_error "Option --manifest requires a file path."; return "$TSL3_EXIT_USAGE"; }
                MANIFEST_FILE="$2"
                shift 2
                ;;
            --dry-run)
                TSL3_DRY_RUN=true
                shift
                ;;
            --yes)
                CONFIRM_ENABLED=true
                shift
                ;;
            -v|--verbose)
                VERBOSE_ENABLED=true
                shift
                ;;
            -h|--help)
                TSL3_SKIP_REPORT=true
                show_help
                exit "$TSL3_EXIT_OK"
                ;;
            -V|--version)
                TSL3_SKIP_REPORT=true
                printf '%s\n' "$SCRIPT_VERSION"
                exit "$TSL3_EXIT_OK"
                ;;
            --)
                shift
                (($# == 0)) || { echo_error "Positional arguments are not supported."; return "$TSL3_EXIT_USAGE"; }
                ;;
            *)
                echo_error "Unknown option: $1"
                return "$TSL3_EXIT_USAGE"
                ;;
        esac
    done

    [[ -n "$MODE" ]] || { echo_error "Choose --add or --delete."; return "$TSL3_EXIT_USAGE"; }
    [[ -z "$INPUT_FILE" || "$INPUT_FILE" != *$'\n'* ]] || { echo_error "Invalid input file path."; return "$TSL3_EXIT_USAGE"; }
    [[ "$MANIFEST_FILE" == /* && "$MANIFEST_FILE" != *$'\n'* ]] || { echo_error "Manifest path must be absolute and contain no newline."; return "$TSL3_EXIT_USAGE"; }
    return 0
}

# Function    : domain_in_list
# Description : Checks whether a domain is present in the selected domain array.
# Arguments   : $1 - domain name
# Returns     : 0 when found, 1 otherwise
domain_in_list() {
    local item
    for item in "${DOMAINS[@]}"; do
        [[ "$item" == "$1" ]] && return 0
    done
    return 1
}

# Function    : add_domain_to_list
# Description : Adds a domain to the selected domain array only once.
# Arguments   : $1 - domain name
# Returns     : 0
add_domain_to_list() {
    domain_in_list "$1" || DOMAINS+=("$1")
}

# Function    : load_domains
# Description : Loads domains from an optional input file or all regular *.db zone files.
# Arguments   : None
# Returns     : 0 when at least one domain is selected, 1 otherwise
load_domains() {
    local domain line_number=0 invalid_count=0 zone_file
    local -a zone_files=()

    if [[ -n "$INPUT_FILE" ]]; then
        [[ -f "$INPUT_FILE" && -r "$INPUT_FILE" ]] || { echo_error "Input file is missing or unreadable."; return 1; }
        while IFS= read -r domain || [[ -n "$domain" ]]; do
            line_number=$((line_number + 1))
            domain="${domain%$'\r'}"
            [[ -z "$domain" || "$domain" == \#* ]] && continue
            domain="${domain,,}"
            if [[ ${#domain} -gt 253 || ! "$domain" =~ $DOMAIN_REGEX ]]; then
                echo_error "Invalid domain at input line ${line_number}; skipping."
                invalid_count=$((invalid_count + 1))
                continue
            fi
            add_domain_to_list "$domain"
        done < "$INPUT_FILE"
    elif [[ "$MODE" == "add" ]]; then
        shopt -s nullglob
        zone_files=("$ZONE_DIR"/*.db)
        shopt -u nullglob
        for zone_file in "${zone_files[@]}"; do
            [[ -f "$zone_file" && ! -L "$zone_file" ]] || continue
            domain="$(basename "$zone_file" .db)"
            if [[ ${#domain} -le 253 && "$domain" =~ $DOMAIN_REGEX ]]; then
                add_domain_to_list "$domain"
            else
                echo_warning "Skipping zone file with an invalid domain filename: ${zone_file}"
            fi
        done
    fi

    if [[ "$MODE" == "add" && ${#DOMAINS[@]} -eq 0 ]]; then
        echo_error "No valid zone domains were found."
        return 1
    fi
    if [[ -n "$INPUT_FILE" && "$MODE" == "delete" && ${#DOMAINS[@]} -eq 0 ]]; then
        echo_error "The input file contains no valid domains."
        return 1
    fi
    ((invalid_count == 0)) || echo_warning "${invalid_count} invalid input line(s) were skipped."
    return 0
}

# Function    : validate_configuration
# Description : Checks root privileges, BIND tools, configuration, manifest and lock.
# Arguments   : None
# Returns     : 0 on success, standard TSL3 exit code otherwise
validate_configuration() {
    require_root || return "$TSL3_EXIT_PERMISSION"

    local required_binary manifest_dir manifest_mode manifest_owner
    for required_binary in awk basename cat chmod chown cp date dirname find flock grep install mktemp mv named-checkconf named-checkzone rm rndc stat tr; do
        check_binary "$required_binary" || { echo_error "Required binary not found: ${required_binary}"; return "$TSL3_EXIT_DEPENDENCY"; }
    done

    [[ -d "$ZONE_DIR" && -r "$ZONE_DIR" && -w "$ZONE_DIR" ]] || { echo_error "Zone directory is missing or not writable: ${ZONE_DIR}"; return "$TSL3_EXIT_PERMISSION"; }
    [[ -r "$NAMED_CONF" ]] || { echo_error "BIND configuration is missing or unreadable: ${NAMED_CONF}"; return "$TSL3_EXIT_DEPENDENCY"; }
    [[ -d /usr/local/directadmin ]] || { echo_error "DirectAdmin installation was not detected."; return "$TSL3_EXIT_DEPENDENCY"; }

    if ! named-checkconf "$NAMED_CONF"; then
        echo_error "BIND configuration validation failed. No zone files were changed."
        return "$TSL3_EXIT_ERROR"
    fi
    if ! rndc status >/dev/null 2>&1; then
        echo_error "BIND is not responding to rndc. No zone files were changed."
        return "$TSL3_EXIT_ERROR"
    fi

    if [[ -n "$INPUT_FILE" ]]; then
        [[ "$INPUT_FILE" != *"/../"* && "$INPUT_FILE" != "../"* && "$INPUT_FILE" != */.. ]] || {
            echo_error "Input file path contains an invalid traversal sequence."
            return "$TSL3_EXIT_USAGE"
        }
        [[ -f "$INPUT_FILE" && -r "$INPUT_FILE" ]] || { echo_error "Input file is missing or unreadable."; return "$TSL3_EXIT_DEPENDENCY"; }
    fi

    manifest_dir="$(dirname "$MANIFEST_FILE")"
    if [[ "$TSL3_DRY_RUN" != "true" ]]; then
        install -d -o root -g root -m 700 "$manifest_dir" || { echo_error "Unable to create manifest directory."; return "$TSL3_EXIT_ERROR"; }
        exec {LOCK_FD}>"${MANIFEST_FILE}.lock" || { echo_error "Unable to open manifest lock file."; return "$TSL3_EXIT_ERROR"; }
        chmod 600 "${MANIFEST_FILE}.lock" || return "$TSL3_EXIT_ERROR"
        flock -n "$LOCK_FD" || { echo_error "Another script instance is using this manifest."; return "$TSL3_EXIT_ERROR"; }

        if [[ "$MODE" == "add" && ! -e "$MANIFEST_FILE" ]]; then
            install -o root -g root -m 600 /dev/null "$MANIFEST_FILE" || { echo_error "Unable to create manifest."; return "$TSL3_EXIT_ERROR"; }
        fi
    fi

    if [[ -e "$MANIFEST_FILE" ]]; then
        [[ -f "$MANIFEST_FILE" && ! -L "$MANIFEST_FILE" && -r "$MANIFEST_FILE" ]] || { echo_error "Manifest is not a readable regular file."; return "$TSL3_EXIT_PERMISSION"; }
        manifest_mode="$(stat -c '%a' "$MANIFEST_FILE")" || return "$TSL3_EXIT_ERROR"
        manifest_owner="$(stat -c '%u' "$MANIFEST_FILE")" || return "$TSL3_EXIT_ERROR"
        [[ "$manifest_mode" == "600" && "$manifest_owner" == "0" ]] || {
            echo_error "Manifest must be owned by root and have mode 600."
            return "$TSL3_EXIT_PERMISSION"
        }
    elif [[ "$MODE" == "delete" ]]; then
        echo_error "Manifest does not exist: ${MANIFEST_FILE}"
        return "$TSL3_EXIT_DEPENDENCY"
    fi

    if [[ "$TSL3_DRY_RUN" != "true" ]]; then
        install -d -o root -g root -m 700 "$BACKUP_DIR" || { echo_error "Unable to create backup directory: ${BACKUP_DIR}"; return "$TSL3_EXIT_ERROR"; }
    fi
    return 0
}

# Function    : manifest_has_domain
# Description : Checks whether a pending record is already tracked for a domain.
# Arguments   : $1 - domain name
# Returns     : 0 when found, 1 otherwise
manifest_has_domain() {
    [[ -f "$MANIFEST_FILE" ]] || return 1
    awk -F '\t' -v target="$1" '$1 == target { found=1 } END { exit !found }' "$MANIFEST_FILE"
}

# Function    : manifest_append
# Description : Atomically appends one successful zone record to the manifest.
# Arguments   : $1 - domain, $2 - record name, $3 - record value
# Returns     : 0 on success, 1 otherwise
manifest_append() {
    local line="$1"$'\t'"$2"$'\t'"$3" temp_file
    temp_file="$(mktemp "${MANIFEST_FILE}.tmp.XXXXXX")" || return 1
    if ! cat -- "$MANIFEST_FILE" > "$temp_file" || ! printf '%s\n' "$line" >> "$temp_file"; then
        rm -f -- "$temp_file"
        return 1
    fi
    chmod 600 "$temp_file" && chown root:root "$temp_file" && run_or_dry mv -f -- "$temp_file" "$MANIFEST_FILE"
}

# Function    : manifest_remove_line
# Description : Atomically removes one exact manifest entry.
# Arguments   : $1 - exact manifest line
# Returns     : 0 on success, 1 otherwise
manifest_remove_line() {
    local target="$1" temp_file
    temp_file="$(mktemp "${MANIFEST_FILE}.tmp.XXXXXX")" || return 1
    if ! awk -v target="$target" 'BEGIN { removed=0 } $0 == target { removed++; next } { print } END { if (removed != 1) exit 1 }' "$MANIFEST_FILE" > "$temp_file"; then
        rm -f -- "$temp_file"
        return 1
    fi
    if ! chmod 600 "$temp_file" || ! chown root:root "$temp_file" || ! run_or_dry mv -f -- "$temp_file" "$MANIFEST_FILE"; then
        rm -f -- "$temp_file"
        return 1
    fi
    return 0
}

# Function    : increment_soa_serial
# Description : Increments the standalone numeric SOA serial without changing other fields.
# Arguments   : $1 - source zone file, $2 - destination temporary file
# Returns     : 0 on success, 1 if the SOA serial format is unsupported
increment_soa_serial() {
    local source_file="$1" destination_file="$2"
    awk '
        toupper($0) ~ /[[:space:]]SOA[[:space:]]/ { in_soa=1; saw_soa=1 }
        {
            line=$0
            if (in_soa && !opened && index(line, "(") > 0) opened=1
            else if (in_soa && opened && !updated) {
                trimmed=line
                sub(/^[[:space:]]+/, "", trimmed)
                sub(/[[:space:]]+$/, "", trimmed)
                if (trimmed ~ /^[0-9]+$/) {
                    if (trimmed + 0 >= 4294967295) { failed=1; exit }
                    match(line, /^[[:space:]]*/)
                    prefix=substr(line, 1, RLENGTH)
                    match(line, /[[:space:]]*$/)
                    suffix=substr(line, length(line)-RLENGTH+1)
                    line=prefix sprintf("%.0f", trimmed + 1) suffix
                    updated=1
                }
            }
            print line
            if (in_soa && index(line, ")") > 0) in_soa=0
        }
        END {
            if (failed || !saw_soa || !updated) exit 1
        }
    ' "$source_file" > "$destination_file"
}

# Function    : validate_zone_file
# Description : Runs named-checkzone and records diagnostic output in the TSL3 log.
# Arguments   : $1 - domain, $2 - zone file
# Returns     : 0 when valid, 1 otherwise
validate_zone_file() {
    local domain="$1" zone_file="$2" output
    if output="$(named-checkzone "$domain" "$zone_file" 2>&1)"; then
        echo_trace "Zone validation passed for ${domain}."
        return 0
    fi
    echo_error "Zone validation failed for ${domain}."
    echo_log_only "named-checkzone output for ${domain}: ${output}"
    return 1
}

# Function    : restore_zone_backup
# Description : Restores a zone file from its per-run backup and reloads the zone.
# Arguments   : $1 - domain, $2 - zone file, $3 - backup file
# Returns     : 0 when the restore succeeds, 1 otherwise
restore_zone_backup() {
    local domain="$1" zone_file="$2" backup_file="$3" restore_file
    restore_file="$(mktemp "${ZONE_DIR}/.${domain}.restore.XXXXXX")" || return 1
    if ! run_or_dry cp -a -- "$backup_file" "$restore_file" || ! run_or_dry mv -f -- "$restore_file" "$zone_file"; then
        rm -f -- "$restore_file"
        return 1
    fi
    if command -v restorecon >/dev/null 2>&1; then
        restorecon "$zone_file" >/dev/null 2>&1 || true
    fi
    run_or_dry rndc reload "$domain" >/dev/null 2>&1
}

# Function    : commit_zone_file
# Description : Backs up, atomically replaces, validates and reloads one zone file.
# Arguments   : $1 - domain, $2 - zone file, $3 - prepared temp file
# Returns     : 0 when committed, 1 otherwise
commit_zone_file() {
    local domain="$1" zone_file="$2" prepared_file="$3" backup_file
    backup_file="${BACKUP_DIR}/${domain}.db"

    if [[ -e "$backup_file" ]]; then
        echo_error "Backup already exists for ${domain}; refusing to overwrite it."
        return 1
    fi
    if ! run_or_dry cp -a -- "$zone_file" "$backup_file"; then
        echo_error "Unable to back up zone file for ${domain}."
        return 1
    fi
    if ! run_or_dry mv -f -- "$prepared_file" "$zone_file"; then
        echo_error "Unable to replace zone file for ${domain}; original file is retained."
        return 1
    fi
    if command -v restorecon >/dev/null 2>&1; then
        restorecon "$zone_file" >/dev/null 2>&1 || true
    fi
    if ! run_or_dry rndc reload "$domain" >/dev/null 2>&1; then
        echo_error "BIND reload failed for ${domain}; restoring the original zone file."
        if ! restore_zone_backup "$domain" "$zone_file" "$backup_file"; then
            echo_error "CRITICAL: automatic rollback failed for ${domain}; backup: ${backup_file}"
        fi
        return 1
    fi
    echo_trace "Zone ${domain} reloaded successfully. Backup: ${backup_file}"
    return 0
}

# Function    : prepare_zone_change
# Description : Produces a validated temporary zone file with an incremented SOA serial.
# Arguments   : $1 - domain, $2 - zone file, $3 - action, $4 - record name, $5 - record value
# Returns     : 0 on success, 1 otherwise; output path is printed to stdout
prepare_zone_change() {
    local domain="$1" zone_file="$2" action="$3" record_name="$4" record_value="$5"
    local serial_file output_file expected_line match_count

    serial_file="$(mktemp "${ZONE_DIR}/.${domain}.serial.XXXXXX")" || return 1
    output_file="$(mktemp "${ZONE_DIR}/.${domain}.prepared.XXXXXX")" || { rm -f -- "$serial_file"; return 1; }

    if ! increment_soa_serial "$zone_file" "$serial_file"; then
        echo_error "Unable to safely increment the SOA serial for ${domain}; expected a standalone numeric serial inside the SOA block."
        rm -f -- "$serial_file" "$output_file"
        return 1
    fi

    expected_line="${record_name} 60 IN TXT \"${record_value}\""
    if [[ "$action" == "add" ]]; then
        if grep -Fqx -- "$expected_line" "$zone_file"; then
            echo_error "Generated TXT record unexpectedly already exists in ${domain}."
            rm -f -- "$serial_file" "$output_file"
            return 1
        fi
        if ! cat -- "$serial_file" > "$output_file" || ! printf '%s\n' "$expected_line" >> "$output_file"; then
            rm -f -- "$serial_file" "$output_file"
            return 1
        fi
    else
        match_count="$(grep -Fxc -- "$expected_line" "$zone_file" 2>/dev/null)"
        if [[ "$match_count" != "1" ]]; then
            echo_error "Expected exactly one tracked TXT record in ${domain}; found ${match_count:-0}. Manifest entry retained."
            rm -f -- "$serial_file" "$output_file"
            return 1
        fi
        if ! awk -v expected="$expected_line" 'BEGIN { removed=0 } $0 == expected { removed++; next } { print } END { if (removed != 1) exit 1 }' "$serial_file" > "$output_file"; then
            rm -f -- "$serial_file" "$output_file"
            return 1
        fi
    fi

    rm -f -- "$serial_file"
    if ! cp --attributes-only --preserve=mode,ownership,xattr -- "$zone_file" "$output_file"; then
        rm -f -- "$output_file"
        return 1
    fi
    if command -v restorecon >/dev/null 2>&1; then
        restorecon "$output_file" >/dev/null 2>&1 || true
    fi
    if ! validate_zone_file "$domain" "$output_file"; then
        rm -f -- "$output_file"
        return 1
    fi
    PREPARED_FILE="$output_file"
    return 0
}

# Function    : add_domain
# Description : Adds one unique TXT record, reloads the zone and saves it in the manifest.
# Arguments   : $1 - domain name
# Returns     : 0 on success, 1 otherwise
add_domain() {
    local domain="$1" zone_file="${ZONE_DIR}/${1}.db" token record_name record_value prepared_file record_line

    if manifest_has_domain "$domain"; then
        echo_warning "A pending TXT record is already tracked for ${domain}; skipping add."
        return 1
    fi
    if [[ ! -f "$zone_file" || -L "$zone_file" ]]; then
        echo_error "Regular zone file not found for ${domain}: ${zone_file}"
        return 1
    fi
    if [[ -e "${zone_file}.jnl" ]]; then
        echo_error "Dynamic zone journal detected for ${domain}; refusing direct file modification."
        return 1
    fi
    if ! validate_zone_file "$domain" "$zone_file"; then
        return 1
    fi

    token="$(tr -d '-' < /proc/sys/kernel/random/uuid)" || return 1
    record_name="tsl3-sync-${token:0:16}"
    token="$(tr -d '-' < /proc/sys/kernel/random/uuid)" || return 1
    record_value="tsl3-sync-${token}"
    record_line="${record_name} 60 IN TXT \"${record_value}\""

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] Would add ${record_line} to ${zone_file}, increment SOA serial and reload ${domain}."
        return 0
    fi

    echo_info "Adding temporary TXT record to ${domain}."
    if ! prepare_zone_change "$domain" "$zone_file" add "$record_name" "$record_value"; then
        return 1
    fi
    prepared_file="$PREPARED_FILE"
    if ! commit_zone_file "$domain" "$zone_file" "$prepared_file"; then
        rm -f -- "$prepared_file"
        return 1
    fi
    if ! manifest_append "$domain" "$record_name" "$record_value"; then
        echo_error "Manifest update failed for ${domain}; rolling back the zone file."
        if ! restore_zone_backup "$domain" "$zone_file" "${BACKUP_DIR}/${domain}.db"; then
            echo_error "CRITICAL: rollback failed for ${domain}; manually inspect ${zone_file}."
        fi
        return 1
    fi
    echo_success "TXT record added and tracked for ${domain}."
    return 0
}

# Function    : delete_manifest_entry
# Description : Deletes one exact manifest-tracked TXT record and removes its manifest entry.
# Arguments   : $1 - exact manifest line
# Returns     : 0 on success, 1 otherwise
delete_manifest_entry() {
    local manifest_line="$1" domain record_name record_value extra zone_file prepared_file
    IFS=$'\t' read -r domain record_name record_value extra <<< "$manifest_line"

    if [[ -n "$extra" || ! "$domain" =~ $DOMAIN_REGEX || ! "$record_name" =~ ^tsl3-sync-[a-f0-9]{16}$ || ! "$record_value" =~ ^tsl3-sync-[a-f0-9]{32}$ ]]; then
        echo_error "Invalid manifest entry; leaving it untouched."
        echo_log_only "Invalid manifest line: ${manifest_line}"
        return 1
    fi
    if [[ -n "$INPUT_FILE" ]] && ! domain_in_list "$domain"; then
        return 2
    fi

    zone_file="${ZONE_DIR}/${domain}.db"
    if [[ ! -f "$zone_file" || -L "$zone_file" ]]; then
        echo_error "Zone file is missing or not a regular file for ${domain}; manifest entry retained."
        return 1
    fi
    if [[ -e "${zone_file}.jnl" ]]; then
        echo_error "Dynamic zone journal detected for ${domain}; refusing direct file modification."
        return 1
    fi
    if ! validate_zone_file "$domain" "$zone_file"; then
        return 1
    fi

    local expected_line="${record_name} 60 IN TXT \"${record_value}\"" match_count
    match_count="$(grep -Fxc -- "$expected_line" "$zone_file" 2>/dev/null)"
    if [[ "$match_count" != "1" ]]; then
        echo_error "Expected exactly one tracked TXT record in ${domain}; found ${match_count:-0}. Manifest entry retained."
        return 1
    fi
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] Would remove ${record_name} TXT record from ${domain}, increment SOA serial and reload the zone."
        return 0
    fi

    echo_info "Deleting manifest-tracked TXT record from ${domain}."
    if ! prepare_zone_change "$domain" "$zone_file" delete "$record_name" "$record_value"; then
        return 1
    fi
    prepared_file="$PREPARED_FILE"
    if ! commit_zone_file "$domain" "$zone_file" "$prepared_file"; then
        rm -f -- "$prepared_file"
        return 1
    fi
    if ! manifest_remove_line "$manifest_line"; then
        echo_error "Manifest cleanup failed for ${domain}; restoring the tracked TXT record."
        if ! restore_zone_backup "$domain" "$zone_file" "${BACKUP_DIR}/${domain}.db"; then
            echo_error "CRITICAL: rollback failed for ${domain}; manually inspect ${zone_file}."
        fi
        return 1
    fi
    echo_success "Tracked TXT record deleted for ${domain}."
    return 0
}

# Function    : process_add
# Description : Processes every selected zone and reports aggregate results.
# Arguments   : None
# Returns     : 0 when all selected zones succeed, 1 otherwise
process_add() {
    local domain processed=0 failed=0
    for domain in "${DOMAINS[@]}"; do
        if add_domain "$domain"; then
            processed=$((processed + 1))
        else
            failed=$((failed + 1))
        fi
    done
    echo_info "Add phase finished: ${processed} successful, ${failed} failed or skipped."
    ((failed == 0))
}

# Function    : process_delete
# Description : Processes manifest entries, optionally restricted by the input domain list.
# Arguments   : None
# Returns     : 0 when all selected entries succeed, 1 otherwise
process_delete() {
    local line domain processed=0 failed=0 selected=0 rc
    local -a manifest_lines=()

    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" ]] && continue
        manifest_lines+=("$line")
    done < "$MANIFEST_FILE"

    for line in "${manifest_lines[@]}"; do
        domain="${line%%$'\t'*}"
        if [[ -n "$INPUT_FILE" ]] && ! domain_in_list "$domain"; then
            continue
        fi
        selected=$((selected + 1))
        if delete_manifest_entry "$line"; then
            processed=$((processed + 1))
        else
            rc=$?
            if ((rc != 2)); then
                failed=$((failed + 1))
            fi
        fi
    done

    if ((selected == 0)); then
        echo_warning "No manifest records matched the selected domains."
    fi
    echo_info "Delete phase finished: ${processed} successful, ${failed} failed."
    ((failed == 0))
}

# Function    : main
# Description : Coordinates parsing, validation, confirmation and selected operation.
# Arguments   : $@ - command-line arguments
# Returns     : Standard TSL3 exit code
main() {
    local answer rc
    parse_arguments "$@" || return $?
    echo_info "Version ${SCRIPT_VERSION}"
    [[ "$VERBOSE_ENABLED" == "true" ]] && echo_trace "Verbose logging enabled."

    validate_configuration || return $?
    if [[ "$MODE" == "add" || -n "$INPUT_FILE" ]]; then
        load_domains || return "$TSL3_EXIT_ERROR"
    fi

    if [[ "$TSL3_DRY_RUN" != "true" && "$CONFIRM_ENABLED" != "true" ]]; then
        if [[ ! -t 0 ]]; then
            echo_error "Non-interactive execution requires --yes (or use --dry-run)."
            return "$TSL3_EXIT_USAGE"
        fi
        echo_warning "This will run the ${MODE} operation. Selected domains: ${#DOMAINS[@]} (zero means all manifest entries for delete)."
        echo_warning "Continue? Enter y to proceed; any other response cancels."
        read -r answer
        [[ "$answer" =~ ^[Yy]$ ]] || { echo_notice "Operation cancelled by user."; return "$TSL3_EXIT_OK"; }
    fi

    if [[ "$MODE" == "add" ]]; then
        process_add
        rc=$?
    else
        process_delete
        rc=$?
    fi
    ((rc == 0)) || return "$TSL3_EXIT_ERROR"
    return "$TSL3_EXIT_OK"
}

main "$@"
