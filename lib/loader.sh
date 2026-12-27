#!/usr/bin/env bash

# ==========================================================
# Tech Support L3 - Loader Library (loader.sh)
# Team    : Tech Support L3
# Version : 1.1.1
# Location: https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh
# Purpose : Shared logging, helpers and error handling for
#           all TSL3 Bash scripts. Load it right after the
#           shebang using the standard bootstrap block from the
#           tsl3_scripting_standards skill, then call log_start.
# ==========================================================

# -------------- GLOBALS --------------
# TSL3_SCRIPT_NAME is declared by each script before loading this file.
# This is necessary because remote execution may make $0 equal to bash or /dev/fd/*.
SCRIPT_NAME="${TSL3_SCRIPT_NAME:-$(basename "$0" .sh)}"
RUN_TIME=$(date +'%Y-%m-%d_%H-%M-%S')
CURRENT_USER=$(whoami)
PROCESS_PID=$$
TSL3_START_EPOCH=$(date +%s)

# Standard exit codes (used by the scripts that source this loader)
# shellcheck disable=SC2034
TSL3_EXIT_OK=0
# shellcheck disable=SC2034
TSL3_EXIT_ERROR=1
# shellcheck disable=SC2034
TSL3_EXIT_USAGE=2
TSL3_EXIT_DEPENDENCY=3
# shellcheck disable=SC2034
TSL3_EXIT_PERMISSION=4

# Directories and remote files location (public repo, "files" folder)
TSL3_LOG_DIR="/var/log/tsl3"
TSL3_TMP_DIR="/tmp/tsl3"
TSL3_FILES_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/files"

