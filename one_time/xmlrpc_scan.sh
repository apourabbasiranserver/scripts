#!/bin/bash
source <(curl -fsSL https://git.greenweb.ir/rd/scripts/-/raw/main/lib/loader.sh || echo 'echo "Error: cannot load R&D loader" >&2; exit 1')
SCRIPT_NAME="phpxmlrpc_scan"
log_start
# ==============================================================================
# Script Name   : phpxmlrpc_scan.sh
# Description   : Read-only scan for phpxmlrpc copies on DirectAdmin/cPanel
#                 servers (CVE-2026-160850, fixed in 4.11.8)
# Author        : Iman
# Version       : 3.3.0
# Date          : 2026-12-30
# Inputs        : --user=NAME, --output=FILE, --all (all optional), -h|--help
# Outputs       : Colored terminal report, HTML report (also copied to /var/www/html), Loader log
# ==============================================================================

set -Eeuo pipefail

MIN_VERSION="4.11.8"
ONLY_USER=""
OUTPUT_FILE="/root/phpxmlrpc_scan.html"
MAP_FILE=""
PANEL=""
COUNT_VULN=0
COUNT_SAFE=0
COUNT_UNKNOWN=0
declare -A VULN_COMPONENTS=()
declare -A CALLER_CACHE=()
SHOW_ALL=0
COUNT_HIDDEN=0
WEB_ROOT="/var/www/html"
CALLER=""

# Function    : show_help
# Description : Print usage information
# Arguments   : None
# Returns     : 0
show_help() {
    cat <<'HELP'
phpxmlrpc_scan.sh
Report sites that run phpxmlrpc older than 4.11.8 AND call its Wrapper API.

Usage:
  bash phpxmlrpc_scan.sh [options]

Options:
  --user=NAME      Scan a single hosting account.
  --output=FILE    Absolute path of the HTML report.
  --all            Also list safe copies and old copies without Wrapper calls.
  -h, --help       Show this help message.

The caller column is the first application file that calls the Wrapper.

Examples:
  bash phpxmlrpc_scan.sh
  bash phpxmlrpc_scan.sh --user=john --output=/root/john.html
  bash phpxmlrpc_scan.sh --all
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

# Function    : is_library_file
# Description : Check whether a file belongs to a phpxmlrpc copy itself
# Arguments   : $1 - File path
# Returns     : 0 if library file, 1 otherwise
is_library_file() {
    local file="$1" dir root
    case "${file##*/}" in
        xmlrpc*.inc | xmlrpc*.inc.php | xmlrpc_wrappers.php | xmlrpcs.php) return 0 ;;
        xmlrpc.php)
            # WordPress also ships an xmlrpc.php, so check the content
            grep -qaE 'class[[:space:]]+xmlrpc_client([^A-Za-z0-9_]|$)' "$file" && return 0
            ;;
    esac
    [[ "$file" == */vendor/phpxmlrpc/* || -f "${file%/*}/PhpXmlRpc.php" ]] && return 0
    for dir in debugger demo demos tests; do
        [[ "$file" == */"$dir"/* ]] || continue
        root="${file%/"$dir"/*}"
        [[ -f "$root/src/PhpXmlRpc.php" || -f "$root/lib/xmlrpc.inc" ]] && return 0
    done
    return 1
}

# Function    : get_site_root
# Description : Resolve the directory of the site that contains a library copy
# Arguments   : $1 - Library file, $2 - Account home directory
# Returns     : Prints the directory to search
get_site_root() {
    local file="$1" home="$2" root=""
    if [[ "$file" == */wp-content/* ]]; then
        root="${file%%/wp-content/*}"
    elif [[ "$PANEL" == "directadmin" && "$file" == "$home"/domains/*/* ]]; then
        root="${file#"$home"/domains/}"
        root="$home/domains/${root%%/*}"
    elif [[ "$PANEL" == "cpanel" ]]; then
        root=$(P="$file" awk -F'\t' '
            index(ENVIRON["P"], $1 "/") == 1 && length($1) > len { len = length($1); r = $1 }
            END { printf "%s", r }' "$MAP_FILE")
    fi
    printf '%s' "${root:-$home}"
}

# Function    : has_wrapper_call
# Description : Check for a real call, ignoring comments and definitions
# Arguments   : $1 - PHP file
# Returns     : 0 if the file calls the Wrapper, 1 otherwise
has_wrapper_call() {
    local names='(wrapXmlrpcServer|wrapXmlrpcMethod|buildWrapMethodSource|buildClientWrapperCode|wrap_xmlrpc_server|wrap_xmlrpc_method|build_remote_method_wrapper_code)'
    local lines
    lines=$(grep -aE "${names}[[:space:]]*\(" "$1" 2>/dev/null |
        grep -avE '^[[:space:]]*(\*|//|#|/\*)' |
        grep -avE "function[[:space:]]+&?[[:space:]]*${names}") || true
    [[ -n "$lines" ]]
}

# Function    : find_wrapper_caller
# Description : Set CALLER to the first application file calling the Wrapper
# Arguments   : $1 - Site root
# Returns     : 0 (CALLER is empty when nothing is found)
find_wrapper_caller() {
    local root="$1" hit
    local pattern='(wrapXmlrpc(Server|Method)|buildWrapMethodSource|buildClientWrapperCode|wrap_xmlrpc_(server|method)|build_remote_method_wrapper_code)[[:space:]]*\('
    if [[ -n "${CALLER_CACHE[$root]+set}" ]]; then
        CALLER="${CALLER_CACHE[$root]}"
        return 0
    fi
    CALLER=""
    while IFS= read -r -d '' hit; do
        if ! is_library_file "$hit" && has_wrapper_call "$hit"; then
            CALLER="$hit"
            break
        fi
    done < <(find "$root" -type f \( -name '*.php' -o -name '*.inc' \) -size -2M -print0 2>/dev/null |
        xargs -0 -r grep -lZE -- "$pattern" 2>/dev/null)
    CALLER_CACHE[$root]="$CALLER"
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

# Function    : html_escape
# Description : Escape text for safe use inside HTML
# Arguments   : $1 - Text
# Returns     : Prints the escaped text
html_escape() {
    printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' \
        -e 's/"/\&quot;/g' -e "s/'/\&#39;/g"
}

# Function    : write_html_header
# Description : Create the report file and open the table
# Arguments   : None
# Returns     : 0 on success, 1 on write failure
write_html_header() {
    local host
    host=$(html_escape "$(hostname)")
    (
        umask 077
        set -o noclobber
        cat >"$OUTPUT_FILE" <<HTML
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>phpxmlrpc scan - $host</title>
<style>
body { font-family: sans-serif; margin: 24px; background: #fff; color: #222; }
.wrap { overflow-x: auto; }
table { border-collapse: collapse; width: 100%; font-size: 14px; }
th, td { border: 1px solid #bbb; padding: 6px 10px; text-align: left; vertical-align: top; }
th { background: #333; color: #fff; }
td.path { word-break: break-all; min-width: 260px; }
tr.VULNERABLE td { background: #f8c9c9; }
tr.SAFE td { background: #cdeccd; }
tr.UNKNOWN td { background: #ffe9a8; }
tr.NO_WRAPPER td { background: #e6e6e6; }
</style>
</head>
<body>
<h1>phpxmlrpc scan (CVE-2026-160850)</h1>
<p>Server: $host | Date: $(date '+%F %T') | Fixed version: $MIN_VERSION</p>
<div class="wrap">
<table>
<tr><th>User</th><th>Domain</th><th>Component</th><th>Version</th><th>Status</th><th>Library path</th><th>Wrapper caller</th></tr>
HTML
    )
}

# Function    : write_html_row
# Description : Append one finding to the report table
# Arguments   : $1 - Status, $2..$8 - Cell values in column order
# Returns     : 0
write_html_row() {
    local status="$1" cell index=0 row
    shift
    row="<tr class=\"$status\">"
    for cell in "$@"; do
        index=$((index + 1))
        if ((index >= 6)); then
            row+="<td class=\"path\">$(html_escape "$cell")</td>"
        else
            row+="<td>$(html_escape "$cell")</td>"
        fi
    done
    printf '%s</tr>\n' "$row" >>"$OUTPUT_FILE"
}

# Function    : write_html_footer
# Description : Close the table and add the totals
# Arguments   : None
# Returns     : 0
write_html_footer() {
    cat >>"$OUTPUT_FILE" <<HTML
</table>
</div>
<p><strong>Vulnerable: $COUNT_VULN</strong> | Unknown: $COUNT_UNKNOWN | Old without Wrapper call: $COUNT_HIDDEN | Safe: $COUNT_SAFE</p>
</body>
</html>
HTML
}

# Function    : publish_report
# Description : Copy the report to the web root and make it readable
# Arguments   : None
# Returns     : 0 on success, 7 on failure
publish_report() {
    local target="$WEB_ROOT/${OUTPUT_FILE##*/}"
    if [[ ! -d "$WEB_ROOT" ]]; then
        echo_error "Web root not found: $WEB_ROOT"
        return 7
    fi
    if [[ ! "$OUTPUT_FILE" -ef "$target" ]]; then
        if [[ -e "$target" || -L "$target" ]]; then
            echo_error "Web report already exists: $target"
            return 7
        fi
        echo_info "Copying report to web root: $target"
        cp -- "$OUTPUT_FILE" "$target" || {
            echo_error "Failed to copy report to $target"
            return 7
        }
    fi
    chmod 755 -- "$OUTPUT_FILE" "$target" || {
        echo_error "Failed to set permissions on the report"
        return 7
    }
    echo_success "Web report: http://$(hostname)/${target##*/}"
}

# Function    : report_finding
# Description : Print one finding and add it to the HTML report
# Arguments   : $1 - User, $2 - Version file, $3 - Account home directory
# Returns     : 0
report_finding() {
    local user="$1" file="$2" home="$3" version lib_root domain status line component seen caller
    version=$(get_version "$file")
    lib_root="${file%/*}"
    lib_root="${lib_root%/*}"

    if [[ -z "$version" ]]; then
        # 4.x compatibility shim: the real version is read from src/PhpXmlRpc.php
        [[ -f "$lib_root/src/PhpXmlRpc.php" && "$file" != */src/PhpXmlRpc.php ]] && return 0
        grep -qaE 'class[[:space:]]+(xmlrpc_client|PhpXmlRpc)([^A-Za-z0-9_]|$)' "$file" || return 0
    fi

    if [[ -n "$version" ]] && ! is_vulnerable "$version"; then
        status="SAFE"
        COUNT_SAFE=$((COUNT_SAFE + 1))
        ((SHOW_ALL == 1)) || return 0
        CALLER=""
    else
        find_wrapper_caller "$(get_site_root "$file" "$home")"
        if [[ -z "$CALLER" ]]; then
            status="NO_WRAPPER"
            COUNT_HIDDEN=$((COUNT_HIDDEN + 1))
            ((SHOW_ALL == 1)) || return 0
        elif [[ -z "$version" ]]; then
            status="UNKNOWN"
        else
            status="VULNERABLE"
        fi
    fi
    caller="${CALLER:--}"
    domain=$(get_domain "$file")
    component=$(get_component "$file")
    line="user=$user domain=$domain component=$component version=${version:-unknown} path=$file caller=$caller"
    line="${line//[[:cntrl:]]/?}"

    case "$status" in
        SAFE) echo_success "[SAFE] $line" ;;
        NO_WRAPPER) echo_notice "[NO_WRAPPER] $line" ;;
        UNKNOWN)
            COUNT_UNKNOWN=$((COUNT_UNKNOWN + 1))
            echo_warning "[UNKNOWN] $line"
            ;;
        VULNERABLE)
            COUNT_VULN=$((COUNT_VULN + 1))
            seen="${VULN_COMPONENTS[$component]:-0}"
            VULN_COMPONENTS[$component]=$((seen + 1))
            echo_error "[VULNERABLE] $line"
            ;;
    esac

    write_html_row "$status" "$user" "$domain" "$component" "${version:-unknown}" \
        "$status" "${file//[[:cntrl:]]/?}" "${caller//[[:cntrl:]]/?}"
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
    done < <(find "$home" -type f \( -name 'PhpXmlRpc.php' -o -name 'xmlrpc.inc' -o -name 'xmlrpc.inc.php' -o -name 'xmlrpc.php' \) -print0 2>/dev/null)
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
            --all)
                SHOW_ALL=1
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
                check_regex "$OUTPUT_FILE" '^/[A-Za-z0-9._/-]+\.html$' || {
                    echo_error "Invalid output path (absolute .html path required)"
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
    for binary in find grep sed awk cat date chmod cp sort head xargs getent cut hostname mktemp; do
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
    write_html_header || {
        echo_error "Cannot create report file: $OUTPUT_FILE"
        return 7
    }

    while IFS= read -r user; do
        scan_user "$user"
    done < <(list_users)

    write_html_footer
    publish_report

    log_separator
    show_component_summary
    echo_info "Vulnerable: $COUNT_VULN | Unknown: $COUNT_UNKNOWN | Old without Wrapper call: $COUNT_HIDDEN | Safe: $COUNT_SAFE"
    echo_info "HTML report: $OUTPUT_FILE"
}

trap cleanup EXIT
main "$@"