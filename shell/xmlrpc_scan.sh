#!/bin/bash
source <(curl -fsSL https://git.greenweb.ir/rd/scripts/-/raw/main/lib/loader.sh || echo 'echo "Error: cannot load R&D loader" >&2; exit 1')
SCRIPT_NAME="phpxmlrpc_scan"
log_start
# ==============================================================================
# Script Name   : phpxmlrpc_scan.sh
# Description   : Read-only scan for phpxmlrpc copies on DirectAdmin/cPanel
#                 servers (CVE-2026-160850, fixed in 4.11.8)
# Author        : Iman
# Version       : 1.1.0
# Date          : 2026-12-30
# Inputs        : --user=NAME (optional), --output=FILE (optional), -h|--help
# Outputs       : Colored terminal report, CSV file, Loader log
# ==============================================================================

set -Eeuo pipefail

MIN_VERSION="4.11.8"
ONLY_USER=""
OUTPUT_FILE="/var/www/html/phpxmlrpc_scan.csv"
MAP_FILE=""
PANEL=""
COUNT_VULN=0
COUNT_SAFE=0
COUNT_UNKNOWN=0
declare -A VULN_COMPONENTS=()

# Function    : show_help
# Description : Print usage information
# Arguments   : None
# Returns     : 0
show_help() {
    cat <<'HELP'
phpxmlrpc_scan.sh
Find phpxmlrpc copies per site and flag versions older than 4.11.8.

Usage:
  bash phpxmlrpc_scan.sh [options]

Options:
  --user=NAME      Scan a single hosting account.
  --output=FILE    Absolute path of the CSV report.
  -h, --help       Show this help message.

USAGE column:
  WRAPPER          Application code references the vulnerable Wrapper API.
  REFERENCED       Application code references the library.
  NO_REF           No reference found near the library.

Examples:
  bash phpxmlrpc_scan.sh
  bash phpxmlrpc_scan.sh --user=john --output=/var/www/html/john.csv
HELP
}

# Function    : cleanup
# Description : Remove temporary files and close the Loader log
# Arguments   : None
# Returns     : None
cleanup() {
    local status=$?
    [[ -n "$MAP_FILE" ]] && rm -f -- "$MAP_FILE"
    log_end "$status"
}

# Function    : list_users
# Description : Print hosting account names of the detected panel
# Arguments   : None
# Returns     : 0
list_users() {
    local base="/var/cpanel/users" entry
    if [[ -n "$ONLY_USER" ]]; then
        printf '%s\n' "$ONLY_USER"
        return 0
    fi
    [[ "$PANEL" == "directadmin" ]] && base="/usr/local/directadmin/data/users"
    for entry in "$base"/*; do
        if [[ -e "$entry" ]]; then
            printf '%s\n' "${entry##*/}"
        fi
    done
}

# Function    : build_domain_map
# Description : Write "docroot<TAB>domain" pairs for cPanel
# Arguments   : None
# Returns     : 0
build_domain_map() {
    if [[ "$PANEL" != "cpanel" ]]; then
        return 0
    fi
    if [[ ! -r /etc/userdatadomains ]]; then
        echo_warning "Cannot read /etc/userdatadomains; domains will be shown as '-'"
        return 0
    fi
    awk -F'==' '{ split($1, a, ": "); if ($5 != "") print $5 "\t" a[1] }' \
        /etc/userdatadomains >"$MAP_FILE"
}

