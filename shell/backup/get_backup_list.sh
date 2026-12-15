#!/usr/bin/env bash

# Set this to the script filename without the .sh suffix.
# shellcheck disable=SC2034 # Consumed by loader.sh after it is sourced.
TSL3_SCRIPT_NAME="get_backup_list"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
# shellcheck disable=SC1090,SC1091 # The loader is downloaded at runtime and cannot be followed statically.
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : get_backup_list.sh
# Description : Builds the list of backup archives stored in the weekly
#               directories of this backup server (DirectAdmin, cPanel and
#               Plesk) together with the latest cluster user size logs, and
#               uploads them over FTP to the central server. cPanel servers
#               have no size log, so their user list is built from the newest
#               backup directories. The previous list is kept when no backup
#               is found.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.2.0
# Usage       : get_backup_list.sh [--dry-run] [-h|--help] [-V|--version]
# Options     : --dry-run       Build the list but do not touch the FTP server
#               -h, --help      Show usage
#               -V, --version   Show script version
# Requires    : root, lftp, awk, sed, grep, stat, date, hostname, mktemp;
#               credentials file with FTP_HOST, FTP_USER and FTP_PASS
#               (owned by root, permission 600)
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : /root/.backup_ftp.cred (read)
#               /home/iolog/cluster_bck_log/cluster_user_sizes-*.log (read)
# ==========================================================

SCRIPT_VERSION="1.2.0"

# -------------- CONSTANTS / GLOBAL VARIABLES --------------
CRED_FILE="/root/.backup_ftp.cred"
LOG_DIR="/home/iolog/cluster_bck_log"
KEEP_DAYS=35
# cPanel servers without a cluster log: users are taken from the newest N backup cycles.
CPANEL_KEEP_CYCLES=2
# Values that end up inside lftp command files: no quotes, spaces or control characters.
FTP_VALUE_REGEX='^[A-Za-z0-9._@:/+=%,-]+$'
SERVER_NAME_REGEX='^[A-Za-z0-9][A-Za-z0-9._-]*$'
CPANEL_USER_REGEX='^[A-Za-z0-9][A-Za-z0-9._-]*$'
REMOTE_USERS_FILE_REGEX='^[A-Za-z0-9][A-Za-z0-9._-]*_users_([0-9]{4}-[0-9]{2}-[0-9]{2})\.txt$'

WORKDIR=""
BODY=""
FINAL=""
LFTP_CMDS=""
CURRENT_HOST=""
ENTRIES=0
USERS_META=""
UPLOAD_CMDS=""
PRUNE_CMDS=""
declare -A HAS_LOG=()
LFTP_BASE=""
FTP_HOST=""
FTP_USER=""
FTP_PASS=""

# Function    : print_help
# Description : Prints usage information.
# Arguments   : None
# Returns     : Exits with status 0
print_help() {
    cat <<EOF
${SCRIPT_NAME} ${SCRIPT_VERSION}

Builds the backup list of this server (DirectAdmin, cPanel, Plesk) and
uploads it, with the latest cluster user size logs, to the central FTP server.

Usage:
  ${SCRIPT_NAME}.sh [options]

Options:
  --dry-run          Build the list but do not touch the FTP server
  -h, --help         Show this help message
  -V, --version      Show script version

Credentials:
  ${CRED_FILE} (root, mode 600) must define FTP_HOST, FTP_USER and FTP_PASS.
EOF
    exit "$TSL3_EXIT_OK"
}

# Function    : cleanup
# Description : Removes the temporary work directory without replacing the loader EXIT trap.
# Arguments   : None
# Returns     : Status of the removal
cleanup() {
    if [[ -n "$WORKDIR" && -d "$WORKDIR" ]]; then
        rm -rf -- "$WORKDIR"
    fi
}

# Function    : cleanup_and_log
# Description : Cleans temporary files and preserves the loader's EXIT logging.
# Arguments   : None
# Returns     : Original script exit status
cleanup_and_log() {
    local exit_code=$?
    cleanup
    log_end "$exit_code"
    return "$exit_code"
}
trap cleanup_and_log EXIT

