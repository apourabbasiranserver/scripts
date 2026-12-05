#!/usr/bin/env bash

# Set this to the script filename without the .sh suffix.
TSL3_SCRIPT_NAME="install_cmc_cpanel"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : install_cmc_cpanel.sh
# Description : Installs ConfigServer ModSecurity Control (CMC) on cPanel
#               from a pinned, SHA-256-verified archive and restarts cpsrvd.
#               Does not install the ModSecurity engine or a ruleset.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.0.0
# Usage       : install_cmc_cpanel.sh [--dry-run] [-y|--yes]
#               install_cmc_cpanel.sh -h|--help|-V|--version
# Options     : -h, --help     Show usage and installer side effects
#               -V, --version  Show version
#               --dry-run      Log planned actions without downloading CMC or changing services
#               -y, --yes      Confirm installation and service restarts
# Requires    : root, Linux with cPanel, curl, tar, gzip, file, sha256sum,
#               mktemp, rm, cmp, sh, mkdir, chmod, cp, cat, cut, sed, flock,
#               cPanel Perl, register_appconfig, restartsrv_cpsrvd, restartsrv_httpd
# Exit codes  : 0 OK, 1 error/cancelled, 2 usage, 3 dependency, 4 permission
# Files       : external CMC archive (pinned upstream URL below)
# Notes       : Upstream may wrap existing modsec.conf files in IfModule and restart
#               Apache. Existing CMC files may be overwritten; no rollback is provided.
# ==========================================================

SCRIPT_VERSION="1.0.0"
# Update the commit and digest together only after reviewing the new archive.
CMC_COMMIT="2923c43f8f8790b1fcdd6b1a4fe269f78044f3e5"
CMC_URL="https://raw.githubusercontent.com/centminmod/configserver-scripts/${CMC_COMMIT}/cmc.tgz"
CMC_SHA256="69566976c4522ff1d0884b8087ddedf259384f397852833f11b52f9b3433f12c"
CMC_DEST="/usr/local/cpanel/whostmgr/docroot/cgi/configserver"
ASSUME_YES="false"
WORK_DIR=""
CMC_LOCK_FD=""

# Function    : resolve_cpanel_binary
# Description : Finds a cPanel binary in its known locations using command -v.
#               Logs the resolved path for debugging.
# Arguments   : $1 - binary name (e.g. restartsrv_cpsrvd)
# Returns     : 0 and prints path on success, 1 if not found
resolve_cpanel_binary() {
    local name="$1" path=""
    # Try the name directly first (handles aliases and PATH entries).
    path=$(command -v "$name" 2>/dev/null) && [[ -x "$path" ]] && echo "$path" && return 0
    # Try known cPanel locations in order of preference.
    for path in \
        "/usr/local/cpanel/bin/$name" \
        "/scripts/$name" \
        "/usr/local/cpanel/scripts/$name" \
        "/usr/cpanel/bin/$name"; do
        [[ -x "$path" ]] && echo "$path" && return 0
    done
    return 1
}

# Function    : usage
# Description : Prints usage, options and upstream installer side effects.
# Arguments   : none
# Returns     : 0
usage() {
    echo_message "${SCRIPT_NAME} ${SCRIPT_VERSION} - Tech Support L3

Usage:
  ${SCRIPT_NAME}.sh [--dry-run] [-y|--yes]
  ${SCRIPT_NAME}.sh -h|--help|-V|--version

Options:
  -h, --help     Show this help
  -V, --version  Show version
  --dry-run      Only log the plan; do not download CMC, install or restart services
  -y, --yes      Skip interactive confirmation (required without a terminal)

Installs CMC only, not the ModSecurity engine or a ruleset.
The upstream installer may wrap existing modsec.conf files in IfModule and restart
Apache. Existing CMC files may be overwritten. cpsrvd is restarted after installation.
No rollback is provided. Review existing CMC settings and take backups before use.
Uses a private TSL3 temporary directory; existing /usr/src/cmc paths are not touched.
Dry-run still loads the standard loader, which creates logs and may report the run."
}

