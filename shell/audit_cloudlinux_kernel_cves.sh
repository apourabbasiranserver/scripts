#!/usr/bin/env bash

# Set this to the script filename without the .sh suffix.
TSL3_SCRIPT_NAME="audit_cloudlinux_kernel_cves"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : audit_cloudlinux_kernel_cves.sh
# Description : Read-only audit of running and installed CloudLinux kernels
#               against the supplied fixed-kernel thresholds for three CVEs.
# Team        : Tech Support L3
# Author      : Ar.hosseini
# Version     : 0.1.0
# Usage       : bash audit_cloudlinux_kernel_cves.sh [--verbose] [--no-report]
# Options     : -h, --help       Show this help.
#               -V, --version    Show script version.
#               -v, --verbose    Enable detailed diagnostic output.
#               --no-report     Disable the TSL3 panel and email reports.
# Requires    : Bash, curl, uname, rpm, sort, awk; CloudLinux 8 or 9.
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

SCRIPT_VERSION="0.1.0"

# Advisory thresholds supplied for this audit.
readonly CL8_FIXED_KERNEL="4.18.0-553.168.1.lve"
readonly CL9_FIXED_KERNEL="5.14.0-687.51.1.el9_8"
readonly CVE_LIST="CVE-2025-39964 CVE-2026-53266 CVE-2025-39682"

VERBOSE=false
NO_REPORT=false

# Function    : print_help
# Description : Prints usage and supported options.
# Arguments   : None
# Returns     : 0
print_help() {
    cat <<'EOF'
Usage:
  bash <(curl -fsS https://git.greenweb.ir/tsl3/scripts/-/raw/main/shell/audit_cloudlinux_kernel_cves.sh) [options]

Options:
  -h, --help       Show this help.
  -V, --version    Show script version.
  -v, --verbose    Enable detailed diagnostic output.
      --no-report  Disable TSL3 panel and email reports for this run.

The audit is read-only. It does not install packages, change boot configuration,
restart services, or reboot the server.
EOF
}

# Function    : version_ge
# Description : Compares two version-like kernel release strings using sort -V.
# Arguments   : $1 - installed/running kernel release, $2 - fixed threshold.
# Returns     : 0 if the first value is equal to or newer than the second.
version_ge() {
    local current="$1"
    local required="$2"
    local newest

    [[ -n "$current" && -n "$required" ]] || return 1
    [[ "$current" != "unknown" && "$required" != "unknown" ]] || return 1
    [[ "$current" =~ ^[0-9][A-Za-z0-9._+~-]*$ ]] || return 1
    [[ "$required" =~ ^[0-9][A-Za-z0-9._+~-]*$ ]] || return 1
    newest="$(printf '%s\n%s\n' "$current" "$required" | sort -V | tail -n 1)"
    [[ "$newest" == "$current" ]]
}

# Function    : get_cloudlinux_major
# Description : Detects CloudLinux major version, including AlmaLinux-like os-release IDs.
# Arguments   : None
# Returns     : Prints major version on success.
get_cloudlinux_major() {
    local version_id=""
    local os_id=""
    local edition=""

    if [[ -r /etc/os-release ]]; then
        version_id="$(. /etc/os-release; printf '%s' "${VERSION_ID:-}")"
        os_id="$(. /etc/os-release; printf '%s' "${ID:-}")"
    fi

    if [[ "$os_id" != "cloudlinux" ]] && check_binary cldetect; then
        edition="$(cldetect --detect-edition 2>/dev/null || true)"
        if [[ "$edition" =~ ([0-9]+) ]]; then
            printf '%s\n' "${BASH_REMATCH[1]}"
            return 0
        fi
    fi

    if [[ "$version_id" =~ ^([0-9]+)(\.|$) ]] && \
       { [[ "$os_id" == "cloudlinux" ]] || check_binary cldetect; }; then
        printf '%s\n' "${BASH_REMATCH[1]}"
        return 0
    fi

    return 1
}

# Function    : get_installed_kernel_releases
# Description : Lists installed kernel package releases, excluding headers and development packages.
# Arguments   : None
# Returns     : Prints one kernel release per line.
get_installed_kernel_releases() {
    rpm -qa --qf '%{NAME}|%{VERSION}-%{RELEASE}.%{ARCH}\n' 'kernel*' 2>/dev/null |
        awk -F'|' '
            $1 ~ /^(kernel|kernel-core|kernel-lve|kernel-lt|kernel-ml|kernel-uek)$/ {
                print $2
            }
        ' |
        sort -Vu
}

# Function    : get_default_kernel_release
# Description : Resolves the default GRUB kernel image to a kernel release.
# Arguments   : None
# Returns     : Prints release string, or "unknown".
get_default_kernel_release() {
    local image=""
    local base=""

    if ! check_binary grubby; then
        printf '%s\n' "unknown"
        return 0
    fi

    image="$(grubby --default-kernel 2>/dev/null)" || image=""
    [[ -n "$image" ]] || {
        printf '%s\n' "unknown"
        return 0
    }

    base="${image##*/vmlinuz-}"
    [[ "$base" != "$image" && -n "$base" ]] || {
        printf '%s\n' "unknown"
        return 0
    }

    printf '%s\n' "$base"
}

# Function    : audit_kernelcare
# Description : Collects KernelCare presence and diagnostic state without treating it as CVE proof.
# Arguments   : None
# Returns     : Prints a concise status; detailed command output is logged.
audit_kernelcare() {
    local status="not detected"
    local uname_output=""
    local patch_output=""

    if check_binary kcarectl; then
        status="installed; CVE-specific patch state not independently verified"
        uname_output="$(kcarectl --uname 2>&1 || true)"
        patch_output="$(kcarectl --patch-info 2>&1 || true)"
        echo_log_only "KernelCare kcarectl --uname output: ${uname_output:-<empty>}"
        echo_log_only "KernelCare kcarectl --patch-info output: ${patch_output:-<empty>}"
    fi

    printf '%s\n' "$status"
}

# Function    : audit_cves
# Description : Evaluates running kernel against the applicable fixed-kernel threshold.
# Arguments   : $1 - CloudLinux major version, $2 - running kernel release.
# Returns     : Sets AUDIT_THRESHOLD and AUDIT_KERNEL_STATUS.
audit_cves() {
    local major="$1"
    local running="$2"

    AUDIT_THRESHOLD=""
    AUDIT_KERNEL_STATUS="UNSUPPORTED"

    case "$major" in
        8) AUDIT_THRESHOLD="$CL8_FIXED_KERNEL" ;;
        9) AUDIT_THRESHOLD="$CL9_FIXED_KERNEL" ;;
        *) return 0 ;;
    esac

    if version_ge "$running" "$AUDIT_THRESHOLD"; then
        AUDIT_KERNEL_STATUS="MEETS_FIXED_THRESHOLD"
    else
        AUDIT_KERNEL_STATUS="BELOW_FIXED_THRESHOLD"
    fi
}