# Run report: at the end of every run the result goes to the TSL3 panel (run stats, «جستجوی اجراها») and by
# email to the team. Best-effort only: it never changes the exit code and never prints to the terminal.
#   TSL3_REPORT_URL   panel endpoint ("" = no panel report)
#   TSL3_REPORT_TOKEN only if «توکن گزارش اجرای اسکریپت‌ها» is set in the panel
#   TSL3_MAIL_TO      recipient ("" = no email)
#   TSL3_MAIL_ON      all (every run) | failed (failed / cancelled runs only) | off
#   TSL3_MAIL_TIMEOUT seconds the mail submission may take (default 10). The email is submitted BEFORE the panel
#                     report so that its outcome can be sent to the panel as "mail_status" / "mail_detail":
#                     accepted | failed | timeout | unavailable | skipped. "accepted" means the local
#                     sendmail-compatible transport (Exim, Postfix, msmtp ...) took the message; it does NOT prove
#                     that it reached the inbox. Diagnostics go to the run log only, never to the terminal.
#   TSL3_SKIP_REPORT  true for runs that should not be reported (e.g. -h / --help)
#   TSL3_REPORT_LOG   true = also upload the full log of the run to the panel (signed-in users only see it)
#   TSL3_MAIL_LOG_LINES  last lines of the log put in the email of a failed run (0 = none)
#   TSL3_PANEL_URL    panel address for the links in the email
TSL3_REPORT_URL="${TSL3_REPORT_URL:-https://api.techsup.ir/api/scripts/run}"
TSL3_REPORT_LOG="${TSL3_REPORT_LOG:-true}"
TSL3_MAIL_LOG_LINES="${TSL3_MAIL_LOG_LINES:-30}"
TSL3_PANEL_URL="${TSL3_PANEL_URL:-https://dash.techsup.ir}"
# Same value as «توکن گزارش اجرای اسکریپت‌ها» (SCRIPT_RUN_TOKEN) in the panel's Settings. Anyone who can read this
# repo can read it: it only keeps random internet traffic out of the run stats. Rotate it in the panel and here together.
TSL3_REPORT_TOKEN="${TSL3_REPORT_TOKEN:-43569f8154245e5340dab839f29d79facb5adc178aba3823ec3a2ab47bc80a29}"
TSL3_MAIL_TO="${TSL3_MAIL_TO:-tsl3@iranserver.com}"
TSL3_MAIL_ON="${TSL3_MAIL_ON:-all}"
TSL3_MAIL_TIMEOUT="${TSL3_MAIL_TIMEOUT:-10}"
TSL3_MAIL_STATUS="skipped"
TSL3_MAIL_DETAIL=""
TSL3_SKIP_REPORT="${TSL3_SKIP_REPORT:-false}"
TSL3_REPORTED=false
# Run context, taken when the loader is sourced: the script's own arguments ("$@" of a sourced file are the
# script's), where it was started from, and an id that ties the report, the log upload and the email together.
TSL3_RUN_ID="$(cat /proc/sys/kernel/random/uuid 2>/dev/null || printf '%s-%s-%s' "$(date +%s)" "$$" "$RANDOM")"
TSL3_WORKDIR="$PWD"
TSL3_SCRIPT_PATH="$0"
# Run as `bash <(curl -kLs …/name.sh) args` the script is /dev/fd/63: report that form, not the fd path.
if [[ "$0" == /dev/fd/* || "$0" == /proc/self/fd/* ]]; then
    TSL3_COMMAND_PREFIX="bash <(curl -kLs …/${TSL3_SCRIPT_NAME:-$SCRIPT_NAME}.sh)"
else
    TSL3_COMMAND_PREFIX="$0"
fi
TSL3_ARGS=("$@")
# Argument names whose values are never reported (password, token, key …).
TSL3_SENSITIVE_REGEX='(pass|pwd|secret|token|api.?key|credential|private.?key|auth)'

SILENT_MODE=${SILENT_MODE:-false}
TSL3_DRY_RUN=${TSL3_DRY_RUN:-false}

# Create directories; fall back to /tmp when /var/log is not writable (non-root run)
mkdir -p "$TSL3_LOG_DIR" "$TSL3_TMP_DIR" 2>/dev/null
# A directory created earlier by another user (e.g. root) is not usable: use a per-user one
if [[ ! -w "$TSL3_TMP_DIR" ]]; then
    TSL3_TMP_DIR="/tmp/tsl3_$(id -u)"
    mkdir -p "$TSL3_TMP_DIR" 2>/dev/null
fi
chmod 700 "$TSL3_TMP_DIR" 2>/dev/null
if [[ ! -w "$TSL3_LOG_DIR" ]]; then
    TSL3_LOG_DIR="${TSL3_TMP_DIR}/logs"
    mkdir -p "$TSL3_LOG_DIR" 2>/dev/null
fi
LOG_FILE="${TSL3_LOG_DIR}/${SCRIPT_NAME}_${RUN_TIME}.log"

# -------------- LOGGER --------------
COLOR_RESET="\e[0m"
COLOR_RED="\e[31m"
COLOR_GREEN="\e[32m"
COLOR_YELLOW="\e[33m"
COLOR_BLUE="\e[34m"
COLOR_MAGENTA="\e[35m"
COLOR_CYAN="\e[36m"
COLOR_WHITE="\e[37m"

# Function    : log_message
# Description : Writes a timestamped entry to the log file and, unless
#               SILENT_MODE=true, to the terminal.
# Arguments   : $1 - level name, $2 - color code, $3.. - message
log_message() {
    local level_name="$1"
    local color_code="$2"
    shift 2
    local timestamp aligned_level log_entry
    printf -v timestamp '%(%Y-%m-%d %H:%M:%S)T' -1
    printf -v aligned_level '%-7s' "$level_name"
    log_entry="[${timestamp}] [${aligned_level}] - $*"

    echo "$log_entry" 2>/dev/null >> "$LOG_FILE"

    if [[ "$SILENT_MODE" != "true" ]]; then
        echo -e "${color_code}${log_entry}${COLOR_RESET}"
    fi
}

echo_error()   { log_message "ERROR"   "$COLOR_RED"     "$@"; }
echo_success() { log_message "SUCCESS" "$COLOR_GREEN"   "$@"; }
echo_warning() { log_message "WARNING" "$COLOR_YELLOW"  "$@"; }
echo_info()    { log_message "INFO"    "$COLOR_BLUE"    "$@"; }
echo_notice()  { log_message "NOTICE"  "$COLOR_CYAN"    "$@"; }
echo_trace()   { log_message "TRACE"   "$COLOR_MAGENTA" "$@"; }
echo_message() { log_message "MESSAGE" "$COLOR_WHITE"   "$@"; }

# Terminal only, nothing is written to the log file
echo_no_log() {
    local timestamp
    printf -v timestamp '%(%Y-%m-%d %H:%M:%S)T' -1
    if [[ "$SILENT_MODE" != "true" ]]; then
        echo -e "${COLOR_WHITE}[${timestamp}] [NO_LOG ] - $*${COLOR_RESET}"
    fi
}

# Log file only, nothing is printed to the terminal
echo_log_only() {
    local timestamp
    printf -v timestamp '%(%Y-%m-%d %H:%M:%S)T' -1
    echo "[${timestamp}] [LOG_ONLY] - $*" 2>/dev/null >> "$LOG_FILE"
}

log_separator() {
    local separator="----------------------------------------"
    local timestamp
    printf -v timestamp '%(%Y-%m-%d %H:%M:%S)T' -1
    echo "[${timestamp}] ${separator}" 2>/dev/null >> "$LOG_FILE"
    if [[ "$SILENT_MODE" != "true" ]]; then
        echo -e "${COLOR_CYAN}${separator}${COLOR_RESET}"
    fi
}

# Function    : log_start
# Description : Must be called right after sourcing the loader. Resolves a
#               usable script name (also for remote execution) and starts logging.
log_start() {
    local invalid_script_name="false"

    # Prefer the explicit script identity supplied before sourcing the loader.
    # Validate it before using it in a log path; otherwise fall back to $0.
    if [[ -n "${TSL3_SCRIPT_NAME:-}" ]]; then
        if [[ "$TSL3_SCRIPT_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
            SCRIPT_NAME="$TSL3_SCRIPT_NAME"
        else
            SCRIPT_NAME="remote_script"
            invalid_script_name="true"
        fi
    elif [[ -z "${SCRIPT_NAME:-}" ]] || [[ "$SCRIPT_NAME" =~ ^[0-9]+$ ]] \
        || [[ "$SCRIPT_NAME" =~ ^/dev/fd ]] || [[ "$SCRIPT_NAME" =~ ^(bash|sh|stdin|-bash)$ ]]; then
        SCRIPT_NAME="remote_script"
    fi

    RUN_TIME=$(date +'%Y-%m-%d_%H-%M-%S')
    LOG_FILE="${TSL3_LOG_DIR}/${SCRIPT_NAME}_${RUN_TIME}.log"
    touch "$LOG_FILE" 2>/dev/null || true

    if [[ "$invalid_script_name" == "true" ]]; then
        echo_warning "Invalid TSL3_SCRIPT_NAME; using remote_script for log naming."
    fi
    echo_info "[${SCRIPT_NAME}] script started by user [${CURRENT_USER}] with PID [${PROCESS_PID}]"
    echo_log_only "Log file: ${LOG_FILE}"
}

# Function    : tsl3_json_escape
# Description : Escapes a string for a JSON value (backslash, quote, control characters dropped).
tsl3_json_escape() {
    local s="${1//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '%s' "$s" | tr -d '\000-\037'
}

# Function    : tsl3_safe_args
# Description : The script's arguments for the report, with secrets replaced: --password=x → --password=****,
#               and the value after a flag like --token. Sets TSL3_SAFE_ARGS (text) and TSL3_INPUTS_JSON
#               (the panel's "inputs" list).
tsl3_safe_args() {
    local out=() json="" i=0 arg hide_next=false redacted had_nocase=false
    shopt -q nocasematch && had_nocase=true
    shopt -s nocasematch
    for arg in "${TSL3_ARGS[@]}"; do
        i=$((i + 1)); redacted=false
        if [[ "$hide_next" == "true" ]]; then
            arg="****"; redacted=true; hide_next=false
        elif [[ "$arg" =~ ^-{1,2}[^=]*${TSL3_SENSITIVE_REGEX}[^=]*= ]]; then
            arg="${arg%%=*}=****"; redacted=true
        elif [[ "$arg" =~ ^-{1,2}[A-Za-z0-9_.-]*${TSL3_SENSITIVE_REGEX}[A-Za-z0-9_.-]*$ ]]; then
            hide_next=true
        fi
        out+=("$arg")
        [[ -n "$json" ]] && json+=","
        if [[ "$redacted" == "true" ]]; then
            json+="{\"kind\":\"arg\",\"index\":${i},\"value\":\"\",\"redacted\":true}"
        else
            json+="{\"kind\":\"arg\",\"index\":${i},\"value\":\"$(tsl3_json_escape "$arg")\",\"redacted\":false}"
        fi
    done
    [[ "$had_nocase" == "true" ]] || shopt -u nocasematch
    TSL3_SAFE_ARGS="${out[*]}"
    TSL3_INPUTS_JSON="[${json}]"
}

# Function    : tsl3_mail_result
# Description : Records the outcome of the email attempt (TSL3_MAIL_STATUS / TSL3_MAIL_DETAIL, sent to the panel)
#               and writes it to the run log only. The detail is one short line: control characters removed,
#               secrets redacted, capped at 200 characters. Message bodies and configs are never logged.
# Arguments   : $1 - status (accepted | failed | timeout | unavailable | skipped), $2 - detail
tsl3_mail_result() {
    TSL3_MAIL_STATUS="$1"
    TSL3_MAIL_DETAIL="$(printf '%s' "$2" | tr '\r\n\t' '   ' | tr -d '\000-\037' \
        | sed -E 's/(pass(word)?|passwd|token|secret|auth[a-z]*)([=: ]+)[^ ]+/\1\3****/Ig' | cut -c1-200)"
    echo_log_only "Email report: status=${TSL3_MAIL_STATUS} - ${TSL3_MAIL_DETAIL}"
}

# Function    : tsl3_mail_transport
# Description : Names the sendmail-compatible implementation behind a command (msmtp, exim, postfix ...).
# Arguments   : $1 - path of the sendmail command
tsl3_mail_transport() {
    local real
    real="$(readlink -f "$1" 2>/dev/null)"
    real="$(basename "${real:-$1}")"
    case "$real" in
        *msmtp*)  echo "msmtp" ;;
        *exim*)   echo "exim" ;;
        *postfix*) echo "postfix" ;;
        *)        echo "$real" ;;
    esac
}

