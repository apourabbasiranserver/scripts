#!/usr/bin/env bash

# Set this to the script filename without the .sh suffix.
# shellcheck disable=SC2034 # Consumed by loader.sh after it is sourced.
TSL3_SCRIPT_NAME="solusvm_master_config"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
# shellcheck disable=SC1090,SC1091 # The loader is downloaded at runtime and cannot be followed statically.
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : solusvm_master_config.sh
# Description : Master script that prepares a SolusVM KVM node in one run. It runs, in this order,
#               setup_bridge.sh, setup_vg_vps.sh and install_solusvm.sh with the same inputs they
#               take on their own (the network and the storage come first, SolusVM last). The first
#               step that fails stops the whole process and the remaining steps are skipped. After
#               SolusVM is installed, the script runs "systemctl enable libvirtd.service --now" as the
#               last step. After every step its result is printed. At the end the screen is cleared
#               and a formatted final report (result, steps, the output of every step such as the
#               SolusVM ID Key and ID Password, and the log files) is printed, also when the user
#               answers no.
#               Before the first step the script restarts itself
#               inside a screen session (named solusvm_master_config), so a dropped SSH connection
#               does not stop the work; setup_bridge can cut the connection for a moment.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.3.0
# Usage       : solusvm_master_config.sh -t|--type <isvps|isvps-ir|euvps|irvps> [--dry-run] [--yes] [-v]
#                    [--no-screen] [--wipe] [--vg <name>] [--md <name>] [--extent <MiB>]
#                    <interface> <ip_address/prefix> <gateway> <dns_servers> [<disk1> <disk2>]
#               solusvm_master_config.sh -h | --help | -V | --version
# Options     : -t, --type NAME   install_solusvm: product line (isvps, isvps-ir, euvps or irvps)
#               <interface>       setup_bridge: physical interface to enslave (e.g. enp94s0f0)
#               <ip_address>      setup_bridge: IPv4 address with prefix (e.g. 185.116.161.119/24)
#               <gateway>         setup_bridge: IPv4 gateway (e.g. 185.116.161.254)
#               <dns_servers>     setup_bridge: comma-separated IPv4 DNS servers (e.g. "8.8.8.8,4.2.2.4")
#               <disk1> <disk2>   setup_vg_vps: two whole disks (optional, the script default is used when omitted)
#               --vg <name>       setup_vg_vps: volume group name (optional)
#               --md <name>       setup_vg_vps: RAID device name, e.g. md0 (optional)
#               --extent <MiB>    setup_vg_vps: LVM physical extent size, a power of two (optional)
#               --wipe            setup_vg_vps: erase existing partitions and signatures on the disks
#               -v, --verbose     install_solusvm: enable trace output
#               --no-screen       Do not start a screen session; run in the current shell
#               --dry-run         Pass --dry-run to every step; nothing is changed (no screen is started)
#               -y, --yes         Do not ask for confirmation (asked once here, never inside the steps)
#               -h, --help        Show usage
#               -V, --version     Show script version
# Requires    : root, curl, bash, systemctl, screen (installed when missing, unless --no-screen), plus the
#               requirements of the three steps (NetworkManager, mdadm, lvm2 ...)
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission; when a step fails, its exit code is returned
# Files       : downloads setup_bridge.sh, setup_vg_vps.sh and install_solusvm.sh from the repo to the TSL3 temp dir
# ==========================================================

SCRIPT_VERSION="1.3.0"
SCRIPTS_BASE_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/installation"
SCREEN_SESSION="solusvm_master_config"
VALID_TYPES="isvps isvps-ir euvps irvps"
# The order is the order of execution.
# The network and the storage must be ready before SolusVM is installed.
# The last step is not a downloaded script: it enables and starts libvirtd once SolusVM is installed.
INLINE_STEP="enable_libvirtd"
STEP_NAMES=("setup_bridge" "setup_vg_vps" "install_solusvm" "$INLINE_STEP")
SKIP_REASON="an earlier step failed"
REPORT_WIDTH=66
# SUCCESS, FAILED or ABORTED; empty means "work it out from the step results".
REPORT_STATUS=""

ASSUME_YES="false"
VERBOSE="false"
WIPE="false"
USE_SCREEN="true"
SCREEN_LAUNCHED="false"
SELF_TMP_FILE=""
VPS_TYPE=""
INTERFACE=""
IP_ADDRESS=""
GATEWAY=""
DNS_SERVERS=""
DISK1=""
DISK2=""
VG_NAME=""
MD_NAME=""
EXTENT_MB=""
PIPELINE_RC=0

