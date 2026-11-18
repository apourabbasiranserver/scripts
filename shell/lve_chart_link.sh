#!/usr/bin/env bash

# Set this to the script filename without the .sh suffix.
# shellcheck disable=SC2034 # Consumed by loader.sh after it is sourced.
TSL3_SCRIPT_NAME="lve_chart_link"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
# shellcheck disable=SC1090,SC1091 # The loader is downloaded at runtime and cannot be followed statically.
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : lve_chart_link.sh
# Description : Builds a CloudLinux LVE usage chart (SVG) for a user with
#               lvechart and prints a one-time link to it. The link works
#               once (the first GET request consumes it) and also expires
#               after the TTL if nobody opens it. A header with the host
#               name, user, period and creation time is drawn on top of
#               the chart so screenshots are self-explanatory.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.1.0
# Usage       : lve_chart_link.sh --user <name> --period <N[m|h|d]> [--ttl <minutes>]
#               lve_chart_link.sh [-h|--help] [-V|--version]
# Options     : --user NAME     System user to chart (required)
#               --period P      Chart period passed to lvechart, e.g. 30m, 12h, 1d, 2d (required)
#               --ttl MINUTES   Link lifetime if it is never opened (default 60, max 10080)
#               -h, --help      Show usage
#               -V, --version   Show script version
# Requires    : root, lvechart (CloudLinux lve-stats), sha256sum, hostname,
#               a web server on this host serving /var/www/html with PHP
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

SCRIPT_VERSION="1.1.0"

HEADER_HEIGHT=56
MIN_CHART_WIDTH=560
WEB_ROOT="/var/www/html"
CHART_DIR="${WEB_ROOT}/lvechart"
DATA_DIR="${CHART_DIR}/data"
VIEWER_NAME="view.php"
DEFAULT_TTL_MIN=60
MAX_TTL_MIN=10080

CHART_USER=""
CHART_PERIOD=""
LINK_TTL_MIN="$DEFAULT_TTL_MIN"
TMP_SVG=""
TMP_LABELED=""
TMP_VIEWER=""
TMP_DATA=""

# Function    : print_help
# Description : Prints usage information.
# Arguments   : None
# Returns     : Exits with status 0
print_help() {
    cat <<EOF
${SCRIPT_NAME} ${SCRIPT_VERSION}

Usage:
  ${SCRIPT_NAME}.sh --user <name> --period <N[m|h|d]> [--ttl <minutes>]

Options:
  --user NAME        System user to chart (required)
  --period P         Chart period for lvechart, e.g. 30m, 12h, 1d, 2d (required)
  --ttl MINUTES      Link lifetime if never opened (default ${DEFAULT_TTL_MIN}, max ${MAX_TTL_MIN})
  -h, --help         Show this help message
  -V, --version      Show script version

The printed link can be opened only once.
EOF
    exit "$TSL3_EXIT_OK"
}

# Function    : parse_arguments
# Description : Parses command-line options (both "--opt value" and "--opt=value").
# Arguments   : $@ - All command-line arguments
# Returns     : 0 on success, 2 on an unknown or incomplete option
parse_arguments() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help) print_help ;;
            -V|--version)
                echo "${SCRIPT_NAME} ${SCRIPT_VERSION}"
                exit "$TSL3_EXIT_OK"
                ;;
            --user=*)   CHART_USER="${1#*=}" ;;
            --period=*) CHART_PERIOD="${1#*=}" ;;
            --ttl=*)    LINK_TTL_MIN="${1#*=}" ;;
            --user|--period|--ttl)
                if [[ $# -lt 2 ]]; then
                    echo_error "Option $1 needs a value"
                    return 2
                fi
                case "$1" in
                    --user)   CHART_USER="$2" ;;
                    --period) CHART_PERIOD="$2" ;;
                    --ttl)    LINK_TTL_MIN="$2" ;;
                esac
                shift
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

