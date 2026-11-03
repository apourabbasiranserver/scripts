#!/usr/bin/env bash


TSL3_SCRIPT_NAME="list_lh_backups_json"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : list_lh_backups_json.sh
# Description : Lists weekly backup archives (*.tar.gz, *.tar.zst) under
#               /home/lh*/weekly* and writes them, newest first, to a JSON file.
# Team        : Tech Support L3
# Author      : sh.rahimpour
# Version     : 1.0.0
# Usage       : list_lh_backups_json.sh [--output-dir=DIR] [-h|--help] [-V|--version]
# Options     : --output-dir=DIR  Directory for the JSON file (default: /var/www/html)
#               -h, --help        Show usage
#               -V, --version     Show script version
# Requires    : find, sort, awk, date, hostname; write access to the output
#               directory and read access to /home/lh* (normally root)
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

# Deliberate: the JSON must not be reported as saved when a step fails.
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
  --output-dir=DIR   Directory for the JSON file (default: /var/www/html)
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

# Function    : bytes_to_gb
# Description : Converts a byte count to gigabytes with two decimals.
# Arguments   : $1 - size in bytes
# Returns     : Prints the size in GB
bytes_to_gb() {
    awk -v bytes="$1" 'BEGIN { printf "%.2f", bytes/1024/1024/1024 }'
}

# Function    : json_escape
# Description : Escapes backslashes and double quotes so a path is a valid JSON string.
# Arguments   : $1 - raw string
# Returns     : Prints the escaped string
json_escape() {
    local value="$1"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    printf '%s' "$value"
}

# Function    : main
# Description : Builds the JSON backup list.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    local bin host_short outfile total i epoch size path date time size_gb comma
    local search_dirs=()
    local lines=()

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"

    for bin in find sort awk date hostname; do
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
    outfile="${OUTPUT_DIR%/}/${host_short}_lh_backups_$(date +%F).json"

    shopt -s nullglob
    search_dirs=(/home/lh*/weekly*)
    shopt -u nullglob
    if [[ ${#search_dirs[@]} -eq 0 ]]; then
        echo_warning "No /home/lh*/weekly* directory found; the JSON will be an empty list."
    else
        # "%T@|%s|%p": modification epoch, size in bytes and path; newest first.
        mapfile -t lines < <(find "${search_dirs[@]}" -type f \( -name "*.tar.gz" -o -name "*.tar.zst" \) \
            -printf "%T@|%s|%p\n" 2>/dev/null | sort -nr)
    fi

    {
        echo "["
        total=${#lines[@]}
        # The ${var+...} form keeps "set -u" happy with an empty array on bash < 4.4.
        for i in ${lines[@]+"${!lines[@]}"}; do
            IFS="|" read -r epoch size path <<< "${lines[$i]}"
            date=$(date -d @"$epoch" +"%Y-%m-%d")
            time=$(date -d @"$epoch" +"%H:%M:%S")
            size_gb=$(bytes_to_gb "$size")
            # Every object except the last one is followed by a comma.
            comma=""
            [[ $i -lt $((total - 1)) ]] && comma=","
            cat <<EOF
{
  "date": "$date",
  "time": "$time",
  "size_gb": $size_gb,
  "path": "$(json_escape "$path")"
}${comma}
EOF
        done
        echo "]"
    } > "$outfile"

    echo_info "Backup files listed: ${#lines[@]}"
    echo_success "JSON saved to ${outfile}"
    return "$TSL3_EXIT_OK"
}

main "$@"
