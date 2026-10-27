#!/usr/bin/env bash


TSL3_SCRIPT_NAME="list_lh_backups_csv"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : list_lh_backups_csv.sh
# Description : Lists weekly backup archives (*.tar.gz, *.tar.zst) under
#               /home/lh*/weekly* and writes them, newest first, to a CSV file.
# Team        : Tech Support L3
# Author      : sh.rahimpour
# Version     : 1.0.0
# Usage       : list_lh_backups_csv.sh [--output-dir=DIR] [-h|--help] [-V|--version]
# Options     : --output-dir=DIR  Directory for the CSV file (default: /var/www/html)
#               -h, --help        Show usage
#               -V, --version     Show script version
# Requires    : find, sort, awk, date, sed, hostname; write access to the output
#               directory and read access to /home/lh* (normally root)
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

# Deliberate: the CSV must not be reported as saved when a step fails.
set -euo pipefail

SCRIPT_VERSION="1.0.0"

OUTPUT_DIR="/var/www/html"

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
  --output-dir=DIR   Directory for the CSV file (default: /var/www/html)
  -h, --help         Show this help message
  -V, --version      Show script version
EOF
    exit "$TSL3_EXIT_OK"
}

# Function    : parse_arguments
# Description : Parses command-line options.
# Arguments   : $@ - All command-line arguments
# Returns     : 0 on success, 2 on an unknown or empty option
parse_arguments() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --output-dir=*)
                OUTPUT_DIR="${1#*=}"
                [[ -n "$OUTPUT_DIR" ]] || { echo_error "--output-dir needs a value."; return 2; }
                ;;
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
# Description : Builds the CSV backup list.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    local bin host_short outfile line epoch path size date time size_gb safe_path
    local search_dirs=()
    local lines=()

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"

    for bin in find sort awk date sed hostname; do
        if ! check_binary "$bin"; then
            echo_error "Required dependency not found: ${bin}"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
    done
    if [[ ! -d "$OUTPUT_DIR" ]]; then
        echo_error "Output directory not found: ${OUTPUT_DIR}"
        return "$TSL3_EXIT_ERROR"
    fi
    if [[ ! -w "$OUTPUT_DIR" ]]; then
        echo_error "Output directory is not writable: ${OUTPUT_DIR}"
        return "$TSL3_EXIT_PERMISSION"
    fi

    host_short=$(hostname -s)
    outfile="${OUTPUT_DIR%/}/${host_short}_lh_backups_$(date +%F).csv"

    shopt -s nullglob
    search_dirs=(/home/lh*/weekly*)
    shopt -u nullglob
    if [[ ${#search_dirs[@]} -eq 0 ]]; then
        echo_warning "No /home/lh*/weekly* directory found; the CSV will only contain the header."
    else
        # "%T@|%p|%s": modification epoch, path and size in bytes; newest first.
        mapfile -t lines < <(find "${search_dirs[@]}" -type f \( -name "*.tar.gz" -o -name "*.tar.zst" \) \
            -printf "%T@|%p|%s\n" 2>/dev/null | sort -nr)
    fi

    echo "date,time,size_gb,path" > "$outfile"
    # The ${var+...} form keeps "set -u" happy with an empty array on bash < 4.4.
    for line in ${lines[@]+"${lines[@]}"}; do
        IFS="|" read -r epoch path size <<< "$line"
        date=$(date -d @"$epoch" +"%Y-%m-%d")
        time=$(date -d @"$epoch" +"%H:%M:%S")
        size_gb=$(awk -v s="$size" 'BEGIN { printf "%.2f", s/1024/1024/1024 }')
        safe_path=$(echo "$path" | sed 's/,/\\,/g')
        echo "$date,$time,$size_gb,$safe_path"
    done >> "$outfile"

    echo_info "Backup files listed: ${#lines[@]}"
    echo_success "CSV saved to ${outfile}"
    return "$TSL3_EXIT_OK"
}

main "$@"
