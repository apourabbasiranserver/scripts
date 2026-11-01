#!/usr/bin/env bash
# ==========================================================
# Script      : install_redis_cpanel.sh
# Description : Installs the Redis-compatible server (Valkey on AlmaLinux 10,
#               Redis otherwise) and the phpredis extension for every
#               installed CloudLinux alt-php version on a cPanel server.
#               Safe to run repeatedly (idempotent).
# Team        : Tech Support L3
# Author      : sh.rahimpour
# Version     : 1.0.0
# Usage       : install_redis_cpanel.sh [-v] [--dry-run] [-y|--yes]
#               install_redis_cpanel.sh -h | --help | -V | --version
# Options     : -h, --help     Show this help
#               -V, --version  Show version
#               -v, --verbose  Enable trace output
#               --dry-run      Only log the actions, change nothing
#               -y, --yes      Do not ask for confirmation
# Requires    : root, cPanel, CloudLinux alt-php (/opt/alt/phpXX), dnf, systemctl, rpm
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

# Set this to the script filename without the .sh suffix.
TSL3_SCRIPT_NAME="install_redis_cpanel"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# -------------- CONSTANTS --------------
SCRIPT_VERSION="1.0.0"
ALT_PHP_ROOT="/opt/alt"
REDIS_PORT="6379"
# Packages are tried in this order; on AlmaLinux 10 "redis" is replaced by valkey.
SERVER_PKGS=(valkey redis)
BUILD_PKGS=(gcc make autoconf)

# -------------- STATE --------------
ASSUME_YES="false"
VERBOSE="false"
SERVICE_NAME=""
CLI_BIN=""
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
  ${SCRIPT_NAME}.sh [-v] [--dry-run] [-y|--yes]
  ${SCRIPT_NAME}.sh -h | --help | -V | --version

Options:
  -h, --help     Show this help
  -V, --version  Show version
  -v, --verbose  Enable trace output
  --dry-run      Only log the actions, change nothing
  -y, --yes      Do not ask for confirmation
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
# Description : Verifies privileges, panel, OS and required binaries.
# Arguments   : none
# Returns     : 0, or exits with the proper code
check_environment() {
    local bin

    if ! require_root; then
        exit "$TSL3_EXIT_PERMISSION"
    fi

    for bin in dnf systemctl rpm; do
        if ! check_binary "$bin"; then
            echo_error "Required binary not found: ${bin}"
            exit "$TSL3_EXIT_DEPENDENCY"
        fi
    done

    if ! is_cpanel; then
        echo_error "cPanel was not detected on this server."
        exit "$TSL3_EXIT_ERROR"
    fi
    if ! is_cloudlinux; then
        echo_warning "OS is not CloudLinux (detected: $(get_os_distro)); alt-php paths may not exist."
    fi

    echo_info "OS: $(get_os_distro) $(check_os_version), web server: $(get_web_server), CageFS: $(is_cagefs_enabled && echo enabled || echo disabled)"
}