# Function    : parse_args
# Description : Parses supported flags and rejects unexpected input.
# Arguments   : $@ - command line arguments
# Returns     : 0, or exits with usage code
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help) TSL3_SKIP_REPORT=true; usage; exit "$TSL3_EXIT_OK" ;;
            -V|--version)
                TSL3_SKIP_REPORT=true
                echo_message "${SCRIPT_NAME} ${SCRIPT_VERSION}"
                exit "$TSL3_EXIT_OK"
                ;;
            --dry-run) TSL3_DRY_RUN=true ;;
            -y|--yes) ASSUME_YES=true ;;
            *) echo_error "Unknown argument: $1"; usage; exit "$TSL3_EXIT_USAGE" ;;
        esac
        shift
    done
    if [[ "$TSL3_DRY_RUN" != "true" && "$TSL3_DRY_RUN" != "false" ]]; then
        echo_error "TSL3_DRY_RUN must be true or false."
        exit "$TSL3_EXIT_USAGE"
    fi
}

# Function    : check_environment
# Description : Uses loader checks for privileges, panel and required commands.
# Arguments   : none
# Returns     : 0, or exits with the appropriate standard code
check_environment() {
    local binary cpanel_version="" resolved=""

    require_root || exit "$TSL3_EXIT_PERMISSION"
    if ! is_cpanel; then
        echo_error "cPanel was not detected on this server."
        exit "$TSL3_EXIT_DEPENDENCY"
    fi

    # Check standard system binaries.
    for binary in curl tar gzip file sha256sum mktemp rm cmp sh mkdir chmod cp cat cut sed flock \
        /scripts/restartsrv_httpd; do
        if ! check_binary "$binary"; then
            echo_error "Required binary not found: ${binary}"
            exit "$TSL3_EXIT_DEPENDENCY"
        fi
    done

    # Check cPanel Perl (required by cmcwrap.pl).
    if ! check_binary /usr/local/cpanel/3rdparty/bin/perl; then
        echo_error "Required binary not found: /usr/local/cpanel/3rdparty/bin/perl"
        exit "$TSL3_EXIT_DEPENDENCY"
    fi

    # Resolve and verify cPanel-specific binaries.
    for binary in register_appconfig restartsrv_cpsrvd; do
        if ! resolved=$(resolve_cpanel_binary "$binary"); then
            echo_error "Required cPanel binary not found: ${binary}"
            exit "$TSL3_EXIT_DEPENDENCY"
        fi
        echo_info "Resolved ${binary}: ${resolved}"
    done

    if [[ ! -s /usr/local/cpanel/version ]]; then
        echo_error "The cPanel version file is missing or empty."
        exit "$TSL3_EXIT_DEPENDENCY"
    fi
    if ! { IFS= read -r cpanel_version </usr/local/cpanel/version || [[ -n "$cpanel_version" ]]; } \
        || ! check_regex "$cpanel_version" '^[0-9]+(\.[0-9]+){2,3}$'; then
        echo_error "The cPanel version file has an unexpected format."
        exit "$TSL3_EXIT_DEPENDENCY"
    fi
    echo_info "OS: $(get_os_distro) $(check_os_version); panel: $(get_control_panel)"
}

# Function    : confirm_run
# Description : Obtains confirmation from the terminal, never from piped script input.
# Arguments   : none
# Returns     : 0 when confirmed, 1 on refusal or no terminal
confirm_run() {
    local answer=""
    [[ "$ASSUME_YES" == "true" || "$TSL3_DRY_RUN" == "true" ]] && return 0
    echo_warning "CMC files may be overwritten; upstream may change modsec.conf wrappers and restart Apache."
    echo_warning "cpsrvd will be restarted. There is no automatic rollback."
    echo_notice "Install CMC on this server? Enter y to continue [y/N]."
    if ! { read -r answer </dev/tty; } 2>/dev/null; then
        echo_error "No terminal available; rerun with --yes after reviewing the warnings."
        return 1
    fi
    if [[ "$answer" != "y" && "$answer" != "Y" ]]; then
        echo_warning "Installation cancelled."
        return 1
    fi
}

