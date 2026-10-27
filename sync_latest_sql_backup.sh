#!/usr/bin/env bash


TSL3_SCRIPT_NAME="sync_latest_sql_backup"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : sync_latest_sql_backup.sh
# Description : Rsyncs the latest SQL backups (sql1, sql2) of every source server
#               from backup18 / backup22 to the central backup server backup17.
#               Source backups are never deleted or modified; rsync --delete is
#               not used. Dry-run is the default; --execute performs the transfer.
# Team        : Tech Support L3
# Author      : Ar.hosseini 
# Version     : 1.0.0
# Usage       : sync_latest_sql_backup.sh [--dry-run | --execute] [-h|--help] [-V|--version]
# Options     : --dry-run      Simulate the transfers (default)
#               --execute      Perform the actual transfers
#               -h, --help     Show usage
#               -V, --version  Show script version
# Requires    : root, rsync, ssh, find, sort, hostname; SSH key
#               /root/.ssh/backup17_sync; runs on backup18 or backup22 only
# Exit codes  : 0 OK, 1 error (including any failed transfer), 2 usage,
#               3 dependency, 4 permission
# Files       : none
# ==========================================================

# Deliberate: catch typos in variable names; failures are checked explicitly.
set -u
umask 077

SCRIPT_VERSION="1.0.0"

DEST="root@backup17"
SSH_PORT=3131
SSH_KEY="/root/.ssh/backup17_sync"
DEST_BASE="/home/backupeu"

# Safe default: simulate unless --execute is given.
TSL3_DRY_RUN="true"

# -n: ssh must not read stdin, which holds the script itself under "curl ... | bash".
SSH_OPTS=(
    -n
    -i "$SSH_KEY"
    -p "$SSH_PORT"
    -o BatchMode=yes
    -o ConnectTimeout=15
)

# rsync -e takes the remote shell as one string; all parts are constants.
RSYNC_RSH="ssh -i $SSH_KEY -p $SSH_PORT -o BatchMode=yes -o ConnectTimeout=15"

HOST_SHORT=""
SOURCE_SERVERS=()
RSYNC_BASE_ARGS=()
SUCCESS=0
FAILED=0
SKIPPED=0

# Function    : print_help
# Description : Prints usage information.
# Arguments   : None
# Returns     : Exits with status 0
print_help() {
    cat <<EOF
${SCRIPT_NAME} ${SCRIPT_VERSION}

Usage:
  ${SCRIPT_NAME}.sh [options]

Options:
  --dry-run          Simulate the transfers (default)
  --execute          Perform the actual transfers
  -h, --help         Show this help message
  -V, --version      Show script version

Run on backup18 or backup22. Review a dry-run log before using --execute.
Long transfers: run inside tmux (tmux new -s sql-sync).
EOF
    exit "$TSL3_EXIT_OK"
}

# Function    : parse_arguments
# Description : Parses command-line options.
# Arguments   : $@ - All command-line arguments
# Returns     : 0 on success, 2 on an unknown option
parse_arguments() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run) TSL3_DRY_RUN="true" ;;
            --execute) TSL3_DRY_RUN="false" ;;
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

# Function    : select_source_servers
# Description : Chooses the allowlisted source servers for this backup host.
# Arguments   : None
# Returns     : 0 on a supported host, 1 otherwise
select_source_servers() {
    HOST_SHORT=$(hostname -s)
    case "$HOST_SHORT" in
        backup18)
            SOURCE_SERVERS=(
                pendar sadra sahab saman sonic03 sonic07 soroush
                wh022 wh026
                lh254 lh264 lh420 lh600 lh700 lh740 lh750 cp10
            )
            ;;
        backup22)
            SOURCE_SERVERS=(
                lh274 lh284 lh490 lh500 lh610 lh620 lh630 lh640
                lh650 lh660 lh670 lh680 lh690 lh710 lh730
                sepidar sonic sonic04 sonic05 sonic06 sonic08
            )
            ;;
        *)
            echo_error "Unsupported source hostname: ${HOST_SHORT}"
            return 1
            ;;
    esac
    return 0
}

