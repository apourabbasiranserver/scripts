#!/usr/bin/env bash

# Set this to the script filename without the .sh suffix.
# shellcheck disable=SC2034 # Consumed by loader.sh after it is sourced.
TSL3_SCRIPT_NAME="setup_vg_vps"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
# shellcheck disable=SC1090,SC1091 # The loader is downloaded at runtime and cannot be followed statically.
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : setup_vg_vps.sh
# Description : Creates the storage of a SolusVM node: one Linux RAID partition on each of two NVMe disks,
#               a RAID1 array (md0) on those partitions and the LVM volume group VG_VPS on top of it.
#               Existing data, partitions or RAID/LVM signatures on the disks stop the script unless
#               --wipe is used.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.0.0
# Usage       : setup_vg_vps.sh [--dry-run] [--yes] [--wipe] [--vg <name>] [--md <name>] [--extent <MiB>]
#                    [-h|--help] [-V|--version] [<disk1> <disk2>]
# Options     : <disk1> <disk2> Two whole disks (default /dev/nvme0n1 /dev/nvme1n1)
#               --vg <name>     Volume group name (default VG_VPS)
#               --md <name>     RAID device name, e.g. md0 (default md0)
#               --extent <MiB>  LVM physical extent size, a power of two (default 128)
#               --wipe          Erase existing partitions and signatures on the disks (asks for confirmation)
#               --dry-run       Show the planned changes without applying them
#               -y, --yes       Do not ask for confirmation
#               -h, --help      Show usage
#               -V, --version   Show script version
# Requires    : root, util-linux >= 2.26 (lsblk, sfdisk, wipefs), mdadm and lvm2 (installed when missing)
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

SCRIPT_VERSION="1.0.0"

DEFAULT_DISK1="/dev/nvme0n1"
DEFAULT_DISK2="/dev/nvme1n1"
DEFAULT_VG="VG_VPS"
DEFAULT_MD="md0"
DEFAULT_EXTENT_MB=128
# GPT partition type GUID of "Linux RAID".
RAID_PART_GUID="A19D880F-05FC-4D3B-A006-743F0F84911E"
DEVICE_WAIT_TRIES=20
MDSTAT_SECONDS=5

ASSUME_YES="false"
WIPE="false"
NEED_WIPE="false"
DISK1=""
DISK2=""
VG_NAME="$DEFAULT_VG"
MD_NAME="$DEFAULT_MD"
EXTENT_MB="$DEFAULT_EXTENT_MB"
MD_DEVICE=""
PART1=""
PART2=""
RUN_OUTPUT=""

# Function    : print_help
# Description : Prints usage information.
# Arguments   : None
# Returns     : Exits with status 0
print_help() {
    cat <<EOF
${SCRIPT_NAME} ${SCRIPT_VERSION}

Usage:
  ${SCRIPT_NAME}.sh [options] [<disk1> <disk2>]

Examples:
  ${SCRIPT_NAME}.sh --dry-run
  ${SCRIPT_NAME}.sh /dev/nvme0n1 /dev/nvme1n1
  ${SCRIPT_NAME}.sh --wipe --yes --vg VG_VPS --extent 128 /dev/nvme0n1 /dev/nvme1n1

Options:
  --vg <name>        Volume group name (default ${DEFAULT_VG})
  --md <name>        RAID device name (default ${DEFAULT_MD})
  --extent <MiB>     LVM physical extent size, a power of two (default ${DEFAULT_EXTENT_MB})
  --wipe             Erase existing partitions and signatures on the disks
  --dry-run          Show the planned changes without applying them
  -y, --yes          Do not ask for confirmation
  -h, --help         Show this help message
  -V, --version      Show script version
EOF
    exit "$TSL3_EXIT_OK"
}

