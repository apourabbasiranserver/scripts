#!/usr/bin/env bash


TSL3_SCRIPT_NAME="splunkforwarder_installer"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : splunkforwarder_installer.sh
# Description : Installs (or reinstalls) Splunk Universal Forwarder 9.4.2 as the
#               splunkfwd user under systemd and points it to the deployment
#               server dp1.issec.ir:8089.
# Team        : Tech Support L3
# Author      : sh.rahimpour
# Version     : 1.0.0
# Usage       : splunkforwarder_installer.sh [--sha256=HASH] [--dry-run] [--yes]
#               [-h|--help] [-V|--version]
# Options     : --sha256=HASH  Expected SHA-256 of the package (overrides the
#                              built-in RPM_SHA256 / DEB_SHA256 value)
#               --dry-run      Download and verify only; show the other actions
#               --yes          Do not ask before removing an existing installation
#               -h, --help     Show usage
#               -V, --version  Show script version
# Requires    : root, RPM (RHEL family) or DEB (Debian/Ubuntu) system, curl,
#               sha256sum, systemctl, sudo, getent, groupadd, useradd
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

SCRIPT_VERSION="1.0.0"

SPLUNK_VERSION="9.4.2"
INSTALL_DIR="/opt/splunkforwarder"
SPLUNK_USER="splunkfwd"
SERVICE_NAME="SplunkForwarder"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
DEPLOYMENT_SERVER="dp1.issec.ir:8089"
RPM_URL="https://lh700.irandns.com/splunk/splunkforwarder-${SPLUNK_VERSION}-x86_64.rpm"
DEB_URL="https://lh700.irandns.com/splunk/splunkforwarder-${SPLUNK_VERSION}-amd64.deb"
# The package is installed as root, so its checksum is mandatory.
# Fill these in once (sha256sum of the published packages) or pass --sha256=HASH.
RPM_SHA256=""
DEB_SHA256=""
SHA256_REGEX="^[a-f0-9]{64}$"

PKG_TYPE=""
PKG_FILE=""
EXPECTED_SHA256=""
SKIP_CONFIRMATION="false"

# Function    : print_help
# Description : Prints usage information.
# Arguments   : None
# Returns     : Exits with status 0
print_help() {
    cat <<EOF
${SCRIPT_NAME} ${SCRIPT_VERSION} (Splunk UF ${SPLUNK_VERSION})

Usage:
  ${SCRIPT_NAME}.sh [options]

Options:
  --sha256=HASH      Expected SHA-256 of the package (overrides the built-in value)
  --dry-run          Download and verify only; show the other actions
  --yes              Do not ask before removing an existing installation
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
            --sha256=*) EXPECTED_SHA256="${1#*=}" ;;
            --dry-run) TSL3_DRY_RUN="true" ;;
            --yes) SKIP_CONFIRMATION="true" ;;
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

# Function    : cleanup_and_log
# Description : Removes the downloaded package and keeps the loader's EXIT logging.
# Arguments   : None
# Returns     : Original script exit status
cleanup_and_log() {
    local exit_code=$?
    if [[ -n "$PKG_FILE" && -f "$PKG_FILE" ]]; then
        rm -f -- "$PKG_FILE"
    fi
    log_end "$exit_code"
    return "$exit_code"
}
trap cleanup_and_log EXIT

# Function    : check_dependencies
# Description : Checks all external commands required by this script.
# Arguments   : None
# Returns     : 0 when all exist, 1 otherwise
check_dependencies() {
    local bin
    for bin in curl sha256sum cut systemctl sudo getent groupadd useradd chown chmod mkdir touch rm hostname grep tr head mktemp; do
        if ! check_binary "$bin"; then
            echo_error "Required dependency not found: ${bin}"
            return 1
        fi
    done
    return 0
}

