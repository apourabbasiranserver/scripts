#!/usr/bin/env bash

TSL3_SCRIPT_NAME="install_wazuh_agent"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
# shellcheck source=lib/loader.sh
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : install_wazuh_agent
# Description : Install the fixed Wazuh 5.0.0 RC3 x86_64 agent on
#               Debian/Ubuntu or RHEL-compatible Linux using a private token.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.1.0
# Usage       : bash install_wazuh_agent.sh [--token-file PATH]
#               [--yes] [--dry-run] [-h] [-V]
# Options     : --token-file PATH  Root-owned token file, mode 400/600.
#               --yes              Confirm package installation and service changes.
#               --dry-run          Preview without installing or reading secrets.
#               -h, --help         Show usage and security notes.
#               -V, --version      Show script version.
# Requires    : root, Bash, curl, CA certificates, systemd, flock,
#               coreutils, grep, apt-get/dpkg-query/dpkg-deb or dnf/yum/rpm.
#               A Wazuh 5.x manager compatible with the installed agent.
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : wazuh-agent-5.0.0-rc3.x86_64.rpm or
#               wazuh-agent_5.0.0-rc3_amd64.deb (fallback mirror).
# ==========================================================

# Disable tracing before touching credentials, including inherited environment values.
set +x
SCRIPT_VERSION="1.1.0"
AGENT_NAME=""
TOKEN_FILE=""
DEFAULT_TOKEN_FILE="/root/.config/tsl3/wazuh-enrollment.token"
PACKAGE_NAME=""
PACKAGE_URL=""
PACKAGE_SHA256=""
PACKAGE_PATH=""
INSTALL_TOKEN="${WAZUH_ENROLLMENT_TOKEN:-}"
export -n INSTALL_TOKEN
unset WAZUH_ENROLLMENT_TOKEN WAZUH_AGENT_NAME
CONFIRM_INSTALL=false
PACKAGE_MANAGER=""
OS_FAMILY=""
WORK_DIR=""
echo_info "Version: ${SCRIPT_VERSION}"

# Function    : fail
# Description : Log a safe error and exit with a standard code.
# Arguments   : $1 - message, $2 - optional exit code
# Returns     : Does not return
fail() {
    echo_error "$1"
    exit "${2:-1}"
}

# Function    : show_help
# Description : Document options and credential handling for local/remote runs.
# Arguments   : none
# Returns     : 0
show_help() {
    echo_message "Usage: bash install_wazuh_agent.sh [--token-file PATH] [--yes] [--dry-run]"
    echo_message "Options: --token-file PATH; --yes; --dry-run; -h/--help; -V/--version"
    echo_message "Token: use a root-owned regular file (400/600), or WAZUH_ENROLLMENT_TOKEN in the environment. Never pass the token as an argument."
    echo_message "File content is data, never sourced. Do not store tokens in Git. Use short-lived, limited-use enrollment tokens."
    echo_message "Default token file: ${DEFAULT_TOKEN_FILE}; used when neither --token-file nor an environment token is supplied."
    echo_message "Installs only the fixed RC3 x86_64/amd64 package. Agent name is always read from the server hostname."
    echo_message "Download priority: official staging URL, then the TSL3 files mirror; both must match the pinned SHA-256."
    echo_message "Only fresh installs are supported. Existing agents/configuration are never overwritten. systemd is required."
    echo_message "No Wazuh repository is added. APT agent upgrades are held; RPM automatic-upgrade policy is not changed."
    echo_message "The source token file is retained; remove/revoke it yourself when no longer needed."
    echo_message "--dry-run does not read or require a token. Loader logging/reporting still occurs. Use --yes for non-interactive execution."
}