# Function    : get_domain
# Description : Resolve the domain that owns a file path
# Arguments   : $1 - File path
# Returns     : Prints the domain or "-"
get_domain() {
    local path="$1" rest
    if [[ "$PANEL" == "directadmin" ]]; then
        if [[ "$path" == */domains/*/* ]]; then
            rest="${path#*/domains/}"
            printf '%s' "${rest%%/*}"
        else
            printf '%s' "-"
        fi
        return 0
    fi
    # Longest matching document root wins (addon domains and subdomains)
    P="$path" awk -F'\t' '
        index(ENVIRON["P"], $1 "/") == 1 && length($1) > len { len = length($1); d = $2 }
        END { printf "%s", (d == "" ? "-" : d) }' "$MAP_FILE"
}

# Function    : get_version
# Description : Extract the literal library version from a file
# Arguments   : $1 - File path
# Returns     : Prints the version or nothing
get_version() {
    local line
    line=$(grep -m1 -aoE "xmlrpcVersion(['\"]\])?[[:space:]]*=[[:space:]]*['\"][0-9][0-9A-Za-z._-]*['\"]" "$1" 2>/dev/null) || return 0
    printf '%s\n' "$line" | sed -E "s/.*=[[:space:]]*['\"]//; s/['\"]$//"
}

# Function    : is_vulnerable
# Description : Check whether a version is older than the fixed release
# Arguments   : $1 - Version
# Returns     : 0 if vulnerable, 1 otherwise
is_vulnerable() {
    local version="$1" base lowest
    base="${version%%[!0-9.]*}"
    base="${base%.}"
    if [[ "$base" == "$MIN_VERSION" ]]; then
        # A suffixed 4.11.8 is a pre-release
        [[ "$version" != "$base" ]]
        return
    fi
    lowest=$(printf '%s\n%s\n' "$base" "$MIN_VERSION" | sort -V | head -n1)
    [[ "$lowest" == "$base" ]]
}

# Function    : search_code
# Description : Search application PHP files, excluding the library itself
# Arguments   : $1 - Application root, $2 - Library root, $3 - Regex
# Returns     : 0 if a match exists, 1 otherwise
search_code() {
    local hit
    hit=$(find "$1" \( -path "$2/src" -o -path "$2/lib/Exception" -o -path "$2/demo" -o -path "$2/debugger" \
        -o -name 'xmlrpc*.inc' -o -name 'xmlrpc*.inc.php' -o -path '*/vendor/phpxmlrpc' -o -path '*/vendor/composer' -o -path '*/node_modules' \) -prune \
        -o -type f \( -name '*.php' -o -name '*.inc' \) -size -2M -print0 2>/dev/null |
        xargs -0 -r grep -lE -- "$3" 2>/dev/null | head -n1) || true
    [[ -n "$hit" ]]
}

# Function    : detect_usage
# Description : Classify how the surrounding application uses the library
# Arguments   : $1 - Library root directory, $2 - Account home directory
# Returns     : Prints WRAPPER, REFERENCED or NO_REF
detect_usage() {
    local lib_root="$1" home="$2" app_root
    if [[ "$lib_root" == */vendor/* ]]; then
        app_root="${lib_root%/vendor/*}"
    else
        app_root="${lib_root%/*}"
    fi
    # Never search above the account home
    [[ "$app_root/" == "$home/"* ]] || app_root="$home"
    if search_code "$app_root" "$lib_root" 'wrapXmlrpc(Server|Method)|wrap_xmlrpc_(server|method)|PhpXmlRpc\\Wrapper'; then
        printf 'WRAPPER'
    elif search_code "$app_root" "$lib_root" 'PhpXmlRpc\\|xmlrpcs?\.inc|new[[:space:]]+xmlrpc(_client|msg|val|_server)'; then
        printf 'REFERENCED'
    else
        printf 'NO_REF'
    fi
}

# Function    : get_component
# Description : Identify the WordPress plugin or theme that ships a file
# Arguments   : $1 - File path
# Returns     : Prints "plugin:NAME", "mu-plugin:NAME", "theme:NAME" or "-"
get_component() {
    local path="$1" kind name
    if [[ "$path" =~ .*/wp-content/(plugins|mu-plugins|themes)/([^/]+)/ ]]; then
        kind="${BASH_REMATCH[1]%s}"
        name="${BASH_REMATCH[2]//[^A-Za-z0-9._-]/_}"
        printf '%s:%s' "$kind" "$name"
    else
        printf '%s' "-"
    fi
}

# Function    : show_component_summary
# Description : List the plugins and themes that ship vulnerable copies
# Arguments   : None
# Returns     : 0
show_component_summary() {
    local key
    if ((COUNT_VULN == 0)); then
        return 0
    fi
    echo_info "Components with vulnerable copies:"
    for key in "${!VULN_COMPONENTS[@]}"; do
        if [[ "$key" == "-" ]]; then
            echo_error "  outside WordPress plugins/themes (copies: ${VULN_COMPONENTS[$key]})"
        else
            echo_error "  $key (copies: ${VULN_COMPONENTS[$key]})"
        fi
    done
}

# Function    : report_finding
# Description : Print one finding and append it to the CSV report
# Arguments   : $1 - User, $2 - Version file, $3 - Account home directory
# Returns     : 0
report_finding() {
    local user="$1" file="$2" home="$3" version lib_root domain usage status line component seen
    version=$(get_version "$file")
    lib_root="${file%/*}"
    lib_root="${lib_root%/*}"

    if [[ -z "$version" ]]; then
        # 4.x compatibility shim: the real version is read from src/PhpXmlRpc.php
        [[ -f "$lib_root/src/PhpXmlRpc.php" && "$file" != */src/PhpXmlRpc.php ]] && return 0
        grep -qaE 'class[[:space:]]+(xmlrpc_client|PhpXmlRpc)([^A-Za-z0-9_]|$)' "$file" || return 0
    fi

    domain=$(get_domain "$file")
    usage=$(detect_usage "$lib_root" "$home")
    component=$(get_component "$file")
    line="user=$user domain=$domain component=$component version=${version:-unknown} usage=$usage path=$file"
    line="${line//[[:cntrl:]]/?}"

    if [[ -z "$version" ]]; then
        status="UNKNOWN"
        COUNT_UNKNOWN=$((COUNT_UNKNOWN + 1))
        echo_warning "[UNKNOWN] $line"
    elif is_vulnerable "$version"; then
        status="VULNERABLE"
        COUNT_VULN=$((COUNT_VULN + 1))
        seen="${VULN_COMPONENTS[$component]:-0}"
        VULN_COMPONENTS[$component]=$((seen + 1))
        echo_error "[VULNERABLE] $line"
    else
        status="SAFE"
        COUNT_SAFE=$((COUNT_SAFE + 1))
        echo_success "[SAFE] $line"
    fi

    file="${file//[[:cntrl:]]/?}"
    printf '"%s","%s","%s","%s","%s","%s","%s","%s"\n' "$(hostname)" "$user" "$domain" \
        "$component" "${version:-unknown}" "$status" "$usage" "${file//\"/\"\"}" >>"$OUTPUT_FILE"
}

# Function    : scan_user
# Description : Scan the home directory of one account
# Arguments   : $1 - User name
# Returns     : 0
scan_user() {
    local user="$1" home file
    home=$(getent passwd "$user" | cut -d: -f6) || true
    if [[ -z "$home" || ! -d "$home" ]]; then
        echo_warning "Skipping user without a home directory: $user"
        return 0
    fi
    echo_log_only "Scanning user=$user home=$home"
    while IFS= read -r -d '' file; do
        report_finding "$user" "$file" "$home"
    done < <(find "$home" -type f \( -name 'PhpXmlRpc.php' -o -name 'xmlrpc.inc' -o -name 'xmlrpc.inc.php' \) -print0 2>/dev/null)
}

# Function    : main
# Description : Parse arguments, validate the environment and run the scan
# Arguments   : $@ - Command line arguments
# Returns     : 0 on success, non-zero on error
main() {
    local arg binary user
    for arg in "$@"; do
        case "$arg" in
            -h | --help)
                show_help
                return 0
                ;;
            --user=*)
                ONLY_USER="${arg#*=}"
                check_regex "$ONLY_USER" '^[a-z0-9_-]{1,32}$' || {
                    echo_error "Invalid user name"
                    return 2
                }
                ;;
            --output=*)
                OUTPUT_FILE="${arg#*=}"
                check_regex "$OUTPUT_FILE" '^/[A-Za-z0-9._/-]+\.csv$' || {
                    echo_error "Invalid output path (absolute .csv path required)"
                    return 2
                }
                ;;
            *)
                echo_error "Unknown argument: $arg"
                return 2
                ;;
        esac
    done

    require_root || return 4
    for binary in find grep sed awk sort head xargs getent cut hostname mktemp; do
        check_binary "$binary" || {
            echo_error "Missing dependency: $binary"
            return 3
        }
    done

    PANEL=$(get_control_panel)
    if [[ "$PANEL" != "cpanel" && "$PANEL" != "directadmin" ]]; then
        echo_error "No supported control panel detected"
        return 1
    fi
    echo_info "Control panel: $PANEL, fixed version: $MIN_VERSION"

    mkdir -p /tmp/rd
    MAP_FILE=$(mktemp "/tmp/rd/${SCRIPT_NAME}.XXXXXX")
    build_domain_map

    if [[ -e "$OUTPUT_FILE" || -L "$OUTPUT_FILE" ]]; then
        echo_error "Output file already exists: $OUTPUT_FILE"
        return 2
    fi
    printf 'server,user,domain,component,version,status,usage,path\n' >"$OUTPUT_FILE" || {
        echo_error "Cannot create report file: $OUTPUT_FILE"
        return 7
    }

    while IFS= read -r user; do
        scan_user "$user"
    done < <(list_users)

    log_separator
    show_component_summary
    echo_info "Vulnerable: $COUNT_VULN | Safe: $COUNT_SAFE | Unknown: $COUNT_UNKNOWN"
    echo_info "CSV report: $OUTPUT_FILE"
}

trap cleanup EXIT
main "$@"