# Function    : detect_package_type
# Description : Chooses RPM or DEB from the OS reported by the loader.
# Arguments   : None
# Returns     : 0 and sets PKG_TYPE, 1 for an unsupported OS, 3 if the package tool is missing
detect_package_type() {
    local distro pkg_tool
    distro=$(get_os_distro)
    case "$distro" in
        rhel|centos|almalinux|rocky|cloudlinux|ol|fedora|amzn) PKG_TYPE="rpm" ;;
        debian|ubuntu) PKG_TYPE="deb" ;;
        *)
            echo_error "Could not detect RPM or DEB based system (OS: ${distro})."
            return 1
            ;;
    esac
    pkg_tool="dpkg"
    [[ "$PKG_TYPE" == "rpm" ]] && pkg_tool="rpm"
    if ! check_binary "$pkg_tool"; then
        echo_error "Package tool for ${PKG_TYPE} is not installed."
        return 3
    fi
    echo_info "Detected package type: ${PKG_TYPE} (OS: ${distro})"
    return 0
}

# Function    : is_installed
# Description : Checks whether a previous forwarder installation is present.
# Arguments   : None
# Returns     : 0 if anything from a previous installation exists, 1 otherwise
is_installed() {
    [[ -d "$INSTALL_DIR" || -f "$SERVICE_FILE" ]] && return 0
    if [[ "$PKG_TYPE" == "rpm" ]]; then
        rpm -q splunkforwarder &>/dev/null
    else
        dpkg -s splunkforwarder &>/dev/null
    fi
}

# Function    : confirm_reinstall
# Description : Asks before an existing installation is removed.
# Arguments   : None
# Returns     : 0 to continue, 1 when declined, 2 without a terminal
confirm_reinstall() {
    local confirmation
    is_installed || return 0
    [[ "$SKIP_CONFIRMATION" == "true" || "$TSL3_DRY_RUN" == "true" ]] && return 0
    if [[ ! -t 0 ]]; then
        echo_error "An existing Splunk forwarder installation will be removed. Re-run with --yes to allow it."
        return 2
    fi
    echo_warning "The existing installation in ${INSTALL_DIR} and its service will be removed."
    read -r -p "Type YES to continue: " confirmation
    if [[ "$confirmation" != "YES" ]]; then
        echo_error "Reinstallation was not confirmed."
        return 1
    fi
    return 0
}

# Function    : download_package
# Description : Downloads the package over HTTPS and verifies its SHA-256.
# Arguments   : None
# Returns     : 0 on success, 1 on download or checksum failure
download_package() {
    local url actual_sha
    if [[ "$PKG_TYPE" == "rpm" ]]; then
        url="$RPM_URL"
    else
        url="$DEB_URL"
    fi
    if ! PKG_FILE=$(mktemp --suffix=".${PKG_TYPE}" "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX"); then
        echo_error "Cannot create a temporary file in ${TSL3_TMP_DIR}"
        return 1
    fi
    echo_info "Downloading ${url} ..."
    if ! curl -fsSL --connect-timeout 10 --max-time 600 -o "$PKG_FILE" "$url"; then
        echo_error "Download failed: ${url}"
        return 1
    fi
    actual_sha=$(sha256sum "$PKG_FILE" | cut -d' ' -f1)
    if [[ "$actual_sha" != "$EXPECTED_SHA256" ]]; then
        echo_error "Checksum mismatch for the downloaded package (got ${actual_sha})."
        return 1
    fi
    echo_success "Package downloaded and checksum verified."
    return 0
}

# Function    : run_to_log
# Description : Runs a command through run_or_dry and sends its output to the log file
#               only (the dry-run notice still reaches the terminal).
# Arguments   : command and its arguments
# Returns     : Exit status of the command (0 in dry-run)
run_to_log() {
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        run_or_dry "$@"
        return 0
    fi
    "$@" >> "$LOG_FILE" 2>&1
}

# Function    : write_file
# Description : Writes stdin to a file, or appends with "append"; only reports in dry-run.
# Arguments   : $1 - destination path, $2 - optional "append"
# Returns     : 0 on success, 1 on write failure
write_file() {
    local dest="$1"
    local mode="${2:-overwrite}"
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        cat > /dev/null
        echo_notice "[DRY-RUN] Would write ${dest}"
        return 0
    fi
    if [[ "$mode" == "append" ]]; then
        cat >> "$dest"
    else
        cat > "$dest"
    fi
}

