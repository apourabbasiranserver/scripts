#!/usr/bin/env bash


TSL3_SCRIPT_NAME="cpanel_remove_users"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : cpanel_remove_users.sh
# Description : Completely purges an orphaned/broken (ghost) cPanel account:
#               cPanel config entries, Linux user, home directory and the
#               account's MySQL users.
#               WARNING: destructive force-deletion. Verify the user name first.
# Team        : Tech Support L3
# Author      : Ar.hosseini 
# Version     : 1.0.0
# Usage       : cpanel_remove_users.sh [USERNAME] [--dry-run] [--yes] [-h|--help] [-V|--version]
# Options     : USERNAME       cPanel user to purge (asked interactively if omitted)
#               --dry-run      Show what would be removed without removing anything
#               --yes          Do not ask for confirmation (needed without a terminal)
#               -h, --help     Show usage
#               -V, --version  Show script version
# Requires    : root, cPanel, sed, rm, userdel, getent, mysql
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

SCRIPT_VERSION="1.0.0"

# cPanel user names: lowercase letters and digits, start with a letter, max 16 chars.
USER_REGEX="^[a-z][a-z0-9]{0,15}$"
# Only MySQL users made of these characters are dropped (no quoting tricks possible).
DB_USER_REGEX="^[A-Za-z0-9_]+$"
# Accounts that must never be purged, whatever their state.
PROTECTED_USERS=("root" "staff" "nobody" "cpanel" "cpanelphpmyadmin" "cpanelphppgadmin"
    "cpanelroundcube" "cpanellogin" "cpaneleximfilter" "cpaneleximscanner" "cpses"
    "mailman" "mysql" "named" "dovecot" "dovenull")
MIN_REGULAR_UID=1000
UPDATE_USERDOMAINS="/usr/local/cpanel/scripts/updateuserdomains"
USERNAME=""
SKIP_CONFIRMATION="false"

# Function    : print_help
# Description : Prints usage information.
# Arguments   : None
# Returns     : Exits with status 0
print_help() {
    cat <<EOF
${SCRIPT_NAME} ${SCRIPT_VERSION}

Usage:
  ${SCRIPT_NAME}.sh [USERNAME] [options]

Options:
  USERNAME           cPanel user to purge (asked interactively if omitted)
  --dry-run          Show what would be removed without removing anything
  --yes              Do not ask for confirmation (needed without a terminal)
  -h, --help         Show this help message
  -V, --version      Show script version

WARNING: this force-deletes the account's config entries, Linux user,
/home/USERNAME and all MySQL users named USERNAME_*. Run --dry-run first.
EOF
    exit "$TSL3_EXIT_OK"
}

# Function    : parse_arguments
# Description : Parses command-line options.
# Arguments   : $@ - All command-line arguments
# Returns     : 0 on success, 2 on an unknown option or extra argument
parse_arguments() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run) TSL3_DRY_RUN="true" ;;
            --yes) SKIP_CONFIRMATION="true" ;;
            -h|--help) print_help ;;
            -V|--version)
                echo "${SCRIPT_NAME} ${SCRIPT_VERSION}"
                exit "$TSL3_EXIT_OK"
                ;;
            -*)
                echo_error "Unknown option: $1"
                return 2
                ;;
            *)
                if [[ -n "$USERNAME" ]]; then
                    echo_error "Unexpected extra argument: $1"
                    return 2
                fi
                USERNAME="$1"
                ;;
        esac
        shift
    done
    return 0
}

# Function    : check_dependencies
# Description : Checks all external commands required by this script.
# Arguments   : None
# Returns     : 0 when all exist, 1 otherwise
check_dependencies() {
    local bin
    for bin in sed rm userdel getent cut mysql; do
        if ! check_binary "$bin"; then
            echo_error "Required dependency not found: ${bin}"
            return 1
        fi
    done
    if [[ ! -x "$UPDATE_USERDOMAINS" ]]; then
        echo_error "Required cPanel script not found: ${UPDATE_USERDOMAINS}"
        return 1
    fi
    return 0
}