# Function    : run_logged
# Description : Captures command diagnostics in the loader log and preserves failures.
# Arguments   : $@ - command and individual arguments, never a command string
# Returns     : exit status of the command
run_logged() {
    local code=0 line
    "$@" >"${WORK_DIR}/command.log" 2>&1 || code=$?
    while IFS= read -r line || [[ -n "$line" ]]; do
        echo_log_only "$line"
    done <"${WORK_DIR}/command.log"
    if [[ "$code" -ne 0 ]]; then
        echo_error "Command failed: $1 (exit ${code}); see ${LOG_FILE}."
    fi
    return "$code"
}

# Function    : cleanup
# Description : Removes only this run's validated private directory.
# Arguments   : none
# Returns     : 0 on success, 1 if cleanup fails or the path is unsafe
cleanup() {
    [[ -z "$WORK_DIR" ]] && return 0
    # mktemp creates exactly six random suffix characters; reject any other path.
    case "$WORK_DIR" in
        "${TSL3_TMP_DIR}/${SCRIPT_NAME}."??????)
            if ! run_or_dry rm -rf -- "$WORK_DIR"; then
                echo_error "Cannot remove temporary directory: ${WORK_DIR}"
                return 1
            fi
            ;;
        *) echo_error "Refusing cleanup of unexpected path: ${WORK_DIR}"; return 1 ;;
    esac
    return 0
}

# Function    : finish
# Description : Chains cleanup with the loader EXIT behavior and preserves failure status.
# Arguments   : $1 - original script exit status
# Returns     : exits with the original error, or 1 for cleanup failure
finish() {
    local code="$1"
    if ! cleanup && [[ "$code" -eq 0 ]]; then
        code="$TSL3_EXIT_ERROR"
    fi
    # Release the lock before the loader starts its best-effort reporting subprocesses.
    if [[ -n "$CMC_LOCK_FD" ]]; then
        if ! { exec {CMC_LOCK_FD}<&-; }; then
            echo_error "Cannot close the installation lock descriptor."
            [[ "$code" -eq 0 ]] && code="$TSL3_EXIT_ERROR"
        fi
    fi
    log_end "$code"
    exit "$code"
}

