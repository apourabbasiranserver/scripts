#!/usr/bin/env bash
# ==========================================================
# Script      : setup_linux_packages.sh
# Description : Creates a DirectAdmin reseller on a Linux (CloudLinux)
#               shared hosting server with a generated password, then
#               installs the user packages and CloudLinux LVE limits for
#               that reseller from linux_packages.zip (files/ folder).
# Team        : Tech Support L3
# Author      : sh.rahimpour
# Version     : 2.1.0
# Usage       : setup_linux_packages.sh [OPTIONS] <reseller>
# Options     : <reseller>      Reseller username (lowercase letters and digits,
#                               4-8 chars, must start with a letter)
#               --domain NAME   Override the reseller domain
#                               (default: <reseller>.<short hostname>.com)
#               --reseller-package NAME
#                               Create the reseller from an existing DirectAdmin
#                               reseller package instead of the built-in limits
#               -n, --dry-run   Show what would be done, change nothing
#               -y, --yes       Do not ask for confirmation
#               -h, --help      Show this help
#               -V, --version   Show the script version
# Requires    : root, DirectAdmin (da binary), CloudLinux (lvectl),
#               curl, unzip, awk, install, mktemp, getent
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : linux_packages.zip
#                 packages/<Name>.pkg   DirectAdmin user packages
#                 lve_packages.xml      LVE <package> blocks, reseller="@RESELLER@"
# ==========================================================

# Set this to the script filename without the .sh suffix.
TSL3_SCRIPT_NAME="setup_linux_packages"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

SCRIPT_VERSION="2.1.0"

readonly DA_ROOT="/usr/local/directadmin"
readonly DA_USERS_DIR="${DA_ROOT}/data/users"
readonly DA_OWNER="diradmin"
readonly VE_CFG="/etc/container/ve.cfg"
readonly RESELLER_EMAIL="syslog@log.iranserver.com"
readonly DOMAIN_SUFFIX="com"
readonly PASSWORD_LENGTH=20
readonly BUNDLE_NAME="linux_packages.zip"
readonly LVE_TEMPLATE="lve_packages.xml"
readonly RESELLER_TOKEN="@RESELLER@"

# Allowed zip entries, one pattern for each kind of file the bundle may contain.
readonly RE_BUNDLE_ENTRY='^(packages/|packages/[A-Za-z0-9_-]+\.pkg|lve_packages\.xml)$'
# One "key=value" line of a DirectAdmin .pkg file.
readonly RE_PKG_LINE='^[a-z_]+=[A-Za-z0-9_.-]*$'
# One line of the LVE template: only the elements ve.cfg needs, nothing else.
readonly RE_LVE_LINE='^[[:space:]]*(<package id="[A-Za-z0-9_-]+" reseller="@RESELLER@">|</package>|<(cpu|io|pmem|nproc|iops|mem|vmem|ncpu) limit="[0-9]+%?"/>|<other maxentryprocs="[0-9]+"/>)?[[:space:]]*$'

RESELLER_NAME=""
RESELLER_DOMAIN=""
DOMAIN_OVERRIDE=""
RESELLER_PACKAGE=""
ASSUME_YES="false"
BUNDLE_DIR=""
LVE_BLOCKS_FILE=""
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
  --reseller-package NAME
                  Create the reseller from an existing DirectAdmin
                  reseller package instead of the built-in limits
  -n, --dry-run   Show what would be done, change nothing
  -y, --yes       Do not ask for confirmation
  -h, --help      Show this help
  -V, --version   Show the script version

Package data comes from files/${BUNDLE_NAME} in the TSL3 repository.

Example:
  ${TSL3_SCRIPT_NAME}.sh islh492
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
            --reseller-package)
                if (($# < 2)); then
                    echo_error "Option --reseller-package requires a value"
                    exit "$TSL3_EXIT_USAGE"
                fi
                RESELLER_PACKAGE="$2"
                shift
                ;;
            --reseller-package=*)
                RESELLER_PACKAGE="${1#--reseller-package=}"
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

    if [[ -n "$RESELLER_PACKAGE" ]] && ! check_regex "$RESELLER_PACKAGE" '^[A-Za-z0-9_-]{1,32}$'; then
        echo_error "Invalid reseller package name '${RESELLER_PACKAGE}'"
        exit "$TSL3_EXIT_USAGE"
    fi

    if ! check_regex "$RESELLER_EMAIL" '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'; then
        echo_error "Invalid reseller email '${RESELLER_EMAIL}'"
        exit "$TSL3_EXIT_USAGE"
    fi
}

