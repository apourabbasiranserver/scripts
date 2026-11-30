#!/usr/bin/env bash
# ==========================================================
# Script      : setup_directadmin_backup.sh
# Description : Creates the DirectAdmin admin backup crons of a server: two
#               weekly FTP backups (/weekly1 and /weekly2, days of the month
#               read from the shared backup calendar of this host) and one
#               daily SQL-only FTP backup (/sql1). The FTP port is always 21.
#               The crons are written to backup_crons.list and the FTP target
#               to backup.conf, both in the DirectAdmin admin data folder.
#               It also configures the DirectAdmin System Backup (sysbk.conf:
#               FTP transfer to /SystemBackup on the same backup server, and
#               sysbk.custom_paths with the extra paths to include), and
#               downloads the multi server file (cluster.conf) from the
#               repository files/ folder into the same folder. The System
#               Backup is only configured, no cron is created for it.
#               It also installs directadmin.conf from the repository files/
#               folder, with ethernet_dev set to the main network interface
#               and servername set to the host name of this server.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.3.0
# Usage       : setup_directadmin_backup.sh [OPTIONS]
# Options     : -u, --user NAME      FTP username, must be the short host name (default)
#               --password PASS      FTP password (asked silently when omitted)
#               -n, --dry-run        Show what would be done, change nothing
#               -y, --yes            Do not ask for confirmation
#               -h, --help           Show this help
#               -V, --version        Show the script version
# Requires    : root, DirectAdmin, curl, awk, sed, base64, install, mktemp,
#               getent, cmp, grep, ip (lsattr and chattr are used when present)
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : /usr/local/directadmin/data/admin/backup_crons.list
#               /usr/local/directadmin/data/admin/backup.conf
#               /usr/local/directadmin/data/admin/sysbk.conf
#               /usr/local/directadmin/data/admin/sysbk.custom_paths
#               /usr/local/directadmin/data/admin/cluster.conf
#               /usr/local/directadmin/conf/directadmin.conf
#               An existing different file is replaced after a timestamped
#               backup (<file>.tsl3.bak.<epoch>) is made next to it. The
#               immutable / append-only flags of a file are removed for the
#               write and restored afterwards.
# ==========================================================

# Set this to the script filename without the .sh suffix.
TSL3_SCRIPT_NAME="setup_directadmin_backup"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

SCRIPT_VERSION="1.3.0"

readonly DA_ROOT="/usr/local/directadmin"
readonly DA_ADMIN_DIR="${DA_ROOT}/data/admin"
readonly DA_OWNER="diradmin"
readonly CRONS_FILE="${DA_ADMIN_DIR}/backup_crons.list"
readonly BACKUP_CONF="${DA_ADMIN_DIR}/backup.conf"
readonly SYSBK_CONF="${DA_ADMIN_DIR}/sysbk.conf"
readonly SYSBK_PATHS_FILE="${DA_ADMIN_DIR}/sysbk.custom_paths"
readonly CLUSTER_CONF="${DA_ADMIN_DIR}/cluster.conf"
readonly CLUSTER_FILE_NAME="cluster.conf"
readonly DA_CONF="${DA_ROOT}/conf/directadmin.conf"
readonly DA_CONF_NAME="directadmin.conf"
readonly CALENDAR_URL="https://scripts.iranserver.com/Is_IO/API_Project/baCapChecK/CaleNdar/CaleNdar_All_Host_.json"
readonly BACKUP_DOMAIN="irandns.com"

readonly FTP_PORT="21"
readonly FTP_SECURE="no"
readonly WEEKLY1_PATH="/weekly1"
readonly WEEKLY2_PATH="/weekly2"
readonly SQL_PATH="/sql1"
readonly WEEKLY_HOUR="1"
readonly WEEKLY_MINUTE="1"
readonly SQL_HOUR="5"
readonly SQL_MINUTE="1"

# System Backup (sysbk.sh): the same backup server and FTP user, its own remote folder.
readonly SYSBK_RPATH="/SystemBackup"
readonly SYSBK_LOCAL_PATH="/usr/SysBack/R_backup/"
readonly SYSBK_MIN_DISK="4096"
readonly SYSBK_PRVID_FILE="/root/.ssh/id_dsa"
# Extra paths of the System Backup (same list as update_tar_sysbk.sh, without /var/lib/mysql).
readonly SYSBK_PATHS=(
    "/etc/my.cnf"
    "/etc/bind/named.conf"
    "/etc/pure-ftpd.conf"
    "/root/my.cnf"
    "/etc/yum.conf"
    "/etc/apt/sources.list"
    "/home/mysqld_exporter/.my.cnf"
    "/root/.my.cnf"
    "/etc/bind"
    "/etc/yum.repos.d"
)