# Function    : install_cmc
# Description : Downloads and verifies the pinned archive, installs CMC and restarts cpsrvd.
# Arguments   : none
# Returns     : 0 on success, 1 on any failed operation
install_cmc() {
    local digest relative register_bin="" restart_bin=""

    # Resolve cPanel binary paths at runtime.
    if ! register_bin=$(resolve_cpanel_binary register_appconfig); then
        echo_error "Cannot resolve register_appconfig path."
        return 1
    fi
    if ! restart_bin=$(resolve_cpanel_binary restartsrv_cpsrvd); then
        echo_error "Cannot resolve restartsrv_cpsrvd path."
        return 1
    fi
    echo_info "Using register_appconfig: ${register_bin}"
    echo_info "Using restartsrv_cpsrvd: ${restart_bin}"

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] Create a private temporary directory and lock installation."
        run_or_dry curl -fsS --connect-timeout 10 --max-time 120 -o '<private-temp>/cmc.tgz' "$CMC_URL"
        echo_notice "[DRY-RUN] Verify SHA-256 ${CMC_SHA256}, check archive and extract into the private directory."
        echo_notice "[DRY-RUN] Run upstream from its cmc directory; it may wrap modsec.conf and restart Apache."
        run_or_dry sh '<private-temp>/cmc/install.sh'
        echo_notice "[DRY-RUN] Verify installed CMC files and register the WHM application."
        run_or_dry "$register_bin" "${CMC_DEST}/cmc/cmc.conf"
        run_or_dry "$restart_bin"
        run_or_dry rm -rf -- '<private-temp>'
        return 0
    fi

    # Lock the shared parent directory without leaving a predictable lock file.
    if ! { exec {CMC_LOCK_FD}<"$TSL3_TMP_DIR"; } || ! flock -n "$CMC_LOCK_FD"; then
        echo_error "Cannot acquire installation lock; another CMC installation may be running."
        return 1
    fi
    if ! WORK_DIR=$(mktemp -d "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX"); then
        echo_error "Cannot create a private temporary directory."
        return 1
    fi
    echo_info "Downloading the pinned CMC archive."
    run_logged curl -fsS --connect-timeout 10 --max-time 120 -o "${WORK_DIR}/cmc.tgz" "$CMC_URL" || return 1
    if ! digest=$(sha256sum "${WORK_DIR}/cmc.tgz"); then
        echo_error "Cannot calculate the archive SHA-256."
        return 1
    fi
    if [[ "${digest%% *}" != "$CMC_SHA256" ]]; then
        echo_error "CMC archive checksum mismatch; refusing extraction or execution."
        return 1
    fi
    echo_info "Archive SHA-256 verified."
    run_logged file "${WORK_DIR}/cmc.tgz" || return 1
    run_logged tar -tzf "${WORK_DIR}/cmc.tgz" || return 1
    run_or_dry run_logged tar -xzf "${WORK_DIR}/cmc.tgz" -C "$WORK_DIR" --no-same-owner || return 1
    if [[ ! -f "${WORK_DIR}/cmc/install.sh" || -L "${WORK_DIR}/cmc/install.sh" ]]; then
        echo_error "The verified archive does not contain a regular cmc/install.sh."
        return 1
    fi

    echo_warning "Running upstream CMC installer; CMC settings may be overwritten and Apache may restart."
    # A subshell supplies the required working directory without changing the caller's directory.
    if ! (cd "${WORK_DIR}/cmc" && run_or_dry run_logged sh install.sh </dev/null); then
        echo_error "CMC installation failed; inspect the log and server state before retrying."
        return 1
    fi
    # Upstream does not propagate every internal error; verify its essential installed artifacts.
    for relative in cmc.cgi cmc/cmcversion.txt cmc/cmc.conf cmc/upgrade.sh; do
        case "$relative" in
            cmc.cgi) digest="${WORK_DIR}/cmc/cmc.cgi" ;;
            *) digest="${WORK_DIR}/cmc/${relative#cmc/}" ;;
        esac
        if ! cmp -s -- "$digest" "${CMC_DEST}/${relative}"; then
            echo_error "Installed CMC file verification failed: ${relative}"
            return 1
        fi
    done
    if [[ ! -x "${CMC_DEST}/cmc.cgi" ]]; then
        echo_error "The installed CMC CGI is not executable."
        return 1
    fi
    # Re-register explicitly because the upstream script can mask registration failures.
    run_or_dry run_logged "$register_bin" "${CMC_DEST}/cmc/cmc.conf" || return 1
    echo_info "Restarting the cPanel control-panel service (cpsrvd)."
    run_or_dry run_logged "$restart_bin" || return 1
    echo_success "CMC installation completed successfully."
}

# Function    : main
# Description : Validates inputs and runs the confirmed installation or dry-run plan.
# Arguments   : $@ - command line arguments
# Returns     : exits with a standard TSL3 exit code
main() {
    trap 'finish "$?"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    echo_info "Script version: ${SCRIPT_VERSION}"
    parse_args "$@"
    check_environment
    confirm_run || exit "$TSL3_EXIT_ERROR"
    install_cmc || exit "$TSL3_EXIT_ERROR"
    [[ "$TSL3_DRY_RUN" == "true" ]] && echo_notice "Dry-run completed; CMC was not installed."
    exit "$TSL3_EXIT_OK"
}

main "$@"
