#!/usr/bin/env bash

# Set this to the script filename without the .sh suffix.
# shellcheck disable=SC2034 # Consumed by loader.sh after it is sourced.
TSL3_SCRIPT_NAME="rclocal-aapanel-Hetzner"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
# shellcheck disable=SC1090,SC1091 # The loader is downloaded at runtime and cannot be followed statically.
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : rclocal-aapanel-Hetzner.sh
# Description : First-boot script for Hetzner servers with aaPanel. Updates
#               the system, sets new random passwords for root and the
#               aaPanel user, e-mails them to the support mailbox, then
#               disables and empties /etc/rc.local so it runs only once.
#               If anything fails before the e-mail is sent, /etc/rc.local
#               is left untouched so the script runs again on the next boot.
# Team        : Tech Support L3
# Author      : Ar.hosseini
# Version     : 1.0.0
# Usage       : rclocal-aapanel-Hetzner.sh [--dry-run] [-h|--help] [-V|--version]
#               Normally started once from /etc/rc.local on first boot.
# Options     : --dry-run       Show what would be done without changing anything
#               -h, --help      Show usage
#               -V, --version   Show script version
# Requires    : root, Debian/Ubuntu (apt), aaPanel (bt command), openssl,
#               curl, chpasswd, mail (postfix)
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : /var/log/TECH/firstbootTECH.log (apt output and progress markers)
#               /etc/rc.local, /etc/postfix/sasl_passwd(.db) (emptied at the end)
# ==========================================================

SCRIPT_VERSION="1.0.0"

AAPANEL_USER="adminpanel"
TECH_DIR="/var/log/TECH"
TECH_LOG="${TECH_DIR}/firstbootTECH.log"
EMAIL="coc.create.ticket@iranserver.com"
RC_LOCAL="/etc/rc.local"
SASL_FILES=("/etc/postfix/sasl_passwd" "/etc/postfix/sasl_passwd.db")
# Output of "openssl rand -base64 12": exactly 16 base64 characters.
PASSWORD_REGEX='^[A-Za-z0-9+/]{16}$'

ROOT_PASS=""
AAPANEL_PASS=""

# Function    : print_help
# Description : Prints usage information.
# Arguments   : None
# Returns     : Exits with status 0
print_help() {
    cat <<EOF
${SCRIPT_NAME} ${SCRIPT_VERSION}

First-boot setup for Hetzner servers with aaPanel: updates the system,
changes the root and aaPanel passwords, e-mails them and empties rc.local.

Usage:
  ${SCRIPT_NAME}.sh [options]

Options:
  --dry-run          Show what would be done without changing anything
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
            --dry-run) TSL3_DRY_RUN="true" ;;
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

# Function    : check_dependencies
# Description : Checks every external command used by this script.
# Arguments   : None
# Returns     : 0 when all dependencies exist, 1 otherwise
check_dependencies() {
    local bin
    for bin in apt bt openssl curl chpasswd mail awk grep chmod mkdir; do
        if ! check_binary "$bin"; then
            echo_error "Required dependency not found: ${bin}"
            return 1
        fi
    done
}

# Function    : tech_log
# Description : Appends a progress line to the first-boot log file. Nothing is
#               written in dry-run mode. Never pass secrets to this function.
# Arguments   : $* - the line to write
# Returns     : Status of the append
tech_log() {
    [[ "$TSL3_DRY_RUN" == "true" ]] && return 0
    printf '%s\n' "$*" >> "$TECH_LOG"
}

# Function    : update_system
# Description : Updates and upgrades all packages. The apt output goes to the
#               first-boot log. A failure is only a warning: changing the
#               passwords must still happen (apt is often locked on first boot).
# Arguments   : None
# Returns     : 0 always
update_system() {
    export DEBIAN_FRONTEND=noninteractive
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] apt update -y && apt upgrade -y"
        return 0
    fi
    echo_info "Updating system packages (output: ${TECH_LOG})..."
    apt update -y >> "$TECH_LOG" 2>&1 \
        || echo_warning "apt update failed; continuing (see ${TECH_LOG})"
    apt upgrade -y >> "$TECH_LOG" 2>&1 \
        || echo_warning "apt upgrade failed; continuing (see ${TECH_LOG})"
    return 0
}

# Function    : generate_password
# Description : Prints a random password. Fails if openssl returns anything
#               unexpected, so an empty password can never be applied.
# Arguments   : None
# Returns     : 0 and the password on stdout, 1 on failure
generate_password() {
    local pw
    pw=$(openssl rand -base64 12) || return 1
    check_regex "$pw" "$PASSWORD_REGEX" || return 1
    printf '%s' "$pw"
}