# Function    : report_mail
# Description : Emails the run's result to TSL3_MAIL_TO through the server's sendmail-compatible command
#               (Exim on DirectAdmin / cPanel, msmtp or Postfix elsewhere). The submission is synchronous with a
#               strict timeout (TSL3_MAIL_TIMEOUT) so its outcome is known before the panel report is sent.
#               It never changes the exit code. A zero exit of sendmail means the local transport ACCEPTED the
#               message (queued or relayed); final delivery to the inbox is asynchronous and not confirmed here.
#               Local SMTP ports (25/465/587) do not have to listen: msmtp talks to its relay directly.
#               Sets TSL3_MAIL_STATUS / TSL3_MAIL_DETAIL.
# Arguments   : $1 - exit code, $2 - status, $3 - duration (s), $4 - server IP, $5 - arguments (secrets hidden)
report_mail() {
    local code="$1" status="$2" duration="$3" ip="$4" args="$5"
    local sendmail host fqdn transport errfile="" rc had_e=false timeout_s="$TSL3_MAIL_TIMEOUT" err=""
    TSL3_MAIL_STATUS="skipped"
    TSL3_MAIL_DETAIL=""

    if [[ -z "$TSL3_MAIL_TO" || "$TSL3_MAIL_ON" == "off" ]]; then
        tsl3_mail_result "skipped" "email disabled (TSL3_MAIL_TO empty or TSL3_MAIL_ON=off)"
        return 0
    fi
    if [[ "$TSL3_MAIL_ON" == "failed" && "$status" == "success" ]]; then
        tsl3_mail_result "skipped" "TSL3_MAIL_ON=failed and the run succeeded"
        return 0
    fi
    sendmail="$(command -v sendmail 2>/dev/null || echo /usr/sbin/sendmail)"
    if [[ ! -x "$sendmail" ]]; then
        tsl3_mail_result "unavailable" "sendmail-compatible command not found; email skipped"
        return 0
    fi
    if ! check_binary timeout; then
        tsl3_mail_result "unavailable" "'timeout' command not found; email skipped to avoid hanging the script"
        return 0
    fi
    [[ "$timeout_s" =~ ^[0-9]+$ && "$timeout_s" -gt 0 ]] || timeout_s=10
    transport="$(tsl3_mail_transport "$sendmail")"
    echo_log_only "Email report: submitting through ${sendmail} (${transport}), timeout ${timeout_s}s"

    host="$(hostname -s 2>/dev/null | tr -cd 'A-Za-z0-9._-')"
    fqdn="$(hostname -f 2>/dev/null | tr -cd 'A-Za-z0-9._-')"
    errfile="$(mktemp "${TSL3_TMP_DIR}/mail_err.XXXXXX" 2>/dev/null)" || errfile=""

    # The exit status of sendmail is read from PIPESTATUS; errexit is paused so a failure cannot end the trap.
    if [[ $- == *e* ]]; then had_e=true; set +e; fi
    {
        printf 'From: TSL3 scripts <root@%s>\nTo: %s\nSubject: [TSL3 script] %s %s on %s (exit %s)\nMIME-Version: 1.0\nContent-Type: text/plain; charset=UTF-8\n\n' \
            "${fqdn:-localhost}" "$TSL3_MAIL_TO" "$SCRIPT_NAME" "$status" "${host:-unknown}" "$code"
        printf 'Script:    %s\nStatus:    %s\nExit code: %s\nServer:    %s (%s)\nUser:      %s (PID %s)\nDuration:  %ss\nStarted in: %s\nCommand:   %s %s\nFinished:  %s\nLog file:  %s\nRun ID:    %s\n' \
            "$SCRIPT_NAME" "$status" "$code" "${fqdn:-$host}" "${ip:-?}" "$CURRENT_USER" "$PROCESS_PID" "$duration" "$TSL3_WORKDIR" \
            "$TSL3_COMMAND_PREFIX" "$args" "$(date '+%F %T %Z')" "$LOG_FILE" "$TSL3_RUN_ID"
        printf '\nThis run:    %s/scripts/runs?q=%s\nServer runs: %s/scripts/runs?hosts=%s\n' "$TSL3_PANEL_URL" "$TSL3_RUN_ID" "$TSL3_PANEL_URL" "${host:-}"
        # A failed run carries the end of its log (successful runs don't: logs may hold generated passwords).
        if [[ "$status" != "success" && "$TSL3_MAIL_LOG_LINES" -gt 0 && -r "$LOG_FILE" ]]; then
            printf '\n--- last %s lines of the log ---\n' "$TSL3_MAIL_LOG_LINES"
            tail -n "$TSL3_MAIL_LOG_LINES" "$LOG_FILE" | tr -d '\033' | sed 's/\[[0-9;]*m//g'
        fi
    } | timeout "$timeout_s" "$sendmail" -t -oi >/dev/null 2>"${errfile:-/dev/null}"
    rc="${PIPESTATUS[1]}"
    if [[ "$had_e" == "true" ]]; then set -e; fi

    [[ -n "$errfile" && -s "$errfile" ]] && err="$(head -c 400 "$errfile" 2>/dev/null)"
    [[ -n "$errfile" ]] && rm -f "$errfile"

    if [[ "$rc" == "0" ]]; then
        tsl3_mail_result "accepted" "accepted by local ${transport} transport (final inbox delivery is not confirmed)"
    elif [[ "$rc" == "124" ]]; then
        tsl3_mail_result "timeout" "${transport} did not finish within ${timeout_s}s; message may or may not have been queued"
    else
        tsl3_mail_result "failed" "${transport} submission failed (exit ${rc})${err:+: ${err}}"
    fi
    return 0
}

