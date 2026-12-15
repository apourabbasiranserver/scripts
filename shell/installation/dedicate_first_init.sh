#!/usr/bin/env bash

TSL3_SCRIPT_NAME="dedicate_first_init"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : dedicate_first_init.sh
# Description : Disables SELinux, installs essential server packages and
#               sets the Asia/Tehran timezone with NTP sync, and runs the
#               Python, SSH, CSF and Node Exporter installers.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.3.0
# Usage       : bash dedicate_first_init.sh [OPTIONS]
# Options     : -h, --help       Show help
#               -V, --version    Show script version
# Requires    : Root, Bash, curl, dnf, tee, mktemp, head, systemctl, sshd, timedatectl
# OS          : AlmaLinux
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : /etc/selinux/config (modified)
# ==========================================================

SCRIPT_VERSION="1.3.0"

PRIMARY_BASE="https://scripts.iranserver.com/Is_IO"
SECONDARY_BASE="https://dl.iranserver.com/Is_IO"

# Function    : show_help
# Description : Displays script usage and available options.
# Arguments   : None
# Returns     : 0
show_help() {
    echo "Usage: bash dedicate_first_init.sh [OPTIONS]"
    echo
    echo "Options:"
    echo "  -h, --help       Show this help message"
    echo "  -V, --version    Show script version"
    echo
    echo "Disables SELinux, installs essential packages, sets the Asia/Tehran"
    echo "timezone with NTP sync and runs IO installers."
}

# Function    : download_installer
# Description : Downloads a file with curl (TLS verified) into a destination path.
# Arguments   : $1 - URL, $2 - destination file
# Returns     : 0 on success, 1 on failure
download_installer() {
    local url="$1"
    local dest="$2"

    curl -fLsS \
        --connect-timeout 5 \
        --max-time 120 \
        --retry 2 \
        --retry-delay 2 \
        -o "$dest" "$url"
}

# Function    : run_installer
# Description : Downloads an installer using primary and fallback URLs,
#               executes it and records its output in the TSL3 log.
# Arguments   : $1 - installer name
#               $2 - primary URL
#               $3 - fallback URL
# Returns     : 0 on success, 1 on failure
run_installer() {
    local name="$1"
    local url1="$2"
    local url2="$3"
    local installer_file
    local installer_rc
    local -a pipeline_status

    log_separator
    echo_info "Starting installer: ${name}"

    installer_file=$(mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX") || {
        echo_error "Cannot create temporary installer file."
        return 1
    }

    if ! download_installer "$url1" "$installer_file"; then
        echo_warning "Primary download failed: ${name}"

        if ! download_installer "$url2" "$installer_file"; then
            echo_error "Both download sources failed: ${name}"
            rm -f "$installer_file"
            return 1
        fi
    fi

    if [[ ! -s "$installer_file" ]]; then
        echo_error "Downloaded installer is empty: ${name}"
        rm -f "$installer_file"
        return 1
    fi

    if [[ "$(head -c 2 "$installer_file")" != "#!" ]]; then
        echo_error "Downloaded file is not a script (missing shebang): ${name}"
        rm -f "$installer_file"
        return 1
    fi

    echo_info "Executing installer: ${name}"

    bash "$installer_file" 2>&1 | tee -a "$LOG_FILE"
    pipeline_status=("${PIPESTATUS[@]}")

    installer_rc="${pipeline_status[0]}"

    rm -f "$installer_file"

    if [[ "$installer_rc" -ne 0 ]]; then
        echo_error "Installer failed: ${name} (exit code: ${installer_rc})"
        return 1
    fi

    if [[ "${pipeline_status[1]}" -ne 0 ]]; then
        echo_error "Failed to write installer output to log: ${name}"
        return 1
    fi

    echo_success "Installer completed: ${name}"
    return 0
}

