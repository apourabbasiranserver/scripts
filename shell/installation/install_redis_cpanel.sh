#!/usr/bin/env bash

# Set this to the script filename without the .sh suffix.
# shellcheck disable=SC2034
TSL3_SCRIPT_NAME="install_redis_cpanel"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : install_redis_cpanel.sh
# Description : Installs Valkey/Redis and enables the packaged phpredis
#               extension for CloudLinux alt-php versions on cPanel using
#               PHP Selector. Safe to run repeatedly.
# Team        : Tech Support L3
# Author      : sh.rahimpour
# Version     : 1.1.0
# Usage       : install_redis_cpanel.sh [-v] [--dry-run] [-y] [-u USER]
#               install_redis_cpanel.sh -h | --help | -V | --version
# Options     : -h, --help        Show this help
#               -V, --version     Show version
#               -v, --verbose     Enable trace output
#               --dry-run         Only log the actions, change nothing
#               -y, --yes         Do not ask for confirmation
#               -u, --user USER   Verify extension loading as this account
# Requires    : root, cPanel, CloudLinux alt-php and PHP Selector
#               (selectorctl), dnf, systemctl, rpm, su
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

# -------------- CONSTANTS --------------
SCRIPT_VERSION="1.1.0"
ALT_PHP_ROOT="/opt/alt"
REDIS_PORT="6379"
# Packages are tried in this order; on AlmaLinux 10 "redis" is replaced by valkey.
SERVER_PKGS=(valkey redis)

# -------------- STATE --------------
ASSUME_YES="false"
VERBOSE="false"
VERIFY_USER=""
SERVICE_NAME=""
PHP_DIRS=()
CHANGED_COUNT=0
FAILED_VERSIONS=()

# Function    : usage
# Description : Prints usage and options.
# Arguments   : none
# Returns     : 0
usage() {
    cat <<EOF
${SCRIPT_NAME} ${SCRIPT_VERSION} - Tech Support L3

Usage:
  ${SCRIPT_NAME}.sh [-v] [--dry-run] [-y] [-u USER]
  ${SCRIPT_NAME}.sh -h | --help | -V | --version

Options:
  -h, --help        Show this help
  -V, --version     Show version
  -v, --verbose     Enable trace output
  --dry-run         Only log the actions, change nothing
  -y, --yes         Do not ask for confirmation
  -u, --user USER   Verify extension loading as this account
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

# Function    : parse_args
# Description : Parses and validates command line options.
# Arguments   : "$@" - command line
# Returns     : 0, or exits with the usage code
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)    usage; exit "$TSL3_EXIT_OK" ;;
            -V|--version) echo "${SCRIPT_NAME} ${SCRIPT_VERSION}"; exit "$TSL3_EXIT_OK" ;;
            -v|--verbose) VERBOSE="true" ;;
            --dry-run)    TSL3_DRY_RUN="true" ;;
            -y|--yes)     ASSUME_YES="true" ;;
            -u|--user)
                if [[ $# -lt 2 ]] || ! check_regex "$2" '^[a-z_][a-z0-9_-]{0,63}$'; then
                    echo_error "Option $1 needs a valid username."
                    exit "$TSL3_EXIT_USAGE"
                fi
                VERIFY_USER="$2"
                shift
                ;;
            *)
                echo_error "Unknown option: $1"
                usage
                exit "$TSL3_EXIT_USAGE"
                ;;
        esac
        shift
    done
}

# Function    : check_environment
# Description : Verifies privileges, panel and required binaries.
# Arguments   : none
# Returns     : 0, or exits with the proper code
check_environment() {
    local bin

    require_root || exit "$TSL3_EXIT_PERMISSION"

    for bin in dnf systemctl rpm su selectorctl; do
        if ! check_binary "$bin"; then
            echo_error "Required binary not found: ${bin}"
            exit "$TSL3_EXIT_DEPENDENCY"
        fi
    done

    if ! is_cpanel; then
        echo_error "cPanel was not detected on this server."
        exit "$TSL3_EXIT_ERROR"
    fi
    if [[ -n "$VERIFY_USER" ]] && ! id "$VERIFY_USER" >/dev/null 2>&1; then
        echo_error "User does not exist: ${VERIFY_USER}"
        exit "$TSL3_EXIT_USAGE"
    fi
    echo_info "OS: $(get_os_distro) $(check_os_version), web server: $(get_web_server)"
}