# Function    : report_run
# Description : Sends the final result once: to the panel (TSL3_REPORT_URL) and by email.
#               Skipped for remote_script (no identity), when TSL3_SKIP_REPORT=true or without curl.
# Arguments   : $1 - exit code of the script
report_run() {
    local code="${1:-0}" status="success" key host ip duration payload args
    [[ "$TSL3_REPORTED" == "true" ]] && return 0
    TSL3_REPORTED=true
    [[ "$TSL3_SKIP_REPORT" == "true" ]] && return 0
    # The panel knows scripts by lower-case name (file name without .sh).
    key="$(printf '%s' "$SCRIPT_NAME" | tr '[:upper:]' '[:lower:]')"
    [[ "$key" =~ ^[a-z0-9_-]{1,64}$ && "$key" != "remote_script" ]] || return 0
    [[ "$code" =~ ^[0-9]+$ ]] || code=1
    [[ "$code" -eq 0 ]] || status="failed"
    # Ctrl+C / SIGHUP / SIGTERM: cancelled by the user, counted apart from failures.
    [[ "$code" -eq 129 || "$code" -eq 130 || "$code" -eq 143 ]] && status="cancelled"
    duration=$(( $(date +%s) - TSL3_START_EPOCH ))
    host="$(hostname 2>/dev/null | tr -cd 'A-Za-z0-9._-' | cut -c1-64)"
    ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    tsl3_safe_args
    args="$TSL3_SAFE_ARGS"

    # Email first (short, bounded), so its outcome can travel in the panel report. Neither step blocks the other.
    report_mail "$code" "$status" "$duration" "$ip" "$args" || true

    if [[ -n "$TSL3_REPORT_URL" ]] && check_binary curl; then
        printf -v payload '{"script":"%s","status":"%s","exit_code":%d,"host":"%s","duration":%d,"run_id":"%s","ip":"%s","user":"%s","pid":%d,"os":"%s","control_panel":"%s","log_file":"%s","workdir":"%s","script_path":"%s","command":"%s","mail_status":"%s","mail_detail":"%s","inputs":%s}' \
            "$key" "$status" "$code" "${host:-unknown}" "$duration" "$(tsl3_json_escape "$TSL3_RUN_ID")" \
            "$(tsl3_json_escape "$ip")" "$(tsl3_json_escape "$CURRENT_USER")" "$PROCESS_PID" \
            "$(tsl3_json_escape "$(get_os_distro 2>/dev/null)")" "$(tsl3_json_escape "$(get_control_panel 2>/dev/null)")" "$(tsl3_json_escape "$LOG_FILE")" \
            "$(tsl3_json_escape "$TSL3_WORKDIR")" "$(tsl3_json_escape "$TSL3_SCRIPT_PATH")" "$(tsl3_json_escape "${TSL3_COMMAND_PREFIX}${args:+ $args}")" \
            "$(tsl3_json_escape "$TSL3_MAIL_STATUS")" "$(tsl3_json_escape "$TSL3_MAIL_DETAIL")" "$TSL3_INPUTS_JSON"
        # The body goes through stdin so nothing of it appears in the process list.
        if printf '%s' "$payload" | curl -fsS --connect-timeout 2 --max-time 4 -X POST -H 'Content-Type: application/json' \
            ${TSL3_REPORT_TOKEN:+-H "X-Run-Token: $TSL3_REPORT_TOKEN"} --data-binary @- "$TSL3_REPORT_URL" >/dev/null 2>&1; then
            # Full log, once, in the background (up to the panel's 2 MB limit; colour codes removed).
            if [[ "$TSL3_REPORT_LOG" == "true" && -s "$LOG_FILE" ]]; then
                tail -c 2000000 "$LOG_FILE" | sed 's/\x1b\[[0-9;]*m//g' | curl -fsS --connect-timeout 2 --max-time 20 -X POST \
                    -H 'Content-Type: text/plain; charset=utf-8' ${TSL3_REPORT_TOKEN:+-H "X-Run-Token: $TSL3_REPORT_TOKEN"} \
                    --data-binary @- "${TSL3_REPORT_URL}/log?script=${key}&run_id=${TSL3_RUN_ID}" >/dev/null 2>&1 &
                disown 2>/dev/null || true
            fi
        else
            echo_log_only "Run report was not delivered to the panel (unreachable or rejected)."
        fi
    else
        echo_log_only "Run report was not sent to the panel (TSL3_REPORT_URL empty or curl missing)."
    fi
    return 0
}