# Function    : parse_arguments
# Description : Parses options and the optional two disk arguments.
# Arguments   : $@ - All command-line arguments
# Returns     : 0 on success, 2 on a usage error
parse_arguments() {
    local positional=()

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run) TSL3_DRY_RUN="true" ;;
            -y|--yes) ASSUME_YES="true" ;;
            --wipe) WIPE="true" ;;
            --vg|--md|--extent)
                if [[ $# -lt 2 ]]; then
                    echo_error "Option $1 needs a value"
                    return 2
                fi
                case "$1" in
                    --vg) VG_NAME="$2" ;;
                    --md) MD_NAME="$2" ;;
                    --extent) EXTENT_MB="$2" ;;
                esac
                shift
                ;;
            -h|--help) TSL3_SKIP_REPORT="true"; print_help ;;
            -V|--version)
                TSL3_SKIP_REPORT="true"
                echo "${SCRIPT_NAME} ${SCRIPT_VERSION}"
                exit "$TSL3_EXIT_OK"
                ;;
            -*)
                echo_error "Unknown option: $1"
                return 2
                ;;
            *) positional+=("$1") ;;
        esac
        shift
    done

    case "${#positional[@]}" in
        0)
            DISK1="$DEFAULT_DISK1"
            DISK2="$DEFAULT_DISK2"
            ;;
        2)
            DISK1="${positional[0]}"
            DISK2="${positional[1]}"
            ;;
        *)
            echo_error "Expected either no disk arguments or exactly two: <disk1> <disk2>"
            return 2
            ;;
    esac
    return 0
}

# Function    : validate_inputs
# Description : Strictly validates the disk names, VG name, RAID name and extent size.
# Arguments   : None
# Returns     : 0 if all inputs are valid, 2 otherwise
validate_inputs() {
    local disk

    for disk in "$DISK1" "$DISK2"; do
        if ! check_regex "$disk" '^/dev/[A-Za-z0-9_-]{1,40}$'; then
            echo_error "Invalid disk name (expected /dev/<name>): ${disk}"
            return 2
        fi
    done
    if [[ "$DISK1" == "$DISK2" ]]; then
        echo_error "The two disks must be different: ${DISK1}"
        return 2
    fi

    if ! check_regex "$VG_NAME" '^[A-Za-z0-9_][A-Za-z0-9_+.-]{0,126}$'; then
        echo_error "Invalid volume group name: ${VG_NAME}"
        return 2
    fi
    if ! check_regex "$MD_NAME" '^md[0-9]{1,3}$'; then
        echo_error "Invalid RAID device name, expected md<number>: ${MD_NAME}"
        return 2
    fi
    MD_DEVICE="/dev/${MD_NAME}"

    # LVM accepts only power-of-two extent sizes; n & (n-1) is zero only for those.
    if ! check_regex "$EXTENT_MB" '^[1-9][0-9]{0,4}$' || (( (EXTENT_MB & (EXTENT_MB - 1)) != 0 )); then
        echo_error "Extent size must be a power of two in MiB (for example 4, 32, 128): ${EXTENT_MB}"
        return 2
    fi
    return 0
}

# Function    : run_step
# Description : Runs a command through run_or_dry and keeps its output in the log.
#               The combined output is stored in RUN_OUTPUT for error messages.
# Arguments   : command and its arguments
# Returns     : exit status of the command
run_step() {
    local rc=0

    RUN_OUTPUT=""
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        run_or_dry "$@"
        return 0
    fi
    RUN_OUTPUT=$("$@" 2>&1) || rc=$?
    echo_log_only "Command: $* (exit ${rc})"
    [[ -n "$RUN_OUTPUT" ]] && echo_log_only "Output: ${RUN_OUTPUT}"
    return "$rc"
}

# Function    : partition_path
# Description : Builds the first partition path of a disk. Disk names that end with a digit
#               (nvme0n1, mmcblk0) use a "p" separator, others (sda) do not.
# Arguments   : $1 - disk path
# Returns     : prints the partition path
partition_path() {
    local disk="$1"

    if [[ "$disk" =~ [0-9]$ ]]; then
        echo "${disk}p1"
    else
        echo "${disk}1"
    fi
}

# Function    : disk_partitions
# Description : Lists the partitions that currently exist on a disk.
# Arguments   : $1 - disk path
# Returns     : prints one partition path per line
disk_partitions() {
    lsblk -nr -o NAME,TYPE "$1" 2>/dev/null | awk 'NR > 1 && $2 == "part" { print "/dev/" $1 }'
}

# Function    : wait_for_device
# Description : Waits until a block device node exists (udev creates it a moment after partitioning).
# Arguments   : $1 - device path
# Returns     : 0 if it appeared, 1 on timeout
wait_for_device() {
    local dev="$1" i

    for ((i = 0; i < DEVICE_WAIT_TRIES; i++)); do
        [[ -b "$dev" ]] && return 0
        sleep 0.5
    done
    return 1
}