# Function    : build_rsync_args
# Description : Fills RSYNC_BASE_ARGS with the rsync options shared by both modes.
# Arguments   : None
# Returns     : 0
build_rsync_args() {
    RSYNC_BASE_ARGS=(
        -a
        --no-owner
        --no-group
        --partial
        --human-readable
        --info=progress2
    )
    # rsync's own dry-run shows exactly what would be transferred.
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        RSYNC_BASE_ARGS+=(--dry-run)
    fi
}

# Function    : sync_flat_zip
# Description : Windows servers keep ZIP files directly in sqlN (no dated subdirectories).
# Arguments   : $1 - server, $2 - sql directory name, $3 - source base, $4 - destination server dir
# Returns     : 0
sync_flat_zip() {
    local server="$1" sql="$2" src_base="$3" dest_server="$4"
    local zip_files=()
    local rsync_args=()

    echo_info "MODE: Flat ZIP backups"
    echo_info "SOURCE: ${src_base}/"
    echo_info "DEST: ${DEST}:${dest_server}/${sql}/"

    shopt -s nullglob
    zip_files=("$src_base"/*.zip "$src_base"/*.ZIP)
    shopt -u nullglob

    if (( ${#zip_files[@]} == 0 )); then
        echo_warning "SKIP: No ZIP files found in ${src_base}"
        SKIPPED=$((SKIPPED + 1))
        return 0
    fi

    # The remote path is built only from allowlisted server names and fixed text.
    if ! ssh "${SSH_OPTS[@]}" "$DEST" "mkdir -p '${dest_server}/${sql}'"; then
        echo_error "Cannot create destination directory"
        FAILED=$((FAILED + 1))
        return 0
    fi

    rsync_args=("${RSYNC_BASE_ARGS[@]}" --include='*.zip' --include='*.ZIP' --exclude='*')

    if rsync "${rsync_args[@]}" \
        -e "$RSYNC_RSH" \
        "${src_base}/" \
        "${DEST}:${dest_server}/${sql}/" >> "$LOG_FILE" 2>&1; then
        echo_success "SUCCESS: ZIP sync ${server}/${sql}"
        SUCCESS=$((SUCCESS + 1))
    else
        echo_error "ZIP sync failed ${server}/${sql} (see log)"
        FAILED=$((FAILED + 1))
    fi
    return 0
}

# Function    : sync_latest_dated
# Description : Linux and cPanel servers: syncs only the latest dated directory
#               (YYYY-MM-DD or YYYY_MM_DD).
# Arguments   : $1 - server, $2 - sql directory name, $3 - source base, $4 - destination server dir
# Returns     : 0
sync_latest_dated() {
    local server="$1" sql="$2" src_base="$3" dest_server="$4"
    local path dir_name normalized latest_line latest src dest_path
    local candidates=()
    local rsync_args=()

    while IFS= read -r -d '' path; do
        dir_name="${path##*/}"
        if [[ "$dir_name" =~ ^[0-9]{4}[-_][0-9]{2}[-_][0-9]{2}$ ]]; then
            # Sort key uses "-" so both naming styles compare correctly.
            normalized="${dir_name//_/-}"
            candidates+=("$normalized"$'\t'"$dir_name")
        fi
    done < <(
        find "$src_base" -mindepth 1 -maxdepth 1 \
            -type d -print0
    )

    if (( ${#candidates[@]} == 0 )); then
        echo_warning "SKIP: No dated backup directory: ${src_base}"
        SKIPPED=$((SKIPPED + 1))
        return 0
    fi

    # Sort on the normalized date (field 1) and keep the newest entry.
    latest_line=$(
        printf '%s\n' "${candidates[@]}" |
            LC_ALL=C sort -t $'\t' -k1,1 |
            tail -n 1
    )

    latest="${latest_line#*$'\t'}"
    src="${src_base}/${latest}"
    dest_path="${dest_server}/${sql}/${latest}"

    echo_info "LATEST BACKUP: ${latest}"
    echo_info "SOURCE: ${src}/"
    echo_info "DEST: ${DEST}:${dest_path}/"

    # The remote path is built from allowlisted names and a regex-checked date only.
    if ! ssh "${SSH_OPTS[@]}" "$DEST" "mkdir -p '${dest_path}'"; then
        echo_error "Cannot create destination: ${dest_path}"
        FAILED=$((FAILED + 1))
        return 0
    fi

    rsync_args=("${RSYNC_BASE_ARGS[@]}")

    if rsync "${rsync_args[@]}" \
        -e "$RSYNC_RSH" \
        "${src}/" \
        "${DEST}:${dest_path}/" >> "$LOG_FILE" 2>&1; then
        echo_success "SUCCESS: ${server}/${sql}/${latest}"
        SUCCESS=$((SUCCESS + 1))
    else
        echo_error "rsync failed: ${server}/${sql}/${latest} (see log)"
        FAILED=$((FAILED + 1))
    fi
    return 0
}

# Function    : main
# Description : Verifies SSH access and syncs the latest backups of every source server.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    local bin server sql src_base dest_server

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"
    require_root || return "$TSL3_EXIT_PERMISSION"
    for bin in rsync ssh find sort tail hostname; do
        if ! check_binary "$bin"; then
            echo_error "Required dependency not found: ${bin}"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
    done
    if [[ ! -r "$SSH_KEY" ]]; then
        echo_error "SSH key not found or not readable: ${SSH_KEY}"
        return "$TSL3_EXIT_DEPENDENCY"
    fi
    select_source_servers || return "$TSL3_EXIT_ERROR"
    build_rsync_args

    log_separator
    echo_info "SOURCE: ${HOST_SHORT}"
    echo_info "DESTINATION: ${DEST}:${DEST_BASE}"
    echo_info "DRY_RUN: ${TSL3_DRY_RUN}"
    log_separator

    # Verify SSH authentication before processing backups.
    if ! ssh "${SSH_OPTS[@]}" "$DEST" "mkdir -p '${DEST_BASE}'"; then
        echo_error "FATAL: SSH connection or destination initialization failed."
        return "$TSL3_EXIT_ERROR"
    fi

    for server in "${SOURCE_SERVERS[@]}"; do

        # Fixed allowlist is used, but validate before building remote paths.
        if ! check_regex "$server" "^[a-zA-Z0-9_-]+$"; then
            echo_error "Invalid server name: ${server}"
            FAILED=$((FAILED + 1))
            continue
        fi

        log_separator
        echo_notice "SERVER: ${server}"

        for sql in sql1 sql2; do
            src_base="/home/${server}/${sql}"
            dest_server="${DEST_BASE}/${server}"

            if [[ ! -d "$src_base" ]]; then
                echo_warning "SKIP: Missing directory: ${src_base}"
                SKIPPED=$((SKIPPED + 1))
                continue
            fi

            # Windows backup directories contain ZIP files directly,
            # without date-named subdirectories.
            if [[ "$server" == wh* ]]; then
                sync_flat_zip "$server" "$sql" "$src_base" "$dest_server"
            else
                sync_latest_dated "$server" "$sql" "$src_base" "$dest_server"
            fi
        done
    done

    log_separator
    echo_info "SOURCE: ${HOST_SHORT}"
    echo_info "SUCCESSFUL OPERATIONS: ${SUCCESS}"
    echo_info "FAILED OPERATIONS: ${FAILED}"
    echo_info "SKIPPED OPERATIONS: ${SKIPPED}"
    echo_info "DRY_RUN: ${TSL3_DRY_RUN}"
    echo_info "LOG: ${LOG_FILE}"
    log_separator

    if [[ "$FAILED" -gt 0 ]]; then
        return "$TSL3_EXIT_ERROR"
    fi
    return "$TSL3_EXIT_OK"
}

main "$@"