# Function    : remove_existing
# Description : Stops, uninstalls and deletes any previous installation.
# Arguments   : None
# Returns     : 0 on success, 1 if systemd could not be reloaded
remove_existing() {
    # Failures are expected here when nothing was installed before.
    run_or_dry systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    run_or_dry systemctl disable "$SERVICE_NAME" 2>/dev/null || true
    if [[ "$PKG_TYPE" == "rpm" ]]; then
        run_or_dry rpm -e splunkforwarder --nodeps 2>/dev/null || true
    else
        run_or_dry dpkg -r splunkforwarder 2>/dev/null || true
    fi
    # Both paths are constants, never empty.
    run_or_dry rm -rf -- "$INSTALL_DIR" "$SERVICE_FILE"
    if ! run_or_dry systemctl daemon-reload; then
        echo_error "systemctl daemon-reload failed."
        return 1
    fi
    return 0
}

# Function    : install_package
# Description : Creates the service user and installs the package.
# Arguments   : None
# Returns     : 0 on success, 1 on failure
install_package() {
    if ! getent group "$SPLUNK_USER" &>/dev/null; then
        run_or_dry groupadd --system "$SPLUNK_USER" || { echo_error "groupadd failed."; return 1; }
    fi
    if ! getent passwd "$SPLUNK_USER" &>/dev/null; then
        run_or_dry useradd --system --no-create-home --gid "$SPLUNK_USER" --shell /sbin/nologin "$SPLUNK_USER" \
            || { echo_error "useradd failed."; return 1; }
    fi

    if [[ "$PKG_TYPE" == "rpm" ]]; then
        run_to_log rpm -ivh "$PKG_FILE" || { echo_error "rpm install failed (see log)."; return 1; }
    else
        run_to_log dpkg -i "$PKG_FILE" || { echo_error "dpkg install failed (see log)."; return 1; }
    fi

    # Fix ownership before anything runs as root
    run_or_dry chown -R "${SPLUNK_USER}:${SPLUNK_USER}" "$INSTALL_DIR" || { echo_error "chown failed."; return 1; }
    return 0
}

# Function    : write_configs
# Description : Writes the seed user, deployment client, systemd unit and server.conf.
# Arguments   : $1 - admin password
# Returns     : 0 on success, 1 on failure
write_configs() {
    local admin_pass="$1"
    local local_dir="${INSTALL_DIR}/etc/system/local"
    local client_name
    client_name=$(hostname -f)

    run_or_dry mkdir -p "$local_dir" || { echo_error "Cannot create ${local_dir}"; return 1; }

    write_file "${local_dir}/user-seed.conf" <<EOF || { echo_error "Cannot write user-seed.conf"; return 1; }
[user_info]
USERNAME = admin
PASSWORD = ${admin_pass}
EOF
    # The seed file holds the admin password in clear text.
    run_or_dry chmod 600 "${local_dir}/user-seed.conf"

    write_file "${local_dir}/deploymentclient.conf" <<EOF || { echo_error "Cannot write deploymentclient.conf"; return 1; }
[deployment-client]
clientName = ${client_name}
phoneHomeIntervalInSecs = 30

[target-broker:deploymentServer]
targetUri = ${DEPLOYMENT_SERVER}
EOF

    run_or_dry chown -R "${SPLUNK_USER}:${SPLUNK_USER}" "$INSTALL_DIR" || { echo_error "chown failed."; return 1; }

    # Write the systemd service file manually (skip splunk's own boot-start to avoid root ownership issues)
    write_file "$SERVICE_FILE" <<'EOF' || { echo_error "Cannot write ${SERVICE_FILE}"; return 1; }
[Unit]
Description=Systemd service file for Splunk, generated by 'splunk enable boot-start'
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
Restart=always
ExecStart=/opt/splunkforwarder/bin/splunk _internal_launch_under_systemd
KillMode=mixed
KillSignal=SIGINT
TimeoutStopSec=360
LimitNOFILE=65536
LimitRTPRIO=99
SuccessExitStatus=51 52
RestartPreventExitStatus=51
RestartForceExitStatus=52
User=splunkfwd
Group=splunkfwd
NoNewPrivileges=yes
PermissionsStartOnly=true
AmbientCapabilities=CAP_DAC_READ_SEARCH
ExecStartPre=-/bin/bash -c "chown -R splunkfwd:splunkfwd /opt/splunkforwarder"

[Install]
WantedBy=multi-user.target
EOF

    # Write server.conf to tell Splunk it's managed by systemd and skip its internal boot-start marker
    write_file "${local_dir}/server.conf" append <<EOF || { echo_error "Cannot write server.conf"; return 1; }

[general]
allowRemoteLogin = requireSetPassword
EOF

    # Touch the boot-start marker file Splunk checks, so it knows it's enabled
    run_or_dry touch "${INSTALL_DIR}/etc/.systemd-managed" 2>/dev/null || true
    return 0
}

