#!/usr/bin/env bash


TSL3_SCRIPT_NAME="backup_layout_creator"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : backup_layout_creator.sh
# Description : Creates a DirectAdmin backup account for a source server and
#               reconciles its standard backup directory layout.
# Team        : Tech Support L3
# Author      : sh.rahimpour
# Version     : 2.0.1
# Usage       : backup_layout_creator.sh SERVER [--package=NAME] [--domain=FQDN]
#               [--dry-run] [--yes] [-v|--verbose] [-h|--help] [-V|--version]
# Options     : --package=NAME  DirectAdmin package; interactive menu if omitted
#               --domain=FQDN   Account domain; defaults to SERVER.RESELLER.com
#               --dry-run       Show intended changes without modifying the host
#               --yes           Skip confirmation before creating the account and
#                               deleting default folders
#               -v, --verbose   Enable trace messages
#               -h, --help      Show usage
#               -V, --version   Show script version
# Requires    : root, DirectAdmin, curl, da, getent, id, awk, grep, cut,
#               sed, tr, head, mktemp, mkdir, chown, chmod, rm
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# Changelog  : see git history
# ==========================================================

set -Eeuo pipefail

SCRIPT_VERSION="2.0.1"

# -------------- CONSTANTS / GLOBAL VARIABLES --------------
HOSTNAME_S="$(hostname -s)"
RESELLER="is${HOSTNAME_S}"
PKG_FILE="/usr/local/directadmin/data/users/${RESELLER}/packages.list"
DA_USERS_DIR="/usr/local/directadmin/data/users"
USER_REGEX="^[a-z][a-z0-9]{0,15}$"
DOMAIN_REGEX="^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\\.)+[A-Za-z]{2,63}$"
PACKAGE_REGEX="^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$"
PASSWORD_REGEX="^[A-Za-z0-9!@#%+=:,._-]{12,128}$"
BACKUP_DIRS=("sql1" "sql2" "weekly1" "weekly2" "SystemBackup")
REMOVE_DIRS=("imap" "Maildir")
TMP_FILE=""
USERNAME=""
DOMAIN=""
PASSWORD="${BACKUP_USER_PASSWORD:-}"
SELECTED_PACKAGE=""
EMAIL=""
SERVER_IP=""
USER_HOME=""
PASSWORD_GENERATED="false"
DRY_RUN="false"
SKIP_CONFIRMATION="false"
VERBOSE="false"

# Function    : print_help
# Description : Displays script usage information.
# Arguments   : None
# Returns     : Exits with status 0
print_help() {
    cat <<EOF
Create Backup User - ${SCRIPT_VERSION}

Usage:
  ${SCRIPT_NAME}.sh <server_name> [options]

Options:
  --package=NAME     DirectAdmin package name (menu if omitted)
  --domain=FQDN      Account domain (default: <server_name>.<reseller>.com)
  --dry-run          Show intended changes without modifying the host
  --yes              Skip confirmation prompts for account creation and directory removal
  -v, --verbose      Enable trace messages
  -V, --version      Show script version
  -h, --help         Show this help message

Password:
  Set BACKUP_USER_PASSWORD in the environment to use a specific password.
  If unset, a random password is generated and printed once to the terminal.
  Do not pass passwords as command-line arguments.

Examples:
  ${SCRIPT_NAME}.sh sonic0330
  ${SCRIPT_NAME}.sh sonic0330 --package=Backup-1 --domain=sonic0330.example.com
  BACKUP_USER_PASSWORD='Use-A-Strong-Password-123' ${SCRIPT_NAME}.sh sonic0330
  ${SCRIPT_NAME}.sh sonic0330 --dry-run
EOF
    exit 0
}

# Function    : cleanup
# Description : Removes temporary files without replacing the loader EXIT trap.
# Arguments   : None
# Returns     : The cleanup command status; the loader EXIT trap logs final status.
cleanup() {
    if [[ -n "$TMP_FILE" && -f "$TMP_FILE" ]]; then
        rm -f -- "$TMP_FILE"
    fi
}
# Function    : cleanup_and_log
# Description : Cleans temporary files and preserves the loader's EXIT logging.
# Arguments   : None
# Returns     : Original script exit status
cleanup_and_log() {
    local exit_code=$?
    cleanup
    log_end "$exit_code"
    return "$exit_code"
}
trap cleanup_and_log EXIT

