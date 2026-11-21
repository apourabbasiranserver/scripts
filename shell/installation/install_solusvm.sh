#!/usr/bin/env bash
# ==========================================================
# Script      : install_solusvm.sh
# Description : Downloads the official SolusVM (PHP 8) installer and runs it
#               with the license key of the selected product line
#               (isvps, isvps-ir, euvps or irvps), answering its menu with
#               "2. KVM virtualization node", and prints the node's ID Key and
#               ID Password from solusvm.conf at the end. The key is requested from the
#               TSL3 panel API, which answers only servers in its allowed IP list;
#               no token is needed and no key is stored in git.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 3.1.1
# Usage       : install_solusvm.sh -t|--type <isvps|isvps-ir|euvps|irvps> [-v] [--dry-run] [-y|--yes]
#               install_solusvm.sh -h | --help | -V | --version
# Options     : -h, --help        Show this help
#               -V, --version     Show version
#               -v, --verbose     Enable trace output
#               -t, --type NAME   Product line: isvps, isvps-ir, euvps or irvps
#               --dry-run         Only log the actions, fetch and install nothing
#               -y, --yes         Do not ask for confirmation
# Requires    : root, curl, network access to api.techsup.ir and
#               files.soluslabs.com over HTTPS, the server's public IP in the
#               panel's allowed list, a mount that allows executing files in
#               the TSL3 temp dir
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : reads /usr/local/solusvm/data/solusvm.conf (written by the installer)
# ==========================================================

# Set this to the script filename without the .sh suffix.
TSL3_SCRIPT_NAME="install_solusvm"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# -------------- CONSTANTS --------------
SCRIPT_VERSION="3.1.1"
INSTALLER_URL="https://files.soluslabs.com/solusvmphp8/install/installer"
# The installer's menu: 1 = Management node, 2 = KVM virtualization node. These servers are always KVM nodes.
NODE_CHOICE="2"
NODE_NAME="KVM virtualization node"
SOLUSVM_CONF="/usr/local/solusvm/data/solusvm.conf"
LICENSE_API_URL="https://api.techsup.ir/api/scripts/license/solusvm"
VALID_TYPES="isvps isvps-ir euvps irvps"

# -------------- STATE --------------
ASSUME_YES="false"
VERBOSE="false"
VPS_TYPE=""
LICENSE_KEY=""
INSTALLER_FILE=""
RESPONSE_FILE=""

# Function    : usage
# Description : Prints usage and options.
# Arguments   : none
# Returns     : 0
usage() {
    cat <<EOF
${SCRIPT_NAME} ${SCRIPT_VERSION} - Tech Support L3

Usage:
  ${SCRIPT_NAME}.sh -t|--type <isvps|isvps-ir|euvps|irvps> [-v] [--dry-run] [-y|--yes]
  ${SCRIPT_NAME}.sh -h | --help | -V | --version

Options:
  -h, --help        Show this help
  -V, --version     Show version
  -v, --verbose     Enable trace output
  -t, --type NAME   Product line: isvps, isvps-ir, euvps or irvps
  --dry-run         Only log the actions, download and install nothing
  -y, --yes         Do not ask for confirmation
EOF
}

# Function    : trace
# Description : Logs a trace message only when --verbose is set.
# Arguments   : $* - message
# Returns     : 0
trace() {
    if [[ "$VERBOSE" == "true" ]]; then
        echo_trace "$@"
    fi
    return 0
}

# Function    : cleanup
# Description : Removes the downloaded installer and the API response file (it holds the
#               license key). Chained before log_end in the EXIT trap.
# Arguments   : none
# Returns     : 0
cleanup() {
    if [[ -n "$INSTALLER_FILE" ]]; then
        rm -f -- "$INSTALLER_FILE"
    fi
    if [[ -n "$RESPONSE_FILE" ]]; then
        rm -f -- "$RESPONSE_FILE"
    fi
    return 0
}