# Function    : ensure_packages
# Description : Installs mdadm and lvm2 when their tools are missing.
# Arguments   : None
# Returns     : 0 on success, TSL3_EXIT_DEPENDENCY otherwise
ensure_packages() {
    local missing=() pm=""

    check_binary mdadm || missing+=("mdadm")
    if ! check_binary pvcreate || ! check_binary vgcreate || ! check_binary vgs; then
        missing+=("lvm2")
    fi
    [[ ${#missing[@]} -eq 0 ]] && return 0

    if check_binary dnf; then
        pm="dnf"
    elif check_binary yum; then
        pm="yum"
    elif check_binary apt-get; then
        pm="apt-get"
    else
        echo_error "No supported package manager found to install: ${missing[*]}"
        return "$TSL3_EXIT_DEPENDENCY"
    fi

    echo_info "Installing missing packages with ${pm}: ${missing[*]}"
    if [[ "$pm" == "apt-get" ]]; then
        run_step apt-get update -qq || echo_warning "apt-get update failed; trying to install anyway"
        run_step env DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}" || {
            echo_error "Package installation failed: ${RUN_OUTPUT}"
            return "$TSL3_EXIT_DEPENDENCY"
        }
    else
        run_step "$pm" install -y "${missing[@]}" || {
            echo_error "Package installation failed: ${RUN_OUTPUT}"
            return "$TSL3_EXIT_DEPENDENCY"
        }
    fi

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        return 0
    fi
    if ! check_binary mdadm || ! check_binary pvcreate || ! check_binary vgcreate || ! check_binary vgs; then
        echo_error "mdadm/lvm2 tools are still missing after installation"
        return "$TSL3_EXIT_DEPENDENCY"
    fi
    echo_success "Packages installed: ${missing[*]}"
    return 0
}

# Function    : inspect_disk
# Description : Checks that a disk is a real, unused whole disk. Mounted disks and disks that carry active
#               RAID/LVM devices are always refused. Partitions or signatures only set NEED_WIPE.
# Arguments   : $1 - disk path
# Returns     : 0 if the disk may be used (maybe after --wipe), 1 if it must not be touched
inspect_disk() {
    local disk="$1" type mounts holders

    if [[ ! -b "$disk" ]]; then
        echo_error "${disk} is not a block device"
        return 1
    fi
    type=$(lsblk -dnro TYPE "$disk" 2>/dev/null)
    if [[ "$type" != "disk" ]]; then
        echo_error "${disk} is not a whole disk (type: ${type:-unknown})"
        return 1
    fi

    mounts=$(lsblk -nr -o MOUNTPOINT "$disk" 2>/dev/null | awk 'NF')
    if [[ -n "$mounts" ]]; then
        echo_error "${disk} or one of its partitions is in use (mounted / swap): $(tr '\n' ' ' <<< "$mounts")"
        return 1
    fi

    # Anything below the disk that is not a plain partition is an active md or LVM device.
    holders=$(lsblk -nr -o NAME,TYPE "$disk" 2>/dev/null | awk 'NR > 1 && $2 != "part" { print $1 " (" $2 ")" }')
    if [[ -n "$holders" ]]; then
        echo_error "${disk} is used by active devices, stop them first: $(tr '\n' ' ' <<< "$holders")"
        return 1
    fi

    if [[ -n "$(disk_partitions "$disk")" ]]; then
        echo_warning "${disk} already has partitions"
        NEED_WIPE="true"
    fi
    if [[ -n "$(wipefs "$disk" 2>/dev/null)" ]]; then
        echo_warning "${disk} already has filesystem/RAID/LVM/partition-table signatures"
        NEED_WIPE="true"
    fi
    return 0
}

# Function    : preflight_checks
# Description : Verifies both disks, the RAID device name and the volume group name before anything changes.
# Arguments   : None
# Returns     : 0 if everything is clear, 1 otherwise
preflight_checks() {
    local disk size

    for disk in "$DISK1" "$DISK2"; do
        inspect_disk "$disk" || return 1
        size=$(lsblk -bdno SIZE "$disk" 2>/dev/null)
        echo_info "Disk ${disk}: $(lsblk -dno SIZE,MODEL "$disk" 2>/dev/null | tr -s ' ') (${size:-?} bytes)"
    done

    if [[ "$NEED_WIPE" == "true" && "$WIPE" != "true" ]]; then
        echo_error "The disks are not empty. Review them and run again with --wipe to erase everything on them"
        return 1
    fi

    if [[ -e "$MD_DEVICE" ]] || grep -q "^${MD_NAME} :" /proc/mdstat 2>/dev/null; then
        echo_error "RAID device ${MD_DEVICE} already exists; choose another name with --md"
        return 1
    fi

    if check_binary vgs && vgs --noheadings -o vg_name 2>/dev/null | awk '{ print $1 }' | grep -qxF "$VG_NAME"; then
        echo_error "Volume group ${VG_NAME} already exists"
        return 1
    fi
    return 0
}

# Function    : confirm_run
# Description : Shows the plan and asks for confirmation unless --yes or --dry-run is used.
#               Reads from the terminal so it also works with remote execution.
# Arguments   : None
# Returns     : 0 to continue, 1 to abort
confirm_run() {
    local answer=""

    echo_info "Plan: partition ${DISK1} and ${DISK2} (GPT, one Linux RAID partition each)"
    echo_info "Plan: create RAID1 ${MD_DEVICE} on those partitions"
    echo_info "Plan: create volume group ${VG_NAME} on ${MD_DEVICE} (extent size ${EXTENT_MB}M)"
    [[ "$NEED_WIPE" == "true" ]] && echo_warning "Existing data on ${DISK1} and ${DISK2} will be ERASED (--wipe)"

    [[ "$ASSUME_YES" == "true" || "$TSL3_DRY_RUN" == "true" ]] && return 0

    echo_warning "This destroys the partition tables of ${DISK1} and ${DISK2}."
    # The prompt is written to /dev/tty by hand: with stdin redirected, "read -p" would not show it.
    if ! { printf 'Continue? [y/N]: ' >/dev/tty; } 2>/dev/null; then
        echo_error "No terminal available for confirmation; use --yes to continue"
        return 1
    fi
    # Drop anything typed or pasted earlier (e.g. the Enter that started the command).
    read -r -t 0.1 -n 10000 -s </dev/tty 2>/dev/null || true
    read -r answer </dev/tty 2>/dev/null || answer=""
    echo_log_only "Confirmation answer: ${answer:-<empty>}"
    [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# Function    : wipe_disk
# Description : Removes RAID superblocks and signatures from the partitions and from the disk itself.
# Arguments   : $1 - disk path
# Returns     : 0 on success, 1 on failure
wipe_disk() {
    local disk="$1" part

    while IFS= read -r part; do
        [[ -n "$part" ]] || continue
        echo_notice "Wiping partition ${part}"
        # A partition without an md superblock makes mdadm fail; that is expected, so it is not an error.
        run_step mdadm --zero-superblock --force "$part" || true
        if ! run_step wipefs --all "$part"; then
            echo_error "Failed to wipe ${part}: ${RUN_OUTPUT}"
            return 1
        fi
    done < <(disk_partitions "$disk")

    echo_notice "Wiping disk ${disk}"
    if ! run_step wipefs --all "$disk"; then
        echo_error "Failed to wipe ${disk}: ${RUN_OUTPUT}"
        return 1
    fi
    return 0
}

# Function    : partition_disk
# Description : Creates a fresh GPT with one Linux RAID partition that fills the disk.
# Arguments   : $1 - disk path, $2 - expected partition path
# Returns     : 0 on success, 1 on failure
partition_disk() {
    local disk="$1" part="$2"

    echo_info "Creating GPT and a Linux RAID partition on ${disk}"
    # With no start/size sfdisk aligns the partition to 1 MiB and uses the whole disk.
    if ! run_step sfdisk "$disk" <<< "label: gpt
type=${RAID_PART_GUID}"; then
        echo_error "sfdisk failed on ${disk}: ${RUN_OUTPUT}"
        return 1
    fi
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        return 0
    fi
    if check_binary udevadm; then
        udevadm settle >/dev/null 2>&1 || true
    fi
    if ! wait_for_device "$part"; then
        echo_error "Partition ${part} did not appear after partitioning ${disk}"
        return 1
    fi
    return 0
}

# Function    : create_raid
# Description : Creates the RAID1 array on the two partitions.
# Arguments   : None
# Returns     : 0 on success, 1 on failure
create_raid() {
    echo_info "Creating RAID1 ${MD_DEVICE} on ${PART1} and ${PART2}"
    # --run skips mdadm's interactive "Continue creating array?" question.
    if ! run_step mdadm --create "$MD_DEVICE" --run --level=1 --raid-devices=2 "$PART1" "$PART2"; then
        echo_error "mdadm --create failed: ${RUN_OUTPUT}"
        return 1
    fi
    if [[ "$TSL3_DRY_RUN" != "true" ]]; then
        if ! wait_for_device "$MD_DEVICE"; then
            echo_error "${MD_DEVICE} did not appear after creating the array"
            return 1
        fi
        echo_success "RAID1 ${MD_DEVICE} created (initial sync runs in the background)"
    fi
    return 0
}

# Function    : create_vg
# Description : Creates the volume group on the RAID device. The physical volume is created by vgcreate.
# Arguments   : None
# Returns     : 0 on success, 1 on failure
create_vg() {
    local info

    echo_info "Creating volume group ${VG_NAME} on ${MD_DEVICE} (extent size ${EXTENT_MB}M)"
    if ! run_step vgcreate -s "${EXTENT_MB}M" "$VG_NAME" "$MD_DEVICE"; then
        echo_error "vgcreate failed: ${RUN_OUTPUT}"
        echo_error "${MD_DEVICE} was created and is left in place; remove it with mdadm --stop if you want to start over"
        return 1
    fi
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        return 0
    fi
    info=$(vgs --noheadings --units g -o vg_name,vg_size,vg_free,vg_extent_size,pv_count "$VG_NAME" 2>/dev/null | tr -s ' ')
    echo_success "Volume group created:${info}"
    return 0
}

# Function    : show_mdstat
# Description : Shows /proc/mdstat for MDSTAT_SECONDS seconds, refreshing it in place, then returns.
#               Without a terminal it is printed once. The content is also written to the log.
# Arguments   : None
# Returns     : Always 0
show_mdstat() {
    local i content lines=0

    if [[ ! -r /proc/mdstat ]]; then
        echo_warning "/proc/mdstat is not readable"
        return 0
    fi
    content=$(cat /proc/mdstat)
    echo_log_only "mdstat: ${content}"
    [[ "$SILENT_MODE" == "true" ]] && return 0

    if [[ ! -t 1 ]]; then
        printf '%s\n' "$content"
        return 0
    fi

    for ((i = 0; i < MDSTAT_SECONDS; i++)); do
        content=$(cat /proc/mdstat)
        # Move the cursor back up over the previous frame and clear it, so the output is refreshed in place.
        (( lines > 0 )) && printf '\e[%dA\e[J' "$lines"
        printf '%s\n' "$content"
        lines=$(printf '%s\n' "$content" | wc -l)
        sleep 1
    done
    return 0
}

# Function    : main
# Description : Validates input and environment, then builds RAID1 and the volume group.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    local bin disk

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    validate_inputs || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"

    require_root || return "$TSL3_EXIT_PERMISSION"
    for bin in lsblk sfdisk wipefs awk; do
        if ! check_binary "$bin"; then
            echo_error "Required dependency not found: ${bin}"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
    done
    ensure_packages || return "$?"

    preflight_checks || return "$TSL3_EXIT_ERROR"
    confirm_run || { echo_notice "Aborted by user"; return "$TSL3_EXIT_ERROR"; }

    PART1=$(partition_path "$DISK1")
    PART2=$(partition_path "$DISK2")

    if [[ "$NEED_WIPE" == "true" ]]; then
        for disk in "$DISK1" "$DISK2"; do
            wipe_disk "$disk" || return "$TSL3_EXIT_ERROR"
        done
    fi

    partition_disk "$DISK1" "$PART1" || return "$TSL3_EXIT_ERROR"
    partition_disk "$DISK2" "$PART2" || return "$TSL3_EXIT_ERROR"
    create_raid || return "$TSL3_EXIT_ERROR"
    create_vg || return "$TSL3_EXIT_ERROR"

    if [[ "$TSL3_DRY_RUN" != "true" ]]; then
        echo_log_only "mdadm --detail: $(mdadm --detail "$MD_DEVICE" 2>&1)"
    fi
    echo_notice "mdadm.conf was not updated; if needed run: mdadm --detail --scan >> /etc/mdadm.conf"
    echo_success "${VG_NAME} is ready on ${MD_DEVICE} (${DISK1} + ${DISK2})"
    [[ "$TSL3_DRY_RUN" == "true" ]] || show_mdstat
    return "$TSL3_EXIT_OK"
}

main "$@"