# Function    : check_dependencies
# Description : Checks all external commands required by this script.
# Arguments   : None
# Returns     : 0 when all dependencies exist, 1 otherwise
check_dependencies() {
    local required_bins=(hostname awk sed grep cut curl da id getent chown chmod mktemp mkdir rm head tr)
    local bin
    for bin in "${required_bins[@]}"; do
        if ! check_binary "$bin"; then
            echo_error "Required dependency not found: ${bin}"
            return 1
        fi
    done
}

# Function    : parse_arguments
# Description : Parses and validates supported command-line options.
# Arguments   : $@ - All command-line arguments
# Returns     : 0 on success, 2 on invalid or conflicting arguments
parse_arguments() {
    local arg
    for arg in "$@"; do
        case "$arg" in
            --package=*)
                [[ -z "$SELECTED_PACKAGE" ]] || { echo_error "Duplicate --package option."; return 2; }
                SELECTED_PACKAGE="${arg#*=}"
                ;;
            --domain=*)
                [[ -z "$DOMAIN" ]] || { echo_error "Duplicate --domain option."; return 2; }
                DOMAIN="${arg#*=}"
                ;;
            --dry-run)
                DRY_RUN="true"
                TSL3_DRY_RUN="true"
                ;;
            --yes) SKIP_CONFIRMATION="true" ;;
            -v|--verbose) VERBOSE="true" ;;
            -h|--help) print_help ;;
            -V|--version)
                echo "${SCRIPT_NAME} ${SCRIPT_VERSION}"
                exit 0
                ;;
            --password=*|-p|--password)
                echo_error "Password command-line options are disabled because arguments may be visible in process listings. Use BACKUP_USER_PASSWORD."
                return 2
                ;;
            -*)
                echo_error "Unknown option: ${arg}"
                return 2
                ;;
            *)
                if [[ -n "$USERNAME" ]]; then
                    echo_error "Unexpected extra argument: ${arg}"
                    return 2
                fi
                USERNAME="$arg"
                ;;
        esac
    done
    return 0
}

# Function    : validate_input
# Description : Validates the username, domain, and optional environment password.
# Arguments   : None
# Returns     : 0 on success, 2 on invalid input
validate_input() {
    if [[ -z "$USERNAME" ]] || ! check_regex "$USERNAME" "$USER_REGEX"; then
        echo_error "Invalid or missing server name. Use lowercase letters and digits, start with a letter, max 16 characters."
        return 2
    fi

    if [[ -z "$DOMAIN" ]]; then
        DOMAIN="${USERNAME}.${RESELLER}.com"
    fi
    if ! check_regex "$DOMAIN" "$DOMAIN_REGEX"; then
        echo_error "Invalid domain format: '${DOMAIN}'."
        return 2
    fi

    EMAIL="admin@${DOMAIN}"
    if [[ -n "$PASSWORD" ]] && ! check_regex "$PASSWORD" "$PASSWORD_REGEX"; then
        echo_error "BACKUP_USER_PASSWORD must be 12-128 characters and use only letters, digits, and !@#%+=:,._-"
        return 2
    fi

    echo_log_only "Input received: username=${USERNAME} domain=${DOMAIN} package=${SELECTED_PACKAGE:-<menu>} password=[REDACTED]"
    return 0
}

# Function    : generate_secure_token
# Description : Generates a random token using the operating system random source.
# Arguments   : $1 - Desired token length, defaults to 24
# Returns     : Prints the generated token to stdout
generate_secure_token() {
    local length="${1:-24}"
    local raw
    raw="$(head -c 2048 /dev/urandom | tr -dc 'A-Za-z0-9!@#%+=:,._-')"
    printf '%s' "${raw:0:length}"
}