readonly RE_USER='^[A-Za-z0-9._-]{1,32}$'
# sysbk.conf is sourced by bash and its password is read by curl: these would break it.
readonly RE_PASS_UNSAFE='["\$`]'
readonly RE_SERVER='^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$'
# One line of cluster.conf: "<server>=<url encoded settings>", nothing else.
readonly RE_CLUSTER_LINE='^[A-Za-z0-9.-]+=[A-Za-z0-9_=&%+/.-]+$'
readonly RE_IFACE='^[A-Za-z0-9._-]{1,15}$'

FTP_USER=""
FTP_PASS=""
FTP_SERVER=""
HOST_NAME=""
ETH_DEV=""
SERVER_NAME=""
ASSUME_YES="false"
CAL_TAG=""
WEEKLY1_DAYS=""
WEEKLY2_DAYS=""
WORK_DIR=""
TMP_DIRS=()

# Function    : print_usage
# Description : Prints usage and options (terminal output only).
# Arguments   : none
# Returns     : 0
print_usage() {
    cat <<EOF
${TSL3_SCRIPT_NAME} v${SCRIPT_VERSION} - Tech Support L3

Usage: ${TSL3_SCRIPT_NAME}.sh [OPTIONS]

Options:
  -u, --user NAME      FTP username on the backup server (optional, default is
                       the short host name, e.g. lh745; any other value is refused)
  --password PASS      FTP password (asked silently when omitted, which is
                       safer: an argument is visible in the process list)
  -n, --dry-run        Show what would be done, change nothing
  -y, --yes            Do not ask for confirmation
  -h, --help           Show this help
  -V, --version        Show the script version

Crons created (FTP port ${FTP_PORT}, all in the admin account):
  weekly 1  ${WEEKLY1_PATH}  at ${WEEKLY_HOUR}:${WEEKLY_MINUTE} on the calendar days weekly1 + weekly1__1
  weekly 2  ${WEEKLY2_PATH}  at ${WEEKLY_HOUR}:${WEEKLY_MINUTE} on the calendar days weekly2 + weekly2__1
  sql       ${SQL_PATH}      at ${SQL_HOUR}:${SQL_MINUTE} every day (databases only, dated folder)
System Backup (config only, no cron): FTP to ${SYSBK_RPATH} on the same server,
  extra paths in sysbk.custom_paths.
The multi server file ${CLUSTER_FILE_NAME} is copied to ${DA_ADMIN_DIR}/.

Examples:
  ${TSL3_SCRIPT_NAME}.sh
  ${TSL3_SCRIPT_NAME}.sh -n
EOF
}

# Function    : cleanup_tmp
# Description : Removes the temporary directories created by this script.
# Arguments   : none
# Returns     : 0
cleanup_tmp() {
    local dir

    for dir in "${TMP_DIRS[@]}"; do
        # Only ever delete below the loader temp directory.
        if [[ -n "$dir" && -n "${TSL3_TMP_DIR:-}" && "$dir" == "${TSL3_TMP_DIR}/"?* ]]; then
            rm -rf -- "$dir"
        fi
    done
    TMP_DIRS=()
}

# Function    : need_value
# Description : Exits with the usage code when an option has no value.
# Arguments   : $1 - option name, $2 - number of remaining arguments
# Returns     : 0, or exits with the usage code
need_value() {
    if (($2 < 2)); then
        echo_error "Option $1 requires a value"
        exit "$TSL3_EXIT_USAGE"
    fi
}

# Function    : parse_args
# Description : Parses command line arguments into global variables.
# Arguments   : $@ - command line arguments
# Returns     : 0, or exits with the usage code on invalid input
parse_args() {
    while (($# > 0)); do
        case "$1" in
            -h|--help)
                print_usage
                exit "$TSL3_EXIT_OK"
                ;;
            -V|--version)
                echo "$SCRIPT_VERSION"
                exit "$TSL3_EXIT_OK"
                ;;
            -n|--dry-run)
                TSL3_DRY_RUN="true"
                ;;
            -y|--yes)
                ASSUME_YES="true"
                ;;
            -u|--user)
                need_value "$1" "$#"
                FTP_USER="$2"
                shift
                ;;
            --user=*)
                FTP_USER="${1#--user=}"
                ;;
            --password)
                need_value "$1" "$#"
                FTP_PASS="$2"
                shift
                ;;
            --password=*)
                FTP_PASS="${1#--password=}"
                ;;
            *)
                echo_error "Unknown argument: $1"
                exit "$TSL3_EXIT_USAGE"
                ;;
        esac
        shift
    done
}

