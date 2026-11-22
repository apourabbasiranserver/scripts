#!/usr/bin/env bash
# ==========================================================
# Script      : setup_wordpress_packages.sh
# Description : Creates a DirectAdmin reseller on a WordPress (CloudLinux)
#               hosting server with a generated password and the reseller
#               package "islh", then installs the WordPress user packages
#               under that reseller and their CloudLinux LVE limits in
#               /etc/container/ve.cfg. It also sets the server default LVE
#               limits ("lvectl set default"), runs "lvectl apply all" and
#               "cagefsctl --update-etc". All values are read from the
#               wp_* files of the files/ folder, so they can be edited
#               without touching this script.
# Team        : Tech Support L3
# Author      : sh.rahimpour
# Version     : 1.1.0
# Usage       : setup_wordpress_packages.sh [OPTIONS] <reseller>
# Options     : <reseller>      Reseller username (lowercase letters and digits,
#                               4-8 chars, must start with a letter)
#               --domain NAME   Override the reseller domain
#                               (default: <reseller>.<short hostname>.com)
#               --packages-only Reseller already exists: only install its user
#                               packages and LVE limits (the reseller and the
#                               reseller package are not touched)
#               -n, --dry-run   Show what would be done, change nothing
#               -y, --yes       Do not ask for confirmation
#               -h, --help      Show this help
#               -V, --version   Show the script version
# Requires    : root, DirectAdmin (da binary), CloudLinux (lvectl, cagefsctl),
#               curl, awk, sed, install, mktemp, getent, cmp
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : all in the files/wp_packages/ folder of the repository
#               wp_packages.list         user package names (one per line)
#               wp_reseller_islh.pkg     DirectAdmin reseller package "islh"
#               wp_pkg_<name>.pkg        DirectAdmin user package, one per name
#               wp_lve_packages.xml      LVE <package> blocks, reseller="@RESELLER@"
#               wp_lve_default.conf      options of "lvectl set default" (server-wide)
# ==========================================================

# Set this to the script filename without the .sh suffix.
TSL3_SCRIPT_NAME="setup_wordpress_packages"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

SCRIPT_VERSION="1.1.0"

readonly DA_ROOT="/usr/local/directadmin"
readonly DA_USERS_DIR="${DA_ROOT}/data/users"
readonly DA_ADMIN_DIR="${DA_ROOT}/data/admin"
readonly DA_OWNER="diradmin"
readonly VE_CFG="/etc/container/ve.cfg"
readonly RESELLER_EMAIL="syslog@log.iranserver.com"
readonly DOMAIN_SUFFIX="com"
readonly PASSWORD_LENGTH=20
readonly RESELLER_PKG_NAME="islh"
# Sub folder of the repository files/ folder that holds every data file of this script.
readonly FILES_SUBDIR="wp_packages"
readonly LIST_FILE_NAME="wp_packages.list"
readonly RESELLER_PKG_FILE="wp_reseller_islh.pkg"
readonly USER_PKG_PREFIX="wp_pkg_"
readonly LVE_TEMPLATE="wp_lve_packages.xml"
readonly LVE_DEFAULT_FILE="wp_lve_default.conf"
readonly RESELLER_TOKEN="@RESELLER@"

# A package name: letters, digits, underscore and dash.
readonly RE_PKG_NAME='^[A-Za-z0-9_-]{1,32}$'
# One "key=value" line of a DirectAdmin .pkg file.
readonly RE_PKG_LINE='^[a-z_]+=[A-Za-z0-9_.-]*$'
# One line of the LVE template: only the elements ve.cfg needs, nothing else.
readonly RE_LVE_LINE='^[[:space:]]*(<package id="[A-Za-z0-9_-]+" reseller="@RESELLER@">|</package>|<(cpu|io|pmem|nproc|iops|mem|vmem|ncpu) limit="[0-9]+%?"/>|<other maxentryprocs="[0-9]+"/>)?[[:space:]]*$'
# One option of "lvectl set default": a known name and a number with an optional unit.
readonly RE_LVE_DEFAULT_OPT='^--(speed|ncpu|io|nproc|pmem|vmem|iops|maxEntryProcs)=[0-9]+[%KMGkmg]?$'

RESELLER_NAME=""
RESELLER_DOMAIN=""
DOMAIN_OVERRIDE=""
ASSUME_YES="false"
PACKAGES_ONLY="false"
BUNDLE_DIR=""
LVE_BLOCKS_FILE=""
LVE_DEFAULT_OPTS=()
PACKAGE_NAMES=()
TMP_FILES=()
TMP_DIRS=()