# Function    : parse_args
# Description : Parses command line options.
# Arguments   : "$@" - command line
# Returns     : 0, or exits with usage code on a bad option
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)    usage; exit "$TSL3_EXIT_OK" ;;
            -V|--version) echo "${SCRIPT_NAME} ${SCRIPT_VERSION}"; exit "$TSL3_EXIT_OK" ;;
            -v|--verbose) VERBOSE="true" ;;
            --dry-run)    TSL3_DRY_RUN="true" ;;
            -y|--yes)     ASSUME_YES="true" ;;
            -t|--type)
                if [[ $# -lt 2 ]]; then
                    echo_error "Option $1 needs a value."
                    usage
                    exit "$TSL3_EXIT_USAGE"
                fi
                VPS_TYPE="$2"
                shift
                ;;
            --type=*)     VPS_TYPE="${1#--type=}" ;;
            *)
                echo_error "Unknown option: $1"
                usage
                exit "$TSL3_EXIT_USAGE"
                ;;
        esac
        shift
    done
}

# Function    : validate_type
# Description : Validates the product line given with --type.
# Arguments   : none
# Returns     : 0, or exits with the usage code
validate_type() {
    local t

    if [[ -z "$VPS_TYPE" ]]; then
        echo_error "Missing required option: --type (${VALID_TYPES// /|})"
        usage
        exit "$TSL3_EXIT_USAGE"
    fi
    for t in $VALID_TYPES; do
        if [[ "$VPS_TYPE" == "$t" ]]; then
            echo_info "Selected product line: ${VPS_TYPE}"
            return 0
        fi
    done
    echo_error "Invalid type: ${VPS_TYPE}. Allowed: ${VALID_TYPES}"
    exit "$TSL3_EXIT_USAGE"
}

# Function    : fetch_license
# Description : Requests the key of the selected product line from the TSL3 panel and stores it
#               in LICENSE_KEY. The panel decides by the server's source IP, so no credential is
#               sent. The response goes to a private temp file (removed by cleanup); the key is
#               never logged.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
fetch_license() {
    local http_code value rc

    RESPONSE_FILE=$(mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}_resp.XXXXXX") || {
        echo_error "Cannot create a temporary file in ${TSL3_TMP_DIR}."
        RESPONSE_FILE=""
        return 1
    }

    echo_info "Requesting the license key for [${VPS_TYPE}] from the panel"
    # No -f: the HTTP status is needed to tell a blocked IP from an unknown type.
    http_code=$(curl -sS --connect-timeout 10 --max-time 20 --get --data-urlencode "type=${VPS_TYPE}" \
        -o "$RESPONSE_FILE" -w '%{http_code}' "$LICENSE_API_URL")
    rc=$?
    if [[ $rc -ne 0 ]]; then
        echo_error "Cannot reach the panel (curl exit ${rc})."
        return 1
    fi

    case "$http_code" in
        200) ;;
        403) echo_error "The panel refused this server's IP. Ask the panel admin to add it to the allowed list."; return 1 ;;
        404) echo_error "The panel has no key for type [${VPS_TYPE}]."; return 1 ;;
        429) echo_error "Too many requests to the panel; wait a minute and retry."; return 1 ;;
        *)   echo_error "Unexpected panel answer: HTTP ${http_code}."; return 1 ;;
    esac

    # The panel answers with the bare key; strip whitespace around it.
    value=$(head -c 512 "$RESPONSE_FILE" | tr -d '\r\n\t ')
    rm -f -- "$RESPONSE_FILE"
    RESPONSE_FILE=""

    if ! check_regex "$value" '^[A-Za-z0-9._-]{8,256}$'; then
        echo_error "The panel returned a key with an unexpected format."
        return 1
    fi
    LICENSE_KEY="$value"
    echo_info "License key received (hidden)"
    return 0
}

# Function    : check_environment
# Description : Verifies privileges and required binaries.
# Arguments   : none
# Returns     : 0, or exits with the proper code
check_environment() {
    if ! require_root; then
        exit "$TSL3_EXIT_PERMISSION"
    fi
    if ! check_binary curl; then
        echo_error "Required binary not found: curl"
        exit "$TSL3_EXIT_DEPENDENCY"
    fi
    echo_info "OS: $(get_os_distro) $(check_os_version), panel: $(get_control_panel)"
}

# Function    : confirm_run
# Description : Asks for confirmation unless --yes or --dry-run is used.
# Arguments   : none
# Returns     : 0 to proceed, 1 to abort
confirm_run() {
    local answer=""

    if [[ "$ASSUME_YES" == "true" || "$TSL3_DRY_RUN" == "true" ]]; then
        return 0
    fi
    # The prompt is printed to the terminal by hand: `read -p` writes it to stderr, which is silenced here.
    if ! { printf 'Install SolusVM (%s) on this server? [y/N] ' "$VPS_TYPE" >/dev/tty && read -r answer </dev/tty; } 2>/dev/null; then
        echo_error "No terminal available for confirmation; rerun with --yes."
        return 1
    fi
    [[ "$answer" =~ ^[Yy]$ ]]
}