# Function    : parse_args
# Description : Parse supported options without accepting secret arguments.
# Arguments   : script arguments
# Returns     : 0 or exits with code 2
parse_args() {
    while (( $# )); do
        case "$1" in
            --token-file)
                [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || fail "Missing option value." 2
                TOKEN_FILE="$2"
                shift 2 ;;
            --yes) CONFIRM_INSTALL=true; shift ;;
            --dry-run) TSL3_DRY_RUN=true; shift ;;
            -h|--help) TSL3_SKIP_REPORT=true; show_help; exit 0 ;;
            -V|--version) TSL3_SKIP_REPORT=true; echo_message "$SCRIPT_VERSION"; exit 0 ;;
            *) fail "Unsupported option. Use --help; tokens must not be passed as arguments." 2 ;;
        esac
    done
    if [[ -z "$TOKEN_FILE" && -z "$INSTALL_TOKEN" ]]; then
        TOKEN_FILE="$DEFAULT_TOKEN_FILE"
    fi
}

# Function    : cleanup
# Description : Remove the downloaded package and preserve loader reporting.
# Arguments   : $1 - original exit code
# Returns     : Exits with the original code unless repository cleanup fails
cleanup() {
    local code="$1"
    unset INSTALL_TOKEN WAZUH_ENROLLMENT_TOKEN
    if [[ -n "$WORK_DIR" ]]; then
        run_or_dry rm -f -- "$PACKAGE_PATH" || code=1
        run_or_dry rmdir -- "$WORK_DIR" || code=1
    fi
    # EXIT is handled here so that cleanup failures reach the official loader trap.
    trap - EXIT
    log_end "$code"
    exit "$code"
}

# Function    : validate_host
# Description : Validate privileges, OS, dependencies and fresh-install preconditions.
# Arguments   : none
# Returns     : 0 or exits with a standard code
validate_host() {
    local binary distro installed
    require_root || exit 4
    for binary in curl systemctl flock stat hostname grep mktemp rm rmdir sleep uname sha256sum; do
        check_binary "$binary" || fail "Missing dependency: ${binary}" 3
    done
    [[ -d /run/systemd/system ]] || fail "A running systemd host is required." 3
    [[ "$(uname -m)" == x86_64 ]] || fail "Only x86_64 hosts are supported." 3
    distro=$(get_os_distro)
    case "$distro" in
        debian|ubuntu|linuxmint|pop|raspbian) OS_FAMILY=deb; PACKAGE_MANAGER=apt-get ;;
        rhel|centos|almalinux|rocky|cloudlinux|ol|amzn|fedora)
            OS_FAMILY=rpm
            if check_binary dnf; then PACKAGE_MANAGER=dnf; else PACKAGE_MANAGER=yum; fi ;;
        *) fail "Unsupported OS. Expected Debian/Ubuntu or a RHEL-compatible distribution." 3 ;;
    esac
    check_binary "$PACKAGE_MANAGER" || fail "Required package manager is missing." 3
    if [[ "$OS_FAMILY" == deb ]]; then
        for binary in dpkg-query apt-mark dpkg-deb; do
            check_binary "$binary" || fail "Missing dependency: ${binary}" 3
        done
        installed=$(dpkg-query -W -f='${Status}' wazuh-agent 2>/dev/null)
        [[ "$installed" != *installed* ]] || fail "An agent is already installed; upgrades/re-enrollment require a separate procedure."
    else
        check_binary rpm || fail "Missing rpm." 3
        if rpm -q wazuh-agent >/dev/null 2>&1; then fail "An agent is already installed; refusing to change it."; fi
    fi
    [[ ! -e /var/ossec && ! -L /var/ossec ]] || fail "Existing /var/ossec detected; refusing to overwrite an installation."
    [[ ! -e /opt/wazuh && ! -L /opt/wazuh ]] || fail "Existing /opt/wazuh detected; refusing a second installation or automatic migration."
    AGENT_NAME=$(hostname) || fail "Cannot read the server hostname."
    check_regex "$AGENT_NAME" '^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$' || fail "Invalid agent name (1-128 letters, digits, dots, underscores or hyphens)." 2
    echo_info "Detected OS: ${distro}; package manager: ${PACKAGE_MANAGER}; agent: ${AGENT_NAME}"
}