# Function    : check_prerequisites
# Description : Verifies privileges, panel, CloudLinux, binaries and files.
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

    for bin in da lvectl curl unzip awk install mktemp getent cmp; do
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

    if [[ ! -d "$DA_USERS_DIR" ]]; then
        echo_error "DirectAdmin users directory not found: ${DA_USERS_DIR}"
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
# Arguments   : none
# Returns     : 0 if usable, 1 if the name is taken by another account
check_name_collision() {
    if is_reseller_account; then
        return 0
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

# Function    : validate_bundle_entries
# Description : Rejects a zip with unexpected paths (traversal, absolute paths, extra files).
# Arguments   : $1 - zip file
# Returns     : 0 if every entry is allowed, 1 otherwise
validate_bundle_entries() {
    local zip_file="$1"
    local listing
    local entry
    local has_pkg=0
    local has_template=0

    if ! listing=$(unzip -Z1 -- "$zip_file" 2>/dev/null) || [[ -z "$listing" ]]; then
        echo_error "${BUNDLE_NAME} is not a valid zip file"
        return 1
    fi

    while IFS= read -r entry; do
        if [[ "$entry" == *..* ]] || ! check_regex "$entry" "$RE_BUNDLE_ENTRY"; then
            echo_error "Unexpected entry in ${BUNDLE_NAME}: ${entry}"
            return 1
        fi
        [[ "$entry" == packages/*.pkg ]] && has_pkg=1
        [[ "$entry" == "$LVE_TEMPLATE" ]] && has_template=1
    done <<< "$listing"

    if ((has_pkg == 0 || has_template == 0)); then
        echo_error "${BUNDLE_NAME} must contain packages/*.pkg and ${LVE_TEMPLATE}"
        return 1
    fi
}

# Function    : validate_bundle_content
# Description : Validates every extracted .pkg line and every LVE template line, and
#               checks that both describe the same set of packages.
# Arguments   : none
# Returns     : 0 if valid, 1 otherwise
validate_bundle_content() {
    local file
    local line
    local name
    local pkg_sorted
    local xml_sorted
    local template="${BUNDLE_DIR}/${LVE_TEMPLATE}"

    PACKAGE_NAMES=()
    for file in "${BUNDLE_DIR}"/packages/*.pkg; do
        name="${file##*/}"
        name="${name%.pkg}"
        PACKAGE_NAMES+=("$name")
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ -z "$line" ]] && continue
            if ! check_regex "$line" "$RE_PKG_LINE"; then
                echo_error "Invalid line in packages/${name}.pkg: ${line}"
                return 1
            fi
        done < "$file"
    done

    while IFS= read -r line || [[ -n "$line" ]]; do
        if ! check_regex "$line" "$RE_LVE_LINE"; then
            echo_error "Invalid line in ${LVE_TEMPLATE} (reseller must be ${RESELLER_TOKEN}): ${line}"
            return 1
        fi
    done < "$template"

    pkg_sorted=$(printf '%s\n' "${PACKAGE_NAMES[@]}" | LC_ALL=C sort)
    xml_sorted=$(grep -o '<package id="[A-Za-z0-9_-]*"' "$template" | cut -d'"' -f2 | LC_ALL=C sort)
    if [[ "$pkg_sorted" != "$xml_sorted" ]]; then
        echo_error "Packages in packages/*.pkg and ${LVE_TEMPLATE} do not match"
        echo_log_only "pkg files : ${pkg_sorted//$'\n'/ }"
        echo_log_only "lve xml   : ${xml_sorted//$'\n'/ }"
        return 1
    fi
}

