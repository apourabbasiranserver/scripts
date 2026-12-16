#!/usr/bin/env bash

TSL3_SCRIPT_NAME="install_wazuh_agent"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
# shellcheck source=../../lib/loader.sh
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : install_wazuh_agent
# Description : Install a new Wazuh 5.x agent on Debian/Ubuntu or
#               RHEL-compatible Linux using an enrollment token.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.0.0
# Usage       : bash install_wazuh_agent.sh [--token-file PATH]
#               [--agent-name NAME] [--yes] [--dry-run] [-h] [-V]
# Options     : --token-file PATH  Root-owned token file, mode 400/600.
#               --agent-name NAME  Unique agent name; default: hostname.
#               --yes              Confirm package/repository changes.
#               --dry-run          Preview without installing or reading secrets.
#               -h, --help         Show usage and security notes.
#               -V, --version      Show script version.
# Requires    : root, Bash, curl, CA certificates, systemd, flock,
#               coreutils, grep, sed, apt-get/dpkg-query or dnf/yum/rpm.
#               RC3 package source verification is pending; execution is blocked.
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

# Disable tracing before touching credentials, including inherited environment values.
set +x
SCRIPT_VERSION="1.0.0"
AGENT_NAME="${WAZUH_AGENT_NAME:-}"
TOKEN_FILE=""
INSTALL_TOKEN="${WAZUH_ENROLLMENT_TOKEN:-}"
export -n INSTALL_TOKEN
unset WAZUH_ENROLLMENT_TOKEN WAZUH_AGENT_NAME
CONFIRM_INSTALL=false
PACKAGE_MANAGER=""
OS_FAMILY=""
WORK_DIR=""
APT_REPO_ACTIVE=false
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
    echo_message "Usage: bash install_wazuh_agent.sh [--token-file PATH] [--agent-name NAME] [--yes] [--dry-run]"
    echo_message "Options: --token-file PATH; --agent-name NAME; --yes; --dry-run; -h/--help; -V/--version"
    echo_message "Token: use a root-owned regular file (400/600), or WAZUH_ENROLLMENT_TOKEN in the environment. Never pass the token as an argument."
    echo_message "File content is data, never sourced. Do not store tokens in Git. Use short-lived, limited-use enrollment tokens."
    echo_message "Requires a compatible Wazuh 5.x manager. Installs the latest agent from the official 5.x repository."
    echo_message "Only fresh installs are supported. Existing agents/configuration are never overwritten. systemd is required."
    echo_message "The APT repository is disabled after the attempt and the agent is held; the RPM repository stays disabled except during installation."
    echo_message "--dry-run does not read or require a token. Loader logging/reporting still occurs. Use --yes for non-interactive execution."
}

# Function    : parse_args
# Description : Parse supported options without accepting secret arguments.
# Arguments   : script arguments
# Returns     : 0 or exits with code 2
parse_args() {
    while (( $# )); do
        case "$1" in
            --token-file|--agent-name)
                [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || fail "Missing option value." 2
                if [[ "$1" == --token-file ]]; then TOKEN_FILE="$2"; else AGENT_NAME="$2"; fi
                shift 2 ;;
            --yes) CONFIRM_INSTALL=true; shift ;;
            --dry-run) TSL3_DRY_RUN=true; shift ;;
            -h|--help) TSL3_SKIP_REPORT=true; show_help; exit 0 ;;
            -V|--version) TSL3_SKIP_REPORT=true; echo_message "$SCRIPT_VERSION"; exit 0 ;;
            *) fail "Unsupported option. Use --help; tokens must not be passed as arguments." 2 ;;
        esac
    done
}