# Function    : validate_username
# Description : Rejects malformed, protected and system user names.
# Arguments   : None
# Returns     : 0 when USERNAME is safe to purge, 2 otherwise
validate_username() {
    local protected uid
    if ! check_regex "$USERNAME" "$USER_REGEX"; then
        echo_error "Invalid cPanel user name '${USERNAME}': lowercase letters and digits, start with a letter, max 16 characters."
        return 2
    fi
    for protected in "${PROTECTED_USERS[@]}"; do
        if [[ "$USERNAME" == "$protected" ]]; then
            echo_error "'${USERNAME}' is a protected account and cannot be purged."
            return 2
        fi
    done
    uid=$(getent passwd "$USERNAME" | cut -d: -f3)
    if [[ -n "$uid" && "$uid" -lt "$MIN_REGULAR_UID" ]]; then
        echo_error "'${USERNAME}' is a system user (UID ${uid}) and cannot be purged."
        return 2
    fi
    return 0
}

# Function    : confirm_purge
# Description : Asks the operator to confirm the purge.
# Arguments   : None
# Returns     : 0 when confirmed or not needed, 1 when declined, 2 without a terminal
confirm_purge() {
    local confirmation
    [[ "$SKIP_CONFIRMATION" == "true" || "$TSL3_DRY_RUN" == "true" ]] && return 0
    if [[ ! -t 0 ]]; then
        echo_error "No terminal available for confirmation. Re-run with --yes."
        return 2
    fi
    echo_warning "All data of '${USERNAME}' (including /home/${USERNAME} and MySQL users ${USERNAME}_*) will be deleted."
    read -r -p "Type the user name again to confirm: " confirmation
    if [[ "$confirmation" != "$USERNAME" ]]; then
        echo_error "Confirmation did not match. Operation cancelled."
        return 1
    fi
    return 0
}

# Function    : remove_config_entries
# Description : Removes the account from the cPanel user/domain maps and metadata.
# Arguments   : None
# Returns     : 0 (missing files are reported as warnings)
remove_config_entries() {
    local file
    local db_files=()
    echo_info "[+] Cleaning cPanel configuration files..."

    # /etc/trueuserowners lines are "user: owner".
    if [[ -f /etc/trueuserowners ]]; then
        run_or_dry sed -i "/^${USERNAME}:/d" /etc/trueuserowners || echo_warning "Could not update /etc/trueuserowners"
    fi
    # /etc/trueuserdomains and /etc/userdomains lines are "domain: user"; the user
    # is matched up to the end of the line so "bob" never matches "bobby".
    for file in /etc/trueuserdomains /etc/userdomains; do
        if [[ -f "$file" ]]; then
            run_or_dry sed -i "/:[[:space:]]*${USERNAME}[[:space:]]*\$/d" "$file" || echo_warning "Could not update ${file}"
        fi
    done

    run_or_dry rm -f -- "/var/cpanel/users/${USERNAME}"
    shopt -s nullglob
    db_files=("/var/cpanel/databases/${USERNAME}".*)
    shopt -u nullglob
    for file in "${db_files[@]}"; do
        run_or_dry rm -f -- "$file"
    done
    return 0
}

# Function    : remove_system_user
# Description : Deletes the Linux user and its home directory.
# Arguments   : None
# Returns     : 0 on success, 1 if the home directory could not be removed
remove_system_user() {
    local home_dir="/home/${USERNAME}"
    echo_info "[+] Removing Linux user and home directory..."
    if getent passwd "$USERNAME" &>/dev/null; then
        run_or_dry userdel -f "$USERNAME" 2>/dev/null || echo_warning "userdel reported an error for ${USERNAME}"
    else
        echo_info "Linux user '${USERNAME}' does not exist; skipped userdel."
    fi
    # USERNAME is validated, so home_dir is always /home/<name>, never /home itself.
    if [[ -e "$home_dir" || -L "$home_dir" ]]; then
        if ! run_or_dry rm -rf -- "$home_dir"; then
            echo_error "Failed to remove ${home_dir}"
            return 1
        fi
    fi
    return 0
}

