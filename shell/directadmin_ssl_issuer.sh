#!/usr/bin/env bash


TSL3_SCRIPT_NAME="directadmin_ssl_issuer"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : directadmin_ssl_issuer.sh
# Description : DirectAdmin bulk SSL issuance. Requests a Let's Encrypt
#               certificate for every domain that points to this server and has
#               no valid certificate, then writes an HTML report to the web root.
# Team        : Tech Support L3
# Author      : sh.rahimpour
# Version     : 1.0.0
# Usage       : directadmin_ssl_issuer.sh [--dry-run] [-h|--help] [-V|--version]
# Options     : --dry-run       Check domains only: do not change DirectAdmin settings,
#                               clear the task queue or issue certificates; the report
#                               is written to the TSL3 temp directory instead of the web root
#               -h, --help      Show usage
#               -V, --version   Show script version
# Requires    : root, DirectAdmin, da, dig, ip, awk, grep, openssl, ping,
#               timeout, systemctl, truncate
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

SCRIPT_VERSION="1.0.0"

OUTPUT_DIR="/var/www/html"
TIMESTAMP=$(date '+%Y%m%d_%H%M%S')
OUTPUT_FILE="${OUTPUT_DIR}/ssl_report.html"
LE_SCRIPT="/usr/local/directadmin/scripts/letsencrypt.sh"
DA_TASK_QUEUE="/usr/local/directadmin/data/task.queue"
DA_TASK_QUEUE_CB="/usr/local/directadmin/data/task.queue.cb"
DA_DATA="/usr/local/directadmin/data/users"
SSL_TIMEOUT=6
CERT_RENEW_THRESHOLD=604800   # 7 days
ISSUANCE_DELAY=3
# Domain and user names come from file names under DA_DATA and are passed to
# dig, openssl and letsencrypt.sh: accept only safe characters.
DOMAIN_REGEX="^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\\.)+[A-Za-z]{2,63}$"
USER_REGEX="^[A-Za-z0-9_][A-Za-z0-9_.-]*$"

SERVER_IP=""
SUCCESS_LIST=()
FAILED_LIST=()
SKIPPED_SSL_LIST=()
SKIPPED_IP_LIST=()
user_count=0
domain_count=0
issued_count=0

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
  --dry-run          Check domains only: do not change DirectAdmin settings, clear the
                     task queue or issue certificates; the report is written to the
                     TSL3 temp directory instead of the web root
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

# ── Preflight ─────────────────────────────────────────────────────────────────

# Function    : preflight
# Description : Checks privileges, panel, dependencies and required paths.
# Arguments   : None
# Returns     : 0 on success, otherwise a TSL3 exit code
preflight() {
    local dep
    require_root || return "$TSL3_EXIT_PERMISSION"
    for dep in da dig ip awk grep openssl ping timeout systemctl truncate; do
        if ! check_binary "$dep"; then
            echo_error "Missing dependency: ${dep}"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
    done
    if ! is_directadmin; then
        echo_error "This script requires a DirectAdmin server."
        return "$TSL3_EXIT_ERROR"
    fi
    [[ -f "$LE_SCRIPT" ]] || { echo_error "letsencrypt.sh not found: ${LE_SCRIPT}"; return "$TSL3_EXIT_DEPENDENCY"; }
    [[ -d "$OUTPUT_DIR" ]] || { echo_error "Output dir not found: ${OUTPUT_DIR}"; return "$TSL3_EXIT_ERROR"; }
    [[ -d "$DA_DATA" ]] || { echo_error "${DA_DATA} not found"; return "$TSL3_EXIT_ERROR"; }
    return 0
}

# Function    : prepare_directadmin
# Description : Sets the DNS TTL to 0 so new records propagate fast, then reloads DirectAdmin.
# Arguments   : None
# Returns     : 0 (failures are reported as warnings)
prepare_directadmin() {
    run_or_dry da config-set dns_ttl 0 >/dev/null < /dev/null || echo_warning "da config-set dns_ttl 0 failed."
    run_or_dry systemctl reload directadmin || echo_warning "Reloading DirectAdmin failed."
    return 0
}

# ── Server IP ─────────────────────────────────────────────────────────────────

