#!/usr/bin/env bash

# Set this to the script filename without the .sh suffix.
# shellcheck disable=SC2034 # Consumed by loader.sh after it is sourced.
TSL3_SCRIPT_NAME="disk_type"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
# shellcheck disable=SC1090,SC1091 # The loader is downloaded at runtime and cannot be followed statically.
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : disk_type.sh
# Description : Lists the physical disks of the server and classifies each
#               one as NVMe SSD, SATA SSD or HDD.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.0.0
# Usage       : disk_type.sh [-h|--help] [-V|--version]
# Options     : -h, --help      Show usage
#               -V, --version   Show script version
# Requires    : hostname, Linux sysfs (/sys/block); root is not required
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

SCRIPT_VERSION="1.0.0"

SYS_BLOCK_DIR="/sys/block"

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
# Description : Classifies every physical block device and prints a summary.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    local host d dev rota type model total
    local details=()
    declare -A count=( ["NVMe SSD"]=0 ["SATA SSD"]=0 ["HDD"]=0 )

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"

    if [[ ! -d "$SYS_BLOCK_DIR" ]]; then
        echo_error "${SYS_BLOCK_DIR} not found; this script needs Linux sysfs."
        return "$TSL3_EXIT_DEPENDENCY"
    fi

    host=$(hostname)

    for d in "${SYS_BLOCK_DIR}"/*; do
        [[ -e "$d" ]] || continue
        dev=$(basename "$d")
        # Skip virtual devices: loop, ramdisk, device-mapper and software RAID.
        [[ "$dev" =~ ^(loop|ram|dm|md) ]] && continue

        rota=$(cat "$d/queue/rotational" 2>/dev/null)

        if [[ "$dev" == nvme* ]]; then
            type="NVMe SSD"
        elif [[ "$rota" == "0" ]]; then
            type="SATA SSD"
        else
            type="HDD"
        fi

        count["$type"]=$(( ${count["$type"]} + 1 ))
        model=$(cat "${SYS_BLOCK_DIR}/${dev}/device/model" 2>/dev/null || echo "Unknown")
        details+=("${dev} → ${type} (${model})")
    done

    total=$(( ${count["NVMe SSD"]} + ${count["SATA SSD"]} + ${count["HDD"]} ))

    echo_info "Physical disk details for ${host}:"
    for d in "${details[@]}"; do
        echo_message "$d"
    done
    log_separator
    echo_success "${host} has ${total} physical disks: ${count["NVMe SSD"]} NVMe SSD, ${count["SATA SSD"]} SATA SSD, ${count["HDD"]} HDD"
    return "$TSL3_EXIT_OK"
}

main "$@"