# Function    : log_end
# Description : Logs the final result with duration. Runs automatically on EXIT.
# Arguments   : $1 - exit code of the script
log_end() {
    local exit_code="${1:-0}"
    local duration=$(( $(date +%s) - TSL3_START_EPOCH ))
    if [[ $exit_code -eq 0 ]]; then
        echo_success "[${SCRIPT_NAME}] script completed successfully (${duration}s)."
    else
        echo_error "[${SCRIPT_NAME}] script failed with exit code: ${exit_code} (${duration}s)"
    fi
    report_run "$exit_code" || true
}

trap 'log_end $?' EXIT

# -------------- HELPERS --------------
is_root() {
    [[ $(id -u) -eq 0 ]]
}

require_root() {
    if ! is_root; then
        echo_error "This script must be run as root!"
        return 1
    fi
    return 0
}

get_control_panel() {
    if [[ -d "/usr/local/cpanel" ]]; then
        echo "cpanel"
    elif [[ -d "/usr/local/directadmin" ]]; then
        echo "directadmin"
    else
        echo "none"
    fi
}

is_cpanel() {
    [[ $(get_control_panel) == "cpanel" ]]
}

is_directadmin() {
    [[ $(get_control_panel) == "directadmin" ]]
}

get_os_distro() {
    if [[ -f /etc/os-release ]]; then
        grep -E '^ID=' /etc/os-release | cut -d'=' -f2 | tr -d '"'
    else
        echo "unknown"
    fi
}

