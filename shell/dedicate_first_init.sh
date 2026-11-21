#!/usr/bin/env bash

TSL3_SCRIPT_NAME="dedicate_first_init"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : dedicate_first_init.sh
# Description : Installs essential server packages and runs
#               SSH, CSF, Security, Node Exporter and Python installers.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.1.0
# Usage       : bash dedicate_first_init.sh [OPTIONS]
# Options     : -h, --help       Show help
#               -V, --version    Show script version
# Requires    : Root, Bash, curl, dnf, tee, mktemp
# OS          : AlmaLinux / RHEL-compatible systems
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

SCRIPT_VERSION="1.1.0"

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
    echo "Installs essential packages and runs IO installers."
}

# Function    : run_installer
# Description : Downloads an installer using primary and fallback URLs,
#               executes it and records its output in the TSL3 log.
# Arguments   : \$1 - installer name
#               \$2 - primary URL
#               \$3 - fallback URL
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

    if ! curl -kfLsS --progress-bar \
        --connect-timeout 5 \
        --max-time 5 \
        --retry-delay 2 \
        --retry 2 \
        -o "$installer_file" "$url1"; then

        echo_warning "Primary download failed: ${name}"
        
        if ! curl -kfLsS --progress-bar \
            --connect-timeout 5 \
            --max-time 5 \
            --retry-delay 2 \
            --retry 2 \
            -o "$installer_file" "$url2"; then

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

# Function    : install_system_packages
# Description : Installs repositories and essential system packages.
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
        screen tmux aria2 mtr nano; then

        echo_error "Essential package installation failed."
        return 1
    fi

    echo_success "Essential packages installed successfully."
    return 0
}

# Function    : main
# Description : Validates the environment and executes all installation tasks.
# Arguments   : \$@ - command-line options
# Returns     : Standard TSL3 exit codes
main() {
    local failed=0
    local installer_count=0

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

    local required_commands=(curl dnf bash tee mktemp)

    for cmd in "${required_commands[@]}"; do
        if ! check_binary "$cmd"; then
            echo_error "Required command not found: ${cmd}"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
    done

    if [[ ! -f /etc/os-release ]] || ! grep -qE '^(ID|ID_LIKE)=' /etc/os-release; then
        echo_error "Cannot identify operating system."
        return "$TSL3_EXIT_DEPENDENCY"
    fi

    if ! grep -qiE '^(ID|ID_LIKE)=.*(almalinux|rocky|rhel|centos|cloudlinux)' /etc/os-release; then
        echo_error "Unsupported operating system."
        return "$TSL3_EXIT_DEPENDENCY"
    fi

    log_separator
    echo_info "Starting server initialization."

    if ! install_system_packages; then
        return "$TSL3_EXIT_ERROR"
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

    log_separator

    if [[ "$failed" -gt 0 ]]; then
        echo_error "Installation finished with ${failed} failed installer(s)."
        return "$TSL3_EXIT_ERROR"
    fi

    echo_success "All installation tasks completed successfully."
    echo_info "Log file: ${LOG_FILE}"

    return 0
}

main "$@"