# Function    : discover_php_dirs
# Description : Finds every installed alt-php version.
# Arguments   : none
# Returns     : 0 if at least one version was found, 1 otherwise
discover_php_dirs() {
    local php_bin dir

    for php_bin in "${ALT_PHP_ROOT}"/php[0-9][0-9]/usr/bin/php; do
        [[ -x "$php_bin" ]] || continue
        dir="${php_bin%/usr/bin/php}"
        PHP_DIRS+=("$dir")
    done

    if [[ ${#PHP_DIRS[@]} -eq 0 ]]; then
        echo_error "No alt-php versions found under ${ALT_PHP_ROOT}."
        return 1
    fi
    echo_info "Detected alt-php versions: ${PHP_DIRS[*]##*/}"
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
    echo_warning "phpredis will be enabled for ALL users on ${#PHP_DIRS[@]} alt-php version(s)."
    if ! { read -r -p "Continue? [y/N] " answer </dev/tty; } 2>/dev/null; then
        echo_error "No terminal available for confirmation; rerun with --yes."
        exit "$TSL3_EXIT_USAGE"
    fi
    [[ "$answer" =~ ^[Yy]$ ]]
}

# Function    : install_server
# Description : Installs the Redis-compatible server package if missing.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
install_server() {
    local pkg

    for pkg in "${SERVER_PKGS[@]}"; do
        if rpm -q "$pkg" >/dev/null 2>&1; then
            SERVICE_NAME="$pkg"
            echo_info "Server package already installed: ${pkg}"
            return 0
        fi
    done

    for pkg in "${SERVER_PKGS[@]}"; do
        if run_or_dry dnf -y install "$pkg"; then
            SERVICE_NAME="$pkg"
            return 0
        fi
        echo_warning "Package install failed: ${pkg}"
    done

    echo_error "Could not install any of: ${SERVER_PKGS[*]}"
    return 1
}

# Function    : start_service
# Description : Enables the service and checks that it answers PING.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
start_service() {
    local cli="${SERVICE_NAME}-cli"
    local attempt

    if ! run_or_dry systemctl enable --now "$SERVICE_NAME"; then
        echo_error "Failed to enable and start ${SERVICE_NAME}."
        return 1
    fi
    [[ "$TSL3_DRY_RUN" == "true" ]] && return 0

    if ! check_binary "$cli"; then
        echo_error "Client binary not found: ${cli}"
        return 1
    fi
    # The service may need a moment to open its socket after start.
    for attempt in 1 2 3 4 5; do
        if [[ "$("$cli" -p "$REDIS_PORT" ping 2>/dev/null)" == "PONG" ]]; then
            echo_success "${SERVICE_NAME} is up and answers PONG."
            return 0
        fi
        trace "PING attempt ${attempt} failed"
        sleep 1
    done
    echo_error "${SERVICE_NAME} did not answer PING on port ${REDIS_PORT}."
    return 1
}

# Function    : check_exposure
# Description : Warns about network exposure and the shared instance.
# Arguments   : none
# Returns     : 0
check_exposure() {
    local listeners=""

    [[ "$TSL3_DRY_RUN" == "true" ]] && return 0
    if check_binary ss; then
        listeners=$(ss -ntlH "sport = :${REDIS_PORT}" 2>/dev/null)
        # Matches wildcard listen addresses only.
        if grep -Eq '(^|[[:space:]])(0\.0\.0\.0|\*|\[::\]):'"${REDIS_PORT}" <<< "$listeners"; then
            echo_warning "Port ${REDIS_PORT} is listening on all addresses. Restrict bind or firewall it."
        fi
    fi
    echo_warning "A passwordless shared instance lets any local account read or flush other users' cache."
}

# Function    : install_packages
# Description : Installs the packaged extensions for one alt-php version.
# Arguments   : $1 - version name (for example php82)
# Returns     : 0 on success, 1 on failure
install_packages() {
    local name="$1"
    local pkg
    local missing=()

    for pkg in "alt-${name}-pecl-ext" "alt-${name}-pecl-redis"; do
        rpm -q "$pkg" >/dev/null 2>&1 || missing+=("$pkg")
    done
    [[ ${#missing[@]} -eq 0 ]] && return 0

    if ! run_or_dry dnf -y install "${missing[@]}"; then
        echo_error "[${name}] package install failed: ${missing[*]}"
        return 1
    fi
    CHANGED_COUNT=$(( CHANGED_COUNT + 1 ))
}

# Function    : edit_ini
# Description : Backs up an ini file and applies one sed expression if the
#               detection pattern matches.
# Arguments   : $1 - file, $2 - extended regex to detect, $3 - sed expression
# Returns     : 0 on success or nothing to do, 1 on failure
edit_ini() {
    local file="$1"
    local pattern="$2"
    local expr="$3"
    local backup="${file}.tsl3bak_${RUN_TIME}"

    [[ -f "$file" ]] || return 0
    grep -Eq "$pattern" "$file" || return 0

    if ! run_or_dry cp -p "$file" "$backup"; then
        echo_error "Cannot back up ${file}"
        return 1
    fi
    if ! run_or_dry sed -i -E "$expr" "$file"; then
        echo_error "Cannot edit ${file}"
        return 1
    fi
    CHANGED_COUNT=$(( CHANGED_COUNT + 1 ))
    [[ "$TSL3_DRY_RUN" == "true" ]] || echo_info "Updated ${file} (backup: ${backup})"
}

# Function    : fix_ini_files
# Description : Removes the manual redis line added by version 1.0.0 and
#               uncomments redis in the PHP Selector module definition.
# Arguments   : $1 - alt-php directory
# Returns     : 0 on success, 1 on failure
fix_ini_files() {
    local dir="$1"
    # A manual line in php.ini loads redis before igbinary and msgpack.
    local manual='^[[:space:]]*extension[[:space:]]*=[[:space:]]*"?redis(\.so)?"?[[:space:]]*$'
    local commented='^[[:space:]]*;[[:space:]]*extension[[:space:]]*=[[:space:]]*redis\.so'

    edit_ini "${dir}/etc/php.ini" "$manual" "/${manual}/d" || return 1
    edit_ini "${dir}/etc/php.d.all/redis.ini" "$commented" \
        's/^[[:space:]]*;[[:space:]]*(extension[[:space:]]*=[[:space:]]*redis\.so)/\1/'
}

# Function    : module_list
# Description : Prints the required modules in load order for one version.
# Arguments   : $1 - alt-php directory
# Returns     : prints a comma separated list, 1 if extension_dir is unknown
module_list() {
    local dir="$1"
    local ext_dir module list=""

    ext_dir=$("${dir}/usr/bin/php" -n -r 'echo PHP_EXTENSION_DIR;' 2>/dev/null)
    [[ -n "$ext_dir" ]] || ext_dir="${dir}/usr/lib64/php/modules"
    [[ -d "$ext_dir" ]] || return 1

    # json is a separate module only on some older PHP builds.
    for module in json msgpack igbinary redis; do
        [[ -f "${ext_dir}/${module}.so" ]] && list+="${list:+,}${module}"
    done
    echo "$list"
}

# Function    : test_load_chain
# Description : Loads the modules in an isolated PHP process.
# Arguments   : $1 - alt-php directory, $2 - comma separated module list
# Returns     : 0 if redis loads, 1 otherwise
test_load_chain() {
    local dir="$1"
    local name="${dir##*/}"
    local module out ext_dir
    local modules=()
    local args=()

    ext_dir="${dir}/usr/lib64/php/modules"
    IFS=',' read -r -a modules <<< "$2"
    for module in "${modules[@]}"; do
        args+=(-d "extension=${module}.so")
    done

    if ! out=$("${dir}/usr/bin/php" -n -d display_startup_errors=1 \
        -d "extension_dir=${ext_dir}" "${args[@]}" --ri redis 2>&1); then
        echo_error "[${name}] module chain cannot load: ${out}"
        return 1
    fi
    trace "[${name}] module chain loads correctly"
}

# Function    : enable_selector
# Description : Enables the modules globally and for all existing users.
# Arguments   : $1 - version name, $2 - comma separated module list
# Returns     : 0 on success, 1 on failure
enable_selector() {
    local name="$1"
    local list="$2"
    local number="${name#php}"
    local version="${number:0:1}.${number:1:1}"
    local out

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        run_or_dry selectorctl "--enable-extensions=${list}" "--version=${version}"
        run_or_dry selectorctl "--enable-user-extensions=${list}" "--version=${version}" --for-all-users
        return 0
    fi

    if ! out=$(selectorctl "--enable-extensions=${list}" "--version=${version}" 2>&1); then
        echo_error "[${name}] cannot set global default modules: ${out}"
        return 1
    fi
    if ! out=$(selectorctl "--enable-user-extensions=${list}" "--version=${version}" --for-all-users 2>&1); then
        echo_error "[${name}] cannot enable modules for users: ${out}"
        return 1
    fi
    CHANGED_COUNT=$(( CHANGED_COUNT + 1 ))
    echo_info "[${name}] enabled via PHP Selector: ${list}"
}

# Function    : process_php_version
# Description : Installs, repairs and enables phpredis for one version.
# Arguments   : $1 - alt-php directory
# Returns     : 0 on success, 1 on failure
process_php_version() {
    local dir="$1"
    local name="${dir##*/}"
    local list

    echo_info "[${name}] processing"
    install_packages "$name" || return 1
    fix_ini_files "$dir" || return 1

    if ! list=$(module_list "$dir"); then
        echo_error "[${name}] extension directory not found."
        return 1
    fi
    if [[ ",${list}," != *",redis,"* ]]; then
        if [[ "$TSL3_DRY_RUN" == "true" ]]; then
            echo_notice "[${name}] redis.so not installed yet; skipping further simulation."
            return 0
        fi
        echo_error "[${name}] redis.so is missing after package install."
        return 1
    fi
    if [[ "$TSL3_DRY_RUN" != "true" ]]; then
        test_load_chain "$dir" "$list" || return 1
    fi
    enable_selector "$name" "$list"
}

# Function    : rebuild_cagefs
# Description : Regenerates per-user alt-php ini files when CageFS is enabled.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
rebuild_cagefs() {
    [[ $CHANGED_COUNT -eq 0 ]] && return 0
    is_cagefs_enabled || return 0
    echo_info "Rebuilding alt-php ini files in CageFS"
    if ! run_or_dry cagefsctl --rebuild-alt-php-ini; then
        echo_error "cagefsctl --rebuild-alt-php-ini failed."
        return 1
    fi
}

# Function    : verify_user
# Description : Checks that redis loads for the given account on each version.
# Arguments   : none
# Returns     : 0 if all versions load, 1 otherwise
verify_user() {
    local dir name out
    local failed=0

    [[ "$TSL3_DRY_RUN" == "true" ]] && return 0
    if [[ -z "$VERIFY_USER" ]]; then
        echo_warning "Runtime load was not verified as a user. Use --user USER to verify."
        return 0
    fi

    for dir in "${PHP_DIRS[@]}"; do
        name="${dir##*/}"
        # The path comes from the fixed glob above, so it is safe inside -c.
        if out=$(su -s /bin/bash - "$VERIFY_USER" -c \
            "${dir}/usr/bin/php -d display_startup_errors=1 --ri redis" 2>&1) \
            && grep -q 'Redis Support => enabled' <<< "$out"; then
            echo_success "[${name}] redis loads for ${VERIFY_USER}"
        else
            echo_error "[${name}] redis does not load for ${VERIFY_USER}"
            echo_log_only "[${name}] output: ${out}"
            failed=1
        fi
    done
    return "$failed"
}

# Function    : main
# Description : Entry point.
# Arguments   : "$@" - command line
# Returns     : exits with the status of the run
main() {
    local dir
    local status="$TSL3_EXIT_OK"

    parse_args "$@"
    echo_info "Script version: ${SCRIPT_VERSION}"
    [[ "$TSL3_DRY_RUN" == "true" ]] && echo_notice "Dry-run mode: no changes will be made."

    check_environment
    discover_php_dirs || exit "$TSL3_EXIT_DEPENDENCY"
    confirm_run || { echo_warning "Aborted by user."; exit "$TSL3_EXIT_OK"; }

    install_server || exit "$TSL3_EXIT_ERROR"
    start_service || exit "$TSL3_EXIT_ERROR"
    check_exposure

    for dir in "${PHP_DIRS[@]}"; do
        process_php_version "$dir" || FAILED_VERSIONS+=("${dir##*/}")
    done

    rebuild_cagefs || status="$TSL3_EXIT_ERROR"
    verify_user || status="$TSL3_EXIT_ERROR"

    if [[ ${#FAILED_VERSIONS[@]} -gt 0 ]]; then
        echo_error "Failed versions: ${FAILED_VERSIONS[*]}"
        status="$TSL3_EXIT_ERROR"
    fi
    if [[ "$status" == "$TSL3_EXIT_OK" ]]; then
        echo_success "Done. Log file: ${LOG_FILE}"
    fi
    exit "$status"
}

main "$@"