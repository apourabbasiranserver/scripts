#!/usr/bin/env bash

# ==========================================================
# Script      : fix_apache_pcre2.sh
# Description : Install PCRE2 development files, expose
#               pcre2-config in /usr/local/bin when absent,
#               validate it, and rebuild Apache via DirectAdmin.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.0.0
#
# Usage:
#   bash fix_apache_pcre2.sh [--dry-run] [--yes]
#
# Options:
#   -h, --help     Show this help and exit.
#   -V, --version  Show script version and exit.
#   --dry-run      Show planned actions without changing the system.
#   --yes          Skip the confirmation before the Apache build.
#
# Requirements:
#   Root access, curl, DirectAdmin, apt-get or dnf, and PCRE2 packages.
#
# Exit codes:
#   0  Success
#   1  General error
#   2  Usage error
#   3  Missing dependency
#   4  Permission error
# ==========================================================

# Set this to the script filename without the .sh suffix.
TSL3_SCRIPT_NAME="fix_apache_pcre2"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { printf '%s\n' "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

SCRIPT_VERSION="1.0.0"
readonly SCRIPT_VERSION
readonly PCRE2_CONFIG_SYSTEM="/usr/bin/pcre2-config"
readonly PCRE2_CONFIG_LOCAL="/usr/local/bin/pcre2-config"
readonly DIRECTADMIN_DIR="/usr/local/directadmin"

show_help() {
    cat <<'EOF'
Usage:
  bash fix_apache_pcre2.sh [--dry-run] [--yes]

Options:
  -h, --help     Show this help and exit.
  -V, --version  Show script version and exit.
  --dry-run      Show planned actions without changing the system.
  --yes          Skip the confirmation before the Apache build.

The script installs the OS-specific PCRE2 development package when
pcre2-config is missing, creates /usr/local/bin/pcre2-config only when
that path does not already exist, validates the configuration tool,
and runs: da build apache
EOF
}

detect_package_family() {
    local os_id os_like
    os_id="$(get_os_distro)"
    os_like="$(awk -F= '$1 == "ID_LIKE" {gsub(/"/, "", $2); print tolower($2)}' /etc/os-release 2>/dev/null)"

    case " ${os_id,,} ${os_like,,} " in
        *" ubuntu "*|*" debian "*)
            printf '%s\n' "debian"
            ;;
        *" cloudlinux "*|*" rhel "*|*" centos "*|*" almalinux "*|*" rocky "*|*" ol "*|*" fedora "*)
            printf '%s\n' "rhel"
            ;;
        *)
            return 1
            ;;
    esac
}

confirm_build() {
    if [[ "${ASSUME_YES}" == "true" ]]; then
        return 0
    fi

    if [[ ! -t 0 ]]; then
        echo_error "Non-interactive execution requires --yes."
        return 2
    fi

    echo_warning "The Apache build may affect the running web service."
    read -r -p "Continue with 'da build apache'? [y/N] " answer
    case "${answer,,}" in
        y|yes) return 0 ;;
        *) echo_notice "Operation cancelled by user."; return 2 ;;
    esac
}

install_pcre2_package() {
    local package_family="$1"

    case "$package_family" in
        debian)
            if ! check_binary apt-get; then
                echo_error "apt-get is not available."
                return 3
            fi
            echo_info "Installing libpcre2-dev."
            run_or_dry apt-get install -y libpcre2-dev
            ;;
        rhel)
            if check_binary dnf; then
                echo_info "Installing pcre2-devel."
                run_or_dry dnf install -y pcre2-devel
            elif check_binary yum; then
                echo_info "Installing pcre2-devel with yum."
                run_or_dry yum install -y pcre2-devel
            else
                echo_error "Neither dnf nor yum is available."
                return 3
            fi
            ;;
        *)
            echo_error "Unsupported package family: ${package_family}"
            return 3
            ;;
    esac
}