# Function    : discover_php_dirs
# Description : Finds every installed alt-php version under /opt/alt.
# Arguments   : none
# Returns     : 0 if at least one version was found, 1 otherwise
discover_php_dirs() {
    local php_bin dir name

    for php_bin in "${ALT_PHP_ROOT}"/php[0-9][0-9]/usr/bin/php; do
        [[ -x "$php_bin" ]] || continue
        dir="${php_bin%/usr/bin/php}"
        name="${dir##*/}"
        check_regex "$name" '^php[0-9]{2}$' || continue
        PHP_DIRS+=("$dir")
    done

    if [[ ${#PHP_DIRS[@]} -eq 0 ]]; then
        echo_error "No alt-php versions found under ${ALT_PHP_ROOT}."
        return 1
    fi
    echo_info "Detected alt-php versions: ${PHP_DIRS[*]##*/}"
    return 0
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
    if ! { read -r -p "Install server and phpredis on ${#PHP_DIRS[@]} PHP version(s)? [y/N] " answer </dev/tty; } 2>/dev/null; then
        echo_error "No terminal available for confirmation; rerun with --yes."
        return 1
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
            echo_info "Server package already installed: ${pkg}"
            return 0
        fi
    done

    for pkg in "${SERVER_PKGS[@]}"; do
        echo_info "Trying to install package: ${pkg}"
        if run_or_dry dnf -y install "$pkg"; then
            echo_success "Installed package: ${pkg}"
            return 0
        fi
        echo_warning "Package install failed: ${pkg}"
    done

    echo_error "Could not install any of: ${SERVER_PKGS[*]}"
    return 1
}

# Function    : start_service
# Description : Detects the service unit, enables it and checks it answers PING.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
start_service() {
    local unit cli i

    for unit in valkey redis; do
        if systemctl list-unit-files "${unit}.service" --no-legend 2>/dev/null | grep -q .; then
            SERVICE_NAME="$unit"
            break
        fi
    done

    if [[ -z "$SERVICE_NAME" ]]; then
        if [[ "$TSL3_DRY_RUN" == "true" ]]; then
            SERVICE_NAME="valkey"
            echo_notice "[DRY-RUN] Service unit not present yet; assuming ${SERVICE_NAME}."
        else
            echo_error "No valkey/redis systemd unit found after installation."
            return 1
        fi
    fi

    if ! run_or_dry systemctl enable --now "$SERVICE_NAME"; then
        echo_error "Failed to enable and start ${SERVICE_NAME}."
        return 1
    fi
    [[ "$TSL3_DRY_RUN" == "true" ]] && return 0

    for cli in valkey-cli redis-cli; do
        if check_binary "$cli"; then
            CLI_BIN="$cli"
            break
        fi
    done
    if [[ -z "$CLI_BIN" ]]; then
        echo_warning "No valkey-cli/redis-cli found; skipping PING check."
        return 0
    fi

    # The service may need a moment to open its socket after start.
    for i in 1 2 3 4 5; do
        if [[ "$("$CLI_BIN" -p "$REDIS_PORT" ping 2>/dev/null)" == "PONG" ]]; then
            echo_success "${SERVICE_NAME} is up and answers PONG."
            return 0
        fi
        trace "PING attempt ${i} failed"
        sleep 1
    done
    echo_error "${SERVICE_NAME} did not answer PING on port ${REDIS_PORT}."
    return 1
}

# Function    : check_exposure
# Description : Warns when the server listens on a non-loopback address and
#               reminds that the instance is shared and unauthenticated.
# Arguments   : none
# Returns     : 0
check_exposure() {
    local listeners=""

    [[ "$TSL3_DRY_RUN" == "true" ]] && return 0
    if check_binary ss; then
        listeners=$(ss -ntlH "sport = :${REDIS_PORT}" 2>/dev/null)
        if grep -Eq '(^|[[:space:]])(0\.0\.0\.0|\*|\[::\]):'"${REDIS_PORT}" <<< "$listeners"; then
            echo_warning "Port ${REDIS_PORT} is listening on a non-loopback address. Restrict bind or firewall it."
        fi
    fi
    echo_notice "Default instance has no password and is reachable by all local accounts; cache data is not isolated between customers."
}

# Function    : ensure_build_tools
# Description : Installs compiler tools needed by pecl when missing.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
ensure_build_tools() {
    local pkg
    local missing=()

    for pkg in "${BUILD_PKGS[@]}"; do
        rpm -q "$pkg" >/dev/null 2>&1 || missing+=("$pkg")
    done
    if [[ ${#missing[@]} -eq 0 ]]; then
        return 0
    fi
    echo_info "Installing build tools: ${missing[*]}"
    run_or_dry dnf -y install "${missing[@]}"
}

# Function    : build_extension
# Description : Builds redis.so with pecl for one alt-php version if it is missing.
# Arguments   : $1 - alt-php directory (for example /opt/alt/php82)
# Returns     : 0 on success, 1 on failure
build_extension() {
    local dir="$1"
    local name="${dir##*/}"
    local php="${dir}/usr/bin/php"
    local pecl="${dir}/usr/bin/pecl"
    local phpize="${dir}/usr/bin/phpize"
    local ext_dir out rc

    ext_dir=$("$php" -r 'echo ini_get("extension_dir");' 2>/dev/null)
    if [[ -z "$ext_dir" ]]; then
        echo_error "[${name}] cannot determine extension_dir."
        return 1
    fi
    if [[ -f "${ext_dir}/redis.so" ]]; then
        trace "[${name}] redis.so already present in ${ext_dir}"
        return 0
    fi

    if [[ ! -x "$pecl" ]]; then
        echo_error "[${name}] pecl not found at ${pecl}."
        return 1
    fi
    if [[ ! -x "$phpize" ]]; then
        echo_info "[${name}] phpize missing, installing alt-${name}-devel"
        if ! run_or_dry dnf -y install "alt-${name}-devel"; then
            echo_error "[${name}] failed to install alt-${name}-devel."
            return 1
        fi
    fi

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] [${name}] pecl install redis"
        return 0
    fi

    echo_info "[${name}] building phpredis with pecl (this can take a few minutes)"
    # Answer every optional-feature prompt with its default.
    out=$(yes '' | "$pecl" install redis 2>&1)
    rc=$?
    echo_log_only "[${name}] pecl output: ${out}"
    if [[ $rc -ne 0 || ! -f "${ext_dir}/redis.so" ]]; then
        echo_error "[${name}] pecl install failed (rc=${rc}); see the log for details."
        return 1
    fi
    return 0
}

# Function    : enable_extension
# Description : Adds extension=redis.so to the global php.ini of one version, once.
# Arguments   : $1 - alt-php directory
# Returns     : 0 on success, 1 on failure
enable_extension() {
    local dir="$1"
    local name="${dir##*/}"
    local ini="${dir}/etc/php.ini"
    local backup="${ini}.tsl3bak_${RUN_TIME}"

    if [[ ! -f "$ini" ]]; then
        echo_error "[${name}] php.ini not found: ${ini}"
        return 1
    fi
    if grep -Eq '^[[:space:]]*extension[[:space:]]*=[[:space:]]*"?redis(\.so)?"?' "$ini"; then
        trace "[${name}] extension already enabled in php.ini"
        return 0
    fi

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] [${name}] append extension=redis.so to ${ini}"
        return 0
    fi

    if ! cp -p "$ini" "$backup"; then
        echo_error "[${name}] cannot back up php.ini."
        return 1
    fi
    # Make sure the last line is terminated, otherwise the append would corrupt it.
    if [[ -n "$(tail -c1 "$ini")" ]]; then
        printf '\n' >> "$ini" || return 1
    fi
    if ! printf '%s\n' 'extension=redis.so' >> "$ini"; then
        echo_error "[${name}] cannot write to ${ini}"
        return 1
    fi
    echo_info "[${name}] enabled redis extension (backup: ${backup})"
    return 0
}

# Function    : process_php_version
# Description : Builds and enables phpredis for one alt-php version and verifies it.
# Arguments   : $1 - alt-php directory
# Returns     : 0 on success, 1 on failure
process_php_version() {
    local dir="$1"
    local name="${dir##*/}"
    local php="${dir}/usr/bin/php"

    echo_info "[${name}] processing"
    if "$php" -m 2>/dev/null | grep -qix 'redis'; then
        echo_info "[${name}] redis extension already loaded, nothing to do"
        return 0
    fi

    build_extension "$dir" || return 1
    enable_extension "$dir" || return 1
    CHANGED_COUNT=$(( CHANGED_COUNT + 1 ))

    [[ "$TSL3_DRY_RUN" == "true" ]] && return 0
    if ! "$php" --ri redis >/dev/null 2>&1; then
        echo_error "[${name}] extension is not loaded after enabling."
        return 1
    fi
    echo_success "[${name}] redis extension is loaded"
    return 0
}

# Function    : refresh_cagefs
# Description : Pushes php.ini changes into CageFS when it is enabled.
# Arguments   : none
# Returns     : 0
refresh_cagefs() {
    if [[ $CHANGED_COUNT -eq 0 ]]; then
        return 0
    fi
    if is_cagefs_enabled; then
        echo_info "Refreshing CageFS"
        run_or_dry cagefsctl --update-etc || echo_warning "cagefsctl --update-etc failed"
    fi
    echo_notice "Running lsphp processes load the extension when they respawn; no forced restart was done."
}

# Function    : main
# Description : Entry point.
# Arguments   : "$@" - command line
# Returns     : exit status of the run
main() {
    local dir

    parse_args "$@"
    echo_info "Script version: ${SCRIPT_VERSION}"
    [[ "$TSL3_DRY_RUN" == "true" ]] && echo_notice "Dry-run mode: no changes will be made."

    check_environment
    discover_php_dirs || exit "$TSL3_EXIT_DEPENDENCY"
    confirm_run || { echo_warning "Aborted by user."; exit "$TSL3_EXIT_OK"; }

    install_server || exit "$TSL3_EXIT_ERROR"
    start_service || exit "$TSL3_EXIT_ERROR"
    check_exposure
    ensure_build_tools || { echo_error "Build tools could not be installed."; exit "$TSL3_EXIT_DEPENDENCY"; }

    for dir in "${PHP_DIRS[@]}"; do
        if ! process_php_version "$dir"; then
            FAILED_VERSIONS+=("${dir##*/}")
        fi
    done

    refresh_cagefs

    if [[ ${#FAILED_VERSIONS[@]} -gt 0 ]]; then
        echo_error "Failed versions: ${FAILED_VERSIONS[*]}"
        exit "$TSL3_EXIT_ERROR"
    fi
    echo_success "Done. Log file: ${LOG_FILE}"
    exit "$TSL3_EXIT_OK"
}

main "$@"