# Function    : main
# Description : Parses arguments, gathers local kernel evidence and prints the audit result.
# Arguments   : Script command-line arguments.
# Returns     : Standard TSL3 exit code.
main() {
    local arg
    local major=""
    local running_kernel=""
    local default_kernel=""
    local installed_kernels=""
    local kernelcare_status=""
    local reboot_status="UNKNOWN"
    local cve
    local overall_status="REVIEW"
    local installed_fixed=false
    local default_fixed=false

    for arg in "$@"; do
        case "$arg" in
            -h|--help)
                TSL3_SKIP_REPORT=true
                print_help
                return "$TSL3_EXIT_OK"
                ;;
            -V|--version)
                TSL3_SKIP_REPORT=true
                printf '%s\n' "$SCRIPT_VERSION"
                return "$TSL3_EXIT_OK"
                ;;
            -v|--verbose)
                VERBOSE=true
                ;;
            --no-report)
                NO_REPORT=true
                ;;
            *)
                echo_error "Unknown option: ${arg}"
                echo_notice "Use --help to see available options."
                return "$TSL3_EXIT_USAGE"
                ;;
        esac
    done

    if [[ "$NO_REPORT" == "true" ]]; then
        TSL3_SKIP_REPORT=true
        TSL3_MAIL_ON="off"
        TSL3_REPORT_URL=""
        echo_notice "TSL3 panel and email reporting disabled for this run."
    fi

    echo_info "Script version: ${SCRIPT_VERSION}"
    echo_info "Audit scope: ${CVE_LIST}"

    for arg in uname rpm sort awk; do
        if ! check_binary "$arg"; then
            echo_error "Required dependency is missing: ${arg}"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
    done

    if ! major="$(get_cloudlinux_major)"; then
        echo_error "Unable to identify a supported CloudLinux major version."
        echo_notice "This script currently evaluates CloudLinux 8 and 9 only."
        return "$TSL3_EXIT_ERROR"
    fi

    running_kernel="$(uname -r 2>/dev/null)" || {
        echo_error "Unable to read the running kernel release."
        return "$TSL3_EXIT_ERROR"
    }
    [[ -n "$running_kernel" ]] || {
        echo_error "Running kernel release is empty."
        return "$TSL3_EXIT_ERROR"
    }

    default_kernel="$(get_default_kernel_release)"
    installed_kernels="$(get_installed_kernel_releases)"
    kernelcare_status="$(audit_kernelcare)"

    audit_cves "$major" "$running_kernel"

    echo_info "Hostname: $(hostname -f 2>/dev/null || hostname)"
    echo_info "CloudLinux major version: ${major}"
    echo_info "Running kernel: ${running_kernel}"
    echo_info "Default boot kernel: ${default_kernel}"
    echo_info "KernelCare: ${kernelcare_status}"

    if [[ -n "$installed_kernels" ]]; then
        echo_message "Installed kernel package releases:"
        while IFS= read -r arg; do
            [[ -n "$arg" ]] && echo_message "  ${arg}"
            if [[ -n "$AUDIT_THRESHOLD" ]] && version_ge "$arg" "$AUDIT_THRESHOLD"; then
                installed_fixed=true
            fi
        done <<< "$installed_kernels"
    else
        echo_warning "No matching installed kernel packages were found."
    fi

    if [[ -n "$AUDIT_THRESHOLD" ]]; then
        if version_ge "$default_kernel" "$AUDIT_THRESHOLD"; then
            default_fixed=true
        fi

        echo_info "Required fixed-kernel threshold: ${AUDIT_THRESHOLD}"
        echo_info "Running-kernel assessment: ${AUDIT_KERNEL_STATUS}"

        if [[ "$AUDIT_KERNEL_STATUS" == "MEETS_FIXED_THRESHOLD" ]]; then
            reboot_status="NO"
            overall_status="PASS"
        elif [[ "$default_fixed" == "true" ]]; then
            reboot_status="YES"
            overall_status="REBOOT_REQUIRED"
        elif [[ "$installed_fixed" == "true" ]]; then
            reboot_status="POSSIBLE - fixed kernel installed; verify GRUB default"
            overall_status="REBOOT_OR_BOOT_CONFIG_REVIEW"
        else
            reboot_status="NO FIXED KERNEL FOUND"
            overall_status="UPDATE_REQUIRED"
        fi

        for cve in $CVE_LIST; do
            if [[ "$AUDIT_KERNEL_STATUS" == "MEETS_FIXED_THRESHOLD" ]]; then
                echo_success "${cve}: running kernel meets the supplied fixed-kernel threshold."
            else
                echo_warning "${cve}: running kernel is below the supplied fixed-kernel threshold."
            fi
        done
    else
        echo_warning "No fixed-kernel threshold is configured for CloudLinux ${major}."
        overall_status="REVIEW_UNSUPPORTED_VERSION"
    fi

    echo_info "Reboot assessment: ${reboot_status}"
    echo_message "AUDIT STATUS: ${overall_status}"

    if [[ "$VERBOSE" == "true" ]]; then
        echo_trace "Kernel release comparison uses sort -V; review package vendor EVR semantics before fleet-wide decisions."
        echo_trace "KernelCare is reported as evidence only; it is not used to mark any CVE as patched."
    fi

    echo_log_only "CVE list: ${CVE_LIST}"
    echo_log_only "OS major: ${major}; running kernel: ${running_kernel}; threshold: ${AUDIT_THRESHOLD:-unknown}"
    echo_log_only "Default kernel: ${default_kernel}; reboot assessment: ${reboot_status}; overall: ${overall_status}"
    return "$TSL3_EXIT_OK"
}

main "$@"