# Function    : get_server_ip
# Description : Prints the public IP of the server, or "unknown" when it
#               cannot be detected.
# Arguments   : None
# Returns     : 0 always
get_server_ip() {
    local ip
    ip=$(curl -fsS --connect-timeout 10 --max-time 10 https://api.ipify.org 2>/dev/null)
    if check_ip "$ip"; then
        printf '%s' "$ip"
    else
        printf 'unknown'
    fi
}

# Function    : get_aapanel_url
# Description : Prints the aaPanel internal address, or "unknown".
# Arguments   : None
# Returns     : 0 always
get_aapanel_url() {
    local url
    # bt 14 prints "<label>      <value>"; the separator is six spaces.
    url=$(bt 14 2>/dev/null | grep "aaPanel Internal Address" | awk -F'      ' '{print $2}')
    printf '%s' "${url:-unknown}"
}

# Function    : set_aapanel_credentials
# Description : Sets the aaPanel username (bt 6) and password (bt 5). The values
#               are passed through stdin so they never appear in the process list.
# Arguments   : None
# Returns     : 0 on success, 1 on failure
set_aapanel_credentials() {
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] bt 6 (set aaPanel username to ${AAPANEL_USER})"
        echo_notice "[DRY-RUN] bt 5 (set aaPanel password)"
        return 0
    fi
    # printf without a newline: bt reads the value until end of input.
    # bt output is discarded because it may contain the new password.
    if ! printf '%s' "$AAPANEL_USER" | bt 6 >/dev/null 2>&1; then
        echo_error "Failed to change the aaPanel username."
        return 1
    fi
    if ! printf '%s' "$AAPANEL_PASS" | bt 5 >/dev/null 2>&1; then
        echo_error "Failed to change the aaPanel password."
        return 1
    fi
    return 0
}

# Function    : empty_file
# Description : Replaces the content of a file with a single blank line.
# Arguments   : $1 - file path
# Returns     : Status of the write
empty_file() {
    local file="$1"
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] Would empty ${file}"
        return 0
    fi
    printf ' \n' > "$file"
}

# Function    : main
# Description : Runs the first-boot sequence.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    local server_ip aapanel_url file

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "Dry-run mode: no changes will be made."
    fi

    require_root || return "$TSL3_EXIT_PERMISSION"
    check_dependencies || return "$TSL3_EXIT_DEPENDENCY"

    if ! run_or_dry mkdir -p "$TECH_DIR"; then
        echo_error "Cannot create ${TECH_DIR}"
        return "$TSL3_EXIT_ERROR"
    fi
    tech_log "===== FIRST BOOT START ====="

    update_system

    # Passwords only live in memory; they are never logged.
    if ! ROOT_PASS=$(generate_password) || ! AAPANEL_PASS=$(generate_password); then
        echo_error "Could not generate a valid random password."
        return "$TSL3_EXIT_ERROR"
    fi

    echo_info "Changing the root password..."
    if ! run_or_dry chpasswd <<< "root:${ROOT_PASS}"; then
        echo_error "Failed to change the root password."
        return "$TSL3_EXIT_ERROR"
    fi

    server_ip=$(get_server_ip)
    [[ "$server_ip" == "unknown" ]] && echo_warning "Could not detect the public IP of the server."
    aapanel_url=$(get_aapanel_url)
    [[ "$aapanel_url" == "unknown" ]] && echo_warning "Could not read the aaPanel address from 'bt 14'."

    echo_info "Changing the aaPanel user and password..."
    set_aapanel_credentials || return "$TSL3_EXIT_ERROR"

    echo_info "Sending the new credentials to ${EMAIL}..."
    if ! run_or_dry mail -s "HZ_Server ${server_ip} password changes!" "$EMAIL" <<EOF
Server IP: ${server_ip}

ROOT USER:
username: root
password: ${ROOT_PASS}

AAPANEL:
URL: ${aapanel_url}
username: ${AAPANEL_USER}
password: ${AAPANEL_PASS}

(Generated on first boot)
EOF
    then
        echo_error "Failed to send the credentials e-mail. rc.local is kept so the script runs again on the next boot."
        return "$TSL3_EXIT_ERROR"
    fi
    tech_log "Passwords sent to ${EMAIL}"

    # From here on the credentials are delivered: make sure this never runs again.
    if ! run_or_dry chmod -x "$RC_LOCAL"; then
        echo_warning "Could not remove the execute bit of ${RC_LOCAL}"
    fi
    tech_log "===== FIRST BOOT DONE ====="

    for file in "${SASL_FILES[@]}"; do
        empty_file "$file" || echo_warning "Could not empty ${file}"
    done
    if ! empty_file "$RC_LOCAL"; then
        echo_error "Could not empty ${RC_LOCAL}; the script may run again on the next boot."
        return "$TSL3_EXIT_ERROR"
    fi

    echo_success "First boot setup completed."
    return "$TSL3_EXIT_OK"
}

main "$@"