# Function    : parse_arguments
# Description : Parses command-line options.
# Arguments   : $@ - All command-line arguments
# Returns     : 0 on success, 2 on an unknown option
parse_arguments() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run) TSL3_DRY_RUN="true" ;;
            -h|--help) print_help ;;
            -V|--version)
                echo "${SCRIPT_NAME} ${SCRIPT_VERSION}"
                exit "$TSL3_EXIT_OK"
                ;;
            *)
                echo_error "Unknown option: $1"
                return 2
                ;;
        esac
        shift
    done
    return 0
}

# Function    : check_dependencies
# Description : Checks every external command used by this script.
# Arguments   : None
# Returns     : 0 when all dependencies exist, 1 otherwise
check_dependencies() {
    local bin
    for bin in lftp awk sed grep stat date hostname mktemp ls basename wc cat; do
        if ! check_binary "$bin"; then
            echo_error "Required dependency not found: ${bin}"
            return 1
        fi
    done
}

# Function    : load_credentials
# Description : Validates the credentials file (exists, owned by root, mode 600)
#               and loads FTP_HOST, FTP_USER and FTP_PASS from it.
# Arguments   : None
# Returns     : 0 on success, 1 on any problem
load_credentials() {
    if [[ ! -f "$CRED_FILE" ]]; then
        echo_error "Credential file not found: ${CRED_FILE}"
        return 1
    fi
    if [[ "$(stat -c %a "$CRED_FILE")" != "600" ]]; then
        echo_error "${CRED_FILE} must have permission 600"
        return 1
    fi
    if [[ "$(stat -c %U "$CRED_FILE")" != "root" ]]; then
        echo_error "${CRED_FILE} must be owned by root"
        return 1
    fi
    # The file is root-only (checked above), so sourcing it is safe.
    # shellcheck disable=SC1090
    . "$CRED_FILE"
    if [[ -z "${FTP_HOST:-}" || -z "${FTP_USER:-}" || -z "${FTP_PASS:-}" ]]; then
        echo_error "FTP_HOST / FTP_USER / FTP_PASS missing in ${CRED_FILE}"
        return 1
    fi
    # These values are written into lftp command files, so quotes and spaces are refused.
    if ! check_regex "$FTP_HOST" "$FTP_VALUE_REGEX" \
        || ! check_regex "$FTP_USER" "$FTP_VALUE_REGEX" \
        || ! check_regex "$FTP_PASS" "$FTP_VALUE_REGEX"; then
        echo_error "FTP_HOST / FTP_USER / FTP_PASS in ${CRED_FILE} contain unsupported characters"
        return 1
    fi
    return 0
}