# Function    : print_usage
# Description : Prints usage and options (terminal output only).
# Arguments   : none
# Returns     : 0
print_usage() {
    cat <<EOF
${TSL3_SCRIPT_NAME} v${SCRIPT_VERSION} - Tech Support L3

Usage: ${TSL3_SCRIPT_NAME}.sh [OPTIONS] <reseller>

Options:
  <reseller>      Reseller username (lowercase letters and digits,
                  4-8 chars, must start with a letter)
  --domain NAME   Override the reseller domain
                  (default: <reseller>.<short hostname>.${DOMAIN_SUFFIX})
  --packages-only Reseller already exists: only install its user packages
                  and LVE limits (the reseller and the reseller package
                  are not created or changed)
  -n, --dry-run   Show what would be done, change nothing
  -y, --yes       Do not ask for confirmation
  -h, --help      Show this help
  -V, --version   Show the script version

The reseller is created with the reseller package "${RESELLER_PKG_NAME}".
Package data comes from files/${FILES_SUBDIR}/ in the TSL3 repository
(${LIST_FILE_NAME}, ${RESELLER_PKG_FILE},
${USER_PKG_PREFIX}<name>.pkg, ${LVE_TEMPLATE}).

Examples:
  ${TSL3_SCRIPT_NAME}.sh islh775
  ${TSL3_SCRIPT_NAME}.sh --packages-only islh775
EOF
}

