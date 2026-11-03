#!/usr/bin/env bash


TSL3_SCRIPT_NAME="change_password_and_email"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : change_pass_email.sh
# Description : Sets new random passwords for root and the panel admin user
#               ('staff' on cPanel, 'admin' on DirectAdmin) and e-mails them.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.0.0
# Usage       : change_pass_email.sh --email=ADDRESS [--dry-run] [--yes]
#               [-h|--help] [-V|--version]
# Options     : --email=ADDRESS  Recipient of the new passwords (required)
#               --dry-run        Show what would change without changing anything
#               --yes            Do not ask for confirmation (needed without a terminal)
#               -h, --help       Show usage
#               -V, --version    Show script version
# Requires    : root, cPanel or DirectAdmin, chpasswd, mail, tr, head, fold, shuf
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

SCRIPT_VERSION="1.0.0"

EMAIL=""
SKIP_CONFIRMATION="false"
EMAIL_REGEX='^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,63}$'
MIN_PASSWORD_LENGTH=18

# Function    : print_help
# Description : Prints usage information.
# Arguments   : None
# Returns     : Exits with status 0
print_help() {
    cat <<EOF
${SCRIPT_NAME} ${SCRIPT_VERSION}

Usage:
  ${SCRIPT_NAME}.sh --email=ADDRESS [options]

Options:
  --email=ADDRESS    Recipient of the new passwords (required)
  --dry-run          Show what would change without changing anything
  --yes              Do not ask for confirmation (needed without a terminal)
  -h, --help         Show this help message
  -V, --version      Show script version

Passwords are changed for root and for 'staff' (cPanel) or 'admin' (DirectAdmin).
They are sent only by e-mail and are never written to the log.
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
            --email=*) EMAIL="${1#*=}" ;;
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

# Function    : generate_password
# Description : Builds a random password that contains upper, lower, digit and special
#               characters and starts and ends with a letter.
# Arguments   : None
# Returns     : Prints the password
generate_password() {
    local first last middle pass
    local upper lower digit special filler

    upper=$(tr -dc 'A-Z' </dev/urandom | head -c 1)
    lower=$(tr -dc 'a-z' </dev/urandom | head -c 1)
    digit=$(tr -dc '0-9' </dev/urandom | head -c 1)
    special=$(tr -dc '!@#$%^&*()_+=' </dev/urandom | head -c 1)
    filler=$(tr -dc 'a-zA-Z0-9!@#$%^&*()_+=' </dev/urandom | head -c 12)

    # Shuffle the 16 middle characters so the required classes are not at fixed positions.
    middle=$(echo "$upper$lower$digit$special$filler" | fold -w1 | shuf | tr -d '\n' | head -c 16)
    first=$(tr -dc 'a-zA-Z' </dev/urandom | head -c 1)
    last=$(tr -dc 'a-zA-Z' </dev/urandom | head -c 1)

    pass="${first}${middle}${last}"
    echo "$pass"
}

# Function    : confirm_change
# Description : Asks the operator to confirm the password change.
# Arguments   : $1 - panel user name
# Returns     : 0 when confirmed or not needed, 1 when declined, 2 without a terminal
confirm_change() {
    local panel_user="$1"
    local confirmation
    [[ "$SKIP_CONFIRMATION" == "true" || "$TSL3_DRY_RUN" == "true" ]] && return 0
    if [[ ! -t 0 ]]; then
        echo_error "No terminal available for confirmation. Re-run with --yes."
        return 2
    fi
    echo_warning "The passwords of 'root' and '${panel_user}' on $(hostname) will be replaced."
    read -r -p "Type YES to continue: " confirmation
    if [[ "$confirmation" != "YES" ]]; then
        echo_error "Password change was not confirmed."
        return 1
    fi
    return 0
}

# Function    : set_password
# Description : Changes the password of a local user with chpasswd (honours --dry-run).
# Arguments   : $1 - user name, $2 - new password
# Returns     : chpasswd exit status (0 in dry-run)
set_password() {
    local user="$1"
    local pass="$2"
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] Would change the password of '${user}'"
        return 0
    fi
    # The password goes through stdin so it never appears in the process list.
    printf '%s:%s\n' "$user" "$pass" | chpasswd
}

# Function    : main
# Description : Changes the passwords and e-mails them.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    local bin panel panel_user panel_label panel_pass root_pass email_body email_subject host rc
    local failed=0

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"

    if ! check_regex "$EMAIL" "$EMAIL_REGEX"; then
        echo_error "A valid --email=ADDRESS is required."
        return "$TSL3_EXIT_USAGE"
    fi
    require_root || return "$TSL3_EXIT_PERMISSION"
    for bin in chpasswd mail tr head fold shuf hostname id; do
        if ! check_binary "$bin"; then
            echo_error "Required dependency not found: ${bin}"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
    done

    panel=$(get_control_panel)
    case "$panel" in
        cpanel) panel_user="staff"; panel_label="Staff" ;;
        directadmin) panel_user="admin"; panel_label="Admin" ;;
        *)
            echo_warning "No supported control panel found. Exiting."
            return "$TSL3_EXIT_OK"
            ;;
    esac
    echo_info "Control panel: ${panel}; panel user: ${panel_user}"

    if ! id "$panel_user" &>/dev/null; then
        echo_error "User '${panel_user}' does not exist on this server."
        return "$TSL3_EXIT_ERROR"
    fi

    confirm_change "$panel_user"
    rc=$?
    [[ "$rc" -eq 2 ]] && return "$TSL3_EXIT_USAGE"
    [[ "$rc" -ne 0 ]] && return "$TSL3_EXIT_ERROR"

    panel_pass=$(generate_password)
    root_pass=$(generate_password)
    if [[ ${#panel_pass} -lt $MIN_PASSWORD_LENGTH || ${#root_pass} -lt $MIN_PASSWORD_LENGTH ]]; then
        echo_error "Could not generate sufficiently long passwords."
        return "$TSL3_EXIT_ERROR"
    fi

    email_body="New passwords:\n"

    echo_info "Changing password for user '${panel_user}' (${panel} detected)..."
    if set_password "$panel_user" "$panel_pass"; then
        email_body+="\n${panel_label}: ${panel_pass}"
    else
        echo_error "Password change failed for '${panel_user}'."
        failed=$((failed + 1))
    fi

    echo_info "Changing password for user 'root'..."
    if set_password root "$root_pass"; then
        email_body+="\nRoot: ${root_pass}"
    else
        echo_error "Password change failed for 'root'."
        failed=$((failed + 1))
    fi

    if [[ "$failed" -eq 2 ]]; then
        echo_error "No password was changed; nothing to send."
        return "$TSL3_EXIT_ERROR"
    fi

    host=$(hostname)
    email_subject="[${host}] New Passwords for Admin and Root"

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] Would e-mail the new passwords to ${EMAIL}"
    elif printf '%b\n' "$email_body" | mail -s "$email_subject" "$EMAIL"; then
        echo_success "Passwords changed and email sent to ${EMAIL}."
    else
        echo_error "Sending the e-mail to ${EMAIL} failed."
        # Without the e-mail the new passwords would be lost: show them on the terminal only.
        echo_no_log "$(printf '%b' "$email_body")"
        return "$TSL3_EXIT_ERROR"
    fi

    [[ "$failed" -gt 0 ]] && return "$TSL3_EXIT_ERROR"
    return "$TSL3_EXIT_OK"
}

main "$@"