# Function    : select_package
# Description : Validates a requested package or prompts the operator to choose one.
# Arguments   : None
# Returns     : 0 on success, 1 on failure
select_package() {
    local packages=()
    local pkg choice i

    if [[ ! -f "$PKG_FILE" ]]; then
        echo_error "Packages file not found for reseller '${RESELLER}': ${PKG_FILE}"
        return 1
    fi

    mapfile -t packages < <(cut -d'=' -f1 "$PKG_FILE" | grep -v '^$' || true)
    if [[ ${#packages[@]} -eq 0 ]]; then
        echo_error "No packages found for reseller '${RESELLER}'."
        return 1
    fi

    if [[ -n "$SELECTED_PACKAGE" ]]; then
        if ! check_regex "$SELECTED_PACKAGE" "$PACKAGE_REGEX"; then
            echo_error "Invalid package name."
            return 1
        fi
        for pkg in "${packages[@]}"; do
            if [[ "$pkg" == "$SELECTED_PACKAGE" ]]; then
                return 0
            fi
        done
        echo_error "Package '${SELECTED_PACKAGE}' does not exist for reseller '${RESELLER}'."
        return 1
    fi

    if [[ ${#packages[@]} -eq 1 ]]; then
        SELECTED_PACKAGE="${packages[0]}"
        echo_info "Only one package available, using: ${SELECTED_PACKAGE}"
        return 0
    fi

    if [[ ! -t 0 ]]; then
        echo_error "No --package given and no terminal available for the menu."
        return 1
    fi

    echo_notice "Select a package:"
    for i in "${!packages[@]}"; do
        echo_message "  $((i + 1))) ${packages[$i]}"
    done
    read -r -p "Number: " choice
    if ! check_regex "$choice" "^[0-9]+$" || (( choice < 1 || choice > ${#packages[@]} )); then
        echo_error "Invalid package selection."
        return 1
    fi
    SELECTED_PACKAGE="${packages[$((choice - 1))]}"
    if ! check_regex "$SELECTED_PACKAGE" "$PACKAGE_REGEX"; then
        echo_error "Package list contains an invalid package name."
        return 1
    fi
    return 0
}

# Function    : user_exists_in_da
# Description : Checks whether a DirectAdmin user exists.
# Arguments   : None
# Returns     : 0 if the DirectAdmin user exists, 1 otherwise
user_exists_in_da() {
    [[ -d "${DA_USERS_DIR}/${USERNAME}" ]]
}

# Function    : create_user_api
# Description : Creates a DirectAdmin user using a protected temporary JSON payload.
# Arguments   : None
# Returns     : 0 on API success, 1 otherwise
create_user_api() {
    local api_url response

    TMP_FILE="$(mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX")"
    chmod 600 "$TMP_FILE"
    umask 077
    cat > "$TMP_FILE" <<EOF
{
  "username":"${USERNAME}",
  "email":"${EMAIL}",
  "passwd":"${PASSWORD}",
  "domain":"${DOMAIN}",
  "package":"${SELECTED_PACKAGE}",
  "ip":"${SERVER_IP}",
  "notify":"no",
  "json":"yes",
  "add":"yes",
  "action":"create"
}
EOF

    api_url="$(da api-url --user="$RESELLER")" || {
        echo_error "Could not obtain the DirectAdmin API URL."
        return 1
    }
    if [[ -n "$SERVER_IP" ]]; then
        api_url="${api_url//"$SERVER_IP"/127.0.0.1}"
    fi

    if ! response="$(curl -fsSk --connect-timeout 10 --max-time 60 -X POST \
        --data-binary @"$TMP_FILE" "${api_url}/CMD_ACCOUNT_USER")"; then
        echo_error "DirectAdmin API request failed."
        echo_log_only "DirectAdmin API request failed; response omitted to avoid logging sensitive data."
        return 1
    fi

    rm -f -- "$TMP_FILE"
    TMP_FILE=""

    if grep -qE '"error"[[:space:]]*:[[:space:]]*"0"|"success"[[:space:]]*:[[:space:]]*true' <<< "$response"; then
        return 0
    fi

    echo_error "DirectAdmin API did not report success."
    echo_log_only "DirectAdmin API returned a non-success response; response omitted."
    return 1
}

# Function    : resolve_user_home
# Description : Resolves the user's home directory and verifies it is directly under /home.
# Arguments   : None
# Returns     : 0 if USER_HOME is safe, 1 otherwise
resolve_user_home() {
    USER_HOME="$(getent passwd "$USERNAME" | cut -d: -f6 || true)"
    if [[ -z "$USER_HOME" || "$USER_HOME" != /home/* || "$USER_HOME" == /home || ! -d "$USER_HOME" ]]; then
        echo_error "Could not resolve a safe home directory for '${USERNAME}'."
        return 1
    fi
    echo_log_only "Resolved home directory: ${USER_HOME}"
    return 0
}

# Function    : confirm_directory_removal
# Description : Requires confirmation before removing default DirectAdmin directories.
# Arguments   : None
# Returns     : 0 when approved or no deletion is needed, 1 when declined
confirm_directory_removal() {
    local dir confirmation
    local found="false"

    for dir in "${REMOVE_DIRS[@]}"; do
        if [[ -d "${USER_HOME}/${dir}" ]]; then
            found="true"
        fi
    done
    [[ "$found" == "true" ]] || return 0
    [[ "$SKIP_CONFIRMATION" == "true" || "$DRY_RUN" == "true" ]] && return 0

    if [[ ! -t 0 ]]; then
        echo_error "Default directories need removal, but no terminal is available. Review them manually or pass --yes."
        return 1
    fi

    echo_warning "The following directories may contain mail data: ${USER_HOME}/imap and ${USER_HOME}/Maildir"
    read -r -p "Remove existing directories? Type YES to continue: " confirmation
    if [[ "$confirmation" != "YES" ]]; then
        echo_error "Directory removal was not confirmed."
        return 1
    fi
}

# Function    : build_directory_layout
# Description : Creates backup directories with restricted permissions and optionally removes default directories.
# Arguments   : None
# Returns     : 0 on success, 1 on failure
build_directory_layout() {
    local dir path

    for dir in "${BACKUP_DIRS[@]}"; do
        path="${USER_HOME}/${dir}"
        if [[ "$DRY_RUN" == "true" ]]; then
            echo_notice "[DRY-RUN] Would create and secure ${path}"
            continue
        fi
        if ! mkdir -p -- "$path"; then
            echo_error "Failed to create ${path}"
            return 1
        fi
        if ! chown "${USERNAME}:${USERNAME}" "$path"; then
            echo_error "Failed to set ownership on ${path}"
            return 1
        fi
        if ! chmod 700 "$path"; then
            echo_error "Failed to set permissions on ${path}"
            return 1
        fi
        echo_info "Directory ready: ${path}"
    done

    for dir in "${REMOVE_DIRS[@]}"; do
        path="${USER_HOME}/${dir}"
        if [[ -d "$path" ]]; then
            if [[ "$DRY_RUN" == "true" ]]; then
                echo_notice "[DRY-RUN] Would remove ${path}"
            else
                if ! run_or_dry rm -rf -- "$path"; then
                    echo_error "Failed to remove ${path}"
                    return 1
                fi
                echo_info "Removed default directory: ${path}"
            fi
        fi
    done
    return 0
}

# Function    : main
# Description : Coordinates validation, account creation, and directory setup.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    local confirmation
    if [[ $# -eq 0 ]]; then
        echo_error "No arguments provided. Run with --help for usage."
        return "$TSL3_EXIT_USAGE"
    fi

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"

    echo_info "Version: ${SCRIPT_VERSION}"
    if [[ "$VERBOSE" == "true" ]]; then
        echo_trace "Verbose logging enabled."
    fi

    require_root || return "$TSL3_EXIT_PERMISSION"
    check_dependencies || return "$TSL3_EXIT_DEPENDENCY"

    if ! is_directadmin; then
        echo_error "This script requires a DirectAdmin environment."
        return "$TSL3_EXIT_ERROR"
    fi

    validate_input || return "$TSL3_EXIT_USAGE"

    SERVER_IP="$(hostname -I | awk '{print $1}')"
    if ! check_ip "${SERVER_IP:-}"; then
        echo_warning "Detected IP '${SERVER_IP:-}' is invalid. Falling back to 127.0.0.1"
        SERVER_IP="127.0.0.1"
    fi

    log_separator
    echo_notice "Backup user setup for server: ${USERNAME}"
    echo_info "Backup server reseller: ${RESELLER}"

    if user_exists_in_da; then
        echo_warning "DirectAdmin user '${USERNAME}' already exists. Skipping creation, reconciling directories only."
    elif id "$USERNAME" &>/dev/null; then
        echo_error "A system user named '${USERNAME}' exists but is not a DirectAdmin user. Aborting."
        return "$TSL3_EXIT_ERROR"
    elif grep -q "^${DOMAIN}:" /etc/virtual/domainowners 2>/dev/null; then
        echo_error "Domain '${DOMAIN}' already exists on this server. Use --domain= with another name."
        return "$TSL3_EXIT_ERROR"
    else
        select_package || return "$TSL3_EXIT_USAGE"

        if [[ -z "$PASSWORD" ]]; then
            PASSWORD="$(generate_secure_token 24)"
            if [[ ${#PASSWORD} -lt 24 ]]; then
                echo_error "Could not generate a sufficiently long password."
                return "$TSL3_EXIT_ERROR"
            fi
            PASSWORD_GENERATED="true"
        fi

        if [[ "$DRY_RUN" == "true" ]]; then
            echo_notice "[DRY-RUN] Would create DirectAdmin user '${USERNAME}' with package '${SELECTED_PACKAGE}' and domain '${DOMAIN}'."
        else
            if [[ "$PASSWORD_GENERATED" == "true" && "${SILENT_MODE:-false}" == "true" ]]; then
                echo_error "SILENT_MODE=true would suppress the generated password. Refusing to create an account whose password cannot be displayed."
                return "$TSL3_EXIT_ERROR"
            fi

            echo_warning "This will create a DirectAdmin account and remove default mail directories if present."
            if [[ "$SKIP_CONFIRMATION" != "true" ]]; then
                if [[ ! -t 0 ]]; then
                    echo_error "Non-interactive account creation requires --yes."
                    return "$TSL3_EXIT_USAGE"
                fi
                read -r -p "Type YES to create the account: " confirmation
                if [[ "$confirmation" != "YES" ]]; then
                    echo_error "Account creation was not confirmed."
                    return "$TSL3_EXIT_ERROR"
                fi
            fi
            echo_info "Creating user '${USERNAME}' (package: ${SELECTED_PACKAGE})..."
            if ! create_user_api; then
                return "$TSL3_EXIT_ERROR"
            fi
            echo_success "DirectAdmin user created."
            if [[ "$PASSWORD_GENERATED" == "true" ]]; then
                echo_no_log "Password    : ${PASSWORD}"
            fi
        fi
    fi

    if [[ "$DRY_RUN" == "true" && ! -d "${DA_USERS_DIR}/${USERNAME}" ]]; then
        echo_notice "[DRY-RUN] Account does not exist yet; home-directory reconciliation cannot be inspected."
        return "$TSL3_EXIT_OK"
    fi

    resolve_user_home || return "$TSL3_EXIT_ERROR"
    confirm_directory_removal || return "$TSL3_EXIT_ERROR"
    build_directory_layout || return "$TSL3_EXIT_ERROR"

    log_separator
    if [[ "$DRY_RUN" == "true" ]]; then
        echo_success "DRY-RUN COMPLETE"
    else
        echo_success "BACKUP USER READY"
    fi
    echo_info "Server/User : ${USERNAME}"
    echo_info "Domain      : ${DOMAIN}"
    echo_info "Home        : ${USER_HOME}"
    if [[ -n "$PASSWORD" && "$PASSWORD_GENERATED" != "true" && "$PASSWORD" == "${BACKUP_USER_PASSWORD:-}" ]]; then
        echo_info "Password    : [provided through BACKUP_USER_PASSWORD]"
    fi
    log_separator
    return "$TSL3_EXIT_OK"
}

main "$@"
