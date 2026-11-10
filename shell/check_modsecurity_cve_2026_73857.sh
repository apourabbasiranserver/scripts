#!/usr/bin/env bash
TSL3_SCRIPT_NAME="check_modsecurity_cve_2026_73857"

# ==========================================================
# Script      : check_modsecurity_cve_2026_73857.sh
# Description : Checks ModSecurity versions against CVE-2026-73857.
# Team        : Tech Support L3
# Author      : Ar.hosseini
# Version     : 1.0.0
#
# Usage       : bash check_modsecurity_cve_2026_73857.sh [OPTIONS]
#
# Options     :
#   -h, --help      Show this help message
#   -V, --version   Show script version
#
# Requires    : curl, rpm (cPanel), sort (DirectAdmin)
#
# Exit codes  :
#   0 - Check completed
#   1 - Error
#   2 - Invalid usage
#   3 - Dependency missing
#   4 - Permission error
# ==========================================================

TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

SCRIPT_VERSION="1.0.0"
FIXED_VERSION="3.0.17"

# Function    : show_help
# Description : Displays script usage and supported options.
# Arguments   : None
# Returns     : 0
show_help() {
    echo_message "Usage: bash ${TSL3_SCRIPT_NAME}.sh [OPTIONS]"
    echo_message "Checks ModSecurity against CVE-2026-73857."
    echo_message "Options:"
    echo_message "  -h, --help      Show this help message"
    echo_message "  -V, --version   Show script version"
}

# Function    : version_is_affected
# Description : Checks whether a ModSecurity 3 version is older than the fixed version.
# Arguments   : $1 - detected version
# Returns     : 0 if affected, 1 if fixed or newer
version_is_affected() {
    local detected_version="$1"

    [[ "$detected_version" =~ ^[0-9]+(\.[0-9]+)+$ ]] || return 1

    [[ "$(printf '%s\n%s\n' "$detected_version" "$FIXED_VERSION" | sort -V | head -n1)" == "$detected_version" \
        && "$detected_version" != "$FIXED_VERSION" ]]
}

# Function    : check_cpanel
# Description : Detects the installed ModSecurity 2 package on cPanel.
# Arguments   : None
# Returns     : 0 if the check completed, 1 on error
check_cpanel() {
    local module_path="/usr/lib64/apache2/modules/mod_security2.so"
    local package_name

    echo_info "Detected control panel: cPanel"

    if ! check_binary rpm; then
        echo_error "Required dependency is missing: rpm"
        return 3
    fi

    if [[ ! -f "$module_path" ]]; then
        echo_warning "ModSecurity module not found at: ${module_path}"
        echo_notice "ModSecurity installation status is unknown."
        return 0
    fi

    package_name=$(rpm -qf "$module_path" 2>/dev/null)

    if [[ $? -ne 0 ]]; then
        echo_warning "Unable to determine the RPM package owning the module."
        return 0
    fi

    echo_info "Installed package: ${package_name}"
    echo_notice "Detected ModSecurity 2 module."
    echo_success "CVE-2026-73857 targets ModSecurity 3.0.x; this ModSecurity 2 package is outside the affected version scope."
    return 0
}

# Function    : check_directadmin
# Description : Reads the ModSecurity 3 version from DirectAdmin CustomBuild versions.txt.
# Arguments   : None
# Returns     : 0 if the check completed, 1 on error
check_directadmin() {
    local versions_file="/usr/local/directadmin/custombuild/versions.txt"
    local detected_version

    echo_info "Detected control panel: DirectAdmin"

    if [[ ! -r "$versions_file" ]]; then
        echo_error "Cannot read CustomBuild versions file: ${versions_file}"
        return 1
    fi

    detected_version=$(awk -F ':' '$1 == "modsecurity3" {print $2; exit}' "$versions_file")

    if [[ -z "$detected_version" ]]; then
        echo_warning "ModSecurity 3 version was not found in versions.txt."
        echo_notice "CVE status: unknown."
        return 0
    fi

    if [[ ! "$detected_version" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
        echo_warning "Invalid ModSecurity 3 version format: ${detected_version}"
        echo_notice "CVE status: unknown."
        return 0
    fi

    echo_info "Installed ModSecurity 3 version: ${detected_version}"
    echo_info "Fixed version: ${FIXED_VERSION}"

    if version_is_affected "$detected_version"; then
        echo_error "AFFECTED: ModSecurity ${detected_version} is older than ${FIXED_VERSION}."
        echo_warning "CVE-2026-73857 requires remediation."
    else
        echo_success "NOT AFFECTED by the version condition: ModSecurity ${detected_version} is ${FIXED_VERSION} or newer."
    fi

    return 0
}

# Function    : main
# Description : Parses arguments, detects the control panel and runs the relevant check.
# Arguments   : $@ - command-line arguments
# Returns     : Standard TSL3 exit code
main() {
    local control_panel
    local arg

    for arg in "$@"; do
        case "$arg" in
            -h|--help)
                TSL3_SKIP_REPORT=true
                show_help
                return 0
                ;;
            -V|--version)
                TSL3_SKIP_REPORT=true
                echo_info "Version: ${SCRIPT_VERSION}"
                return 0
                ;;
            *)
                echo_error "Unknown option: ${arg}"
                show_help
                return 2
                ;;
        esac
    done

    echo_info "Script version: ${SCRIPT_VERSION}"
    echo_info "Checking CVE-2026-73857..."

    control_panel=$(get_control_panel)

    case "$control_panel" in
        cpanel)
            check_cpanel
            return $?
            ;;
        directadmin)
            check_directadmin
            return $?
            ;;
        *)
            echo_warning "No supported control panel detected."
            echo_notice "Supported panels: cPanel, DirectAdmin."
            return 1
            ;;
    esac
}

main "$@"