declare -A STEP_FILES=()
# One entry per step that ran, in the order of STEP_NAMES.
STEP_RC=()
STEP_SECS=()
STEP_OUTPUTS=()
STEP_LOGS=()

# Function    : print_help
# Description : Prints usage information.
# Arguments   : None
# Returns     : Exits with status 0
print_help() {
    cat <<EOF
${SCRIPT_NAME} ${SCRIPT_VERSION}

Runs setup_bridge.sh, setup_vg_vps.sh and install_solusvm.sh in this order, then
enables and starts libvirtd. The first step that fails stops the whole process.

Usage:
  ${SCRIPT_NAME}.sh -t|--type <isvps|isvps-ir|euvps|irvps> [options]
      <interface> <ip_address/prefix> <gateway> <dns_servers> [<disk1> <disk2>]

Example:
  ${SCRIPT_NAME}.sh --type isvps enp94s0f0 185.116.161.119/24 185.116.161.254 "8.8.8.8,4.2.2.4"
  ${SCRIPT_NAME}.sh -t euvps --wipe --yes enp94s0f0 185.116.161.119/24 185.116.161.254 "8.8.8.8,4.2.2.4" /dev/nvme0n1 /dev/nvme1n1

Options:
  -t, --type NAME    install_solusvm: product line (isvps, isvps-ir, euvps or irvps)
  --vg <name>        setup_vg_vps: volume group name
  --md <name>        setup_vg_vps: RAID device name, e.g. md0
  --extent <MiB>     setup_vg_vps: LVM physical extent size, a power of two
  --wipe             setup_vg_vps: erase existing partitions and signatures on the disks
  -v, --verbose      install_solusvm: enable trace output
  --no-screen        Do not start a screen session; run in the current shell
  --dry-run          Pass --dry-run to every step; nothing is changed (no screen is started)
  -y, --yes          Do not ask for confirmation
  -h, --help         Show this help message
  -V, --version      Show script version
EOF
    exit "$TSL3_EXIT_OK"
}

# Function    : cleanup
# Description : Removes the downloaded step scripts. Chained before log_end in the EXIT trap.
# Arguments   : None
# Returns     : Always 0
cleanup() {
    local file

    for file in "${STEP_FILES[@]}"; do
        [[ -n "$file" ]] && rm -f -- "$file"
    done
    [[ -n "$SELF_TMP_FILE" ]] && rm -f -- "$SELF_TMP_FILE"
    return 0
}

# Function    : parse_arguments
# Description : Parses options and the positional arguments (4 for setup_bridge, plus 2 disks for setup_vg_vps).
# Arguments   : $@ - All command-line arguments
# Returns     : 0 on success, 2 on a usage error
parse_arguments() {
    local positional=()

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run) TSL3_DRY_RUN="true" ;;
            -y|--yes) ASSUME_YES="true" ;;
            -v|--verbose) VERBOSE="true" ;;
            --wipe) WIPE="true" ;;
            --no-screen) USE_SCREEN="false" ;;
            --type=*) VPS_TYPE="${1#--type=}" ;;
            -t|--type|--vg|--md|--extent)
                if [[ $# -lt 2 ]]; then
                    echo_error "Option $1 needs a value"
                    return 2
                fi
                case "$1" in
                    -t|--type) VPS_TYPE="$2" ;;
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
        4) ;;
        6)
            DISK1="${positional[4]}"
            DISK2="${positional[5]}"
            ;;
        *)
            echo_error "Expected 4 arguments <interface> <ip_address/prefix> <gateway> <dns_servers>, optionally followed by <disk1> <disk2>"
            echo_info "Example: ${SCRIPT_NAME}.sh --type isvps enp94s0f0 185.116.161.119/24 185.116.161.254 \"8.8.8.8,4.2.2.4\""
            return 2
            ;;
    esac
    INTERFACE="${positional[0]}"
    IP_ADDRESS="${positional[1]}"
    GATEWAY="${positional[2]}"
    DNS_SERVERS="${positional[3]}"
    return 0
}

