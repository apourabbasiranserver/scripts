#!/usr/bin/env bash


TSL3_SCRIPT_NAME="cpanel_live_dump_database"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : disk_healthcheck.sh
# Description : Comprehensive disk and RAID health report (HP Smart Array,
#               mdadm software RAID or standalone disks, SMART, partitions).
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 6.2.0
# Usage       : disk_healthcheck.sh [-h|--help] [-V|--version]
# Options     : -h, --help      Show usage
#               -V, --version   Show script version
# Requires    : root, df, awk, grep, lsblk; optional: ssacli, dmidecode,
#               mdadm, smartctl, parted
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

# Deliberate: this is a read-only report, so any unexpected failure stops it.
# Commands that are allowed to fail are guarded with "|| ..." below.
set -euo pipefail

SCRIPT_VERSION="6.2.0"

SERVER_TYPE=""
HP_RAID=0
declare -A RAID_MAP=()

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

# Function    : log_lines
# Description : Sends every line read from stdin to the loader log (MESSAGE level).
# Arguments   : None (reads stdin)
# Returns     : 0
log_lines() {
    local line
    while IFS= read -r line || [[ -n "$line" ]]; do
        echo_message "$line"
    done
}

# Function    : check_dependencies
# Description : Checks the binaries that the report cannot work without.
# Arguments   : None
# Returns     : 0 when all exist, 1 otherwise
check_dependencies() {
    local bin
    for bin in df awk grep lsblk; do
        if ! check_binary "$bin"; then
            echo_error "Required dependency not found: ${bin}"
            return 1
        fi
    done
    return 0
}

# Function    : detect_server_type
# Description : Detects an HP Smart Array controller, otherwise reads the manufacturer.
# Arguments   : None
# Returns     : 0; sets SERVER_TYPE and HP_RAID
detect_server_type() {
    if check_binary ssacli && ssacli ctrl all show status &>/dev/null; then
        SERVER_TYPE="HP Smart Array Server"
        HP_RAID=1
    else
        SERVER_TYPE="$(dmidecode -s system-manufacturer 2>/dev/null || echo 'Generic/Asus Server')"
        HP_RAID=0
    fi
    echo_info "Server Type: ${SERVER_TYPE}"
}

# Function    : report_os_disk
# Description : Shows the device and mount point of the root file system.
# Arguments   : None
# Returns     : 0
report_os_disk() {
    local os_disk os_part os_dev
    os_disk=$(df / | tail -1 | awk '{print $1}')
    os_part=$(df / | tail -1 | awk '{print $6}')
    os_dev=$(lsblk -no PKNAME "$os_disk" 2>/dev/null || echo "$os_disk")
    echo_info "System OS is installed on: ${os_disk} (${os_dev}) mounted on ${os_part}"
}

# Function    : report_raid_config
# Description : Shows the hardware or software RAID layout and fills RAID_MAP.
# Arguments   : None
# Returns     : 0
report_raid_config() {
    local drive md d
    if [[ "$HP_RAID" -eq 1 ]]; then
        echo_info "HP RAID Configuration:"
        # RS="" makes awk read blank-line separated paragraphs; print only logical drive blocks.
        ssacli ctrl all show config | awk 'BEGIN{RS=""} /logicaldrive/ {print $0 "\n----------------"}' | log_lines
        for drive in $(ssacli ctrl slot=0 pd all show detail | grep -oP 'physicaldrive \K\S+'); do
            RAID_MAP[$drive]="Hardware RAID"
        done
    elif grep -q md /proc/mdstat 2>/dev/null; then
        echo_info "Software RAID detected (mdadm):"
        log_lines < /proc/mdstat
        if ! check_binary mdadm; then
            echo_warning "mdadm is not installed; RAID member details are skipped."
            return 0
        fi
        for md in /dev/md*; do
            [[ -b "$md" ]] || continue
            echo_info "Details for ${md}:"
            mdadm --detail "$md" | log_lines
            log_separator
            # Column 7 of the member lines is the member device path (e.g. /dev/sda1).
            for d in $(mdadm --detail "$md" | awk '/\/dev\// {print $7}'); do
                RAID_MAP[$d]="Software RAID"
            done
        done
    else
        echo_info "No RAID detected (Hardware or Software)"
    fi
}