# Prints the OS version (e.g. 8.10 or 9.4), or "unknown"
check_os_version() {
    if [[ -f /etc/os-release ]]; then
        grep -E '^VERSION_ID=' /etc/os-release | cut -d'=' -f2 | tr -d '"'
    else
        echo "unknown"
    fi
}

# Function    : check_uptime
# Description : Prints server uptime in a human readable form (e.g. "3d 4h 12m").
# Arguments   : $1 - optional "--seconds" to print raw seconds instead
# Returns     : 0 on success, 1 if /proc/uptime is not readable
check_uptime() {
    local up_seconds days hours minutes
    [[ -r /proc/uptime ]] || return 1
    read -r up_seconds _ < /proc/uptime
    up_seconds=${up_seconds%.*}
    if [[ "${1:-}" == "--seconds" ]]; then
        echo "$up_seconds"
        return 0
    fi
    days=$(( up_seconds / 86400 ))
    hours=$(( (up_seconds % 86400) / 3600 ))
    minutes=$(( (up_seconds % 3600) / 60 ))
    echo "${days}d ${hours}h ${minutes}m"
}

# Function    : is_cloudlinux
# Description : Detects legacy CloudLinux and CloudLinux Subsystem Mode.
# Arguments   : none
# Returns     : 0 if CloudLinux is detected, 1 otherwise
is_cloudlinux() {
    local os

    case "$(get_os_distro)" in
        cloudlinux) return 0 ;;
        almalinux) ;;
        *) return 1 ;;
    esac

    # Subsystem Mode leaves os-release as AlmaLinux. Require the CloudLinux
    # release package as well: cldetect can infer its OS name from AlmaLinux alone.
    rpm -q cloudlinux-release >/dev/null 2>&1 || return 1
    os=$(cldetect --detect-os 2>/dev/null) || return 1
    [[ "$os" =~ ^CloudLinux[[:blank:]]+[0-9]+(\.[0-9]+)*$ ]]
}