# Function    : validate_inputs
# Description : Validates every input of the three steps before anything runs, so that a typo
#               is not found after the long SolusVM install. The steps validate again on their own.
# Arguments   : None
# Returns     : 0 if all inputs are valid, 2 otherwise
validate_inputs() {
    local t known="false" ip_part prefix dns_item disk
    local dns_list=()

    if [[ -z "$VPS_TYPE" ]]; then
        echo_error "Missing required option: --type (${VALID_TYPES// /|})"
        return 2
    fi
    for t in $VALID_TYPES; do
        [[ "$VPS_TYPE" == "$t" ]] && known="true"
    done
    if [[ "$known" != "true" ]]; then
        echo_error "Invalid type: ${VPS_TYPE}. Allowed: ${VALID_TYPES}"
        return 2
    fi

    if ! check_regex "$INTERFACE" '^[A-Za-z0-9_.:-]{1,15}$' || [[ "$INTERFACE" == "br0" || "$INTERFACE" == "br0-port" ]]; then
        echo_error "Invalid interface name (it must be the physical NIC): ${INTERFACE}"
        return 2
    fi

    if ! check_regex "$IP_ADDRESS" '^[0-9.]+/[0-9]{1,2}$'; then
        echo_error "Invalid IP address, expected <ip>/<prefix>: ${IP_ADDRESS}"
        return 2
    fi
    ip_part="${IP_ADDRESS%/*}"
    prefix="${IP_ADDRESS#*/}"
    if ! check_ip "$ip_part" || [[ "$prefix" -lt 1 || "$prefix" -gt 32 ]]; then
        echo_error "Invalid IP address or prefix: ${IP_ADDRESS}"
        return 2
    fi

    if ! check_ip "$GATEWAY"; then
        echo_error "Invalid gateway: ${GATEWAY}"
        return 2
    fi

    IFS=',' read -r -a dns_list <<< "$DNS_SERVERS"
    if [[ ${#dns_list[@]} -eq 0 ]]; then
        echo_error "At least one DNS server is required"
        return 2
    fi
    for dns_item in "${dns_list[@]}"; do
        dns_item="${dns_item// /}"
        if ! check_ip "$dns_item"; then
            echo_error "Invalid DNS server: ${dns_item:-<empty>}"
            return 2
        fi
    done

    if [[ -n "$DISK1" ]]; then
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
    fi
    if [[ -n "$VG_NAME" ]] && ! check_regex "$VG_NAME" '^[A-Za-z0-9_][A-Za-z0-9_+.-]{0,126}$'; then
        echo_error "Invalid volume group name: ${VG_NAME}"
        return 2
    fi
    if [[ -n "$MD_NAME" ]] && ! check_regex "$MD_NAME" '^md[0-9]{1,3}$'; then
        echo_error "Invalid RAID device name, expected md<number>: ${MD_NAME}"
        return 2
    fi
    # LVM accepts only power-of-two extent sizes; n & (n-1) is zero only for those.
    if [[ -n "$EXTENT_MB" ]] && { ! check_regex "$EXTENT_MB" '^[1-9][0-9]{0,4}$' || (( (EXTENT_MB & (EXTENT_MB - 1)) != 0 )); }; then
        echo_error "Extent size must be a power of two in MiB (for example 4, 32, 128): ${EXTENT_MB}"
        return 2
    fi
    return 0
}

# Function    : install_screen
# Description : Installs the screen package with the available package manager.
# Arguments   : None
# Returns     : 0 on success, 1 otherwise
install_screen() {
    local pm=""

    if check_binary dnf; then
        pm="dnf"
    elif check_binary yum; then
        pm="yum"
    elif check_binary apt-get; then
        pm="apt-get"
    else
        echo_error "No supported package manager found to install screen"
        return 1
    fi

    echo_info "screen is not installed; installing it with ${pm}"
    if [[ "$pm" == "apt-get" ]]; then
        apt-get update -qq >/dev/null 2>&1 || echo_warning "apt-get update failed; trying to install anyway"
        DEBIAN_FRONTEND=noninteractive apt-get install -y screen >/dev/null 2>&1 || return 1
    else
        "$pm" install -y screen >/dev/null 2>&1 || return 1
    fi
    check_binary screen
}

# Function    : launch_in_screen
# Description : Restarts this script inside a new screen session with the same arguments.
#               A local script file is reused; a remote run (bash <(curl ...)) downloads its own copy
#               to the temp dir, because the original is not readable a second time. The copy is
#               removed by the session when it ends. With a terminal the session is attached; without
#               one it starts detached and must be attached by hand. The outer run is not reported to
#               the panel, because the run inside screen reports itself.
# Arguments   : None
# Returns     : 0 if the session ran or started (SCREEN_LAUNCHED=true), 1 on failure
launch_in_screen() {
    local self="$0" delete_flag="0" rc=0 wrapper

    if [[ ! -f "$self" ]]; then
        SELF_TMP_FILE=$(mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}_self.XXXXXX") || {
            echo_error "Cannot create a temporary file in ${TSL3_TMP_DIR}"
            SELF_TMP_FILE=""
            return 1
        }
        self="$SELF_TMP_FILE"
        delete_flag="1"
        if ! curl -fsS --connect-timeout 10 --max-time 60 -o "$self" "${SCRIPTS_BASE_URL}/${SCRIPT_NAME}.sh" || [[ ! -s "$self" ]]; then
            echo_error "Cannot download ${SCRIPT_NAME}.sh to run it inside screen; use --no-screen to run without it"
            return 1
        fi
    fi

    # Runs the script, removes the downloaded copy and keeps the window open so the result stays readable.
    # shellcheck disable=SC2016 # The variables belong to the inner shell, so they must not expand here.
    wrapper='bash "$2" "${@:3}"; rc=$?; [[ "$1" == "1" ]] && rm -f -- "$2"
if [[ "$rc" -eq 0 ]]; then c="\033[1;32m"; t="DONE - all steps finished"; else c="\033[1;31m"; t="STOPPED - exit code ${rc}"; fi
printf "\n%b  %s%b\n  Press Enter to close this screen.\n\n" "$c" "$t" "\033[0m"
read -r _; exit "$rc"'

    # From here the session owns the copy and removes it.
    SELF_TMP_FILE=""
    TSL3_SKIP_REPORT="true"
    if [[ -t 0 && -t 1 ]]; then
        echo_info "Starting screen session [${SCREEN_SESSION}]; detach with Ctrl+A then D, reattach with: screen -r ${SCREEN_SESSION}"
        screen -S "$SCREEN_SESSION" bash -c "$wrapper" bash "$delete_flag" "$self" "${TSL3_ARGS[@]}" || rc=$?
        if [[ "$rc" -ne 0 ]]; then
            echo_error "screen exited with code ${rc}"
            return 1
        fi
        echo_info "The screen session ended or was detached; if it is still running, reattach with: screen -r ${SCREEN_SESSION}"
    else
        screen -dmS "$SCREEN_SESSION" bash -c "$wrapper" bash "$delete_flag" "$self" "${TSL3_ARGS[@]}" || rc=$?
        if [[ "$rc" -ne 0 ]]; then
            echo_error "screen could not start a detached session (exit ${rc})"
            return 1
        fi
        echo_notice "No terminal here: the work runs in a detached screen session. Attach with: screen -r ${SCREEN_SESSION}"
    fi
    SCREEN_LAUNCHED="true"
    return 0
}

# Function    : ensure_screen
# Description : Makes sure the work runs inside screen. Does nothing for --no-screen, --dry-run, or when
#               already inside screen or tmux. A running session with the same name stops the run, so the
#               installation cannot start twice.
# Arguments   : None
# Returns     : 0 to continue (check SCREEN_LAUNCHED), TSL3_EXIT_DEPENDENCY or 1 on failure
ensure_screen() {
    if [[ "$USE_SCREEN" != "true" || "$TSL3_DRY_RUN" == "true" ]]; then
        return 0
    fi
    if [[ -n "${STY:-}" || -n "${TMUX:-}" ]]; then
        echo_info "Already inside a screen/tmux session"
        return 0
    fi
    if ! check_binary screen && ! install_screen; then
        echo_error "screen is not available and could not be installed; install it or use --no-screen"
        return "$TSL3_EXIT_DEPENDENCY"
    fi
    if screen -ls 2>/dev/null | grep -qE "[0-9]+\.${SCREEN_SESSION}[[:space:]]"; then
        echo_error "A screen session [${SCREEN_SESSION}] already exists; attach with: screen -r ${SCREEN_SESSION}"
        return 1
    fi
    launch_in_screen || return 1
    return 0
}

# Function    : confirm_run
# Description : Shows the plan and asks once for confirmation unless --yes or --dry-run is used.
#               Reads from the terminal so it also works with remote execution.
# Arguments   : None
# Returns     : 0 to continue, 1 to abort
confirm_run() {
    local answer=""

    echo_info "Plan: 1) setup_bridge ${INTERFACE} ${IP_ADDRESS} ${GATEWAY} ${DNS_SERVERS}"
    echo_info "Plan: 2) setup_vg_vps${DISK1:+ ${DISK1} ${DISK2}}${VG_NAME:+ --vg ${VG_NAME}}${MD_NAME:+ --md ${MD_NAME}}${EXTENT_MB:+ --extent ${EXTENT_MB}}"
    echo_info "Plan: 3) install_solusvm --type ${VPS_TYPE}"
    [[ "$WIPE" == "true" ]] && echo_warning "--wipe is set: existing data on the RAID disks will be ERASED"

    [[ "$ASSUME_YES" == "true" || "$TSL3_DRY_RUN" == "true" ]] && return 0

    echo_warning "The network will move to a bridge, the disks will be partitioned and SolusVM will be installed. Use a console or a screen session."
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

# Function    : download_steps
# Description : Downloads all step scripts before any of them runs, so a missing script
#               is found before the first change. Paths go to STEP_FILES.
# Arguments   : None
# Returns     : 0 on success, 1 on failure
download_steps() {
    local name file

    for name in "${STEP_NAMES[@]}"; do
        [[ "$name" == "$INLINE_STEP" ]] && continue
        file=$(mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}_${name}.XXXXXX") || {
            echo_error "Cannot create a temporary file in ${TSL3_TMP_DIR}"
            return 1
        }
        STEP_FILES["$name"]="$file"
        echo_info "Downloading ${name}.sh"
        if ! curl -fsS --connect-timeout 10 --max-time 60 -o "$file" "${SCRIPTS_BASE_URL}/${name}.sh"; then
            echo_error "Download failed: ${SCRIPTS_BASE_URL}/${name}.sh"
            return 1
        fi
        if [[ ! -s "$file" ]]; then
            echo_error "The downloaded ${name}.sh is empty"
            return 1
        fi
    done
    return 0
}

# Function    : find_step_log
# Description : Finds the newest log file written by a step (the steps log to the same directory).
# Arguments   : $1 - step name
# Returns     : prints the log path, or nothing when none exists
find_step_log() {
    local name="$1" file newest=""

    for file in "${TSL3_LOG_DIR}/${name}_"*.log; do
        [[ -e "$file" ]] || continue
        if [[ -z "$newest" || "$file" -nt "$newest" ]]; then
            newest="$file"
        fi
    done
    [[ -n "$newest" ]] && echo "$newest"
    return 0
}

# Function    : collect_step_output
# Description : Prints the result lines of a finished step, taken from its log: the SUCCESS lines
#               (for example the SolusVM ID Key and ID Password) or, for a failed step, its last
#               ERROR lines. It must not log anything itself, because its output is captured.
# Arguments   : $1 - exit code, $2 - step log path
# Returns     : prints the lines; 0 always
collect_step_output() {
    local rc="$1" log="$2"

    [[ -n "$log" && -r "$log" ]] || return 0
    if [[ "$rc" -eq 0 ]]; then
        grep -E '^\[[^]]*\] \[SUCCESS\] - ' "$log" | grep -vE 'script completed successfully| Done\. Log file' \
            | sed -E 's/^\[[^]]*\] \[[^]]*\] - //'
    else
        grep -E '^\[[^]]*\] \[ERROR  \] - ' "$log" | tail -n 5 | sed -E 's/^\[[^]]*\] \[[^]]*\] - //'
    fi
    return 0
}

# Function    : show_step_output
# Description : Prints the collected output of a step to the terminal only (the step's own log
#               already holds it).
# Arguments   : $1 - step name, $2 - output text
# Returns     : Always 0
show_step_output() {
    local name="$1" lines="$2" line

    [[ -n "$lines" ]] || return 0
    echo_no_log "Output of ${name}:"
    while IFS= read -r line; do
        echo_no_log "    ${line}"
    done <<< "$lines"
    return 0
}

# Function    : run_step
# Description : Runs one step script with its arguments and prints its output. The step gets /dev/null
#               as stdin so it cannot swallow this script when it is piped into bash.
# Arguments   : $1 - position, $2 - step name, $3.. - arguments of the step
# Returns     : the exit code of the step
run_step() {
    local position="$1" name="$2" rc start duration log output
    shift 2

    log_separator
    echo_info "[${position}/${#STEP_NAMES[@]}] Running ${name}"
    start=$(date +%s)
    bash "${STEP_FILES[$name]}" "$@" </dev/null
    rc=$?
    duration=$(( $(date +%s) - start ))
    log=$(find_step_log "$name")

    if [[ "$rc" -eq 0 ]]; then
        echo_success "[${position}/${#STEP_NAMES[@]}] ${name} finished OK (${duration}s)"
    else
        echo_error "[${position}/${#STEP_NAMES[@]}] ${name} FAILED with exit code ${rc} (${duration}s)"
    fi
    if [[ -n "$log" ]]; then
        echo_info "Log of ${name}: ${log}"
    else
        echo_warning "[${name}] log file not found; no output to show"
    fi
    output=$(collect_step_output "$rc" "$log")
    STEP_RC+=("$rc")
    STEP_SECS+=("$duration")
    STEP_OUTPUTS+=("$output")
    STEP_LOGS+=("$log")
    show_step_output "$name" "$output"
    return "$rc"
}

# Function    : run_libvirtd_step
# Description : Last step, after SolusVM is installed: runs "systemctl enable libvirtd.service --now" and
#               checks that the service is enabled and active. Its output (one line, or the last error
#               lines) goes to STEP_OUTPUTS like the output of the other steps.
# Arguments   : $1 - position
# Returns     : 0 on success, the failure code otherwise
run_libvirtd_step() {
    local position="$1" rc=0 start duration output="" err="" enabled active

    log_separator
    echo_info "[${position}/${#STEP_NAMES[@]}] Running ${INLINE_STEP}: systemctl enable libvirtd.service --now"
    start=$(date +%s)

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        run_or_dry systemctl enable libvirtd.service --now
        output="[DRY-RUN] systemctl enable libvirtd.service --now"
    elif ! check_binary systemctl; then
        echo_error "Required dependency not found: systemctl"
        rc="$TSL3_EXIT_DEPENDENCY"
        output="systemctl was not found"
    else
        err=$(systemctl enable libvirtd.service --now 2>&1) || rc=$?
        [[ -n "$err" ]] && echo_log_only "systemctl output: ${err}"
        if [[ "$rc" -eq 0 ]]; then
            enabled=$(systemctl is-enabled libvirtd.service 2>/dev/null)
            active=$(systemctl is-active libvirtd.service 2>/dev/null)
            if [[ "$active" != "active" ]]; then
                echo_error "libvirtd.service is not active after start (state: ${active:-unknown})"
                rc=1
                output="libvirtd.service is ${active:-unknown}"
            else
                echo_success "libvirtd.service is ${enabled:-enabled} and ${active}"
                output="libvirtd.service is ${enabled:-enabled} and ${active}"
            fi
        else
            echo_error "systemctl enable libvirtd.service --now failed (exit ${rc})"
            output=$(tail -n 3 <<< "$err")
        fi
    fi
    duration=$(( $(date +%s) - start ))

    if [[ "$rc" -eq 0 ]]; then
        echo_success "[${position}/${#STEP_NAMES[@]}] ${INLINE_STEP} finished OK (${duration}s)"
    else
        echo_error "[${position}/${#STEP_NAMES[@]}] ${INLINE_STEP} FAILED with exit code ${rc} (${duration}s)"
    fi
    STEP_RC+=("$rc")
    STEP_SECS+=("$duration")
    STEP_OUTPUTS+=("$output")
    STEP_LOGS+=("")
    return "$rc"
}

# Function    : run_pipeline
# Description : Runs the steps in order and stops at the first failure.
# Arguments   : None
# Returns     : 0 if every step succeeded, otherwise the exit code of the failed step in PIPELINE_RC
run_pipeline() {
    local name position=0 rc
    local args=() install_args=() bridge_args=() vg_args=()

    install_args=(--yes --type "$VPS_TYPE")
    bridge_args=(--yes "$INTERFACE" "$IP_ADDRESS" "$GATEWAY" "$DNS_SERVERS")
    vg_args=(--yes)
    [[ "$VERBOSE" == "true" ]] && install_args+=(--verbose)
    [[ "$TSL3_DRY_RUN" == "true" ]] && { install_args+=(--dry-run); bridge_args+=(--dry-run); vg_args+=(--dry-run); }
    [[ "$WIPE" == "true" ]] && vg_args+=(--wipe)
    [[ -n "$VG_NAME" ]] && vg_args+=(--vg "$VG_NAME")
    [[ -n "$MD_NAME" ]] && vg_args+=(--md "$MD_NAME")
    [[ -n "$EXTENT_MB" ]] && vg_args+=(--extent "$EXTENT_MB")
    [[ -n "$DISK1" ]] && vg_args+=("$DISK1" "$DISK2")

    for name in "${STEP_NAMES[@]}"; do
        position=$((position + 1))
        case "$name" in
            install_solusvm) args=("${install_args[@]}") ;;
            setup_bridge) args=("${bridge_args[@]}") ;;
            setup_vg_vps) args=("${vg_args[@]}") ;;
            "$INLINE_STEP") args=() ;;
        esac
        if [[ "$name" == "$INLINE_STEP" ]]; then
            run_libvirtd_step "$position"
        else
            run_step "$position" "$name" "${args[@]}"
        fi
        rc=$?
        if [[ "$rc" -ne 0 ]]; then
            PIPELINE_RC="$rc"
            return "$rc"
        fi
    done
    return 0
}

