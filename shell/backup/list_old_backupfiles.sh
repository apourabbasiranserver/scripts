#!/usr/bin/env bash


TSL3_SCRIPT_NAME="list_old_backupfiles"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : list_old_backupfiles.sh
# Description : Reports backup archives older than 60 days in the weekly
#               directories of DirectAdmin backup servers: /home/lh*/weekly*
#               (.tar.gz, .tar.zst) and /home/wh*/weekly* (.zip).
# Team        : Tech Support L3
# Author      : sh.rahimpour
# Version     : 1.0.0
# Usage       : list_old_backupfiles.sh [-h|--help] [-V|--version]
# Options     : -h, --help      Show usage
#               -V, --version   Show script version
# Requires    : find, du, stat, awk, sed, sort, uniq, grep; read access to
#               /home/lh* and /home/wh* (normally root). Read-only, nothing is deleted.
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

SCRIPT_VERSION="1.0.0"

MAX_AGE_DAYS=60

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
  -h, --help         Show this help message
  -V, --version      Show script version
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

# Function    : main
# Description : Lists old backup files with size and age, then counts them per home folder.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    local bin file size mtime_epoch now_epoch diff_months total line count id
    local search_dirs=()
    local files=()

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"

    for bin in find du stat awk sed sort uniq grep; do
        if ! check_binary "$bin"; then
            echo_error "Required dependency not found: ${bin}"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
    done
    is_root || echo_warning "Not running as root; some backup directories may be unreadable."

    shopt -s nullglob
    search_dirs=(/home/lh*/weekly*)
    shopt -u nullglob
    if [[ ${#search_dirs[@]} -gt 0 ]]; then
        mapfile -t files < <(find "${search_dirs[@]}" \
            -type f \
            \( -name "*.tar.gz" -o -name "*.tar.zst" \) \
            -mtime +"$MAX_AGE_DAYS" \
            -print)
    fi

    shopt -s nullglob
    search_dirs=(/home/wh*/weekly*)
    shopt -u nullglob
    if [[ ${#search_dirs[@]} -gt 0 ]]; then
        mapfile -t -O "${#files[@]}" files < <(find "${search_dirs[@]}" \
            -type f \
            -name "*.zip" \
            -mtime +"$MAX_AGE_DAYS" \
            -print)
    fi

    if [[ ${#files[@]} -eq 0 ]]; then
        echo_info "nothing found"
        return "$TSL3_EXIT_OK"
    fi

    echo_info "===== File Sizes With Age ====="
    now_epoch=$(date +%s)
    for file in "${files[@]}"; do
        size=$(du -sh "$file" | awk '{print $1}')
        mtime_epoch=$(stat -c %Y "$file")
        # Seconds -> days -> months (30-day months; an approximation is enough here).
        diff_months=$(( (now_epoch - mtime_epoch) / 60 / 60 / 24 / 30 ))
        printf -v line "%-8s %-3s months ago  %s" "$size" "$diff_months" "$file"
        echo_message "$line"
    done

    total=$(du -sch "${files[@]}" | grep total)
    echo_info "$total"

    echo_info "===== Count per Home Folder ====="
    # Field 3 of /home/lhNNN/... (or /home/whNNN/...) is the home folder name; count files per folder.
    while read -r count id; do
        echo_message "${id}    ${count}"
    done < <(printf '%s\n' "${files[@]}" | awk -F'/' '{print $3}' | sort | uniq -c)
    return "$TSL3_EXIT_OK"
}

main "$@"