# Function    : prepare_bundle
# Description : Downloads linux_packages.zip from the files/ folder, extracts it into a
#               private temp directory, validates it and renders the LVE blocks.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
prepare_bundle() {
    local zip_file

    zip_file=$(mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX") || return 1
    TMP_FILES+=("$zip_file")
    BUNDLE_DIR=$(mktemp -d "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX") || return 1
    TMP_DIRS+=("$BUNDLE_DIR")

    echo_info "Downloading ${BUNDLE_NAME} from the files/ folder"
    # No checksum on purpose: the zip is data only (never executed) and is validated
    # strictly below, which keeps it editable without touching this script.
    if ! fetch_file "$BUNDLE_NAME" "$zip_file"; then
        echo_error "Could not download ${BUNDLE_NAME}"
        return 1
    fi

    validate_bundle_entries "$zip_file" || return 1

    if ! unzip -q -o -- "$zip_file" -d "$BUNDLE_DIR"; then
        echo_error "Could not extract ${BUNDLE_NAME}"
        return 1
    fi

    # A symlink inside the bundle could redirect later writes.
    if [[ -n "$(find "$BUNDLE_DIR" -type l -print -quit)" ]]; then
        echo_error "${BUNDLE_NAME} contains a symbolic link"
        return 1
    fi

    validate_bundle_content || return 1

    LVE_BLOCKS_FILE=$(mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX") || return 1
    TMP_FILES+=("$LVE_BLOCKS_FILE")
    # The reseller name is already validated as [a-z0-9], so it is safe in the replacement.
    awk -v token="$RESELLER_TOKEN" -v reseller="$RESELLER_NAME" '
        { while ((i = index($0, token)) > 0) $0 = substr($0, 1, i - 1) reseller substr($0, i + length(token)); print }
    ' "${BUNDLE_DIR}/${LVE_TEMPLATE}" > "$LVE_BLOCKS_FILE" || return 1

    echo_info "Bundle OK: ${#PACKAGE_NAMES[@]} packages (${PACKAGE_NAMES[*]})"
}

# Function    : confirm_action
# Description : Shows the plan and asks for confirmation unless --yes or --dry-run.
# Arguments   : none
# Returns     : 0 to proceed, 1 to abort
confirm_action() {
    local answer
    local reseller_state="will be created"

    if is_reseller_account; then
        reseller_state="already exists, kept as is, password unchanged"
    fi

    echo_info "Reseller : ${RESELLER_NAME} (${reseller_state})"
    echo_info "Email    : ${RESELLER_EMAIL}"
    echo_info "Domain   : ${RESELLER_DOMAIN}"
    echo_info "Packages : ${PACKAGE_NAMES[*]}"
    echo_info "LVE file : ${VE_CFG} (backup is kept next to it)"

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

# Function    : check_reseller_conf
# Description : Warns when the reseller cannot use the server's main IP or still has its
#               own DNS enabled; DirectAdmin then cannot create sites or nameservers.
# Arguments   : none
# Returns     : 0
check_reseller_conf() {
    local conf="${DA_USERS_DIR}/${RESELLER_NAME}/reseller.conf"

    if ! grep -qx 'serverip=ON' "$conf" 2>/dev/null; then
        echo_warning "Reseller ${RESELLER_NAME} is not allowed to use the server IP (serverip is not ON in reseller.conf)"
    fi
    if ! grep -qx 'dns=OFF' "$conf" 2>/dev/null; then
        echo_warning "Reseller ${RESELLER_NAME} has its own DNS enabled (dns is not OFF in reseller.conf)"
    fi
    return 0
}

# Function    : create_reseller
# Description : Creates the reseller through the local DirectAdmin API and prints
#               the generated password on the terminal only (never logged).
# Arguments   : none
# Returns     : 0 on success or when the reseller already exists, 1 on failure
create_reseller() {
    local api_base
    local response
    local password
    local -a fields

    if is_reseller_account; then
        echo_warning "Reseller '${RESELLER_NAME}' already exists, skipping creation (password unchanged)"
        check_reseller_conf
        return 0
    fi

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_info "[DRY-RUN] Would create reseller ${RESELLER_NAME} <${RESELLER_EMAIL}> on ${RESELLER_DOMAIN}"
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

    echo_info "Creating reseller ${RESELLER_NAME}"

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
    )
    if [[ -n "$RESELLER_PACKAGE" ]]; then
        fields+=(package "$RESELLER_PACKAGE")
    else
        # dns OFF: the reseller uses the server nameservers, so it needs no IPs of its own.
        # serverip ON: it may use the server main IP for its users.
        fields+=(
            dns OFF
            serverip ON
            ubandwidth ON
            uquota ON
            uvdomains ON
            unsubdomains ON
            unemails ON
            unemailf ON
            unemailml ON
            unemailr ON
            umysql ON
            udomainptr ON
            uftp ON
            unusers ON
            oversell ON
            php ON
            ssl ON
            dnscontrol ON
        )
    fi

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

# Function    : write_packages
# Description : Installs the bundle's package files and writes packages.list for the reseller.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
write_packages() {
    local reseller_dir="${DA_USERS_DIR}/${RESELLER_NAME}"
    local pkg_dir="${reseller_dir}/packages"
    local list_file="${reseller_dir}/packages.list"
    local name
    local tmp_list

    if [[ "$TSL3_DRY_RUN" != "true" && ! -d "$reseller_dir" ]]; then
        echo_error "Reseller directory not found: ${reseller_dir}"
        return 1
    fi

    if [[ ! -d "$pkg_dir" ]]; then
        if [[ "$TSL3_DRY_RUN" == "true" ]]; then
            echo_info "[DRY-RUN] Would create ${pkg_dir}"
        elif ! run_or_dry install -d -m 700 -o "$DA_OWNER" -g "$DA_OWNER" -- "$pkg_dir"; then
            echo_error "Could not create ${pkg_dir}"
            return 1
        fi
    fi

    for name in "${PACKAGE_NAMES[@]}"; do
        install_file_if_changed "${BUNDLE_DIR}/packages/${name}.pkg" "${pkg_dir}/${name}.pkg" || return 1
    done

    # Merge with any existing list, then sort in C locale like DirectAdmin does.
    tmp_list=$(mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX") || return 1
    TMP_FILES+=("$tmp_list")
    {
        [[ -f "$list_file" ]] && cat -- "$list_file"
        printf '%s\n' "${PACKAGE_NAMES[@]}"
    } | LC_ALL=C sort -u > "$tmp_list"
    install_file_if_changed "$tmp_list" "$list_file" || return 1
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
# Description : Replaces this reseller's package blocks in ve.cfg and applies the limits.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
update_ve_cfg() {
    local new_cfg
    local ids

    new_cfg=$(mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX") || return 1
    TMP_FILES+=("$new_cfg")
    ids=" ${PACKAGE_NAMES[*]} "

    # Drop this reseller's existing blocks for our package ids (any attribute order),
    # then insert the fresh blocks right before the closing root tag.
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
        echo_info "[DRY-RUN] Would run: lvectl apply all"
        return 0
    else
        install_ve_cfg "$new_cfg" || return 1
    fi

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_info "[DRY-RUN] Would run: lvectl apply all"
        return 0
    fi

    echo_info "Applying LVE limits"
    if ! run_or_dry lvectl apply all; then
        echo_error "'lvectl apply all' failed"
        return 1
    fi
    echo_success "LVE limits applied for ${RESELLER_NAME} packages"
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

    # Download and validate the bundle before anything on the server is changed.
    if ! prepare_bundle; then
        cleanup_tmp
        exit "$TSL3_EXIT_ERROR"
    fi

    if ! confirm_action; then
        cleanup_tmp
        echo_warning "Aborted, nothing was changed"
        exit "$TSL3_EXIT_ERROR"
    fi

    create_reseller && write_packages && update_ve_cfg || rc=$TSL3_EXIT_ERROR
    cleanup_tmp

    if ((rc != 0)); then
        echo_error "Finished with errors, check the log: ${LOG_FILE}"
        exit "$rc"
    fi
    echo_success "Done for reseller ${RESELLER_NAME}"
    exit "$TSL3_EXIT_OK"
}

main "$@"