# Function    : format_duration
# Description : Turns seconds into a short text such as "45s" or "12m 3s".
# Arguments   : $1 - seconds
# Returns     : prints the text
format_duration() {
    local secs="$1"

    if [[ "$secs" -ge 3600 ]]; then
        printf '%dh %dm %ds' $((secs / 3600)) $(((secs % 3600) / 60)) $((secs % 60))
    elif [[ "$secs" -ge 60 ]]; then
        printf '%dm %ds' $((secs / 60)) $((secs % 60))
    else
        printf '%ds' "$secs"
    fi
}

# Function    : report_line
# Description : Prints one line of the final report to the terminal with a color. Plain printf is used on
#               purpose: the report has its own layout and must not carry log timestamps.
# Arguments   : $1 - color code (may be empty), $2 - text
# Returns     : Always 0
report_line() {
    [[ "$SILENT_MODE" == "true" ]] && return 0
    printf '%b%s%b\n' "$1" "$2" "$COLOR_RESET"
    return 0
}

# Function    : report_rule
# Description : Prints a horizontal rule of REPORT_WIDTH characters.
# Arguments   : $1 - character to repeat
# Returns     : Always 0
report_rule() {
    local rule
    rule=$(printf '%*s' "$REPORT_WIDTH" '' | tr ' ' "$1")
    report_line "$COLOR_CYAN" "$rule"
}