# Function    : read_token
# Description : Read a bounded single-line secret without printing its value.
# Arguments   : none; uses TOKEN_FILE or captured environment
# Returns     : 0 or exits with code 2/4
read_token() {
    local metadata size owner mode
    if [[ -n "$TOKEN_FILE" ]]; then
        [[ -z "$INSTALL_TOKEN" ]] || fail "Choose either --token-file or the environment, not both." 2
        [[ "$TOKEN_FILE" == /* && "$TOKEN_FILE" != *'/../'* && "$TOKEN_FILE" != */.. ]] || fail "Token file must be an absolute path without traversal." 2
        [[ -f "$TOKEN_FILE" && ! -L "$TOKEN_FILE" && -r "$TOKEN_FILE" ]] || fail "Token file must be a readable, non-symlink regular file." 4
        metadata=$(stat -c '%u %a %s' -- "$TOKEN_FILE") || fail "Cannot inspect token file." 4
        read -r owner mode size <<< "$metadata"
        [[ "$owner" == 0 && ( "$mode" == 600 || "$mode" == 400 ) ]] || fail "Token file must be root-owned with permissions 400 or 600." 4
        [[ "$size" -gt 0 && "$size" -le 65536 ]] || fail "Token file is empty or exceeds 64 KiB." 2
        INSTALL_TOKEN=$(< "$TOKEN_FILE")
    fi
    # Allow opaque printable tokens; the vendor installer validates the token format.
    if [[ ${#INSTALL_TOKEN} -gt 65536 ]] || ! check_regex "$INSTALL_TOKEN" '^[!-~]+$'; then
        fail "Provide a nonempty, single-line enrollment token through a protected file or environment." 2
    fi
}

# Function    : select_package
# Description : Select the fixed RC3 package for the detected OS family.
# Arguments   : none
# Returns     : 0
select_package() {
    if [[ "$OS_FAMILY" == deb ]]; then
        PACKAGE_NAME="wazuh-agent_5.0.0-rc3_amd64.deb"
        PACKAGE_URL="https://packages-staging.xdrsiem.wazuh.info/pre-release/5.x/apt/pool/main/w/wazuh-agent/${PACKAGE_NAME}"
        PACKAGE_SHA256="PENDING_DEB_HASH"
    else
        PACKAGE_NAME="wazuh-agent-5.0.0-rc3.x86_64.rpm"
        PACKAGE_URL="https://packages-staging.xdrsiem.wazuh.info/pre-release/5.x/yum/${PACKAGE_NAME}"
        PACKAGE_SHA256="PENDING_RPM_HASH"
    fi
}

# Function    : verify_download
# Description : Compare the downloaded bytes with the independently pinned package digest.
# Arguments   : none
# Returns     : 0 on matching SHA-256, nonzero otherwise
verify_download() {
    local digest
    digest=$(sha256sum -- "$PACKAGE_PATH") || return 1
    [[ "${digest%% *}" == "$PACKAGE_SHA256" ]]
}

# Function    : download_package
# Description : Try official staging first, then the loader mirror; reject untrusted bytes.
# Arguments   : none
# Returns     : 0 or exits with code 1
download_package() {
    local metadata
    echo_info "Downloading the fixed RC3 package from official staging."
    if curl -fLsS --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 300 \
        -o "$PACKAGE_PATH" "$PACKAGE_URL" && verify_download; then
        echo_success "Official package SHA-256 verified."
    else
        echo_warning "Official download failed or checksum mismatched; trying the TSL3 files mirror."
        fetch_file "$PACKAGE_NAME" "$PACKAGE_PATH" "$PACKAGE_SHA256" || fail "Fallback download failed or checksum mismatched."
        verify_download || fail "Fallback package checksum verification failed."
    fi
    if [[ "$OS_FAMILY" == deb ]]; then
        metadata=$(dpkg-deb -f "$PACKAGE_PATH" Package Architecture) || fail "Cannot read DEB metadata."
        [[ "$metadata" == $'Package: wazuh-agent\nArchitecture: amd64' ]] || fail "Unexpected DEB package identity or architecture."
    else
        metadata=$(rpm -qp --qf '%{NAME} %{ARCH}' "$PACKAGE_PATH" 2>/dev/null) || fail "Cannot read RPM metadata."
        [[ "$metadata" == 'wazuh-agent x86_64' ]] || fail "Unexpected RPM package identity or architecture."
    fi
}

# Function    : install_agent
# Description : Expose token only to the package installation subprocess, never command arguments/output.
# Arguments   : none
# Returns     : 0 or exits with code 1
install_agent() {
    local result
    if [[ "$TSL3_DRY_RUN" == true ]]; then
        echo_notice "[DRY-RUN] Install the exact selected agent package using private deployment credentials."
        return 0
    fi
    echo_info "Installing Wazuh agent; package output is suppressed to protect deployment credentials."
    # Do not use env TOKEN=... or run_or_dry with the token as an argument.
    (
        export WAZUH_ENROLLMENT_TOKEN="$INSTALL_TOKEN" WAZUH_AGENT_NAME="$AGENT_NAME"
        if [[ "$OS_FAMILY" == deb ]]; then
            export DEBIAN_FRONTEND=noninteractive
            apt-get install -y "$PACKAGE_PATH"
        else
            "$PACKAGE_MANAGER" install -y "$PACKAGE_PATH"
        fi
    ) >/dev/null 2>&1
    result=$?
    unset INSTALL_TOKEN
    [[ "$result" == 0 ]] || fail "Agent installation failed. Package output was suppressed; inspect package state locally without sharing credentials."
    if [[ "$OS_FAMILY" == deb ]]; then
        run_or_dry apt-mark hold wazuh-agent || fail "Cannot hold the agent package; prevent automatic upgrades manually."
    fi
}

# Function    : main
# Description : Validate, confirm, install and verify agent connectivity with a bounded wait.
# Arguments   : script arguments
# Returns     : 0 on connected agent or dry-run; otherwise exits with a standard code
main() {
    local answer attempt
    parse_args "$@"
    validate_host
    select_package
    echo_info "Fixed RC3 package: ${PACKAGE_NAME}; agent name: ${AGENT_NAME}"
    if [[ "$TSL3_DRY_RUN" == true ]]; then
        unset INSTALL_TOKEN
        run_or_dry echo_info "Would download ${PACKAGE_URL}; fallback: ${TSL3_FILES_URL}/${PACKAGE_NAME}; verify pinned SHA-256; install the local package with a private token; enable/start the service."
        return 0
    fi
    # A persistent lock file is intentional: deleting it could allow concurrent installers.
    [[ ! -L /run/lock/tsl3-wazuh-agent.lock ]] || fail "Unsafe lock path." 4
    exec 9>/run/lock/tsl3-wazuh-agent.lock || fail "Cannot open installation lock." 4
    flock -n 9 || fail "Another agent installer is running."
    # Recheck after locking, before making any changes.
    validate_host
    read_token
    if [[ "$CONFIRM_INSTALL" != true ]]; then
        echo_notice "Install ${PACKAGE_NAME} and enable/start its service? Type yes."
        read -r answer < /dev/tty || fail "No terminal available; use --yes." 2
        [[ "$answer" == yes ]] || fail "Installation cancelled." 2
    fi
    umask 077
    WORK_DIR=$(mktemp -d "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX") || fail "Cannot create private workspace."
    PACKAGE_PATH="${WORK_DIR}/${PACKAGE_NAME}"
    trap 'cleanup $?' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    download_package
    install_agent
    run_or_dry systemctl daemon-reload || fail "systemd reload failed."
    run_or_dry systemctl enable wazuh-agent || fail "Cannot enable wazuh-agent."
    run_or_dry systemctl start wazuh-agent || fail "Cannot start wazuh-agent."
    echo_info "Waiting up to 60 seconds for enrollment and connectivity."
    for (( attempt=0; attempt<12; attempt++ )); do
        if systemctl is-active --quiet wazuh-agent && grep -Eq "^status='connected'" /var/ossec/var/run/wazuh-agentd.state 2>/dev/null; then
            echo_success "Wazuh agent is running and connected."
            return 0
        fi
        sleep 5 || fail "Connectivity wait interrupted."
    done
    fail "Agent did not connect within 60 seconds. Inspect /var/ossec/logs/ossec.log locally and verify token validity, unique name, manager compatibility and connectivity."
}

main "$@"