# Function    : cleanup_tmp
# Description : Removes the temporary files and directories created by this script.
# Arguments   : none
# Returns     : 0
cleanup_tmp() {
    local dir

    if ((${#TMP_FILES[@]} > 0)); then
        rm -f -- "${TMP_FILES[@]}"
    fi
    for dir in "${TMP_DIRS[@]}"; do
        # Only ever delete below the loader temp directory.
        if [[ -n "$dir" && -n "${TSL3_TMP_DIR:-}" && "$dir" == "${TSL3_TMP_DIR}/"?* ]]; then
            rm -rf -- "$dir"
        fi
    done
    TMP_FILES=()
    TMP_DIRS=()
}

# Function    : parse_args
# Description : Parses command line arguments into global variables.
# Arguments   : $@ - command line arguments
# Returns     : 0, or exits with the usage code on invalid input
parse_args() {
    while (($# > 0)); do
        case "$1" in
            -h|--help)
                print_usage
                exit "$TSL3_EXIT_OK"
                ;;
            -V|--version)
                echo "$SCRIPT_VERSION"
                exit "$TSL3_EXIT_OK"
                ;;
            -n|--dry-run)
                TSL3_DRY_RUN="true"
                ;;
            -y|--yes)
                ASSUME_YES="true"
                ;;
            --packages-only)
                PACKAGES_ONLY="true"
                ;;
            --domain)
                if (($# < 2)); then
                    echo_error "Option --domain requires a value"
                    exit "$TSL3_EXIT_USAGE"
                fi
                DOMAIN_OVERRIDE="$2"
                shift
                ;;
            --domain=*)
                DOMAIN_OVERRIDE="${1#--domain=}"
                ;;
            --)
                shift
                break
                ;;
            -*)
                echo_error "Unknown option: $1"
                exit "$TSL3_EXIT_USAGE"
                ;;
            *)
                if [[ -n "$RESELLER_NAME" ]]; then
                    echo_error "Only one reseller name is allowed (got extra argument: $1)"
                    exit "$TSL3_EXIT_USAGE"
                fi
                RESELLER_NAME="$1"
                ;;
        esac
        shift
    done

    # Anything left after "--" is treated as the reseller name.
    if (($# > 0)); then
        if [[ -n "$RESELLER_NAME" || $# -gt 1 ]]; then
            echo_error "Only one reseller name is allowed"
            exit "$TSL3_EXIT_USAGE"
        fi
        RESELLER_NAME="$1"
    fi
}

# Function    : validate_inputs
# Description : Validates the reseller name and builds the reseller domain.
# Arguments   : none
# Returns     : 0, or exits with the usage code on invalid input
validate_inputs() {
    local short_host

    if [[ -z "$RESELLER_NAME" ]]; then
        echo_error "Reseller name is required. Usage: ${TSL3_SCRIPT_NAME}.sh [OPTIONS] <reseller>"
        exit "$TSL3_EXIT_USAGE"
    fi

    # DirectAdmin reseller usernames: 4-8 chars, lowercase letters and digits, letter first.
    if ! check_regex "$RESELLER_NAME" '^[a-z][a-z0-9]{3,7}$'; then
        echo_error "Invalid reseller name '${RESELLER_NAME}' (4-8 lowercase letters/digits, must start with a letter)"
        exit "$TSL3_EXIT_USAGE"
    fi

    # The domain and the email are only used to create the reseller.
    if [[ "$PACKAGES_ONLY" == "true" ]]; then
        if [[ -n "$DOMAIN_OVERRIDE" ]]; then
            echo_error "--domain cannot be used with --packages-only (the reseller is not created)"
            exit "$TSL3_EXIT_USAGE"
        fi
        return 0
    fi

    if [[ -n "$DOMAIN_OVERRIDE" ]]; then
        RESELLER_DOMAIN="${DOMAIN_OVERRIDE,,}"
    else
        short_host=$(hostname -s 2>/dev/null)
        if [[ -z "$short_host" ]]; then
            echo_error "Cannot determine the short hostname; use --domain"
            exit "$TSL3_EXIT_ERROR"
        fi
        RESELLER_DOMAIN="${RESELLER_NAME}.${short_host,,}.${DOMAIN_SUFFIX}"
    fi

    # Strict hostname-style pattern: labels of 1-63 chars, at least two labels.
    if ! check_regex "$RESELLER_DOMAIN" '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$'; then
        echo_error "Invalid domain '${RESELLER_DOMAIN}'"
        exit "$TSL3_EXIT_USAGE"
    fi

    if ! check_regex "$RESELLER_EMAIL" '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'; then
        echo_error "Invalid reseller email '${RESELLER_EMAIL}'"
        exit "$TSL3_EXIT_USAGE"
    fi
}

# Function    : check_prerequisites
# Description : Verifies privileges, panel, CloudLinux, binaries and directories.
# Arguments   : none
# Returns     : 0, or exits with the dependency/permission code
check_prerequisites() {
    local bin
    local missing=0

    if ! require_root; then
        exit "$TSL3_EXIT_PERMISSION"
    fi

    if ! is_directadmin; then
        echo_error "This script supports DirectAdmin servers only"
        exit "$TSL3_EXIT_DEPENDENCY"
    fi

    if ! is_cloudlinux; then
        echo_error "CloudLinux is required (LVE limits are written to ${VE_CFG})"
        exit "$TSL3_EXIT_DEPENDENCY"
    fi

    for bin in da lvectl cagefsctl curl awk sed install mktemp getent cmp; do
        if ! check_binary "$bin"; then
            missing=1
        fi
    done
    if ((missing == 1)); then
        exit "$TSL3_EXIT_DEPENDENCY"
    fi

    if ! getent passwd "$DA_OWNER" >/dev/null; then
        echo_error "System user '${DA_OWNER}' does not exist"
        exit "$TSL3_EXIT_DEPENDENCY"
    fi

    if [[ ! -d "$DA_USERS_DIR" || ! -d "$DA_ADMIN_DIR" ]]; then
        echo_error "DirectAdmin data directories not found: ${DA_USERS_DIR}, ${DA_ADMIN_DIR}"
        exit "$TSL3_EXIT_DEPENDENCY"
    fi

    if [[ ! -r "$VE_CFG" || ! -w "$VE_CFG" ]] || ! grep -q '</lveconfig>' "$VE_CFG"; then
        echo_error "${VE_CFG} is missing, not writable or not a valid LVE config"
        exit "$TSL3_EXIT_DEPENDENCY"
    fi

    if ! is_cagefs_enabled; then
        echo_warning "CageFS is not enabled on this server"
    fi
}

# Function    : is_reseller_account
# Description : Checks whether the reseller already exists as a DirectAdmin reseller.
# Arguments   : none
# Returns     : 0 if it is an existing reseller, 1 otherwise
is_reseller_account() {
    local conf="${DA_USERS_DIR}/${RESELLER_NAME}/user.conf"
    [[ -f "$conf" ]] && grep -qx 'usertype=reseller' "$conf"
}

# Function    : check_name_collision
# Description : Fails when the name is already taken by something that is not a reseller.
#               With --packages-only the reseller must already exist.
# Arguments   : none
# Returns     : 0 if usable, 1 if the name is taken by another account or, with
#               --packages-only, when the reseller does not exist
check_name_collision() {
    if is_reseller_account; then
        return 0
    fi
    if [[ "$PACKAGES_ONLY" == "true" ]]; then
        echo_error "--packages-only: '${RESELLER_NAME}' is not an existing DirectAdmin reseller"
        return 1
    fi
    if [[ -e "${DA_USERS_DIR}/${RESELLER_NAME}" ]]; then
        echo_error "'${RESELLER_NAME}' exists in DirectAdmin but is not a reseller"
        return 1
    fi
    if getent passwd "$RESELLER_NAME" >/dev/null; then
        echo_error "'${RESELLER_NAME}' is already a system user"
        return 1
    fi
    return 0
}

# Function    : fetch_data_file
# Description : Downloads one wp_* file from the files/ folder into the bundle directory
#               and removes Windows line endings, so the files can be edited anywhere.
# Arguments   : $1 - file name in the files/ folder
# Returns     : 0 on success, 1 on failure
fetch_data_file() {
    local name="$1"
    local dest="${BUNDLE_DIR}/${name}"

    # No checksum on purpose: these files are data only (never executed) and are
    # validated strictly below, which keeps them editable without touching this script.
    if ! fetch_file "$name" "$dest"; then
        echo_error "Could not download ${name}"
        return 1
    fi
    if [[ ! -s "$dest" ]]; then
        echo_error "${name} is empty"
        return 1
    fi
    if ! sed -i 's/\r$//' -- "$dest"; then
        echo_error "Could not normalise line endings of ${name}"
        return 1
    fi
}

# Function    : read_package_list
# Description : Reads wp_packages.list into PACKAGE_NAMES (comments and blank lines skipped,
#               every name validated, duplicates rejected).
# Arguments   : none
# Returns     : 0 on success, 1 on failure
read_package_list() {
    local line
    local name
    local seen=" "

    PACKAGE_NAMES=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        name="${line%%#*}"
        # Trim surrounding whitespace.
        name="${name#"${name%%[![:space:]]*}"}"
        name="${name%"${name##*[![:space:]]}"}"
        [[ -z "$name" ]] && continue
        if ! check_regex "$name" "$RE_PKG_NAME"; then
            echo_error "Invalid package name in ${LIST_FILE_NAME}: ${name}"
            return 1
        fi
        if [[ "$seen" == *" ${name} "* ]]; then
            echo_error "Duplicate package name in ${LIST_FILE_NAME}: ${name}"
            return 1
        fi
        seen+="${name} "
        PACKAGE_NAMES+=("$name")
    done < "${BUNDLE_DIR}/${LIST_FILE_NAME}"

    if ((${#PACKAGE_NAMES[@]} == 0)); then
        echo_error "${LIST_FILE_NAME} contains no package names"
        return 1
    fi
}

# Function    : validate_pkg_file
# Description : Checks that every line of a DirectAdmin .pkg file is "key=value".
# Arguments   : $1 - file path, $2 - display name
# Returns     : 0 if valid, 1 otherwise
validate_pkg_file() {
    local file="$1"
    local label="$2"
    local line

    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" ]] && continue
        if ! check_regex "$line" "$RE_PKG_LINE"; then
            echo_error "Invalid line in ${label}: ${line}"
            return 1
        fi
    done < "$file"
}

# Function    : validate_bundle_content
# Description : Validates every downloaded .pkg line and every LVE template line, and
#               checks that the template describes exactly the listed packages.
# Arguments   : none
# Returns     : 0 if valid, 1 otherwise
validate_bundle_content() {
    local name
    local line
    local list_sorted
    local xml_sorted
    local template="${BUNDLE_DIR}/${LVE_TEMPLATE}"

    if [[ "$PACKAGES_ONLY" != "true" ]]; then
        validate_pkg_file "${BUNDLE_DIR}/${RESELLER_PKG_FILE}" "$RESELLER_PKG_FILE" || return 1
    fi
    for name in "${PACKAGE_NAMES[@]}"; do
        validate_pkg_file "${BUNDLE_DIR}/${USER_PKG_PREFIX}${name}.pkg" "${USER_PKG_PREFIX}${name}.pkg" || return 1
    done

    while IFS= read -r line || [[ -n "$line" ]]; do
        if ! check_regex "$line" "$RE_LVE_LINE"; then
            echo_error "Invalid line in ${LVE_TEMPLATE} (reseller must be ${RESELLER_TOKEN}): ${line}"
            return 1
        fi
    done < "$template"

    list_sorted=$(printf '%s\n' "${PACKAGE_NAMES[@]}" | LC_ALL=C sort)
    xml_sorted=$(grep -o '<package id="[A-Za-z0-9_-]*"' "$template" | cut -d'"' -f2 | LC_ALL=C sort)
    if [[ "$list_sorted" != "$xml_sorted" ]]; then
        echo_error "Packages in ${LIST_FILE_NAME} and ${LVE_TEMPLATE} do not match"
        echo_log_only "list file : ${list_sorted//$'\n'/ }"
        echo_log_only "lve xml   : ${xml_sorted//$'\n'/ }"
        return 1
    fi
}

# Function    : read_lve_default_opts
# Description : Reads wp_lve_default.conf into LVE_DEFAULT_OPTS (comments and blank lines
#               skipped). Every option must match RE_LVE_DEFAULT_OPT, so nothing else can
#               ever reach the lvectl command line.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
read_lve_default_opts() {
    local line

    LVE_DEFAULT_OPTS=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        # Trim surrounding whitespace.
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" ]] && continue
        if ! check_regex "$line" "$RE_LVE_DEFAULT_OPT"; then
            echo_error "Invalid option in ${LVE_DEFAULT_FILE}: ${line}"
            return 1
        fi
        LVE_DEFAULT_OPTS+=("$line")
    done < "${BUNDLE_DIR}/${LVE_DEFAULT_FILE}"

    if ((${#LVE_DEFAULT_OPTS[@]} == 0)); then
        echo_error "${LVE_DEFAULT_FILE} contains no options"
        return 1
    fi
}

# Function    : prepare_bundle
# Description : Downloads the wp_* files from the files/ folder into a private temp
#               directory, validates them and renders the LVE blocks.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
prepare_bundle() {
    local name

    BUNDLE_DIR=$(mktemp -d "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX") || return 1
    TMP_DIRS+=("$BUNDLE_DIR")

    # fetch_file only accepts plain file names and downloads from TSL3_FILES_URL, so the
    # sub folder is added to that base URL once instead of reimplementing the download.
    TSL3_FILES_URL="${TSL3_FILES_URL}/${FILES_SUBDIR}"

    echo_info "Downloading package files from files/${FILES_SUBDIR}"
    fetch_data_file "$LIST_FILE_NAME" || return 1
    read_package_list || return 1

    if [[ "$PACKAGES_ONLY" != "true" ]]; then
        fetch_data_file "$RESELLER_PKG_FILE" || return 1
    fi
    fetch_data_file "$LVE_TEMPLATE" || return 1
    fetch_data_file "$LVE_DEFAULT_FILE" || return 1
    for name in "${PACKAGE_NAMES[@]}"; do
        fetch_data_file "${USER_PKG_PREFIX}${name}.pkg" || return 1
    done

    validate_bundle_content || return 1
    read_lve_default_opts || return 1

    LVE_BLOCKS_FILE=$(mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX") || return 1
    TMP_FILES+=("$LVE_BLOCKS_FILE")
    # The reseller name is already validated as [a-z0-9], so it is safe in the replacement.
    awk -v token="$RESELLER_TOKEN" -v reseller="$RESELLER_NAME" '
        { while ((i = index($0, token)) > 0) $0 = substr($0, 1, i - 1) reseller substr($0, i + length(token)); print }
    ' "${BUNDLE_DIR}/${LVE_TEMPLATE}" > "$LVE_BLOCKS_FILE" || return 1

    echo_info "Files OK: ${#PACKAGE_NAMES[@]} packages (${PACKAGE_NAMES[*]})"
}

# Function    : confirm_action
# Description : Shows the plan and asks for confirmation unless --yes or --dry-run.
# Arguments   : none
# Returns     : 0 to proceed, 1 to abort
confirm_action() {
    local answer
    local reseller_state="will be created"
    local pkg_state="will be created"

    if is_reseller_account; then
        reseller_state="already exists, kept as is, password unchanged"
    fi
    if [[ -f "${DA_ADMIN_DIR}/packages/${RESELLER_PKG_NAME}.pkg" ]]; then
        pkg_state="exists, replaced if different (backup is kept)"
    fi

    if [[ "$PACKAGES_ONLY" == "true" ]]; then
        echo_info "Mode             : --packages-only (reseller and reseller package are not touched)"
        echo_info "Reseller         : ${RESELLER_NAME} (existing)"
    else
        echo_info "Reseller         : ${RESELLER_NAME} (${reseller_state})"
        echo_info "Reseller package : ${RESELLER_PKG_NAME} (${pkg_state})"
        echo_info "Email            : ${RESELLER_EMAIL}"
        echo_info "Domain           : ${RESELLER_DOMAIN}"
    fi
    echo_info "User packages    : ${PACKAGE_NAMES[*]}"
    echo_info "LVE file         : ${VE_CFG} (backup is kept next to it)"
    echo_warning "Server default LVE limits will be set (affects the whole server): lvectl set default ${LVE_DEFAULT_OPTS[*]}"
    echo_info "Then            : lvectl apply all ; cagefsctl --update-etc"

    if [[ "$ASSUME_YES" == "true" || "$TSL3_DRY_RUN" == "true" ]]; then
        return 0
    fi

    # Read from the terminal so the prompt also works when run via curl | bash.
    if ! { : </dev/tty; } 2>/dev/null; then
        echo_error "No terminal available for confirmation; re-run with --yes"
        return 1
    fi
    read -r -p "Proceed? [y/N]: " answer </dev/tty
    [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# Function    : generate_password
# Description : Generates a random alphanumeric password with upper, lower and digit.
# Arguments   : none
# Returns     : prints the password; 1 if it could not be generated
generate_password() {
    local pw
    local attempt

    for ((attempt = 0; attempt < 20; attempt++)); do
        pw=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c "$PASSWORD_LENGTH")
        if ((${#pw} == PASSWORD_LENGTH)) && [[ "$pw" =~ [A-Z] && "$pw" =~ [a-z] && "$pw" =~ [0-9] ]]; then
            printf '%s' "$pw"
            return 0
        fi
    done
    return 1
}

# Function    : install_file_if_changed
# Description : Installs a file as diradmin:diradmin 600, keeping a timestamped
#               backup when an existing file differs.
# Arguments   : $1 - source file, $2 - destination file
# Returns     : 0 on success, 1 on failure
install_file_if_changed() {
    local src="$1"
    local dest="$2"

    if [[ -f "$dest" ]] && cmp -s "$src" "$dest"; then
        echo_info "Unchanged: ${dest}"
        return 0
    fi

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_info "[DRY-RUN] Would write ${dest}"
        return 0
    fi

    if [[ -f "$dest" ]]; then
        if ! run_or_dry cp -p -- "$dest" "${dest}.tsl3.bak.$(date +%s)"; then
            echo_error "Could not back up ${dest}"
            return 1
        fi
    fi

    if ! run_or_dry install -m 600 -o "$DA_OWNER" -g "$DA_OWNER" -- "$src" "$dest"; then
        echo_error "Could not write ${dest}"
        return 1
    fi
    echo_success "Wrote ${dest}"
}

# Function    : merge_list_file
# Description : Adds names to a DirectAdmin packages.list without dropping existing
#               entries (C-locale sorted, no duplicates, so re-runs never repeat a name).
# Arguments   : $1 - list file, $2.. - names to add
# Returns     : 0 on success, 1 on failure
merge_list_file() {
    local list_file="$1"
    local tmp_list
    shift

    tmp_list=$(mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX") || return 1
    TMP_FILES+=("$tmp_list")
    {
        [[ -f "$list_file" ]] && cat -- "$list_file"
        printf '%s\n' "$@"
    } | LC_ALL=C sort -u > "$tmp_list"
    install_file_if_changed "$tmp_list" "$list_file"
}

# Function    : ensure_pkg_dir
# Description : Creates a package directory owned by diradmin when it is missing.
# Arguments   : $1 - directory
# Returns     : 0 on success, 1 on failure
ensure_pkg_dir() {
    local dir="$1"

    [[ -d "$dir" ]] && return 0
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_info "[DRY-RUN] Would create ${dir}"
        return 0
    fi
    if ! run_or_dry install -d -m 700 -o "$DA_OWNER" -g "$DA_OWNER" -- "$dir"; then
        echo_error "Could not create ${dir}"
        return 1
    fi
}

# Function    : install_reseller_package
# Description : Installs the reseller package "islh" in the admin packages and lists it
#               in the admin packages.list. An existing different file is backed up first.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
install_reseller_package() {
    local pkg_dir="${DA_ADMIN_DIR}/packages"

    ensure_pkg_dir "$pkg_dir" || return 1
    install_file_if_changed "${BUNDLE_DIR}/${RESELLER_PKG_FILE}" "${pkg_dir}/${RESELLER_PKG_NAME}.pkg" || return 1
    merge_list_file "${DA_ADMIN_DIR}/packages.list" "$RESELLER_PKG_NAME"
}

# Function    : check_reseller_conf
# Description : Warns when the reseller does not use the "islh" package, cannot use the
#               server main IP or still has its own DNS enabled. An existing reseller is
#               never modified, so these are only reported.
# Arguments   : none
# Returns     : 0
check_reseller_conf() {
    local conf="${DA_USERS_DIR}/${RESELLER_NAME}/reseller.conf"

    if ! grep -qx "package=${RESELLER_PKG_NAME}" "$conf" 2>/dev/null; then
        echo_warning "Reseller ${RESELLER_NAME} does not use the reseller package ${RESELLER_PKG_NAME} (reseller.conf says otherwise); it was left unchanged"
    fi
    if ! grep -qx 'serverip=ON' "$conf" 2>/dev/null; then
        echo_warning "Reseller ${RESELLER_NAME} is not allowed to use the server IP (serverip is not ON in reseller.conf)"
    fi
    if ! grep -qx 'dns=OFF' "$conf" 2>/dev/null; then
        echo_warning "Reseller ${RESELLER_NAME} has its own DNS enabled (dns is not OFF in reseller.conf)"
    fi
    return 0
}

# Function    : create_reseller
# Description : Creates the reseller from the reseller package "islh" through the local
#               DirectAdmin API and prints the generated password on the terminal only
#               (never logged). An existing reseller is left untouched.
# Arguments   : none
# Returns     : 0 on success or when the reseller already exists, 1 on failure
create_reseller() {
    local api_base
    local response
    local password
    local -a fields

    if is_reseller_account; then
        echo_warning "Reseller '${RESELLER_NAME}' already exists, skipping creation (password and settings unchanged)"
        check_reseller_conf
        return 0
    fi

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_info "[DRY-RUN] Would create reseller ${RESELLER_NAME} <${RESELLER_EMAIL}> on ${RESELLER_DOMAIN} with package ${RESELLER_PKG_NAME}"
        return 0
    fi

    password=$(generate_password) || { echo_error "Failed to generate a password"; return 1; }

    # The URL contains a temporary admin login key, so it is never logged or put on a command line.
    api_base=$(da api-url 2>/dev/null | tail -n 1)
    api_base="${api_base%/}"
    if ! check_regex "$api_base" '^https://[^[:space:]]+$'; then
        echo_error "Could not get a valid API URL from 'da api-url'"
        return 1
    fi

    echo_info "Creating reseller ${RESELLER_NAME} with package ${RESELLER_PKG_NAME}"

    # All limits come from the reseller package, nothing is hardcoded here.
    fields=(
        action create
        add Submit
        username "$RESELLER_NAME"
        email "$RESELLER_EMAIL"
        passwd "$password"
        passwd2 "$password"
        domain "$RESELLER_DOMAIN"
        notify no
        ip shared
        package "$RESELLER_PKG_NAME"
    )

    # The config goes through stdin so the password and key stay out of ps. -k is only
    # for the local self-signed panel certificate.
    response=$(
        {
            printf 'url = "%s/CMD_API_ACCOUNT_RESELLER"\n' "$api_base"
            printf 'data-urlencode = "%s=%s"\n' "${fields[@]}"
        } | curl -K - -fsS -k --connect-timeout 10 --max-time 60
    )

    if [[ ! "$response" =~ (^|\&)error=0(\&|$) ]]; then
        echo_error "DirectAdmin API failed to create the reseller: ${response:-no response}"
        return 1
    fi

    if ! is_reseller_account; then
        echo_error "API reported success but ${RESELLER_NAME} is not a reseller in ${DA_USERS_DIR}"
        return 1
    fi

    check_reseller_conf
    echo_success "Reseller ${RESELLER_NAME} created"
    echo_no_log "Reseller login : ${RESELLER_NAME}"
    echo_no_log "Reseller pass  : ${password}   (shown once, not logged)"
    password=""
    return 0
}

# Function    : write_packages
# Description : Installs the user package files under the reseller and merges their names
#               into the reseller packages.list.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
write_packages() {
    local reseller_dir="${DA_USERS_DIR}/${RESELLER_NAME}"
    local pkg_dir="${reseller_dir}/packages"
    local name

    if [[ "$TSL3_DRY_RUN" != "true" && ! -d "$reseller_dir" ]]; then
        echo_error "Reseller directory not found: ${reseller_dir}"
        return 1
    fi

    ensure_pkg_dir "$pkg_dir" || return 1

    for name in "${PACKAGE_NAMES[@]}"; do
        install_file_if_changed "${BUNDLE_DIR}/${USER_PKG_PREFIX}${name}.pkg" "${pkg_dir}/${name}.pkg" || return 1
    done

    merge_list_file "${reseller_dir}/packages.list" "${PACKAGE_NAMES[@]}"
}

# Function    : validate_ve_cfg
# Description : Structural sanity check of a candidate ve.cfg.
# Arguments   : $1 - candidate file
# Returns     : 0 if valid, 1 otherwise
validate_ve_cfg() {
    local file="$1"
    local name
    local count
    local opened
    local closed

    if (($(grep -c '</lveconfig>' "$file") != 1)); then
        echo_error "Candidate ve.cfg must contain exactly one </lveconfig>"
        return 1
    fi

    opened=$(grep -Ec '<package[[:space:]]' "$file")
    closed=$(grep -c '</package>' "$file")
    if ((opened != closed)); then
        echo_error "Candidate ve.cfg has unbalanced <package> tags (${opened} open, ${closed} closed)"
        return 1
    fi

    for name in "${PACKAGE_NAMES[@]}"; do
        count=$(grep -c "<package id=\"${name}\" reseller=\"${RESELLER_NAME}\">" "$file")
        if ((count != 1)); then
            echo_error "Candidate ve.cfg has ${count} entries for ${name}/${RESELLER_NAME}, expected 1"
            return 1
        fi
    done
}

# Function    : install_ve_cfg
# Description : Backs up ve.cfg and replaces it with the candidate, keeping owner and mode.
# Arguments   : $1 - candidate file
# Returns     : 0 on success, 1 on failure
install_ve_cfg() {
    local new_cfg="$1"
    local backup
    local mode
    local owner
    local group

    backup="${VE_CFG}.tsl3.bak.$(date +%s)"
    mode=$(stat -c '%a' "$VE_CFG") || return 1
    owner=$(stat -c '%u' "$VE_CFG") || return 1
    group=$(stat -c '%g' "$VE_CFG") || return 1

    if ! run_or_dry cp -p -- "$VE_CFG" "$backup"; then
        echo_error "Could not back up ${VE_CFG}"
        return 1
    fi
    echo_info "Backup: ${backup}"

    if ! run_or_dry install -m "$mode" -o "$owner" -g "$group" -- "$new_cfg" "$VE_CFG"; then
        echo_error "Could not write ${VE_CFG} (backup: ${backup})"
        return 1
    fi
    echo_success "Updated ${VE_CFG}"
}

# Function    : update_ve_cfg
# Description : Replaces this reseller's package blocks in ve.cfg (with a backup). The
#               limits are applied later by apply_lve_limits.
#               Blocks of other resellers and the <lve> sections are never touched.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
update_ve_cfg() {
    local new_cfg
    local ids

    new_cfg=$(mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX") || return 1
    TMP_FILES+=("$new_cfg")
    ids=" ${PACKAGE_NAMES[*]} "

    # Drop this reseller's existing blocks for our package ids (any attribute order),
    # then insert the fresh blocks right before the closing root tag. This makes
    # re-runs idempotent: a block is never duplicated.
    if ! awk -v reseller="$RESELLER_NAME" -v ids="$ids" -v blocks="$LVE_BLOCKS_FILE" '
        skip { if ($0 ~ /<\/package>/) skip = 0; next }
        /<package[[:space:]]/ {
            id = ""; rs = ""
            if (match($0, /id="[^"]*"/))       id = substr($0, RSTART + 4, RLENGTH - 5)
            if (match($0, /reseller="[^"]*"/)) rs = substr($0, RSTART + 10, RLENGTH - 11)
            if (rs == reseller && index(ids, " " id " ") > 0) {
                if ($0 !~ /<\/package>/ && $0 !~ /\/>[[:space:]]*$/) skip = 1
                next
            }
        }
        /<\/lveconfig>/ {
            while ((getline line < blocks) > 0) print line
            close(blocks)
        }
        { print }
    ' "$VE_CFG" > "$new_cfg"; then
        echo_error "Failed to build the new ${VE_CFG}"
        return 1
    fi

    validate_ve_cfg "$new_cfg" || return 1

    if cmp -s "$VE_CFG" "$new_cfg"; then
        echo_info "Unchanged: ${VE_CFG}"
    elif [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_info "[DRY-RUN] Would update ${VE_CFG} with ${#PACKAGE_NAMES[@]} package blocks for ${RESELLER_NAME}"
    else
        install_ve_cfg "$new_cfg" || return 1
    fi
}

# Function    : set_default_limits
# Description : Sets the server default LVE limits with "lvectl set default" using the
#               options of wp_lve_default.conf. The command sets absolute values, so a
#               re-run writes the same values again. ve.cfg is always backed up first.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
set_default_limits() {
    local backup

    echo_info "Setting default LVE limits: ${LVE_DEFAULT_OPTS[*]}"
    if [[ "$TSL3_DRY_RUN" != "true" ]]; then
        # update_ve_cfg keeps its own backup only when it changed the file, so a run that
        # only changes the defaults still needs one here.
        backup="${VE_CFG}.tsl3.bak.defaults.$(date +%s)"
        if ! cp -p -- "$VE_CFG" "$backup"; then
            echo_error "Could not back up ${VE_CFG}"
            return 1
        fi
        echo_info "Backup: ${backup}"
    fi

    if ! run_or_dry lvectl set default "${LVE_DEFAULT_OPTS[@]}"; then
        echo_error "'lvectl set default' failed"
        return 1
    fi
    echo_success "Default LVE limits set"
}

# Function    : apply_lve_limits
# Description : Applies all LVE limits and refreshes /etc inside CageFS:
#               "lvectl apply all" then "cagefsctl --update-etc".
# Arguments   : none
# Returns     : 0 on success, 1 on failure
apply_lve_limits() {
    echo_info "Applying LVE limits"
    if ! run_or_dry lvectl apply all; then
        echo_error "'lvectl apply all' failed"
        return 1
    fi
    echo_success "LVE limits applied"

    echo_info "Updating /etc inside CageFS"
    if ! run_or_dry cagefsctl --update-etc; then
        echo_error "'cagefsctl --update-etc' failed"
        return 1
    fi
    echo_success "CageFS /etc updated"
}

# Function    : main
# Description : Entry point.
# Arguments   : $@ - command line arguments
# Returns     : exit status of the workflow
main() {
    local rc=0

    parse_args "$@"
    echo_info "Starting ${TSL3_SCRIPT_NAME} v${SCRIPT_VERSION}"
    validate_inputs
    check_prerequisites
    check_name_collision || exit "$TSL3_EXIT_ERROR"

    # Remove temp files on interrupt; the loader's EXIT trap is left untouched.
    trap 'cleanup_tmp; exit 130' INT TERM

    # Download and validate every file before anything on the server is changed.
    if ! prepare_bundle; then
        cleanup_tmp
        exit "$TSL3_EXIT_ERROR"
    fi

    if ! confirm_action; then
        cleanup_tmp
        echo_warning "Aborted, nothing was changed"
        exit "$TSL3_EXIT_ERROR"
    fi

    if [[ "$PACKAGES_ONLY" == "true" ]]; then
        write_packages && update_ve_cfg && set_default_limits && apply_lve_limits || rc=$TSL3_EXIT_ERROR
    else
        install_reseller_package && create_reseller && write_packages && update_ve_cfg \
            && set_default_limits && apply_lve_limits || rc=$TSL3_EXIT_ERROR
    fi
    cleanup_tmp

    if ((rc != 0)); then
        echo_error "Finished with errors, check the log: ${LOG_FILE}"
        exit "$rc"
    fi

    # MySQL Governor is a separate CloudLinux component, so it is not set here.
    echo_warning "MySQL Governor limits (cpu 400%, io 1.86G/s) are NOT applied by this script; set them with dbctl and check with 'dbctl list'"
    echo_success "Done for reseller ${RESELLER_NAME}"
    exit "$TSL3_EXIT_OK"
}

main "$@"