# Function    : check_prerequisites
# Description : Verifies privileges, panel, binaries and directories.
# Arguments   : none
# Returns     : 0, or exits with the dependency/permission code
check_prerequisites() {
    local bin
    local missing=0

    if ! require_root; then
        exit "$TSL3_EXIT_PERMISSION"
    fi

    if ! is_directadmin; then
        echo_error "This script supports DirectAdmin servers only"
        exit "$TSL3_EXIT_DEPENDENCY"
    fi

    for bin in curl awk sed grep base64 install mktemp getent cmp ip; do
        if ! check_binary "$bin"; then
            missing=1
        fi
    done
    if ((missing == 1)); then
        exit "$TSL3_EXIT_DEPENDENCY"
    fi

    if ! getent passwd "$DA_OWNER" >/dev/null; then
        echo_error "System user '${DA_OWNER}' does not exist"
        exit "$TSL3_EXIT_DEPENDENCY"
    fi

    if [[ ! -d "$DA_ADMIN_DIR" ]]; then
        echo_error "DirectAdmin admin data directory not found: ${DA_ADMIN_DIR}"
        exit "$TSL3_EXIT_DEPENDENCY"
    fi
}

# Function    : prompt_missing_inputs
# Description : Sets the FTP username to the short host name when it was not given,
#               and asks for the password when it was not given.
# Arguments   : none
# Returns     : 0 on success, 1 when a value is missing and no terminal is available
prompt_missing_inputs() {
    if [[ -z "$FTP_USER" ]]; then
        FTP_USER="$HOST_NAME"
    fi

    if [[ -z "$FTP_PASS" ]]; then
        # Read from the terminal so the prompt also works when run via curl | bash.
        if ! { : </dev/tty; } 2>/dev/null; then
            echo_error "No terminal available to ask for the password; pass --password"
            return 1
        fi
    fi

    if [[ -z "$FTP_PASS" ]]; then
        read -r -s -p "FTP password: " FTP_PASS </dev/tty
        echo >/dev/tty
    fi
}

# Function    : validate_inputs
# Description : Validates the FTP username (it must be the short host name) and password.
# Arguments   : none
# Returns     : 0, or exits with the usage code on invalid input
validate_inputs() {
    if ! check_regex "$FTP_USER" "$RE_USER"; then
        echo_error "Invalid FTP username (letters, digits, dot, underscore and dash, up to 32 chars)"
        exit "$TSL3_EXIT_USAGE"
    fi

    if [[ "$FTP_USER" != "$HOST_NAME" ]]; then
        echo_error "FTP username '${FTP_USER}' must be the host name '${HOST_NAME}'"
        exit "$TSL3_EXIT_USAGE"
    fi

    # Printable ASCII only: the password is Base64 encoded and URL encoded byte by byte.
    if ! printf '%s\n' "$FTP_PASS" | LC_ALL=C grep -Eq '^[ -~]+$'; then
        echo_error "Invalid FTP password (empty or contains non printable / non ASCII characters)"
        exit "$TSL3_EXIT_USAGE"
    fi

    if [[ "$FTP_PASS" =~ $RE_PASS_UNSAFE ]]; then
        echo_error "The FTP password must not contain \" \\ \$ or a backtick (sysbk.conf is read by bash and curl)"
        exit "$TSL3_EXIT_USAGE"
    fi
}

