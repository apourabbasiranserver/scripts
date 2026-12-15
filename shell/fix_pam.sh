#!/usr/bin/env bash


TSL3_SCRIPT_NAME="fix_pam"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : fix_pam.sh
# Description : Comments out the '-session optional pam_systemd.so' line
#               in every file under /etc/pam.d, and binds systemd-logind
#               to dbus-broker via a systemd drop-in (then daemon-reload
#               and restart of systemd-logind).
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.1.0
# Usage       : fix_pam.sh [--dry-run] [-h|--help] [-V|--version]
# Options     : --dry-run       Show which files would change without editing them
#               -h, --help      Show usage
#               -V, --version   Show script version
# Requires    : root, grep, sed, systemctl
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : /etc/systemd/system/systemd-logind.service.d/20-bind-dbus.conf
# ==========================================================

SCRIPT_VERSION="1.1.0"

PAM_DIR="/etc/pam.d"
# Matches an active (not commented) "-session optional pam_systemd.so" line.
PAM_LINE_REGEX='^-session[[:space:]]\+optional[[:space:]]\+pam_systemd.so'

DROPIN_DIR="/etc/systemd/system/systemd-logind.service.d"
DROPIN_FILE="${DROPIN_DIR}/20-bind-dbus.conf"
DROPIN_CONTENT='[Unit]
BindsTo=dbus-broker.service
After=dbus-broker.service'

# Function    : print_help
# Description : Prints usage information.
# Arguments   : None
# Returns     : Exits with status 0
print_help() {
    cat <<EOF
${SCRIPT_NAME} ${SCRIPT_VERSION}

Usage:
  ${SCRIPT_NAME}.sh [options]

Options:
  --dry-run          Show which files would change without editing them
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

# Function    : write_dropin
# Description : Writes the logind drop-in content to DROPIN_FILE.
# Arguments   : None
# Returns     : 0 on success, non-zero on write failure
write_dropin() {
    printf '%s\n' "$DROPIN_CONTENT" > "$DROPIN_FILE"
}

# Function    : fix_logind_dropin
# Description : Makes systemd-logind bound to dbus-broker through a systemd drop-in,
#               and reloads systemd. Skipped when the drop-in is already in place.
# Arguments   : None
# Returns     : 0 on success or when nothing to do, 1 on error
fix_logind_dropin() {
    if [[ -f "$DROPIN_FILE" ]] && [[ "$(cat "$DROPIN_FILE")" == "$DROPIN_CONTENT" ]]; then
        echo_info "logind drop-in already in place: ${DROPIN_FILE}"
        return 0
    fi

    echo_info "Creating logind drop-in: ${DROPIN_FILE}"
    run_or_dry mkdir -p "$DROPIN_DIR" || return 1
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] write ${DROPIN_FILE}"
    else
        write_dropin || return 1
    fi
    run_or_dry systemctl daemon-reload || return 1
    echo_success "logind drop-in created and systemd reloaded"
    return 0
}

# Function    : restart_logind
# Description : Restarts systemd-logind.service.
# Arguments   : None
# Returns     : 0 on success, 1 on error
restart_logind() {
    echo_info "Restarting systemd-logind.service"
    run_or_dry systemctl restart systemd-logind.service || return 1
    echo_success "systemd-logind.service restarted"
    return 0
}

# Function    : main
# Description : Comments out the active pam_systemd session line in /etc/pam.d
#               binds systemd-logind to dbus-broker, and always restarts
#               systemd-logind at the end.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    local file bin
    local files=()
    local updated=0

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"

    require_root || return "$TSL3_EXIT_PERMISSION"
    for bin in grep sed systemctl; do
        if ! check_binary "$bin"; then
            echo_error "Required dependency not found: ${bin}"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
    done
    if [[ ! -d "$PAM_DIR" ]]; then
        echo_error "PAM directory not found: ${PAM_DIR}"
        return "$TSL3_EXIT_ERROR"
    fi

    # NUL-separated list so file names with spaces are handled safely.
    # (read -d '' instead of mapfile -d, which needs bash >= 4.4.)
    while IFS= read -r -d '' file; do
        files+=("$file")
    done < <(grep -lirZ -- "pam_systemd.so" "$PAM_DIR" 2>/dev/null)
    echo_log_only "Files mentioning pam_systemd.so: ${#files[@]}"

    for file in "${files[@]}"; do
        if grep -q "$PAM_LINE_REGEX" "$file"; then
            echo_info "Updating: ${file}"
            # '#&' prefixes the whole matched text with '#', commenting the line out.
            if ! run_or_dry sed -i "s/${PAM_LINE_REGEX}/#&/" "$file"; then
                echo_error "Failed to update ${file}"
                return "$TSL3_EXIT_ERROR"
            fi
            updated=$((updated + 1))
        fi
    done

    if [[ "$updated" -eq 0 ]]; then
        echo_info "No active '-session optional pam_systemd.so' line found. Nothing to change."
    else
        echo_success "Files updated: ${updated}"
    fi

    fix_logind_dropin || {
        echo_error "Failed to configure the systemd-logind drop-in"
        return "$TSL3_EXIT_ERROR"
    }

    restart_logind || {
        echo_error "Failed to restart systemd-logind.service"
        return "$TSL3_EXIT_ERROR"
    }
    return "$TSL3_EXIT_OK"
}

main "$@"