# Function    : validate_input
# Description : Strictly validates user, period and TTL before anything is run or written.
# Arguments   : None
# Returns     : 0 when valid, 2 otherwise
validate_input() {
    if [[ -z "$CHART_USER" || -z "$CHART_PERIOD" ]]; then
        echo_error "--user and --period are required (see --help)"
        return 2
    fi
    if ! check_regex "$CHART_USER" '^[A-Za-z0-9_][A-Za-z0-9_.-]{0,31}$'; then
        echo_error "Invalid user name: [${CHART_USER}]"
        return 2
    fi
    if ! id -u "$CHART_USER" >/dev/null 2>&1; then
        echo_error "User [${CHART_USER}] does not exist on this server"
        return 2
    fi
    if ! check_regex "$CHART_PERIOD" '^[0-9]{1,4}[mhd]$'; then
        echo_error "Invalid period: [${CHART_PERIOD}] (examples: 30m, 12h, 1d, 2d)"
        return 2
    fi
    if ! check_regex "$LINK_TTL_MIN" '^[0-9]{1,5}$' \
        || (( 10#$LINK_TTL_MIN < 1 || 10#$LINK_TTL_MIN > MAX_TTL_MIN )); then
        echo_error "Invalid --ttl: [${LINK_TTL_MIN}] (1-${MAX_TTL_MIN} minutes)"
        return 2
    fi
    LINK_TTL_MIN=$((10#$LINK_TTL_MIN))
    return 0
}

# Function    : cleanup_tmp
# Description : Removes the temporary files created by this run.
# Arguments   : None
# Returns     : 0
cleanup_tmp() {
    [[ -n "$TMP_SVG" ]] && rm -f -- "$TMP_SVG"
    [[ -n "$TMP_LABELED" ]] && rm -f -- "$TMP_LABELED"
    [[ -n "$TMP_VIEWER" ]] && rm -f -- "$TMP_VIEWER"
    [[ -n "$TMP_DATA" ]] && rm -f -- "$TMP_DATA"
    return 0
}

# Function    : svg_attr
# Description : Prints the value of a double-quoted attribute of the root <svg> tag.
# Arguments   : $1 - root tag text, $2 - attribute name
# Returns     : printed value (empty if the attribute is missing)
svg_attr() {
    # The leading whitespace in the pattern keeps "width" from matching "stroke-width".
    printf '%s' "$1" | sed -nE 's/.*[[:space:]]'"$2"'="([^"]*)".*/\1/p'
}

# Function    : add_chart_header
# Description : Wraps the lvechart SVG in a larger SVG that has a white background and a header with
#               host, user, period and creation time. The original SVG is embedded untouched (as a
#               nested <svg>), so only its width and height are read, never rewritten.
# Arguments   : $1 - source SVG, $2 - destination SVG, $3 - host name
# Returns     : 0 on success, 1 when the size of the source SVG cannot be determined
add_chart_header() {
    local src="$1" dest="$2" host="$3"
    local content root_tag width height vb out_w out_h created

    content=$(<"$src")
    # Drop the XML declaration / DOCTYPE / comments before the root element: they are invalid inside a nested SVG.
    content="<svg${content#*<svg}"
    root_tag=$(printf '%s' "$content" | tr '\n\r\t' '   ' | grep -oE -m1 '<svg[^>]*>')

    width=$(svg_attr "$root_tag" "width")
    height=$(svg_attr "$root_tag" "height")
    if [[ ! "$width" =~ ^[0-9]+(\.[0-9]+)?(px)?$ || ! "$height" =~ ^[0-9]+(\.[0-9]+)?(px)?$ ]]; then
        # No usable width/height: try the viewBox ("min-x min-y width height").
        vb=$(svg_attr "$root_tag" "viewBox")
        read -r _ _ width height <<< "${vb//,/ }"
    fi
    width="${width%px}"
    height="${height%px}"
    if [[ ! "$width" =~ ^[0-9]+(\.[0-9]+)?$ || ! "$height" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        echo_log_only "add_chart_header: root tag without usable size: ${root_tag:0:200}"
        return 1
    fi
    width="${width%%.*}"
    height="${height%%.*}"

    out_w=$(( width > MIN_CHART_WIDTH ? width : MIN_CHART_WIDTH ))
    out_h=$(( height + HEADER_HEIGHT ))
    created=$(date '+%F %H:%M %Z')

    # Host, user and period are regex-validated earlier, so they need no XML escaping.
    {
        printf '<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="%s" height="%s" viewBox="0 0 %s %s">\n' \
            "$out_w" "$out_h" "$out_w" "$out_h"
        printf '<rect width="100%%" height="100%%" fill="#ffffff"/>\n'
        printf '<text x="10" y="22" font-family="Arial, Helvetica, sans-serif" font-size="16" font-weight="bold" fill="#111111">Host: %s    User: %s    Period: %s</text>\n' \
            "$host" "$CHART_USER" "$CHART_PERIOD"
        printf '<text x="10" y="42" font-family="Arial, Helvetica, sans-serif" font-size="12" fill="#555555">Created: %s</text>\n' "$created"
        printf '<line x1="0" y1="%s" x2="%s" y2="%s" stroke="#cccccc"/>\n' "$((HEADER_HEIGHT - 4))" "$out_w" "$((HEADER_HEIGHT - 4))"
        printf '<g transform="translate(0,%s)">\n%s\n</g>\n</svg>\n' "$HEADER_HEIGHT" "$content"
    } > "$dest"
    return 0
}

# Function    : write_viewer
# Description : Writes the PHP viewer that serves a chart exactly once. The token in the URL is
#               never the file name: the file is named sha256(token), so the SVG cannot be
#               fetched directly from the web server without going through the viewer.
#               The unlink() result decides who wins a race between two simultaneous requests.
# Arguments   : $1 - destination path
# Returns     : 0
write_viewer() {
    local dest="$1"
    cat > "$dest" <<'EOF'
<?php
// One-time viewer for LVE charts created by lve_chart_link.sh (Tech Support L3).
header('X-Robots-Tag: noindex, nofollow');
header('Cache-Control: no-store, max-age=0');
header('Referrer-Policy: no-referrer');
header('X-Content-Type-Options: nosniff');

function fail($code) {
    http_response_code($code);
    header('Content-Type: text/plain; charset=utf-8');
    echo "Link not found, expired or already used.\n";
    exit;
}

// HEAD and other methods must not consume the link (link-preview bots often send them).
if (($_SERVER['REQUEST_METHOD'] ?? '') !== 'GET') {
    header('Allow: GET');
    fail(405);
}

$token = $_GET['t'] ?? '';
if (!is_string($token) || !preg_match('/^[a-f0-9]{48}$/', $token)) {
    fail(404);
}

$file = __DIR__ . '/data/' . hash('sha256', $token) . '.bin';
$handle = @fopen($file, 'rb');
if ($handle === false) {
    fail(404);
}
if (!flock($handle, LOCK_EX)) {
    fclose($handle);
    fail(500);
}
$data = stream_get_contents($handle);
// Only the request whose unlink() succeeds may see the chart.
$consumed = @unlink($file);
flock($handle, LOCK_UN);
fclose($handle);
if (!$consumed || $data === false) {
    fail(404);
}

$newline = strpos($data, "\n");
if ($newline === false || strncmp($data, 'EXPIRES ', 8) !== 0) {
    fail(404);
}
if ((int) substr($data, 8, $newline - 8) < time()) {
    fail(404);
}
$svg = substr($data, $newline + 1);

header('Content-Type: image/svg+xml; charset=utf-8');
header("Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; img-src data:");
header('Content-Length: ' . strlen($svg));
echo $svg;
EOF
}

# Function    : remove_expired
# Description : Deletes chart files whose expiry time has passed and were never opened.
# Arguments   : None
# Returns     : 0
remove_expired() {
    local f first expires now
    now=$(date +%s)
    for f in "${DATA_DIR}"/*.bin; do
        [[ -f "$f" ]] || continue
        first=""
        IFS= read -r first < "$f" || true
        expires="${first#EXPIRES }"
        # An unreadable or malformed file is treated as expired.
        if [[ ! "$expires" =~ ^[0-9]+$ ]] || (( expires < now )); then
            rm -f -- "$f"
            echo_log_only "Removed expired chart file [$(basename "$f")]"
        fi
    done
    return 0
}

# Function    : create_link
# Description : Generates the chart, stores it under a random token and prints the link.
# Arguments   : None
# Returns     : 0 on success, 1 on failure
create_link() {
    local fqdn token hash expires_at final_svg

    fqdn=$(hostname -f 2>/dev/null | tr -cd 'A-Za-z0-9._-')
    [[ -n "$fqdn" ]] || fqdn=$(hostname | tr -cd 'A-Za-z0-9._-')
    if [[ -z "$fqdn" ]]; then
        echo_error "Cannot determine the server hostname"
        return 1
    fi

    # 0733 on the data dir: the web user can delete a file (one-time use) but cannot list the tokens.
    if ! install -d -m 0755 "$CHART_DIR" || ! install -d -m 0733 "$DATA_DIR"; then
        echo_error "Cannot create ${CHART_DIR}"
        return 1
    fi
    chmod 0733 "$DATA_DIR"

    TMP_VIEWER=$(mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX") || return 1
    write_viewer "$TMP_VIEWER"
    if ! install -m 0644 "$TMP_VIEWER" "${CHART_DIR}/${VIEWER_NAME}"; then
        echo_error "Cannot install ${CHART_DIR}/${VIEWER_NAME}"
        return 1
    fi

    remove_expired

    TMP_SVG=$(mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX") || return 1
    echo_info "Building chart for [${CHART_USER}], period [${CHART_PERIOD}]"
    if ! lvechart --user "$CHART_USER" --period="$CHART_PERIOD" --output="$TMP_SVG" >/dev/null 2>&1; then
        echo_error "lvechart failed for user [${CHART_USER}] (period ${CHART_PERIOD})"
        return 1
    fi
    if [[ ! -s "$TMP_SVG" ]] || ! grep -q '<svg' "$TMP_SVG"; then
        echo_error "lvechart did not produce a valid SVG (no data for this user/period?)"
        return 1
    fi

    # 24 random bytes = 48 hex characters. The raw token is never written to the log or to disk.
    token=$(head -c 24 /dev/urandom | od -An -v -tx1 | tr -d ' \n')
    if [[ ! "$token" =~ ^[a-f0-9]{48}$ ]]; then
        echo_error "Cannot generate a random token"
        return 1
    fi
    hash=$(printf '%s' "$token" | sha256sum | cut -d' ' -f1)
    expires_at=$(( $(date +%s) + LINK_TTL_MIN * 60 ))

    TMP_LABELED=$(mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX") || return 1
    if add_chart_header "$TMP_SVG" "$TMP_LABELED" "$fqdn" && [[ -s "$TMP_LABELED" ]]; then
        final_svg="$TMP_LABELED"
    else
        echo_warning "Could not read the chart size; the chart is published without the info header"
        final_svg="$TMP_SVG"
    fi

    TMP_DATA=$(mktemp "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX") || return 1
    { printf 'EXPIRES %s\n' "$expires_at"; cat "$final_svg"; } > "$TMP_DATA"
    if ! install -m 0644 "$TMP_DATA" "${DATA_DIR}/${hash}.bin"; then
        echo_error "Cannot store the chart in ${DATA_DIR}"
        return 1
    fi

    echo_success "One-time link created (valid for ${LINK_TTL_MIN} min if not opened)"
    # Terminal only: the link is a secret and must not reach the log, the email or the panel.
    echo_no_log "https://${fqdn}/lvechart/${VIEWER_NAME}?t=${token}"
    return 0
}

# Function    : main
# Description : Validates input and creates the one-time chart link.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    # Chain the cleanup with the loader's EXIT trap so log_end still runs.
    trap 'rc=$?; cleanup_tmp; log_end "$rc"' EXIT

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"
    validate_input || return "$TSL3_EXIT_USAGE"

    if ! require_root; then
        return "$TSL3_EXIT_PERMISSION"
    fi
    local bin
    for bin in lvechart sha256sum hostname install od; do
        if ! check_binary "$bin"; then
            echo_error "Required binary not found: ${bin}"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
    done
    if [[ ! -d "$WEB_ROOT" ]]; then
        echo_error "${WEB_ROOT} not found; a web server serving it is required"
        return "$TSL3_EXIT_DEPENDENCY"
    fi

    create_link || return "$TSL3_EXIT_ERROR"
    return "$TSL3_EXIT_OK"
}

main "$@"
