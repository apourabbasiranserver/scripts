#!/usr/bin/env bash

# Set this to the script filename without the .sh suffix.
TSL3_SCRIPT_NAME="suspend_list"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : suspend_list.sh
# Description : Lists all DirectAdmin users with type, plan, disk usage, plan
#               quota/bandwidth and creation date. Active and suspended users
#               are shown in two separate tables sorted by disk usage, each
#               with a total of the used space.
# Team        : Tech Support L3
# Author      : a.pourabbas
# Version     : 1.0.0
# Usage       : suspend_list.sh [-h|--help] [-V|--version]
# Options     : -h, --help      Show usage
#               -V, --version   Show script version
# Requires    : grep, cut, sort, awk; repquota (optional, used space shows "!"
#               without it); root; DirectAdmin. Read-only, nothing is changed.
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

SCRIPT_VERSION="1.0.0"

USER_PATH="/usr/local/directadmin/data/users"
PKG_PATH="/usr/local/directadmin/data/packages"
QUOTA_MOUNT="/home"
SEPARATOR="-------------------------------------------------------------------------------------------------------------"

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

# Function    : print_row
# Description : Prints one table row with the fixed column layout.
# Arguments   : $1..$8 - Type, Username, Plan, Used, Limit, BW, Suspended, Date Created
# Returns     : 0
print_row() {
    printf '%-12s %-20s %-16s %-14s %-14s %-14s %-12s %-20s\n' "$@"
}

# Function    : kb_to_gb
# Description : Converts a size in KB to GB with two decimals.
# Arguments   : $1 - size in KB
# Returns     : Prints the value in GB
kb_to_gb() {
    awk -v kb="$1" 'BEGIN { printf "%.2f", kb / 1024 / 1024 }'
}

# Function    : mb_to_gb
# Description : Converts a size in MB to GB with two decimals.
# Arguments   : $1 - size in MB
# Returns     : Prints the value in GB
mb_to_gb() {
    awk -v mb="$1" 'BEGIN { printf "%.2f", mb / 1024 }'
}

# Function    : print_section
# Description : Prints a table of rows sorted by used space (descending) and its total.
# Arguments   : $1 - total label, $2 - total used in KB, $3.. - rows
#               (tab separated: sort key in KB, then the 8 columns)
# Returns     : 0
print_section() {
    local label="$1" total_kb="$2" key type user plan used limit bw suspended created
    shift 2

    print_row "Type" "Username" "Plan" "Used (GB)" "Limit (GB)" "BW (GB)" "Suspended" "Date Created"
    echo "$SEPARATOR"
    if [[ $# -gt 0 ]]; then
        # Fields are never empty (placeholders are used), so tab splitting is safe.
        while IFS=$'\t' read -r key type user plan used limit bw suspended created; do
            print_row "$type" "$user" "$plan" "$used" "$limit" "$bw" "$suspended" "$created"
        done < <(printf '%s\n' "$@" | sort -t $'\t' -k1,1nr)
    fi
    echo "$SEPARATOR"
    printf '%-50s %-14s\n' "${label}:" "$(kb_to_gb "$total_kb")"
    echo
}

# Function    : main
# Description : Collects every DirectAdmin user and prints the active and suspended tables.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    local bin dir user conf plan suspended date_created user_type
    local used_raw used_gb sort_key quota_val bandwidth_val quota_gb bandwidth_gb row
    local total_active_kb=0 total_suspended_kb=0
    local active_rows=() suspended_rows=()
    local -A used_kb=()
    local quota_user quota_used

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"

    for bin in grep cut sort awk; do
        if ! check_binary "$bin"; then
            echo_error "Required dependency not found: ${bin}"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
    done
    require_root || return "$TSL3_EXIT_PERMISSION"

    if [[ ! -d "$USER_PATH" ]]; then
        echo_error "DirectAdmin users directory not found: ${USER_PATH}"
        return "$TSL3_EXIT_DEPENDENCY"
    fi

    # One repquota call for all users instead of one call per user.
    if check_binary repquota; then
        while read -r quota_user quota_used; do
            used_kb["$quota_user"]="$quota_used"
        done < <(repquota -u "$QUOTA_MOUNT" 2>/dev/null | awk '$3 ~ /^[0-9]+$/ {print $1, $3}')
    else
        echo_warning "repquota not found; used space will be shown as \"!\"."
    fi

    shopt -s nullglob
    for dir in "$USER_PATH"/*/; do
        user="${dir%/}"
        user="${user##*/}"
        conf="${USER_PATH}/${user}/user.conf"
        [[ -f "$conf" ]] || continue

        plan=$(grep -m1 '^package=' "$conf" | cut -d= -f2)
        if grep -qi '^suspended=Yes' "$conf"; then
            suspended="Yes"
        else
            suspended="No"
        fi
        date_created=$(grep -i -m1 '^date_created=' "$conf" | cut -d= -f2-)

        case "$user" in
            admin*) user_type="Admin" ;;
            v[0-9]*) user_type="VM" ;;
            vm*) user_type="VM-Custom" ;;
            u[0-9]*) user_type="User" ;;
            isbackup*|backup*) user_type="Backup" ;;
            *) user_type="Other" ;;
        esac

        used_raw="${used_kb[$user]:-}"
        if [[ "$used_raw" =~ ^[0-9]+$ ]]; then
            used_gb=$(kb_to_gb "$used_raw")
            sort_key="$used_raw"
        else
            used_gb="!"
            sort_key=-1
        fi

        quota_gb="N/A"
        bandwidth_gb="N/A"
        # The plan name comes from a file; accept only a plain name before using it in a path.
        if check_regex "$plan" '^[A-Za-z0-9_.-]+$' && [[ "$plan" != *..* && -f "${PKG_PATH}/${plan}" ]]; then
            quota_val=$(grep -i -m1 '^quota=' "${PKG_PATH}/${plan}" | cut -d= -f2)
            bandwidth_val=$(grep -i -m1 '^bandwidth=' "${PKG_PATH}/${plan}" | cut -d= -f2)
            [[ "$quota_val" =~ ^[0-9]+$ ]] && quota_gb=$(mb_to_gb "$quota_val")
            [[ "$bandwidth_val" =~ ^[0-9]+$ ]] && bandwidth_gb=$(mb_to_gb "$bandwidth_val")
        fi

        printf -v row '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
            "$sort_key" "$user_type" "$user" "${plan:--}" "$used_gb" "$quota_gb" "$bandwidth_gb" "$suspended" "${date_created:--}"

        if [[ "$suspended" == "Yes" ]]; then
            suspended_rows+=("$row")
            [[ "$used_raw" =~ ^[0-9]+$ ]] && total_suspended_kb=$(( total_suspended_kb + used_raw ))
        else
            active_rows+=("$row")
            [[ "$used_raw" =~ ^[0-9]+$ ]] && total_active_kb=$(( total_active_kb + used_raw ))
        fi
    done
    shopt -u nullglob

    echo_info "Active users: ${#active_rows[@]}, suspended users: ${#suspended_rows[@]}"

    print_section "Total Used (Active Users)" "$total_active_kb" "${active_rows[@]}"
    print_section "Total Used (Suspended Users)" "$total_suspended_kb" "${suspended_rows[@]}"
    return "$TSL3_EXIT_OK"
}

main "$@"