# Function    : download_installer
# Description : Downloads the installer to a private temp file and makes it executable.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
download_installer() {
    INSTALLER_FILE=$(mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX") || {
        echo_error "Cannot create a temporary file in ${TSL3_TMP_DIR}."
        INSTALLER_FILE=""
        return 1
    }

    echo_info "Downloading the installer from ${INSTALLER_URL}"
    if ! curl -fsS --connect-timeout 10 --max-time 120 -o "$INSTALLER_FILE" "$INSTALLER_URL"; then
        echo_error "Installer download failed."
        return 1
    fi
    if [[ ! -s "$INSTALLER_FILE" ]]; then
        echo_error "The downloaded installer is empty."
        return 1
    fi
    if ! chmod 700 "$INSTALLER_FILE"; then
        echo_error "Cannot make the installer executable."
        return 1
    fi
    trace "Installer saved to ${INSTALLER_FILE}"
    return 0
}

# Function    : run_installer
# Description : Runs the installer with the selected license key. The command is
#               not passed to run_or_dry because that would log the key.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
run_installer() {
    local rc

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] request the key for [${VPS_TYPE}] from ${LICENSE_API_URL}"
        echo_notice "[DRY-RUN] download ${INSTALLER_URL}, chmod +x, run: installer -license-key **** (answer 2 = ${NODE_NAME}), then show the ID Key and ID Password from ${SOLUSVM_CONF}"
        return 0
    fi

    fetch_license || return 1
    download_installer || return 1

    echo_info "Running the installer as: ${NODE_NAME} (this can take a while)"
    # The installer asks "1. Management node / 2. KVM virtualization node / 3. Quit"; the answer comes from stdin.
    "$INSTALLER_FILE" -license-key "$LICENSE_KEY" <<< "$NODE_CHOICE"
    rc=$?
    if [[ $rc -ne 0 ]]; then
        if [[ $rc -eq 126 ]]; then
            echo_error "The installer cannot be executed; ${TSL3_TMP_DIR} may be mounted noexec."
        else
            echo_error "The installer failed with exit code ${rc}."
        fi
        return 1
    fi
    show_node_credentials
    return 0
}

# Function    : show_node_credentials
# Description : Prints the node's ID Key and ID Password from SOLUSVM_CONF (one line, "ID_KEY:ID_PASSWORD",
#               written by the installer) at the end of the run, with or without -v. They go to the
#               terminal and to the log file (by decision), and the log is sent to the panel.
# Arguments   : none
# Returns     : 0 (a missing or unreadable file only warns; the install itself already succeeded)
show_node_credentials() {
    local line id_key id_password

    if [[ ! -r "$SOLUSVM_CONF" ]]; then
        echo_warning "Cannot read ${SOLUSVM_CONF}; the ID Key and ID Password are not shown."
        return 0
    fi
    line=$(head -n 1 -- "$SOLUSVM_CONF" | tr -d '\r\n')
    if [[ "$line" != *:* ]]; then
        echo_warning "${SOLUSVM_CONF} is not in the expected ID_KEY:ID_PASSWORD format; nothing is shown."
        return 0
    fi
    id_key="${line%%:*}"
    id_password="${line#*:}"
    echo_success "SolusVM node credentials (${SOLUSVM_CONF}):"
    echo_success "ID Key:      ${id_key}"
    echo_success "ID Password: ${id_password}"
    return 0
}

# Function    : main
# Description : Entry point.
# Arguments   : "$@" - command line
# Returns     : exit status of the run
main() {
    # Keep the loader's behavior: remove temp files first, then run log_end with the original status.
    trap 'rc=$?; cleanup; log_end "$rc"' EXIT

    parse_args "$@"
    echo_info "Script version: ${SCRIPT_VERSION}"
    [[ "$TSL3_DRY_RUN" == "true" ]] && echo_notice "Dry-run mode: no changes will be made."

    validate_type
    check_environment
    confirm_run || { echo_warning "Aborted by user."; exit "$TSL3_EXIT_OK"; }

    run_installer || exit "$TSL3_EXIT_ERROR"

    echo_success "Done. Log file: ${LOG_FILE}"
    exit "$TSL3_EXIT_OK"
}

main "$@"