main() {
    local package_family config_version config_libs confirm_status

    if [[ $# -gt 0 ]]; then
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
                --dry-run)
                    TSL3_DRY_RUN=true
                    ;;
                --yes)
                    ASSUME_YES=true
                    ;;
                *)
                    echo_error "Unknown option: ${arg}"
                    echo_info "Use --help for usage."
                    return 2
                    ;;
            esac
        done
    fi

    if ! require_root; then
        return 4
    fi

    if [[ ! -d "$DIRECTADMIN_DIR" ]]; then
        echo_error "DirectAdmin installation was not found at ${DIRECTADMIN_DIR}."
        return 3
    fi

    if ! check_binary da; then
        echo_error "The 'da' command is not available in PATH."
        return 3
    fi

    if ! package_family="$(detect_package_family)"; then
        echo_error "Unsupported operating system: $(get_os_distro)."
        return 3
    fi
    echo_info "Detected package family: ${package_family}."

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        if [[ ! -x "$PCRE2_CONFIG_SYSTEM" ]]; then
            case "$package_family" in
                debian) echo_notice "[DRY-RUN] Would run: apt-get install -y libpcre2-dev" ;;
                rhel)
                    if check_binary dnf; then
                        echo_notice "[DRY-RUN] Would run: dnf install -y pcre2-devel"
                    else
                        echo_notice "[DRY-RUN] Would run: yum install -y pcre2-devel"
                    fi
                    ;;
            esac
        else
            echo_info "System PCRE2 config tool already exists: ${PCRE2_CONFIG_SYSTEM}."
        fi

        if [[ ! -e "$PCRE2_CONFIG_LOCAL" && ! -L "$PCRE2_CONFIG_LOCAL" ]]; then
            echo_notice "[DRY-RUN] Would create symlink: ${PCRE2_CONFIG_LOCAL} -> ${PCRE2_CONFIG_SYSTEM}"
        else
            echo_info "${PCRE2_CONFIG_LOCAL} already exists; it will not be overwritten."
        fi
        echo_notice "[DRY-RUN] Would validate pcre2-config and run: da build apache"
        return 0
    fi

    confirm_build
    confirm_status=$?
    if [[ "$confirm_status" -ne 0 ]]; then
        return "$confirm_status"
    fi

    if [[ ! -x "$PCRE2_CONFIG_SYSTEM" ]]; then
        echo_warning "${PCRE2_CONFIG_SYSTEM} is missing or not executable; installing the development package."
        install_pcre2_package "$package_family" || return $?
    else
        echo_success "System PCRE2 config tool is available."
    fi

    if [[ ! -x "$PCRE2_CONFIG_SYSTEM" ]]; then
        echo_error "PCRE2 config tool is still unavailable after package installation."
        return 3
    fi

    if [[ ! -e "$PCRE2_CONFIG_LOCAL" && ! -L "$PCRE2_CONFIG_LOCAL" ]]; then
        if [[ ! -d /usr/local/bin ]]; then
            run_or_dry mkdir -p /usr/local/bin || {
                echo_error "Failed to create /usr/local/bin."
                return 1
            }
        fi
        run_or_dry ln -s "$PCRE2_CONFIG_SYSTEM" "$PCRE2_CONFIG_LOCAL" || {
            echo_error "Failed to create the pcre2-config symlink."
            return 1
        }
        echo_success "Created symlink: ${PCRE2_CONFIG_LOCAL} -> ${PCRE2_CONFIG_SYSTEM}"
    else
        echo_notice "${PCRE2_CONFIG_LOCAL} already exists; leaving it unchanged."
    fi

    if [[ ! -x "$PCRE2_CONFIG_LOCAL" ]]; then
        echo_error "${PCRE2_CONFIG_LOCAL} is missing, broken, or not executable."
        return 3
    fi

    if ! config_version=$("$PCRE2_CONFIG_LOCAL" --version 2>&1); then
        echo_error "pcre2-config --version failed: ${config_version}"
        return 1
    fi
    echo_success "PCRE2 version: ${config_version}"

    if ! config_libs=$("$PCRE2_CONFIG_LOCAL" --libs8 2>&1); then
        echo_error "pcre2-config --libs8 failed: ${config_libs}"
        return 1
    fi
    echo_success "PCRE2 --libs8 validation passed: ${config_libs}"

    echo_info "Starting DirectAdmin Apache build."
    if ! run_or_dry da build apache; then
        echo_error "DirectAdmin Apache build failed."
        return 1
    fi

    echo_success "DirectAdmin Apache build completed."
    return 0
}

ASSUME_YES=false
main "$@"
exit $?