# Function    : fetch_calendar
# Description : Downloads the backup calendar and reads the backup server and the four
#               days of the month of this host.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
fetch_calendar() {
    local file="${WORK_DIR}/calendar.json"
    local row
    local w1a w1b w2a w2b

    # The host name always comes from the server itself (short name, e.g. lh775).
    HOST_NAME=$(hostname -s 2>/dev/null)
    HOST_NAME="${HOST_NAME,,}"
    if [[ -z "$HOST_NAME" ]]; then
        echo_error "Cannot determine the host name of this server"
        return 1
    fi

    echo_info "Downloading the backup calendar"
    if ! curl -fsS --connect-timeout 10 --max-time 30 -o "$file" "$CALENDAR_URL"; then
        echo_error "Could not download the backup calendar: ${CALENDAR_URL}"
        return 1
    fi
    if ! grep -q '"Host Name"' "$file"; then
        echo_error "The backup calendar has an unexpected format"
        return 1
    fi

    # The file is a flat list of objects with one "key": "value" per line. The first
    # object whose "Host Name" matches wins. Fields: server weekly1 weekly2 weekly1__1 weekly2__1 tag
    row=$(awk -v host="$HOST_NAME" '
        { sub(/\r$/, "") }
        /\{/ { split("", rec); next }
        /\}/ {
            if (tolower(rec["Host Name"]) == host) {
                print rec["Backup Server"], rec["weekly1"], rec["weekly2"], rec["weekly1__1"], rec["weekly2__1"], rec["tag"]
                found = 1
                exit
            }
            next
        }
        { n = split($0, q, "\""); if (n >= 4) rec[q[2]] = q[4] }
        END { exit found ? 0 : 1 }
    ' "$file") || {
        echo_error "Host '${HOST_NAME}' was not found in the backup calendar"
        return 1
    }

    read -r FTP_SERVER w1a w2a w1b w2b CAL_TAG <<< "$row"
    FTP_SERVER="${FTP_SERVER,,}"
    if [[ "$FTP_SERVER" != *.* ]]; then
        FTP_SERVER="${FTP_SERVER}.${BACKUP_DOMAIN}"
    fi
    if ! check_regex "$FTP_SERVER" "$RE_SERVER"; then
        echo_error "Invalid backup server in the calendar for ${HOST_NAME}: '${FTP_SERVER}'"
        return 1
    fi

    WEEKLY1_DAYS=$(days_csv "$w1a" "$w1b") || { echo_error "Invalid weekly1 days in the calendar for ${HOST_NAME}: '${w1a}' '${w1b}'"; return 1; }
    WEEKLY2_DAYS=$(days_csv "$w2a" "$w2b") || { echo_error "Invalid weekly2 days in the calendar for ${HOST_NAME}: '${w2a}' '${w2b}'"; return 1; }

    if [[ "$CAL_TAG" != "da" ]]; then
        echo_warning "Calendar entry of ${HOST_NAME} has tag '${CAL_TAG}', not 'da'"
    fi
    echo_info "Calendar ${HOST_NAME}: server ${FTP_SERVER}, weekly1 days ${WEEKLY1_DAYS}, weekly2 days ${WEEKLY2_DAYS}"
}

