#!/usr/bin/env bash


TSL3_SCRIPT_NAME="fix_pam"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : fix_pam.sh
# Description : Comments out the '-session optional pam_systemd.so' line
#               in every file under /etc/pam.d.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.0.0
# Usage       : fix_pam.sh [--dry-run] [-h|--help] [-V|--version]
# Options     : --dry-run       Show which files would change without editing them
#               -h, --help      Show usage
#               -V, --version   Show script version
# Requires    : root, grep, sed
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

SCRIPT_VERSION="1.0.0"

PAM_DIR="/etc/pam.d"
# Matches an active (not commented) "-session optional pam_systemd.so" line.
PAM_LINE_REGEX='^-session[[:space:]]\+optional[[:space:]]\+pam_systemd.so'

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
  --dry-run          Show which files would change without editing them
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

# Function    : main
# Description : Finds PAM files with an active pam_systemd session line and comments it out.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    local file bin
    local files=()
    local updated=0

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"

    require_root || return "$TSL3_EXIT_PERMISSION"
    for bin in grep sed; do
        if ! check_binary "$bin"; then
            echo_error "Required dependency not found: ${bin}"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
    done
    if [[ ! -d "$PAM_DIR" ]]; then
        echo_error "PAM directory not found: ${PAM_DIR}"
        return "$TSL3_EXIT_ERROR"
    fi

    # NUL-separated list so file names with spaces are handled safely.
    # (read -d '' instead of mapfile -d, which needs bash >= 4.4.)
    while IFS= read -r -d '' file; do
        files+=("$file")
    done < <(grep -lirZ -- "pam_systemd.so" "$PAM_DIR" 2>/dev/null)
    echo_log_only "Files mentioning pam_systemd.so: ${#files[@]}"

    for file in "${files[@]}"; do
        if grep -q "$PAM_LINE_REGEX" "$file"; then
            echo_info "Updating: ${file}"
            # '#&' prefixes the whole matched text with '#', commenting the line out.
            if ! run_or_dry sed -i "s/${PAM_LINE_REGEX}/#&/" "$file"; then
                echo_error "Failed to update ${file}"
                return "$TSL3_EXIT_ERROR"
            fi
            updated=$((updated + 1))
        fi
    done

    if [[ "$updated" -eq 0 ]]; then
        echo_info "No active '-session optional pam_systemd.so' line found. Nothing to change."
    else
        echo_success "Files updated: ${updated}"
    fi
    return "$TSL3_EXIT_OK"
}

main "$@"