check_regex() {
    local input="$1"
    local pattern="$2"
    if [[ -z "${input// }" ]]; then
        return 1
    fi
    [[ "$input" =~ $pattern ]]
}

check_ip() {
    local ip="$1"
    local ip_regex="^((25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\.){3}(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)$"
    check_regex "$ip" "$ip_regex"
}

get_web_server() {
    if [[ -d "/usr/local/lsws" ]] || pgrep -x "lshttpd" >/dev/null; then
        echo "litespeed"
    elif pgrep -x "nginx" >/dev/null; then
        echo "nginx"
    elif pgrep -x "httpd" >/dev/null || pgrep -x "apache2" >/dev/null; then
        echo "apache"
    else
        echo "unknown"
    fi
}

check_binary() {
    local cmd="$1"
    command -v "$cmd" >/dev/null 2>&1
}

is_cagefs_enabled() {
    if check_binary "cagefsctl"; then
        cagefsctl --cagefs-status >/dev/null 2>&1
        return $?
    fi
    return 1
}

# Function    : run_or_dry
# Description : Runs a command, or only logs it when TSL3_DRY_RUN=true.
#               Use it for every destructive action (delete, restart, overwrite).
# Arguments   : command and its arguments (no eval, no string commands)
run_or_dry() {
    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_notice "[DRY-RUN] $*"
        return 0
    fi
    "$@"
}

