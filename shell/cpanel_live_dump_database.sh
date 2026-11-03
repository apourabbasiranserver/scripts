#!/usr/bin/env bash


TSL3_SCRIPT_NAME="db_backupcpanel_live_dump_database_cpanel"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : cpanel_live_dump_database.sh
# Description : Online (no downtime) backup of every MySQL user and its
#               privileges, one file per user plus one full dump, and the
#               MySQL / cPanel MySQL configuration files.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.0.0
# Usage       : cpanel_live_dump_database.sh [-h|--help] [-V|--version]
# Options     : -h, --help      Show usage
#               -V, --version   Show script version
# Requires    : root, mysql, mysqldump, gzip, cp, du; MySQL/MariaDB with
#               root credentials in /root/.my.cnf (cPanel default)
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

SCRIPT_VERSION="1.0.0"

BACKUP_DIR="/root/mysql_backups_users_$(date +%F_%H-%M)"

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

# Function    : sql_escape
# Description : Escapes a value for use inside a single-quoted MySQL string literal.
# Arguments   : $1 - raw value
# Returns     : Prints the escaped value
sql_escape() {
    local value="$1"
    value="${value//\\/\\\\}"
    value="${value//\'/\'\'}"
    printf '%s' "$value"
}

# Function    : dump_gz
# Description : Runs mysqldump for the mysql.user and mysql.db tables and gzips the result.
# Arguments   : $1 - destination file, $2.. - extra mysqldump arguments
# Returns     : 0 when both mysqldump and gzip succeed, 1 otherwise
dump_gz() {
    local dest="$1"
    local status=()
    shift
    # </dev/null: never let a child read stdin (the caller's loop input or a piped script).
    mysqldump "$@" mysql user db < /dev/null | gzip > "$dest"
    # Check both sides of the pipe: a failed dump still produces a valid empty gzip.
    status=("${PIPESTATUS[@]}")
    [[ "${status[0]}" -eq 0 && "${status[1]}" -eq 0 ]]
}

# Function    : main
# Description : Backs up MySQL users, privileges and configuration.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    local bin mysql_users db_user db_host safe_name filename line
    local failed=0

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"
    require_root || return "$TSL3_EXIT_PERMISSION"
    for bin in mysql mysqldump gzip cp du; do
        if ! check_binary "$bin"; then
            echo_error "Required dependency not found: ${bin}"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
    done

    # The dumps contain password hashes: keep the directory private.
    if ! mkdir -p "$BACKUP_DIR" || ! chmod 700 "$BACKUP_DIR"; then
        echo_error "Cannot create backup directory: ${BACKUP_DIR}"
        return "$TSL3_EXIT_ERROR"
    fi

    # List all database users
    if ! mysql_users=$(mysql -N -B -e "SELECT User, Host FROM mysql.user WHERE User NOT IN ('mysql.infoschema','mysql.session','mysql.sys');"); then
        echo_error "Cannot read the MySQL user list."
        return "$TSL3_EXIT_ERROR"
    fi
    if [[ -z "$mysql_users" ]]; then
        echo_error "MySQL returned no users."
        return "$TSL3_EXIT_ERROR"
    fi

    echo_info "=== Found users ==="
    while IFS= read -r line; do
        echo_message "$line"
    done <<< "$mysql_users"

    # backup each database user
    while IFS=$'\t' read -r db_user db_host; do
        # User and host are used in a file name: replace "/" (allowed in MySQL hosts
        # such as 10.0.0.0/255.0.0.0) so the file stays inside BACKUP_DIR.
        safe_name="${db_user}@${db_host}"
        safe_name="${safe_name//\//_}"
        filename="${BACKUP_DIR}/${safe_name}.sql.gz"
        echo_info "Backing up user: ${db_user}@${db_host} → ${filename}"
        if ! dump_gz "$filename" --where="User='$(sql_escape "$db_user")' AND Host='$(sql_escape "$db_host")'"; then
            echo_error "Backup failed for ${db_user}@${db_host}"
            failed=$((failed + 1))
        fi
    done <<< "$mysql_users"

    # backup all in one
    echo_info "=== Backing up MySQL users and privileges (compressed) ==="
    if ! dump_gz "${BACKUP_DIR}/mysql_users_db.sql.gz"; then
        echo_error "Full users/privileges backup failed."
        failed=$((failed + 1))
    fi

    # backup configs
    echo_info "=== Backing up MySQL configuration files ==="
    if [[ -f /etc/my.cnf ]]; then
        cp -a /etc/my.cnf "${BACKUP_DIR}/my.cnf" || { echo_error "Cannot copy /etc/my.cnf"; failed=$((failed + 1)); }
    else
        echo_warning "/etc/my.cnf not found; skipped."
    fi
    if [[ -d /etc/my.cnf.d ]]; then
        cp -a /etc/my.cnf.d "${BACKUP_DIR}/my.cnf.d" || { echo_error "Cannot copy /etc/my.cnf.d"; failed=$((failed + 1)); }
    fi

    echo_info "=== cPanel MySQL config (optional, if exists) ==="
    if [[ -d /var/cpanel/conf/mysql ]]; then
        cp -a /var/cpanel/conf/mysql "${BACKUP_DIR}/cpanel_mysql_conf" || { echo_error "Cannot copy cPanel MySQL config"; failed=$((failed + 1)); }
    fi

    # show backup size
    echo_info "=== Verifying backup size ==="
    while IFS= read -r line; do
        echo_message "$line"
    done < <(du -sh "$BACKUP_DIR"/*)

    echo_info "Backup path: ${BACKUP_DIR}"
    if [[ "$failed" -gt 0 ]]; then
        echo_error "Backup finished with ${failed} failed step(s)."
        return "$TSL3_EXIT_ERROR"
    fi
    echo_success "Online backup completed successfully."
    return "$TSL3_EXIT_OK"
}

main "$@"