# Function    : cleanup
# Description : Remove private workspace, disable temporary APT source, preserve loader reporting.
# Arguments   : $1 - original exit code
# Returns     : Exits with the original code unless repository cleanup fails
cleanup() {
    local code="$1"
    unset INSTALL_TOKEN WAZUH_ENROLLMENT_TOKEN
    if [[ "$APT_REPO_ACTIVE" == true ]]; then
        if ! run_or_dry sed -i 's/^deb /#deb /' /etc/apt/sources.list.d/wazuh.list; then
            echo_error "Could not disable the Wazuh APT repository; disable it manually."
            code=1
        fi
    fi
    if [[ -n "$WORK_DIR" ]]; then
        run_or_dry rm -f -- "$WORK_DIR/key.asc" "$WORK_DIR/wazuh.gpg" "$WORK_DIR/repo" || code=1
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
    for binary in curl systemctl flock stat hostname grep sed install mktemp rm rmdir; do
        check_binary "$binary" || fail "Missing dependency: ${binary}" 3
    done
    [[ -d /run/systemd/system ]] || fail "A running systemd host is required." 3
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
        check_binary dpkg-query && check_binary apt-mark || fail "Missing dpkg-query or apt-mark." 3
        installed=$(dpkg-query -W -f='${Status}' wazuh-agent 2>/dev/null)
        [[ "$installed" != *installed* ]] || fail "An agent is already installed; upgrades/re-enrollment require a separate procedure."
        [[ ! -e /etc/apt/sources.list.d/wazuh.list && ! -L /etc/apt/sources.list.d/wazuh.list ]] || fail "Existing Wazuh repository file; inspect it manually."
    else
        check_binary rpm || fail "Missing rpm." 3
        if rpm -q wazuh-agent >/dev/null 2>&1; then fail "An agent is already installed; refusing to change it."; fi
        [[ ! -e /etc/yum.repos.d/wazuh.repo && ! -L /etc/yum.repos.d/wazuh.repo ]] || fail "Existing Wazuh repository file; inspect it manually."
    fi
    [[ ! -e /var/ossec && ! -L /var/ossec ]] || fail "Existing /var/ossec detected; refusing to overwrite an installation."
    [[ -n "$AGENT_NAME" ]] || AGENT_NAME=$(hostname)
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
    [[ ${#INSTALL_TOKEN} -le 65536 ]] && check_regex "$INSTALL_TOKEN" '^[!-~]+$' || fail "Provide a nonempty, single-line enrollment token through a protected file or environment." 2
}

# Function    : prepare_repository
# Description : Configure the official signed Wazuh 5.x package repository.
# Arguments   : none
# Returns     : 0 or exits with code 1
prepare_repository() {
    if [[ "$OS_FAMILY" == deb ]]; then
        run_or_dry apt-get update || fail "APT metadata refresh failed."
        run_or_dry apt-get install -y gnupg apt-transport-https ca-certificates || fail "APT prerequisites installation failed."
    fi
    run_or_dry curl -fsS --connect-timeout 10 --max-time 60 -o "$WORK_DIR/key.asc" https://packages.wazuh.com/key/GPG-KEY-WAZUH || fail "Wazuh signing key download failed."
    if [[ "$OS_FAMILY" == deb ]]; then
        check_binary gpg || fail "Missing gpg after prerequisite installation." 3
        run_or_dry gpg --batch --yes --dearmor --output "$WORK_DIR/wazuh.gpg" "$WORK_DIR/key.asc" || fail "Signing key conversion failed."
        run_or_dry install -d -m 755 /usr/share/keyrings || fail "Cannot create keyring directory."
        run_or_dry install -m 644 "$WORK_DIR/wazuh.gpg" /usr/share/keyrings/wazuh.gpg || fail "Cannot install signing key."
        printf '%s\n' 'deb [signed-by=/usr/share/keyrings/wazuh.gpg] https://packages.wazuh.com/production/5.x/apt/ stable main' > "$WORK_DIR/repo" || fail "Cannot stage repository."
        APT_REPO_ACTIVE=true
        run_or_dry install -m 644 "$WORK_DIR/repo" /etc/apt/sources.list.d/wazuh.list || fail "Cannot install APT repository."
        run_or_dry apt-get update || fail "Wazuh APT metadata refresh failed."
    else
        run_or_dry rpm --import "$WORK_DIR/key.asc" || fail "Cannot import signing key."
        printf '%s\n' '[wazuh]' 'name=Wazuh 5.x' 'baseurl=https://packages.wazuh.com/production/5.x/yum/' 'gpgcheck=1' 'gpgkey=https://packages.wazuh.com/key/GPG-KEY-WAZUH' 'enabled=0' 'priority=1' > "$WORK_DIR/repo" || fail "Cannot stage repository."
        run_or_dry install -m 644 "$WORK_DIR/repo" /etc/yum.repos.d/wazuh.repo || fail "Cannot install RPM repository."
    fi
}

# Function    : install_agent
# Description : Expose token only to the package installation subprocess, never command arguments/output.
# Arguments   : none
# Returns     : 0 or exits with code 1
install_agent() {
    local result
    echo_info "Installing Wazuh agent; package output is suppressed to protect deployment credentials."
    # Do not use env TOKEN=... or run_or_dry with the token as an argument.
    (
        export WAZUH_ENROLLMENT_TOKEN="$INSTALL_TOKEN" WAZUH_AGENT_NAME="$AGENT_NAME"
        if [[ "$OS_FAMILY" == deb ]]; then
            export DEBIAN_FRONTEND=noninteractive
            apt-get install -y wazuh-agent
        else
            "$PACKAGE_MANAGER" --enablerepo=wazuh install -y wazuh-agent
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
    # The target manager is 5.0.0-rc3-1. Never install a newer stable
    # agent implicitly while the matching signed RC repositories are unverified.
    fail "Installation is blocked: the signed agent package source for manager 5.0.0-rc3-1 must be verified before this draft can be used." 3
    validate_host
    if [[ "$TSL3_DRY_RUN" == true ]]; then
        unset INSTALL_TOKEN
        run_or_dry echo_info "Would add the official signed 5.x repository, install prerequisites and wazuh-agent with a private token, prevent automatic upgrades, and enable/start the service."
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
        echo_notice "Install the latest Wazuh 5.x agent, modify repositories, and enable/start its service? Type yes."
        read -r answer < /dev/tty || fail "No terminal available; use --yes." 2
        [[ "$answer" == yes ]] || fail "Installation cancelled." 2
    fi
    umask 077
    WORK_DIR=$(mktemp -d "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX") || fail "Cannot create private workspace."
    trap 'cleanup $?' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    prepare_repository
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