# Function    : print_summary
# Description : Clears the terminal and prints the final report: the overall result, one line per step
#               (OK, FAILED or SKIPPED), the output of every step (for example the SolusVM ID Key and
#               ID Password) and the log files. Steps that did not run are shown as skipped with
#               SKIP_REASON. Used for every ending: success, failure or "no". The report goes to the terminal;
#               only its status lines are copied to the log, never the step outputs (they can hold credentials).
# Arguments   : None
# Returns     : Always 0
print_summary() {
    local i total="${#STEP_NAMES[@]}" name rc secs mark color status status_color
    local duration host ip line shown_logs=0 any_output="false"

    # Work out the overall result unless the caller already decided (for example "ABORTED").
    status="$REPORT_STATUS"
    if [[ -z "$status" ]]; then
        status="SUCCESS"
        [[ ${#STEP_RC[@]} -lt $total ]] && status="FAILED"
        for rc in "${STEP_RC[@]}"; do
            [[ "$rc" -ne 0 ]] && status="FAILED"
        done
    fi
    case "$status" in
        SUCCESS) status_color="$COLOR_GREEN" ;;
        ABORTED) status_color="$COLOR_YELLOW" ;;
        *) status_color="$COLOR_RED" ;;
    esac
    duration=$(format_duration $(( $(date +%s) - TSL3_START_EPOCH )))
    host=$(hostname 2>/dev/null)
    ip=$(hostname -I 2>/dev/null | awk '{print $1}')

    # The steps print a lot; clear the screen so the final report is the only thing left. Only for a
    # real terminal, so redirected output and logs are never filled with escape codes.
    if [[ -t 1 && "$SILENT_MODE" != "true" ]]; then
        printf '\033[H\033[2J\033[3J'
    fi

    log_separator
    report_line "" ""
    report_rule "="
    report_line "${COLOR_WHITE}\033[1m" "  SOLUSVM MASTER CONFIG   v${SCRIPT_VERSION}"
    report_line "${status_color}\033[1m" "  RESULT : ${status}"
    report_rule "="
    report_line "" "  Server   : ${host:-unknown} (${ip:-?})"
    report_line "" "  Type     : ${VPS_TYPE}"
    report_line "" "  Network  : ${INTERFACE}  ${IP_ADDRESS}  gw ${GATEWAY}"
    report_line "" "  Duration : ${duration}"
    report_rule "-"
    report_line "${COLOR_WHITE}\033[1m" "  STEPS"
    for ((i = 0; i < total; i++)); do
        name="${STEP_NAMES[$i]}"
        if [[ $i -lt ${#STEP_RC[@]} ]]; then
            rc="${STEP_RC[$i]}"
            secs=$(format_duration "${STEP_SECS[$i]}")
            if [[ "$rc" -eq 0 ]]; then
                mark="[ OK      ]"; color="$COLOR_GREEN"; line="${secs}"
            else
                mark="[ FAILED  ]"; color="$COLOR_RED"; line="${secs}, exit code ${rc}"
            fi
        else
            mark="[ SKIPPED ]"; color="$COLOR_YELLOW"; line="${SKIP_REASON}"
        fi
        report_line "$color" "$(printf '  %s %d. %-18s %s' "$mark" "$((i + 1))" "$name" "$line")"
        echo_log_only "Report: ${mark} $((i + 1)). ${name} ${line}"
    done

    for ((i = 0; i < ${#STEP_OUTPUTS[@]}; i++)); do
        [[ -n "${STEP_OUTPUTS[$i]}" ]] && any_output="true"
    done
    if [[ "$any_output" == "true" ]]; then
        report_rule "-"
        report_line "${COLOR_WHITE}\033[1m" "  OUTPUT"
        for ((i = 0; i < ${#STEP_OUTPUTS[@]}; i++)); do
            [[ -n "${STEP_OUTPUTS[$i]}" ]] || continue
            if [[ "${STEP_RC[$i]}" -eq 0 ]]; then color="$COLOR_CYAN"; else color="$COLOR_RED"; fi
            report_line "${COLOR_WHITE}" ""
            report_line "${COLOR_WHITE}" "  ${STEP_NAMES[$i]}"
            while IFS= read -r line; do
                # The node credentials are the part the operator needs to copy: make them stand out.
                if [[ "$line" == ID\ * ]]; then
                    report_line "${COLOR_GREEN}\033[1m" "      ${line}"
                else
                    report_line "$color" "      ${line}"
                fi
            done <<< "${STEP_OUTPUTS[$i]}"
        done
    fi

    report_rule "-"
    report_line "${COLOR_WHITE}\033[1m" "  LOGS"
    report_line "" "  $(printf '%-16s' "master") : ${LOG_FILE}"
    for ((i = 0; i < ${#STEP_LOGS[@]}; i++)); do
        [[ -n "${STEP_LOGS[$i]}" ]] || continue
        report_line "" "  $(printf '%-16s' "${STEP_NAMES[$i]}") : ${STEP_LOGS[$i]}"
        shown_logs=$((shown_logs + 1))
    done
    report_rule "="
    report_line "" ""
    echo_log_only "Report: result=${status}, duration=${duration}, step logs shown=${shown_logs}"
    return 0
}

# Function    : main
# Description : Validates input and environment, then runs the three steps in order.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code, or the exit code of the failed step
main() {
    local bin

    # Keep the loader's behavior: remove temp files first, then run log_end with the original status.
    trap 'rc=$?; cleanup; log_end "$rc"' EXIT

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    validate_inputs || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"
    [[ "$TSL3_DRY_RUN" == "true" ]] && echo_notice "Dry-run mode: no changes will be made."

    require_root || return "$TSL3_EXIT_PERMISSION"
    for bin in curl bash; do
        if ! check_binary "$bin"; then
            echo_error "Required dependency not found: ${bin}"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
    done

    ensure_screen || return "$?"
    # The run inside screen does the work; this outer run is finished.
    [[ "$SCREEN_LAUNCHED" == "true" ]] && return "$TSL3_EXIT_OK"

    if ! confirm_run; then
        SKIP_REASON="aborted by user"
        REPORT_STATUS="ABORTED"
        print_summary
        echo_notice "Aborted by user; nothing was changed"
        return "$TSL3_EXIT_ERROR"
    fi
    if ! download_steps; then
        SKIP_REASON="the step scripts could not be downloaded"
        REPORT_STATUS="FAILED"
        print_summary
        return "$TSL3_EXIT_ERROR"
    fi

    run_pipeline
    print_summary
    if [[ "$PIPELINE_RC" -ne 0 ]]; then
        echo_error "Stopped: a step failed, the remaining steps were not run"
        return "$PIPELINE_RC"
    fi

    echo_success "All steps finished: bridge configured, VG ready, SolusVM installed, libvirtd running. Log file: ${LOG_FILE}"
    return "$TSL3_EXIT_OK"
}

main "$@"