# Function    : detect_server_ip
# Description : Finds the primary IPv4 address of the server.
# Arguments   : None
# Returns     : 0 and sets SERVER_IP, 1 if no valid IP was found
detect_server_ip() {
    # Print the word after "src" in the route to a public address.
    SERVER_IP=$(ip route get 1.1.1.1 2>/dev/null \
        | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
    [[ -z "$SERVER_IP" ]] && SERVER_IP=$(ip route get 1.1.1.1 2>/dev/null | awk '{print $7; exit}')
    [[ -z "$SERVER_IP" ]] && SERVER_IP=$(hostname -I | awk '{print $1}')
    if ! check_ip "$SERVER_IP"; then
        echo_error "Cannot determine server IP"
        return 1
    fi
    echo_info "Hostname:  $(hostname)"
    echo_info "Server IP: ${SERVER_IP}"
    return 0
}

# ── DNS check ─────────────────────────────────────────────────────────────────

# Function    : points_here
# Description : Checks whether any A record of the domain is the server IP.
# Arguments   : $1 - domain
# Returns     : 0 if a resolved IP matches the server IP, 1 otherwise
points_here() {
    local domain="$1"

    # dig — returns all A records
    local ips
    ips=$(dig +short +time=5 +tries=2 A "$domain" 2>/dev/null \
        | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true)

    # ping fallback — libc resolver, parse "(IP)" from first line
    if [[ -z "$ips" ]]; then
        ips=$(ping -c1 -W1 "$domain" 2>/dev/null \
            | grep -oE '\([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\)' \
            | tr -d '()' | head -1 || true)
    fi

    [[ -z "$ips" ]] && return 1
    # Whole-line match: 1.2.3.4 must not match 1.2.3.45.
    echo "$ips" | grep -qxF "$SERVER_IP"
}

# ── SSL / cert check ──────────────────────────────────────────────────────────

# Function    : cert_ok
# Description : Checks whether the domain already has a valid certificate that does
#               not expire within CERT_RENEW_THRESHOLD seconds.
# Arguments   : $1 - domain, $2 - DirectAdmin user
# Returns     : 0 if the certificate is valid, 1 otherwise
cert_ok() {
    local domain="$1" username="$2"
    local cert_file="${DA_DATA}/${username}/domains/${domain}.cert"

    # Fast path: cert file on disk
    if [[ -s "$cert_file" ]]; then
        if openssl x509 -noout -checkend "$CERT_RENEW_THRESHOLD" -in "$cert_file" 2>/dev/null; then
            return 0
        fi
    fi

    # Slow path: live SSL check
    local output
    output=$(echo | timeout "$SSL_TIMEOUT" openssl s_client \
        -connect "${domain}:443" -servername "$domain" 2>&1)
    echo "$output" | grep -q "Verify return code: 0 (ok)" || return 1
    echo "$output" | openssl x509 -noout -checkend "$CERT_RENEW_THRESHOLD" 2>/dev/null
}

# ── Clear DA task queue ───────────────────────────────────────────────────────

# Function    : clear_task_queue
# Description : Backs up and empties the DirectAdmin task queue files.
# Arguments   : None
# Returns     : 0 on success, 1 if the backup or the truncation failed
clear_task_queue() {
    local backup="${TSL3_TMP_DIR}/task.queue.bak.${TIMESTAMP}"
    echo_info "Clearing DirectAdmin task queue..."
    if [[ -f "$DA_TASK_QUEUE" ]]; then
        # Never clear the queue without a backup of the pending tasks.
        if ! cp "$DA_TASK_QUEUE" "$backup"; then
            echo_error "Cannot back up ${DA_TASK_QUEUE} to ${backup}; the queue was not cleared."
            return 1
        fi
        echo_info "task.queue backup: ${backup}"
        run_or_dry truncate -s 0 "$DA_TASK_QUEUE" || { echo_error "Cannot clear ${DA_TASK_QUEUE}"; return 1; }
        echo_info "task.queue cleared"
    else
        echo_warning "${DA_TASK_QUEUE} not found"
    fi
    if [[ -f "$DA_TASK_QUEUE_CB" ]]; then
        run_or_dry truncate -s 0 "$DA_TASK_QUEUE_CB" || { echo_error "Cannot clear ${DA_TASK_QUEUE_CB}"; return 1; }
        echo_info "task.queue.cb cleared"
    fi
    return 0
}

# ── Scan domains ──────────────────────────────────────────────────────────────

# Function    : issue_ssl
# Description : Requests a Let's Encrypt certificate and records the result.
# Arguments   : $1 - domain, $2 - DirectAdmin user
# Returns     : 0
issue_ssl() {
    local domain="$1" username="$2"
    local cmd_output cmd_exit err

    # Let's Encrypt rate limits: wait between consecutive requests.
    [[ "$issued_count" -gt 0 && "$TSL3_DRY_RUN" != "true" ]] && sleep "$ISSUANCE_DELAY"

    echo_info "Requesting SSL: ${domain} (user: ${username})"
    issued_count=$((issued_count + 1))
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        run_or_dry "$LE_SCRIPT" request "$domain" 2048
        SUCCESS_LIST+=("$domain|$username|DRY-RUN (not issued)")
        return 0
    fi

    # </dev/null: under "curl ... | bash" stdin is the script itself.
    cmd_output=$("$LE_SCRIPT" request "$domain" 2048 2>&1 < /dev/null) && cmd_exit=0 || cmd_exit=$?

    if [[ "$cmd_exit" -eq 0 ]]; then
        SUCCESS_LIST+=("$domain|$username|Issued OK")
        echo_success "SUCCESS   ${domain}"
    else
        # Keep the last two error-looking lines of the output as the reason.
        err=$(echo "$cmd_output" \
            | grep -i "error\|could not\|failed\|timeout" 2>/dev/null \
            | grep -v "^#" | tail -2 | tr '\n' ' ' || true)
        [[ -z "$err" ]] && err=$(echo "$cmd_output" | tail -2 | tr '\n' ' ')
        FAILED_LIST+=("$domain|$username|${err:0:200}")
        echo_error "FAILED    ${domain} — ${err}"
        echo_log_only "letsencrypt.sh output for ${domain}: ${cmd_output}"
    fi
    return 0
}

# Function    : scan_domains
# Description : Walks all DirectAdmin users and domains and issues missing certificates.
# Arguments   : None
# Returns     : 0
scan_domains() {
    local user_dir username domains_dir conf_file domain resolved
    local conf_files=()

    echo_info "Scanning ${DA_DATA} ..."

    for user_dir in "${DA_DATA}"/*/; do
        [[ -d "$user_dir" ]] || continue
        username=$(basename "$user_dir")
        if ! check_regex "$username" "$USER_REGEX"; then
            echo_warning "Skipping unexpected user directory: ${user_dir}"
            continue
        fi
        domains_dir="${user_dir}domains"
        [[ -d "$domains_dir" ]] || continue
        user_count=$((user_count + 1))

        shopt -s nullglob
        conf_files=("${domains_dir}"/*.conf)
        shopt -u nullglob
        [[ ${#conf_files[@]} -eq 0 ]] && continue

        for conf_file in "${conf_files[@]}"; do
            [[ -f "$conf_file" ]] || continue
            domain=$(basename "$conf_file" .conf)
            if ! check_regex "$domain" "$DOMAIN_REGEX"; then
                echo_warning "Skipping invalid domain name: ${domain} (user: ${username})"
                continue
            fi
            domain_count=$((domain_count + 1))

            # Step 1: Does domain resolve to this server?
            if ! points_here "$domain"; then
                resolved=$(dig +short +time=3 +tries=1 A "$domain" 2>/dev/null \
                    | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)
                SKIPPED_IP_LIST+=("$domain|$username|${resolved:-no A record}")
                echo_info "SKIP IP   ${domain} → ${resolved:-no A record}"
                continue
            fi

            # Step 2: Does it already have a valid cert?
            if cert_ok "$domain" "$username"; then
                SKIPPED_SSL_LIST+=("$domain|$username|cert valid")
                echo_info "SKIP SSL  ${domain}"
                continue
            fi

            # Step 3: Issue SSL
            issue_ssl "$domain" "$username"
        done
    done

    echo_info "Scan complete: ${user_count} users, ${domain_count} domains"
    return 0
}

# ── HTML report ───────────────────────────────────────────────────────────────

# Function    : html_escape
# Description : Escapes text for safe use inside HTML (the report is served from the web root).
# Arguments   : $1 - raw text
# Returns     : Prints the escaped text
html_escape() {
    local text="$1"
    # Replacements are quoted: since bash 5.2 an unquoted "&" means "the matched text".
    text="${text//&/"&amp;"}"
    text="${text//</"&lt;"}"
    text="${text//>/"&gt;"}"
    text="${text//\"/"&quot;"}"
    text="${text//\'/"&#39;"}"
    printf '%s' "$text"
}

# Function    : render_rows
# Description : Prints one HTML table row per "domain|user|note" entry.
# Arguments   : $1 - CSS class, $2 - badge label, $3.. - entries
# Returns     : Prints HTML
render_rows() {
    local css_class="$1" label="$2"
    shift 2
    local entry domain user note
    for entry in "$@"; do
        IFS='|' read -r domain user note <<< "$entry"
        echo "    <tr><td class=\"badge ${css_class}\">${label}</td><td>$(html_escape "$domain")</td><td>$(html_escape "$user")</td><td>$(html_escape "$note")</td></tr>"
    done
}

# Function    : write_report
# Description : Writes the HTML report to OUTPUT_FILE.
# Arguments   : None
# Returns     : 0 on success, 1 if the file cannot be written
write_report() {
    local total_success=${#SUCCESS_LIST[@]}
    local total_failed=${#FAILED_LIST[@]}
    local total_skip_ssl=${#SKIPPED_SSL_LIST[@]}
    local total_skip_ip=${#SKIPPED_IP_LIST[@]}

    echo_info "Writing report: ${OUTPUT_FILE}"

    {
cat << 'HTMLSTART'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
HTMLSTART

echo "<title>SSL Report — $(date '+%Y-%m-%d %H:%M')</title>"

cat << 'HTMLSTYLE'
<style>
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body { font-family: 'Courier New', monospace; background: #0d1117; color: #c9d1d9; padding: 24px; font-size: 14px; }
  h1 { color: #58a6ff; margin-bottom: 18px; font-size: 20px; letter-spacing: 1px; }
  .meta { background: #161b22; border: 1px solid #30363d; border-radius: 6px; padding: 14px 18px; margin-bottom: 18px; line-height: 2.2; }
  .meta span { color: #8b949e; }
  .pills { display: flex; gap: 10px; flex-wrap: wrap; margin-bottom: 20px; }
  .pill { padding: 5px 14px; border-radius: 20px; font-size: 13px; font-weight: bold; }
  .p-ok  { background:#0d4429; color:#3fb950; border:1px solid #3fb950; }
  .p-err { background:#3d0c0c; color:#f85149; border:1px solid #f85149; }
  .p-ssl { background:#1c2128; color:#8b949e; border:1px solid #30363d; }
  .p-ip  { background:#2d1f00; color:#d29922; border:1px solid #d29922; }
  table { width:100%; border-collapse:collapse; }
  thead tr { background:#161b22; }
  th { padding:9px 14px; text-align:left; color:#8b949e; border-bottom:1px solid #30363d; font-size:12px; text-transform:uppercase; letter-spacing:.5px; }
  td { padding:7px 14px; border-bottom:1px solid #21262d; vertical-align:top; word-break:break-word; }
  tr:hover td { background:#161b22; }
  .badge { border-radius:4px; padding:2px 8px; font-size:12px; font-weight:bold; white-space:nowrap; }
  .SUCCESS  { background:#0d4429; color:#3fb950; }
  .FAILED   { background:#3d0c0c; color:#f85149; }
  .SKIP_SSL { background:#1c2128; color:#8b949e; }
  .SKIP_IP  { background:#2d1f00; color:#d29922; }
  .section-hdr td { background:#161b22; color:#58a6ff; font-weight:bold; font-size:12px; padding:5px 14px; letter-spacing:.5px; }
</style>
</head>
<body>
HTMLSTYLE

echo "<h1>&#x1F512; DirectAdmin SSL Report</h1>"
echo "<div class=\"meta\">"
echo "  <span>Generated:</span> $(date '+%Y-%m-%d %H:%M:%S') &nbsp;&nbsp;"
echo "  <span>Server IP:</span> ${SERVER_IP} &nbsp;&nbsp;"
echo "  <span>Users:</span> ${user_count} &nbsp;&nbsp;"
echo "  <span>Domains:</span> ${domain_count}"
echo "</div>"
echo "<div class=\"pills\">"
echo "  <div class=\"pill p-ok\">&#x2713; Issued: ${total_success}</div>"
echo "  <div class=\"pill p-err\">&#x2717; Failed: ${total_failed}</div>"
echo "  <div class=\"pill p-ssl\">&#x23E9; Has SSL: ${total_skip_ssl}</div>"
echo "  <div class=\"pill p-ip\">&#x26A0; IP mismatch: ${total_skip_ip}</div>"
echo "</div>"

cat << 'HTMLTABLE'
<table>
  <thead>
    <tr><th>Status</th><th>Domain</th><th>User</th><th>Note</th></tr>
  </thead>
  <tbody>
HTMLTABLE

if [[ "$total_success" -gt 0 ]]; then
    echo "    <tr class=\"section-hdr\"><td colspan=\"4\">&#x2713; ISSUED</td></tr>"
    render_rows "SUCCESS" "ISSUED" "${SUCCESS_LIST[@]}"
fi
if [[ "$total_failed" -gt 0 ]]; then
    echo "    <tr class=\"section-hdr\"><td colspan=\"4\">&#x2717; FAILED</td></tr>"
    render_rows "FAILED" "FAILED" "${FAILED_LIST[@]}"
fi
if [[ "$total_skip_ip" -gt 0 ]]; then
    echo "    <tr class=\"section-hdr\"><td colspan=\"4\">&#x26A0; IP MISMATCH</td></tr>"
    render_rows "SKIP_IP" "IP" "${SKIPPED_IP_LIST[@]}"
fi
if [[ "$total_skip_ssl" -gt 0 ]]; then
    echo "    <tr class=\"section-hdr\"><td colspan=\"4\">&#x23E9; HAS VALID SSL</td></tr>"
    render_rows "SKIP_SSL" "HAS SSL" "${SKIPPED_SSL_LIST[@]}"
fi

if [[ "$((total_success + total_failed + total_skip_ssl + total_skip_ip))" -eq 0 ]]; then
    echo "    <tr><td colspan=\"4\" style=\"text-align:center;padding:20px;color:#8b949e;\">No domain conf files found under ${DA_DATA}</td></tr>"
fi

cat << 'HTMLEND'
  </tbody>
</table>
</body>
</html>
HTMLEND
    } > "$OUTPUT_FILE" || { echo_error "Cannot write ${OUTPUT_FILE}"; return 1; }
    return 0
}

# Function    : main
# Description : Runs preflight, SSL issuance, report and config rewrite.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    local rc

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"
    # A dry-run report must not replace the published one.
    [[ "$TSL3_DRY_RUN" == "true" ]] && OUTPUT_FILE="${TSL3_TMP_DIR}/ssl_report.html"

    preflight
    rc=$?
    [[ "$rc" -ne 0 ]] && return "$rc"

    prepare_directadmin
    detect_server_ip || return "$TSL3_EXIT_ERROR"
    clear_task_queue || return "$TSL3_EXIT_ERROR"
    scan_domains
    write_report || return "$TSL3_EXIT_ERROR"

    echo_info "Rewriting Configs..."
    run_or_dry da build rewrite_confs >> "$LOG_FILE" 2>&1 < /dev/null || echo_warning "da build rewrite_confs failed (see log)."

    echo_success "Done. Issued: ${#SUCCESS_LIST[@]} | Failed: ${#FAILED_LIST[@]} | Has SSL: ${#SKIPPED_SSL_LIST[@]} | IP mismatch: ${#SKIPPED_IP_LIST[@]}"
    echo_info "Report: ${OUTPUT_FILE}"
    [[ "$TSL3_DRY_RUN" == "true" ]] || echo_info "Link: $(hostname)/ssl_report.html"
    return "$TSL3_EXIT_OK"
}

main "$@"