# Function    : disable_selinux
# Description : Sets SELinux to permissive at runtime and to disabled in
#               the persistent configuration (fully effective after reboot).
# Arguments   : None
# Returns     : 0 on success, 1 on failure
disable_selinux() {
    local selinux_config="/etc/selinux/config"

    echo_info "Disabling SELinux..."

    if check_binary getenforce && [[ "$(getenforce 2>/dev/null)" == "Enforcing" ]]; then
        if setenforce 0; then
            echo_info "SELinux switched to permissive mode (runtime)."
        else
            echo_warning "Could not switch SELinux to permissive mode at runtime."
        fi
    fi

    if [[ ! -f "$selinux_config" ]]; then
        echo_warning "SELinux configuration file not found: ${selinux_config}"
        return 0
    fi

    if grep -q '^SELINUX=' "$selinux_config"; then
        if ! sed -i --follow-symlinks 's/^SELINUX=.*/SELINUX=disabled/' "$selinux_config"; then
            echo_error "Failed to update ${selinux_config}."
            return 1
        fi
    else
        if ! echo 'SELINUX=disabled' >> "$selinux_config"; then
            echo_error "Failed to write to ${selinux_config}."
            return 1
        fi
    fi

    if ! grep -q '^SELINUX=disabled$' "$selinux_config"; then
        echo_error "SELinux configuration verification failed."
        return 1
    fi

    echo_success "SELinux is disabled in configuration (fully effective after reboot)."
    return 0
}

# Function    : install_system_packages
# Description : Installs repositories and essential system packages,
#               then enables time synchronization.
# Arguments   : None
# Returns     : 0 on success, 1 on failure
install_system_packages() {
    echo_info "Installing repositories..."

    if ! dnf install -y almalinux-release-devel epel-release; then
        echo_error "Repository installation failed."
        return 1
    fi

    log_separator
    echo_info "Installing essential packages..."

    if ! dnf install -y \
        iftop vim-enhanced nload htop wget ncdu \
        ca-certificates iotop zip tar traceroute \
        bind-utils lsof tcpdump rsync chrony \
        screen tmux aria2 mtr nano nvme-cli; then

        echo_error "Essential package installation failed."
        return 1
    fi

    echo_success "Essential packages installed successfully."
    return 0
}

# Function    : configure_time
# Description : Sets the timezone to Asia/Tehran (+03:30) and enables
#               time synchronization through chrony.
# Arguments   : None
# Returns     : 0 on success, 1 on failure
configure_time() {
    local timezone="Asia/Tehran"
    local current_tz

    log_separator
    echo_info "Configuring timezone and time synchronization..."

    if ! timedatectl set-timezone "$timezone"; then
        echo_error "Failed to set timezone to ${timezone}."
        return 1
    fi

    current_tz=$(timedatectl show --property=Timezone --value 2>/dev/null)
    if [[ "$current_tz" != "$timezone" ]]; then
        echo_error "Timezone verification failed (current: ${current_tz:-unknown})."
        return 1
    fi

    if ! systemctl enable --now chronyd; then
        echo_error "Failed to enable and start chronyd."
        return 1
    fi

    if ! timedatectl set-ntp true; then
        echo_error "Failed to enable NTP synchronization."
        return 1
    fi

    if ! chronyc makestep >/dev/null 2>&1; then
        echo_warning "Immediate time step failed; chrony will sync gradually."
    fi

    echo_success "Timezone is ${timezone} ($(date +%z)); NTP synchronization is enabled."
    echo_info "Current time: $(date '+%Y-%m-%d %H:%M:%S %Z')"
    return 0
}

# Function    : restart_sshd
# Description : Validates the SSH configuration, restarts sshd and checks it is active.
# Arguments   : None
# Returns     : 0 on success, 1 on failure
restart_sshd() {
    log_separator
    echo_info "Validating SSHD configuration..."

    if ! sshd -t; then
        echo_error "SSHD configuration is invalid; restart skipped to keep access safe."
        return 1
    fi

    echo_info "Restarting SSHD..."

    if ! systemctl restart sshd; then
        echo_error "SSHD restart failed."
        return 1
    fi

    if ! systemctl is-active --quiet sshd; then
        echo_error "SSHD is not active."
        return 1
    fi

    echo_success "SSHD restarted and active."
    return 0
}