# Function    : days_csv
# Description : Turns two day-of-month values ("03", "18") into an ascending
#               comma separated list without leading zeros ("3,18").
# Arguments   : $1 - first day, $2 - second day
# Returns     : prints the list; 1 when a value is not a day between 1 and 31
days_csv() {
    local a="$1"
    local b="$2"
    local tmp

    [[ "$a" =~ ^[0-9]{1,2}$ && "$b" =~ ^[0-9]{1,2}$ ]] || return 1
    a=$((10#$a))
    b=$((10#$b))
    ((a >= 1 && a <= 31 && b >= 1 && b <= 31)) || return 1
    if ((a > b)); then
        tmp=$a
        a=$b
        b=$tmp
    fi
    if ((a == b)); then
        printf '%s' "$a"
    else
        printf '%s,%s' "$a" "$b"
    fi
}

# Function    : fetch_cluster_conf
# Description : Downloads cluster.conf from the files/ folder and validates every line.
#               The content holds passwords, so it is never logged.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
fetch_cluster_conf() {
    local dest="${WORK_DIR}/${CLUSTER_FILE_NAME}"
    local line

    echo_info "Downloading ${CLUSTER_FILE_NAME} from the files folder"
    if ! fetch_file "$CLUSTER_FILE_NAME" "$dest"; then
        echo_error "Could not download ${CLUSTER_FILE_NAME}"
        return 1
    fi
    if [[ ! -s "$dest" ]]; then
        echo_error "${CLUSTER_FILE_NAME} is empty"
        return 1
    fi
    if ! sed -i 's/\r$//' -- "$dest"; then
        echo_error "Could not normalise line endings of ${CLUSTER_FILE_NAME}"
        return 1
    fi

    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" ]] && continue
        if ! check_regex "$line" "$RE_CLUSTER_LINE"; then
            echo_error "Invalid line in ${CLUSTER_FILE_NAME} (content not shown, it holds passwords)"
            return 1
        fi
    done < "$dest"
}

# Function    : detect_eth_dev
# Description : Prints the network interface of the default route (e.g. ens3).
# Arguments   : none
# Returns     : 0 on success, 1 when no default route interface is found
detect_eth_dev() {
    local dev

    dev=$(ip -o route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
    [[ -n "$dev" ]] || return 1
    printf '%s' "$dev"
}

# Function    : fetch_directadmin_conf
# Description : Downloads directadmin.conf from the files/ folder and fills
#               ethernet_dev (default route interface) and servername (host name)
#               with the values of this server.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
fetch_directadmin_conf() {
    local dest="${WORK_DIR}/${DA_CONF_NAME}"

    echo_info "Downloading ${DA_CONF_NAME} from the files folder"
    if ! fetch_file "$DA_CONF_NAME" "$dest"; then
        echo_error "Could not download ${DA_CONF_NAME}"
        return 1
    fi
    if [[ ! -s "$dest" ]]; then
        echo_error "${DA_CONF_NAME} is empty"
        return 1
    fi

    ETH_DEV=$(detect_eth_dev) || { echo_error "Could not detect the network interface (no default route)"; return 1; }
    if ! check_regex "$ETH_DEV" "$RE_IFACE"; then
        echo_error "Invalid network interface: '${ETH_DEV}'"
        return 1
    fi

    SERVER_NAME=$(hostname -f 2>/dev/null || hostname 2>/dev/null)
    SERVER_NAME="${SERVER_NAME,,}"
    if ! check_regex "$SERVER_NAME" "$RE_SERVER"; then
        echo_error "Invalid server name: '${SERVER_NAME}'"
        return 1
    fi

    if ! awk -v eth="$ETH_DEV" -v srv="$SERVER_NAME" '
        /^ethernet_dev=/ { $0 = "ethernet_dev=" eth }
        /^servername=/  { $0 = "servername=" srv }
        { print }
    ' "$dest" > "${dest}.new" || ! mv -f -- "${dest}.new" "$dest"; then
        echo_error "Could not fill ${DA_CONF_NAME}"
        return 1
    fi
    if ! grep -qx "ethernet_dev=${ETH_DEV}" "$dest" || ! grep -qx "servername=${SERVER_NAME}" "$dest"; then
        echo_error "${DA_CONF_NAME} does not contain ethernet_dev and servername lines"
        return 1
    fi
}

# Function    : url_encode
# Description : Percent-encodes a string the way DirectAdmin writes its cron files:
#               everything except letters becomes %XX (digits, dots and underscores too).
# Arguments   : $1 - string
# Returns     : prints the encoded string
url_encode() {
    local LC_ALL=C
    local s="$1"
    local out=""
    local c
    local hex
    local i

    for ((i = 0; i < ${#s}; i++)); do
        c="${s:i:1}"
        if [[ "$c" =~ [A-Za-z] ]]; then
            out+="$c"
        else
            printf -v hex '%%%02X' "'$c"
            out+="$hex"
        fi
    done
    printf '%s' "$out"
}

# Function    : build_cron_line
# Description : Builds one backup_crons.list line: "<id>=<key>=<value>&...", keys and
#               values encoded. The pairs are written in the order they are given.
# Arguments   : $1 - cron id, then key value pairs
# Returns     : prints the line
build_cron_line() {
    local id="$1"
    local line="${id}="
    local first="true"

    shift
    while (($# >= 2)); do
        if [[ "$first" == "true" ]]; then
            first="false"
        else
            line+="&"
        fi
        line+="$(url_encode "$1")=$(url_encode "$2")"
        shift 2
    done
    printf '%s' "$line"
}

# Function    : build_crons_file
# Description : Writes the three cron lines (weekly 1, weekly 2, daily SQL) to a file.
# Arguments   : $1 - destination file
# Returns     : 0 on success, 1 on failure
build_crons_file() {
    local dest="$1"
    local pass_b64
    local pass_enc

    pass_b64=$(printf '%s' "$FTP_PASS" | base64 -w0) || return 1
    pass_enc="$pass_b64"

    {
        build_cron_line 1 \
            action backup append_to_path nothing database_data_aware yes \
            dayofmonth "$WEEKLY1_DAYS" dayofweek '*' email_data_aware yes \
            ftp_ip "$FTP_SERVER" ftp_password "$pass_enc" ftp_path "$WEEKLY1_PATH" \
            ftp_port "$FTP_PORT" ftp_secure "$FTP_SECURE" ftp_username "$FTP_USER" \
            hour "$WEEKLY_HOUR" minute "$WEEKLY_MINUTE" month '*' owner admin select0 admin \
            trash_aware yes type admin value multiple when now where ftp who except
        echo
        build_cron_line 2 \
            action backup append_to_path nothing database_data_aware yes \
            dayofmonth "$WEEKLY2_DAYS" dayofweek '*' email_data_aware yes \
            ftp_ip "$FTP_SERVER" ftp_password "$pass_enc" ftp_path "$WEEKLY2_PATH" \
            ftp_port "$FTP_PORT" ftp_secure "$FTP_SECURE" ftp_username "$FTP_USER" \
            hour "$WEEKLY_HOUR" minute "$WEEKLY_MINUTE" month '*' owner admin select0 admin \
            trash_aware yes type admin value multiple when now where ftp who except
        echo
        build_cron_line 3 \
            action backup append_to_path date database_data_aware yes \
            dayofmonth '*' dayofweek '*' email_data_aware yes \
            ftp_ip "$FTP_SERVER" ftp_password "$pass_enc" ftp_path "$SQL_PATH" \
            ftp_port "$FTP_PORT" ftp_secure "$FTP_SECURE" ftp_username "$FTP_USER" \
            hour "$SQL_HOUR" minute "$SQL_MINUTE" month '*' option0 database option1 database_data \
            owner admin select0 admin trash_aware yes type admin value multiple what select \
            when now where ftp who except
        echo
    } > "$dest"
}

# Function    : build_backup_conf
# Description : Writes backup.conf (the FTP target of the admin backup page, first
#               weekly path) to a file. The password is stored Base64 encoded.
# Arguments   : $1 - destination file
# Returns     : 0 on success, 1 on failure
build_backup_conf() {
    local dest="$1"
    local pass_b64

    pass_b64=$(printf '%s' "$FTP_PASS" | base64 -w0) || return 1

    {
        printf 'append_to_path=nothing\n'
        printf 'ftp_ip=%s\n' "$FTP_SERVER"
        printf 'ftp_password=%s\n' "$pass_b64"
        printf 'ftp_path=%s\n' "$WEEKLY1_PATH"
        printf 'ftp_port=%s\n' "$FTP_PORT"
        printf 'ftp_secure=%s\n' "$FTP_SECURE"
        printf 'ftp_username=%s\n' "$FTP_USER"
        printf 'local_ns=yes\n'
        printf 'local_path=/home/admin/\n'
        printf 'message=yes\n'
    } > "$dest"
}

# Function    : build_sysbk_conf
# Description : Writes sysbk.conf (DirectAdmin System Backup): remote transfer by FTP to
#               /SystemBackup on the backup server, the same user and password. The SCP
#               values are filled too (unused with ftp), like the GUI does. The file is
#               sourced by sysbk.sh, so every value is double quoted.
# Arguments   : $1 - destination file
# Returns     : 0 on success, 1 on failure
build_sysbk_conf() {
    local dest="$1"

    {
        printf 'BACKUP_PATH="%s"\t\t# Backup path relative to mount point [e.g: /home/backups]\n' "$SYSBK_LOCAL_PATH"
        printf 'MIN_DISK="%s"\t\t# Min. amount of availible disk space required to perform backups\n' "$SYSBK_MIN_DISK"
        printf 'USE_RTRANS="1"\t\t# Enable remote transfer of backup data [1=on,0=off]\n'
        printf 'RTRANS_METHOD="ftp"\t\t# Transport method for remote transfer [valid methods: ftp, scp]\n'
        printf 'DEL_AFTERTRANS="0"\t\t# Delete the local date specific backup path after remote transfer of backup [1=on,0=off]\n'
        printf 'FTP_HOST="%s"\t\t# The host/ip of desired ftp site\n' "$FTP_SERVER"
        printf 'FTP_PORT="%s"\t\t# Port number of the remote ftp site\n' "$FTP_PORT"
        printf 'FTP_USER="%s"\t\t# Username for ftp transfer of backups [remote user]\n' "$FTP_USER"
        printf 'FTP_PASS="%s"\t\t# Password for above user...\n' "$FTP_PASS"
        printf 'FTP_RPATH="%s"\t\t# Remote path to store data, relative to remote user permissions\n' "$SYSBK_RPATH"
        printf 'SCP_HOST="%s"\t\t# The host/ip of desired scp site\n' "$FTP_SERVER"
        printf 'SCP_USER="%s"\t\t# Username for scp transfer of backups [remote user]\n' "$FTP_USER"
        printf 'SCP_RPATH="%s"\t\t# Remote path to store data, relative to remote user permissions\n' "$SYSBK_RPATH"
        printf 'PRVID_FILE="%s"\t\t# Private key file for public/private key identification (e.g: /root/.ssh/id_rsa)\n' "$SYSBK_PRVID_FILE"
        printf 'HTTP_BK="1"\n'
        printf 'LOGS_BK="1"\n'
        printf 'ROOT_BK="0"\n'
        printf 'BIND_BK="1"\n'
        printf 'ETC_BK="1"\n'
        printf 'WWW_BK="1"\n'
        printf 'DA_BK="1"\n'
        printf 'RCDB_BK="1"\n'
    } > "$dest"
}

# Function    : build_sysbk_paths
# Description : Writes sysbk.custom_paths (one path per line) to a file.
# Arguments   : $1 - destination file
# Returns     : 0 on success, 1 on failure
build_sysbk_paths() {
    printf '%s\n' "${SYSBK_PATHS[@]}" > "$1"
}

# Function    : get_special_attrs
# Description : Reads the immutable and append-only flags of a file.
# Arguments   : $1 - file
# Returns     : prints the blocking flags (e.g. "i", "a", "ia" or nothing); 1 when
#               lsattr is missing or its output cannot be read
get_special_attrs() {
    local output
    local field
    local flags=""
    local flag

    check_binary lsattr || return 1
    output=$(lsattr -d -- "$1" 2>/dev/null) || return 1
    field="${output%%[[:space:]]*}"
    [[ -n "$field" ]] || return 1
    for flag in i a; do
        [[ "$field" == *"$flag"* ]] && flags+="$flag"
    done
    printf '%s' "$flags"
}

# Function    : install_file_if_changed
# Description : Installs a file as owner:owner 600, keeping a timestamped
#               backup when an existing file differs. Immutable / append-only flags
#               of the old file are removed for the write and set again afterwards.
# Arguments   : $1 - source file, $2 - destination file, $3 - owner (default diradmin)
# Returns     : 0 on success, 1 on failure
install_file_if_changed() {
    local src="$1"
    local dest="$2"
    local owner="${3:-$DA_OWNER}"
    local flags=""
    local rc=0

    if [[ -L "$dest" ]]; then
        echo_error "${dest} is a symbolic link; refusing to replace it"
        return 1
    fi

    if [[ -f "$dest" ]] && cmp -s "$src" "$dest"; then
        echo_info "Unchanged: ${dest}"
        return 0
    fi

    if [[ "$TSL3_DRY_RUN" == "true" ]]; then
        echo_info "[DRY-RUN] Would write ${dest}"
        return 0
    fi

    if [[ -f "$dest" ]]; then
        if ! cp -p -- "$dest" "${dest}.tsl3.bak.$(date +%s)"; then
            echo_error "Could not back up ${dest}"
            return 1
        fi
        echo_info "Backup of the old file kept next to ${dest}"

        if check_binary lsattr; then
            flags=$(get_special_attrs "$dest") || { echo_error "Could not read the chattr flags of ${dest}; not modifying it"; return 1; }
            if [[ -n "$flags" ]]; then
                echo_warning "Removing chattr flag(s) [${flags}] from ${dest} for the write"
                chattr "-${flags}" -- "$dest" || { echo_error "Could not remove the chattr flags of ${dest}"; return 1; }
            fi
        fi
    fi

    if ! install -m 600 -o "$owner" -g "$owner" -- "$src" "$dest"; then
        echo_error "Could not write ${dest}"
        rc=1
    fi

    if [[ -n "$flags" && -e "$dest" ]]; then
        chattr "+${flags}" -- "$dest" || { echo_error "Could not restore the chattr flags [${flags}] of ${dest}"; rc=1; }
    fi

    ((rc == 0)) || return 1
    echo_success "Wrote ${dest}"
}

# Function    : confirm_action
# Description : Shows the plan (never the password) and asks for confirmation unless
#               --yes or --dry-run.
# Arguments   : none
# Returns     : 0 to proceed, 1 to abort
confirm_action() {
    local answer
    local existing
    local removed

    echo_info "Host             : ${HOST_NAME}"
    echo_info "Backup server    : ${FTP_SERVER} (FTP port ${FTP_PORT}, user ${FTP_USER})"
    echo_info "Weekly 1         : ${WEEKLY1_PATH} on days ${WEEKLY1_DAYS} at ${WEEKLY_HOUR}:${WEEKLY_MINUTE}"
    echo_info "Weekly 2         : ${WEEKLY2_PATH} on days ${WEEKLY2_DAYS} at ${WEEKLY_HOUR}:${WEEKLY_MINUTE}"
    echo_info "SQL              : ${SQL_PATH} every day at ${SQL_HOUR}:${SQL_MINUTE}"
    echo_info "System Backup    : FTP to ${SYSBK_RPATH} on ${FTP_SERVER} (config only, no cron)"
    echo_info "System Backup    : extra paths ${SYSBK_PATHS[*]}"
    echo_info "Files            : ${CRONS_FILE}, ${BACKUP_CONF}, ${SYSBK_CONF}, ${SYSBK_PATHS_FILE}, ${CLUSTER_CONF}"
    echo_info "DA config        : ${DA_CONF} (ethernet_dev=${ETH_DEV}, servername=${SERVER_NAME})"

    if [[ -s "$CRONS_FILE" ]]; then
        existing=$(grep -c . "$CRONS_FILE")
        echo_warning "${CRONS_FILE} has ${existing} cron(s) now: it is replaced by these 3 (old file is backed up)"
    fi
    if [[ -f "$SYSBK_PATHS_FILE" ]]; then
        removed=$(printf '%s\n' "${SYSBK_PATHS[@]}" | grep -vxFf - "$SYSBK_PATHS_FILE" | grep -v '^[[:space:]]*$')
        if [[ -n "$removed" ]]; then
            echo_warning "These entries of ${SYSBK_PATHS_FILE} are not in the new list and will be removed: ${removed//$'\n'/ }"
        fi
    fi

    if [[ "$ASSUME_YES" == "true" || "$TSL3_DRY_RUN" == "true" ]]; then
        return 0
    fi

    if ! { : </dev/tty; } 2>/dev/null; then
        echo_error "No terminal available for confirmation; re-run with --yes"
        return 1
    fi
    read -r -p "Proceed? [y/N]: " answer </dev/tty
    [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# Function    : write_all
# Description : Builds and installs backup_crons.list, backup.conf, sysbk.conf,
#               sysbk.custom_paths, cluster.conf and directadmin.conf.
# Arguments   : none
# Returns     : 0 on success, 1 on failure
write_all() {
    local crons_tmp="${WORK_DIR}/backup_crons.list"
    local conf_tmp="${WORK_DIR}/backup.conf"
    local sysbk_tmp="${WORK_DIR}/sysbk.conf"
    local paths_tmp="${WORK_DIR}/sysbk.custom_paths"

    build_crons_file "$crons_tmp" || { echo_error "Could not build the cron list"; return 1; }
    build_backup_conf "$conf_tmp" || { echo_error "Could not build backup.conf"; return 1; }
    build_sysbk_conf "$sysbk_tmp" || { echo_error "Could not build sysbk.conf"; return 1; }
    build_sysbk_paths "$paths_tmp" || { echo_error "Could not build sysbk.custom_paths"; return 1; }

    install_file_if_changed "$crons_tmp" "$CRONS_FILE" || return 1
    install_file_if_changed "$conf_tmp" "$BACKUP_CONF" || return 1
    install_file_if_changed "$sysbk_tmp" "$SYSBK_CONF" || return 1
    install_file_if_changed "$paths_tmp" "$SYSBK_PATHS_FILE" || return 1
    install_file_if_changed "${WORK_DIR}/${CLUSTER_FILE_NAME}" "$CLUSTER_CONF" || return 1
    install_file_if_changed "${WORK_DIR}/${DA_CONF_NAME}" "$DA_CONF" root || return 1
}

# Function    : main
# Description : Entry point.
# Arguments   : $@ - command line arguments
# Returns     : exit status of the workflow
main() {
    parse_args "$@"
    echo_info "Starting ${TSL3_SCRIPT_NAME} v${SCRIPT_VERSION}"
    check_prerequisites

    # Remove temp files on interrupt; the loader's EXIT trap is left untouched.
    trap 'cleanup_tmp; exit 130' INT TERM

    WORK_DIR=$(mktemp -d "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX") || exit "$TSL3_EXIT_ERROR"
    TMP_DIRS+=("$WORK_DIR")

    # Download and validate everything before anything on the server is changed.
    if ! fetch_calendar || ! fetch_cluster_conf || ! fetch_directadmin_conf; then
        cleanup_tmp
        exit "$TSL3_EXIT_ERROR"
    fi

    if ! prompt_missing_inputs; then
        cleanup_tmp
        exit "$TSL3_EXIT_USAGE"
    fi
    validate_inputs

    if ! confirm_action; then
        cleanup_tmp
        echo_warning "Aborted, nothing was changed"
        exit "$TSL3_EXIT_ERROR"
    fi

    if ! write_all; then
        cleanup_tmp
        echo_error "Finished with errors, check the log: ${LOG_FILE}"
        exit "$TSL3_EXIT_ERROR"
    fi
    cleanup_tmp

    echo_success "DirectAdmin backup crons and System Backup are set for ${HOST_NAME}"
    echo_info "System Backup has no cron here: run it with ${DA_ROOT}/shared/sysbk.sh -q or schedule it in DirectAdmin"
    exit "$TSL3_EXIT_OK"
}

main "$@"