# Function    : start_service
# Description : Runs the first-time init as the service user and enables the service.
# Arguments   : None
# Returns     : 0 on success, 1 if the service cannot be enabled
start_service() {
    # Do first-time init as splunkfwd user (sets up internal certs, etc.)
    run_to_log sudo -u "$SPLUNK_USER" "${INSTALL_DIR}/bin/splunk" start --accept-license --no-prompt --answer-yes || true
    [[ "$TSL3_DRY_RUN" == "true" ]] || sleep 5

    run_to_log sudo -u "$SPLUNK_USER" "${INSTALL_DIR}/bin/splunk" stop --no-prompt || true
    [[ "$TSL3_DRY_RUN" == "true" ]] || sleep 2

    # Final ownership fix after first start
    run_or_dry chown -R "${SPLUNK_USER}:${SPLUNK_USER}" "$INSTALL_DIR" || { echo_error "chown failed."; return 1; }

    run_or_dry systemctl daemon-reload || { echo_error "systemctl daemon-reload failed."; return 1; }
    if ! run_or_dry systemctl enable --now "$SERVICE_NAME"; then
        echo_error "Cannot enable/start ${SERVICE_NAME}."
        return 1
    fi
    [[ "$TSL3_DRY_RUN" == "true" ]] || sleep 5
    return 0
}

# Function    : main
# Description : Installs and configures the Splunk Universal Forwarder.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    local admin_pass status rc

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION} (Splunk UF ${SPLUNK_VERSION})"
    require_root || return "$TSL3_EXIT_PERMISSION"
    check_dependencies || return "$TSL3_EXIT_DEPENDENCY"

    detect_package_type
    rc=$?
    [[ "$rc" -eq 3 ]] && return "$TSL3_EXIT_DEPENDENCY"
    [[ "$rc" -ne 0 ]] && return "$TSL3_EXIT_ERROR"

    if [[ -z "$EXPECTED_SHA256" ]]; then
        if [[ "$PKG_TYPE" == "rpm" ]]; then
            EXPECTED_SHA256="$RPM_SHA256"
        else
            EXPECTED_SHA256="$DEB_SHA256"
        fi
    fi
    EXPECTED_SHA256="${EXPECTED_SHA256,,}"
    if ! check_regex "$EXPECTED_SHA256" "$SHA256_REGEX"; then
        echo_error "No valid SHA-256 for the ${PKG_TYPE} package. Set ${PKG_TYPE^^}_SHA256 in the script or pass --sha256=HASH."
        return "$TSL3_EXIT_USAGE"
    fi

    confirm_reinstall
    rc=$?
    [[ "$rc" -eq 2 ]] && return "$TSL3_EXIT_USAGE"
    [[ "$rc" -ne 0 ]] && return "$TSL3_EXIT_ERROR"

    admin_pass=$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c20)
    if [[ ${#admin_pass} -lt 20 ]]; then
        echo_error "Could not generate the admin password."
        return "$TSL3_EXIT_ERROR"
    fi
    log_separator
    echo_info "Splunk UF INSTALLER"
    # Terminal only: the password must never reach the log file.
    echo_no_log "Password: ${admin_pass}"
    log_separator

    download_package || return "$TSL3_EXIT_ERROR"
    remove_existing || return "$TSL3_EXIT_ERROR"
    install_package || return "$TSL3_EXIT_ERROR"
    write_configs "$admin_pass" || return "$TSL3_EXIT_ERROR"
    start_service || return "$TSL3_EXIT_ERROR"

    log_separator
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_success "DRY-RUN COMPLETE"
    else
        echo_success "100% SUCCESS!"
        echo_no_log "Password: ${admin_pass}"
    fi
    echo_info "Client: $(hostname -f)"
    status=$(systemctl status "$SERVICE_NAME" --no-pager 2>/dev/null | grep Active)
    echo_info "Status: ${status:-unknown}"
    log_separator
    return "$TSL3_EXIT_OK"
}

main "$@"