# Function    : fetch_file
# Description : Downloads a file from the public "files" folder of the TSL3 repo.
# Arguments   : $1 - file name (no path), $2 - destination path,
#               $3 - optional expected sha256 (recommended for anything executed or sourced)
# Returns     : 0 on success, TSL3_EXIT_DEPENDENCY if curl/sha256sum is missing, 1 otherwise
fetch_file() {
    local name="$1"
    local dest="$2"
    local expected_sha="${3:-}"
    local actual_sha

    if ! [[ "$name" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]]; then
        echo_error "fetch_file: invalid file name [${name}]"
        return 1
    fi
    if ! check_binary curl; then
        echo_error "fetch_file: curl is not installed"
        return "$TSL3_EXIT_DEPENDENCY"
    fi
    if ! curl -fsS --connect-timeout 10 --max-time 60 -o "$dest" "${TSL3_FILES_URL}/${name}"; then
        echo_error "fetch_file: download failed for [${name}]"
        rm -f "$dest"
        return 1
    fi
    if [[ -n "$expected_sha" ]]; then
        if ! check_binary sha256sum; then
            echo_error "fetch_file: sha256sum is not installed"
            rm -f "$dest"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
        actual_sha=$(sha256sum "$dest" | cut -d' ' -f1)
        if [[ "$actual_sha" != "$expected_sha" ]]; then
            echo_error "fetch_file: checksum mismatch for [${name}]"
            rm -f "$dest"
            return 1
        fi
    fi
    echo_log_only "fetch_file: downloaded [${name}] to [${dest}]"
    return 0
}