# Function    : disk_info
# Description : Shows type, size, RAID membership and SMART summary of one disk.
# Arguments   : $1 - block device path
# Returns     : 0
disk_info() {
    local disk="$1"
    local type size raid_status
    [[ -b "$disk" ]] || return 0
    type=$(cat "/sys/block/$(basename "$disk")/queue/rotational" 2>/dev/null || echo 1)
    if [[ "$type" == "1" ]]; then
        type="HDD"
    else
        type="SSD/NVMe"
    fi
    size=$(lsblk -dno SIZE "$disk")
    raid_status=${RAID_MAP[$disk]:-Standalone}
    log_separator
    echo_message "Drive: ${disk}"
    echo_message "Type: ${type}"
    echo_message "Size: ${size}"
    echo_message "RAID: ${raid_status}"
    if check_binary smartctl && [[ "$HP_RAID" -eq 0 ]]; then
        # smartctl returns a non-zero bit mask for many healthy disks and grep may match
        # nothing; neither case must stop the report.
        smartctl -a "$disk" 2>&1 \
            | grep -E "Device Model|SMART overall-health|Temperature_Celsius|Remaining_Lifetime_Perc|Power_On_Hours|Wear_Leveling_Count" \
            | log_lines || true
    fi
}

# Function    : report_physical_drives
# Description : Shows health information for every physical drive.
# Arguments   : None
# Returns     : 0
report_physical_drives() {
    local drive disk
    echo_info "Physical Drives Info and SMART Health:"
    if [[ "$HP_RAID" -eq 1 ]]; then
        for drive in $(ssacli ctrl slot=0 pd all show detail | grep -oP 'physicaldrive \K\S+'); do
            log_separator
            ssacli ctrl slot=0 pd "$drive" show detail | awk '
                /Model:/ {print $0}
                /Serial Number:/ {print $0}
                /Firmware Version:/ {print $0}
                /Capacity:/ {print $0}
                /Media Error Count:/ {print $0}
                /Predictive Failure Count:/ {print $0}
                /Temperature:/ {print $0}
                /Status:/ {print $0}' | log_lines
            echo_message "RAID: Hardware RAID"
        done
    else
        for disk in /dev/sd? /dev/nvme?n?; do
            [[ -b "$disk" ]] || continue
            disk_info "$disk"
        done
    fi
}

# Function    : report_partitions
# Description : Shows software RAID sync state and the partition table of every disk.
# Arguments   : None
# Returns     : 0
report_partitions() {
    local disk
    if [[ "$HP_RAID" -eq 0 && -f /proc/mdstat ]]; then
        log_separator
        echo_info "RAID Sync Status:"
        log_lines < /proc/mdstat
    fi

    log_separator
    echo_info "Disks & Partitions:"
    if ! check_binary parted; then
        echo_warning "parted is not installed; partition tables are skipped."
        return 0
    fi
    for disk in /dev/sd? /dev/nvme?n?; do
        [[ -b "$disk" ]] || continue
        # A disk without a partition label makes parted fail; report it and continue.
        parted -s "$disk" print 2>/dev/null | log_lines \
            || echo_warning "parted could not read ${disk}"
    done
}

# Function    : main
# Description : Builds the disk and RAID health report.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"
    require_root || return "$TSL3_EXIT_PERMISSION"
    check_dependencies || return "$TSL3_EXIT_DEPENDENCY"

    echo_notice "================ Disk & RAID Health Report ================"
    echo_info "Date: $(date)"
    detect_server_type
    report_os_disk
    report_raid_config
    report_physical_drives
    report_partitions
    echo_notice "===================== End of Report ====================="
    return "$TSL3_EXIT_OK"
}

main "$@"