# Function    : remove_db_users
# Description : Drops every MySQL user that belongs to the account (USERNAME_*).
# Arguments   : None
# Returns     : 0 (individual failures are expected for hosts the user does not have)
remove_db_users() {
    local db_user db_list
    local db_users=()
    echo_info "[+] Cleaning up associated database users..."
    # "\_" makes the underscore literal; a bare "_" in LIKE matches any character
    # and would also select other accounts' users (e.g. "bobby_x" for "bob").
    if ! db_list=$(mysql -Bne "SELECT DISTINCT User FROM mysql.user WHERE User LIKE '${USERNAME}\\_%';" 2>/dev/null); then
        echo_warning "Could not read the MySQL user list; DB users were not removed."
    fi
    [[ -n "$db_list" ]] && mapfile -t db_users <<< "$db_list"

    for db_user in "${db_users[@]}"; do
        if ! check_regex "$db_user" "$DB_USER_REGEX"; then
            echo_warning "Skipping unexpected DB user name: ${db_user}"
            continue
        fi
        echo_info "  - Removing DB user: ${db_user}"
        run_or_dry mysql -e "DROP USER '${db_user}'@'localhost';" 2>/dev/null
        run_or_dry mysql -e "DROP USER '${db_user}'@'%';" 2>/dev/null
        run_or_dry mysql -e "DELETE FROM mysql.db WHERE User='${db_user}';" 2>/dev/null
        run_or_dry mysql -e "DELETE FROM mysql.tables_priv WHERE User='${db_user}';" 2>/dev/null
    done
    run_or_dry mysql -e "FLUSH PRIVILEGES;" 2>/dev/null || echo_warning "FLUSH PRIVILEGES failed."
    return 0
}

# Function    : main
# Description : Validates the target and purges the account.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    local rc

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"
    require_root || return "$TSL3_EXIT_PERMISSION"
    check_dependencies || return "$TSL3_EXIT_DEPENDENCY"
    if ! is_cpanel; then
        echo_error "This script requires a cPanel server."
        return "$TSL3_EXIT_ERROR"
    fi

    if [[ -z "$USERNAME" ]]; then
        if [[ ! -t 0 ]]; then
            echo_error "No username provided. Operation cancelled."
            return "$TSL3_EXIT_USAGE"
        fi
        read -r -p "Enter the cPanel username to purge: " USERNAME
    fi
    if [[ -z "$USERNAME" ]]; then
        echo_error "No username provided. Operation cancelled."
        return "$TSL3_EXIT_USAGE"
    fi
    validate_username || return "$TSL3_EXIT_USAGE"

    confirm_purge
    rc=$?
    [[ "$rc" -eq 2 ]] && return "$TSL3_EXIT_USAGE"
    [[ "$rc" -ne 0 ]] && return "$TSL3_EXIT_ERROR"

    log_separator
    echo_notice "Starting full purge for ghost/orphaned account: ${USERNAME}"
    log_separator

    remove_config_entries
    remove_system_user || return "$TSL3_EXIT_ERROR"
    remove_db_users

    echo_info "[+] Updating cPanel/WHM userdomains cache..."
    if ! run_or_dry "$UPDATE_USERDOMAINS"; then
        echo_error "updateuserdomains failed."
        return "$TSL3_EXIT_ERROR"
    fi

    log_separator
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_success "[DRY-RUN] Nothing was removed for ${USERNAME}."
    else
        echo_success "[✓] Account ${USERNAME} has been successfully purged."
    fi
    log_separator
    return "$TSL3_EXIT_OK"
}

main "$@"