# Function    : main
# Description : Validates the environment and executes all installation tasks.
# Arguments   : $@ - command-line options
# Returns     : Standard TSL3 exit codes
main() {
    local failed=0
    local cmd

    if [[ $# -gt 1 ]]; then
        echo_error "Too many arguments."
        show_help
        return "$TSL3_EXIT_USAGE"
    fi

    case "${1:-}" in
        -h|--help)
            TSL3_SKIP_REPORT=true
            show_help
            return 0
            ;;
        -V|--version)
            TSL3_SKIP_REPORT=true
            echo "${SCRIPT_VERSION}"
            return 0
            ;;
        "")
            ;;
        *)
            echo_error "Invalid argument: ${1}"
            show_help
            return "$TSL3_EXIT_USAGE"
            ;;
    esac

    echo_info "Script version: ${SCRIPT_VERSION}"

    if ! require_root; then
        return "$TSL3_EXIT_PERMISSION"
    fi

    local required_commands=(curl dnf bash tee mktemp head systemctl sshd timedatectl)

    for cmd in "${required_commands[@]}"; do
        if ! check_binary "$cmd"; then
            echo_error "Required command not found: ${cmd}"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
    done

    if [[ ! -f /etc/os-release ]]; then
        echo_error "Cannot identify operating system."
        return "$TSL3_EXIT_DEPENDENCY"
    fi

    if [[ "$(get_os_distro)" != "almalinux" ]]; then
        echo_error "Unsupported operating system (AlmaLinux only)."
        return "$TSL3_EXIT_DEPENDENCY"
    fi

    log_separator
    echo_info "Starting server initialization."

    if ! disable_selinux; then
        failed=$((failed + 1))
    fi

    log_separator
    if ! install_system_packages; then
        return "$TSL3_EXIT_ERROR"
    fi

    if ! configure_time; then
        failed=$((failed + 1))
    fi

    # Python Installer
    if ! run_installer "Python_Install_Update" \
        "${PRIMARY_BASE}/Centos_Ubuntu/python_installer/Python_install_Update_.sh" \
        "${SECONDARY_BASE}/Centos_Ubuntu/python_installer/Python_install_Update_.sh"; then
        failed=$((failed + 1))
    fi

    # SSH Installer
    if ! run_installer "sSh3_iNstAlLeR" \
        "${PRIMARY_BASE}/Centos_Ubuntu/sSh3_iNstAlLeR.sh" \
        "${SECONDARY_BASE}/Centos_Ubuntu/sSh3_iNstAlLeR.sh"; then
        failed=$((failed + 1))
    fi

    # CSF Installer
    if ! run_installer "csf_installer" \
        "${PRIMARY_BASE}/Sec/csf_installer.sh" \
        "${SECONDARY_BASE}/Sec/csf_installer.sh"; then
        failed=$((failed + 1))
    fi

    # Node Exporter
    if ! run_installer "Chech_And_Repair_Node_Exporter" \
        "${PRIMARY_BASE}/Centos_Ubuntu/Chech_And_Repair_Node_Exporter.sh" \
        "${SECONDARY_BASE}/Centos_Ubuntu/Chech_And_Repair_Node_Exporter.sh"; then
        failed=$((failed + 1))
    fi

    # SSHD restart runs even if an installer failed, so that any SSH
    # configuration change made by the SSH installer takes effect.
    if ! restart_sshd; then
        failed=$((failed + 1))
    fi

    log_separator

    if [[ "$failed" -gt 0 ]]; then
        echo_error "Initialization finished with ${failed} failed step(s)."
        echo_info "Log file: ${LOG_FILE}"
        return "$TSL3_EXIT_ERROR"
    fi

    echo_success "All installation tasks completed successfully."
    echo_info "Log file: ${LOG_FILE}"
    return 0
}

main "$@"
exit $?