# Function    : collect_backups
# Description : Scans the weekly directories for DirectAdmin, cPanel and Plesk
#               archives and writes one "user | host | owner | size | date | panel | path"
#               line per archive to $BODY.
# Arguments   : None
# Returns     : 0 always
collect_backups() {
    local perms links owner group size date time path filename name_no_ext username owner_server

    # DirectAdmin: /home/<owner>/weekly*/<name>.<user>.tar*
    while read -r perms links owner group size date time path; do
        [[ -z "$path" ]] && continue
        filename=$(basename "$path")
        name_no_ext=${filename%%.tar*}
        username=$(echo "$name_no_ext" | awk -F'.' '{print $NF}')
        owner_server=$(echo "$path" | awk -F'/' '{print $3}')
        echo "$username | $CURRENT_HOST | $owner_server | $size | $date $time | DirectAdmin | $path" >> "$BODY"
    done < <(ls -lha --time-style=long-iso /home/*/weekly*/*.tar* 2>/dev/null)

    # cPanel: /home/<owner>/weekly*/<dir>/cpmove-<user>.tar*
    while read -r perms links owner group size date time path; do
        [[ -z "$path" ]] && continue
        filename=$(basename "$path")
        name_no_ext=${filename%%.tar*}
        username=${name_no_ext#cpmove-}
        owner_server=$(echo "$path" | awk -F'/' '{print $3}')
        echo "$username | $CURRENT_HOST | $owner_server | $size | $date $time | CPanel | $path" >> "$BODY"
    done < <(ls -lha --time-style=long-iso /home/*/weekly*/*/cpmove-*.tar* 2>/dev/null)

    # Plesk: /home/<owner>/weekly*/<user>.zip
    while read -r perms links owner group size date time path; do
        [[ -z "$path" ]] && continue
        filename=$(basename "$path")
        username=${filename%%.zip*}
        owner_server=$(echo "$path" | awk -F'/' '{print $3}')
        echo "$username | $CURRENT_HOST | $owner_server | $size | $date $time | Plesk | $path" >> "$BODY"
    done < <(ls -lha --time-style=long-iso /home/*/weekly*/*.zip 2>/dev/null)

    ENTRIES=$(wc -l < "$BODY")
    return 0
}

# Function    : prepare_user_logs
# Description : Finds the latest cluster user size log of every server and prepares
#               the lftp upload commands (dated copy and stable copy) in $UPLOAD_CMDS
#               and the "#USERS" metadata lines in $USERS_META.
# Arguments   : None
# Returns     : 0 always
prepare_user_logs() {
    local latest_logs filepath server_name fname raw_date log_date date_src dated stable

    # Newest log first; the awk keeps only the first (newest) log of each server.
    # The server name is the file name without the "cluster_user_sizes-" prefix
    # and without the "-YYYY-Mon-DD.log" suffix.
    latest_logs=$(ls -t "$LOG_DIR"/cluster_user_sizes-*.log 2>/dev/null | awk '
    {
        filepath = $0
        n = split(filepath, a, "/")
        filename = a[n]
        tmp = filename
        sub(/^cluster_user_sizes-/, "", tmp)
        sub(/-[0-9]{4}-[a-zA-Z]{3}-[0-9]{2}\.log$/, "", tmp)
        if (tmp != "" && !seen[tmp]++) print filepath "|" tmp
    }')

    [[ -z "$latest_logs" ]] && return 0

    while IFS='|' read -r filepath server_name; do
        [[ -z "$server_name" ]] && continue
        # The name becomes part of FTP file names and lftp commands.
        if ! check_regex "$server_name" "$SERVER_NAME_REGEX"; then
            echo_warning "Skipping log with an unsupported server name: ${server_name}"
            continue
        fi
        fname=$(basename "$filepath")

        # Real date of the log, taken from its own name (e.g. 2026-Oct-14).
        raw_date=$(echo "$fname" | grep -oE '[0-9]{4}-[a-zA-Z]{3}-[0-9]{2}\.log$' | sed 's/\.log$//')
        log_date=""
        date_src="name"
        if [[ -n "$raw_date" ]]; then
            log_date=$(date -d "${raw_date:9:2} ${raw_date:5:3} ${raw_date:0:4}" +%F 2>/dev/null)
        fi
        if [[ -z "$log_date" ]]; then
            log_date=$(date -r "$filepath" +%F)
            date_src="mtime"
        fi

        HAS_LOG["${server_name,,}"]=1
        queue_users_file "$filepath" "$server_name" "$log_date" "$date_src"
    done <<< "$latest_logs"
    return 0
}

# Function    : queue_users_file
# Description : Adds the "#USERS" metadata line and the lftp commands that upload a
#               users file as a dated copy and a stable copy.
# Arguments   : $1 - Local users file, $2 - Server name, $3 - Date (YYYY-MM-DD), $4 - Date source
# Returns     : 0 always
queue_users_file() {
    local filepath="$1" server_name="$2" log_date="$3" date_src="$4"
    local dated="${server_name}_users_${log_date}.txt"
    local stable="${server_name}_users.txt"

    USERS_META+="#USERS | $server_name | log_date=$log_date | src=$date_src"$'\n'
    # Dated copy (idempotent: a stale log keeps overwriting the same dated name).
    UPLOAD_CMDS+="put \"$filepath\" -o \".$dated.tmp\""$'\n'
    UPLOAD_CMDS+="rm -f \"$dated\""$'\n'
    UPLOAD_CMDS+="mv \".$dated.tmp\" \"$dated\""$'\n'
    # Stable copy for the current panel.
    UPLOAD_CMDS+="put \"$filepath\" -o \".$stable.tmp\""$'\n'
    UPLOAD_CMDS+="rm -f \"$stable\""$'\n'
    UPLOAD_CMDS+="mv \".$stable.tmp\" \"$stable\""$'\n'
    return 0
}

# Function    : prepare_cpanel_user_lists
# Description : cPanel servers have no cluster user size log, so their users would never
#               reach the panel. For every cPanel owner that has no log, the user list is
#               built from the cpmove archives of its newest $CPANEL_KEEP_CYCLES backup
#               directories (weekly*/<date>/), written as a names-only users file
#               (sizes are unknown) and queued for upload like a normal log.
# Arguments   : None
# Returns     : 0 always
prepare_cpanel_user_lists() {
    local owner user today file count
    local -A owner_users=()
    local -A owner_count=()

    today=$(date +%F)

    # owner<TAB>user pairs of the newest cycles. A cycle is the directory that holds
    # the cpmove file; names such as 2026_11_09 sort correctly as plain text.
    while IFS=$'\t' read -r owner user; do
        [[ -z "$owner" || -z "$user" ]] && continue
        [[ -n "${HAS_LOG[${owner,,}]:-}" ]] && continue
        if ! check_regex "$owner" "$SERVER_NAME_REGEX" || ! check_regex "$user" "$CPANEL_USER_REGEX"; then
            echo_warning "Skipping cPanel user with an unsupported name: ${owner}/${user}"
            continue
        fi
        owner_users[$owner]+="'${user}', "
        owner_count[$owner]=$(( ${owner_count[$owner]:-0} + 1 ))
    done < <(
        awk -F' [|] ' '
            $6 == "CPanel" {
                n = split($7, a, "/")
                if (n >= 2 && $1 != "" && $3 != "") print $3 "\t" a[n - 1] "\t" $1
            }' "$BODY" \
            | LC_ALL=C sort -t $'\t' -k1,1 -k2,2r \
            | awk -F'\t' -v keep="$CPANEL_KEEP_CYCLES" '
                $1 != owner { owner = $1; last = ""; rank = 0 }
                $2 != last  { last = $2; rank++ }
                rank <= keep { print $1 "\t" $3 }' \
            | LC_ALL=C sort -u
    )

    [[ ${#owner_users[@]} -eq 0 ]] && return 0

    for owner in "${!owner_users[@]}"; do
        file="${WORKDIR}/cpanel_${owner}_users.txt"
        count=${owner_count[$owner]}
        user="${owner_users[$owner]}"
        printf '[%s]\n' "${user%, }" > "$file" || continue
        queue_users_file "$file" "$owner" "$today" "backups"
        echo_info "cPanel server without a user log: ${owner} (${count} users from backups)"
    done
    return 0
}

# Function    : build_final_list
# Description : Writes the final backup list, with a metadata header, to $FINAL.
# Arguments   : None
# Returns     : Status of the write
build_final_list() {
    {
        echo "#META | generated_at=$(date '+%Y-%m-%d %H:%M:%S') | host=$CURRENT_HOST | entries=$ENTRIES"
        [[ -n "$USERS_META" ]] && printf '%s' "$USERS_META"
        cat "$BODY"
    } > "$FINAL"
}

# Function    : prepare_prune_commands
# Description : Lists the remote directory and prepares the lftp commands that
#               remove dated user files older than KEEP_DAYS into $PRUNE_CMDS.
# Arguments   : None
# Returns     : 0 always (a failed listing only means nothing is pruned)
prepare_prune_commands() {
    local remote_list cutoff rname

    echo_info "Checking old dated files on FTP..."
    cat > "$LFTP_CMDS" <<EOF
${LFTP_BASE}
mkdir -p "${CURRENT_HOST}"
cd "${CURRENT_HOST}"
cls -1
quit
EOF
    remote_list=$(lftp -f "$LFTP_CMDS" 2>/dev/null)
    if [[ -z "$remote_list" ]]; then
        echo_warning "Could not list the remote directory; old files are not pruned this run."
        return 0
    fi

    cutoff=$(date -d "$KEEP_DAYS days ago" +%F)
    while read -r rname; do
        # The name comes from the FTP server and is used in a command: accept only the expected shape.
        [[ "$rname" =~ $REMOTE_USERS_FILE_REGEX ]] || continue
        if [[ "${BASH_REMATCH[1]}" < "$cutoff" ]]; then
            PRUNE_CMDS+="rm -f \"$rname\""$'\n'
        fi
    done <<< "$remote_list"
    return 0
}

# Function    : upload_to_ftp
# Description : Uploads the list and the user logs (temporary name, then rename)
#               and removes old dated files.
# Arguments   : None
# Returns     : 0 on success, 1 when the upload fails
upload_to_ftp() {
    echo_info "Uploading list and logs to FTP..."
    cat > "$LFTP_CMDS" <<EOF
${LFTP_BASE}
mkdir -p "${CURRENT_HOST}"
cd "${CURRENT_HOST}"
put "${FINAL}" -o ".backuplist.txt.tmp"
rm -f "backuplist.txt"
mv ".backuplist.txt.tmp" "backuplist.txt"
${UPLOAD_CMDS}
${PRUNE_CMDS}
quit
EOF
    lftp -f "$LFTP_CMDS"
}

# Function    : main
# Description : Collects the backup list and uploads it to the central FTP server.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "Dry-run mode: the FTP server will not be touched."
    fi

    require_root || return "$TSL3_EXIT_PERMISSION"
    check_dependencies || return "$TSL3_EXIT_DEPENDENCY"
    load_credentials || return "$TSL3_EXIT_ERROR"

    CURRENT_HOST=$(hostname -s)
    if ! check_regex "$CURRENT_HOST" "$SERVER_NAME_REGEX"; then
        echo_error "Unsupported host name: ${CURRENT_HOST}"
        return "$TSL3_EXIT_ERROR"
    fi

    if ! WORKDIR=$(mktemp -d "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX"); then
        echo_error "Cannot create a temporary directory in ${TSL3_TMP_DIR}"
        return "$TSL3_EXIT_ERROR"
    fi
    BODY="${WORKDIR}/body.txt"
    FINAL="${WORKDIR}/backuplist.txt"
    LFTP_CMDS="${WORKDIR}/lftp.cmds"
    : > "$BODY"

    collect_backups
    echo_info "Backup archives found: ${ENTRIES}"

    # Never replace a good list with an empty one (e.g. disk not mounted).
    if [[ "$ENTRIES" -eq 0 ]]; then
        echo_error "No backups found, aborting upload to keep the previous list."
        return "$TSL3_EXIT_ERROR"
    fi

    prepare_user_logs
    prepare_cpanel_user_lists
    build_final_list || { echo_error "Cannot write the final list."; return "$TSL3_EXIT_ERROR"; }

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] Would upload the list (${ENTRIES} entries) to ${FTP_HOST}:${CURRENT_HOST}/"
        echo_success "DRY-RUN COMPLETE"
        return "$TSL3_EXIT_OK"
    fi

    # The lftp command files hold the FTP password; they live in the 0700 work directory.
    LFTP_BASE="set net:max-retries 2
set net:timeout 20
open -u \"${FTP_USER}\",\"${FTP_PASS}\" \"${FTP_HOST}\""

    prepare_prune_commands
    if ! upload_to_ftp; then
        echo_error "FTP upload failed."
        return "$TSL3_EXIT_ERROR"
    fi

    echo_success "Uploaded to FTP directory: ${CURRENT_HOST}/"
    return "$TSL3_EXIT_OK"
}

main "$@"
