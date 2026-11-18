#!/usr/bin/env bash
# ==========================================================
# Script      : cpanel_perm_fixer.sh
# Description : Fixes ownership and permissions of cPanel account web
#               content (public_html and document roots outside it) 
# Team        : Tech Support L3
# Author      : sh.rahimpour
# Version     : 2.0.0
# Usage       : fixpecpanel_perm_fixerrms.sh [options] (-a <account> | --all)
# Options     :
#   -a, --account <name>   Fix a single cPanel account
#       --all, -all        Fix all cPanel accounts (asks for confirmation)
#   -g, --web-group <grp>  Web server group for public_html (default: nobody)
#   -y, --yes              Skip the confirmation prompt used by --all
#       --dry-run          Report what would change, modify nothing
#   -v, --verbose          Verbose output (passes -v to chown/chmod)
#   -V, --version          Print version and exit
#   -h, --help             Print this help and exit
# Requires    : root, cPanel, find chown chmod runuser flock getent stat
#               readlink awk sort wc nice ionice
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

# Set this to the script filename without the .sh suffix.
# shellcheck disable=SC2034  # consumed by the loader
TSL3_SCRIPT_NAME="cpanel_perm_fixer"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ----------------------------------------------------------
# Constants
# ----------------------------------------------------------
SCRIPT_VERSION="2.0.0"
MIN_UID=500
CPANEL_USERS_DIR="/var/cpanel/users"
CPANEL_USERDATA_DIR="/var/cpanel/userdata"
DEFAULT_WEB_GROUP="nobody"
ACCOUNT_REGEX='^[a-z][a-z0-9_-]{0,31}$'
GROUP_REGEX='^[a-z_][a-z0-9_-]{0,31}$'
PATH_REGEX='^/[A-Za-z0-9._/-]+$'

# Home sub-directories that must never be treated as a document root.
PROTECTED_HOME_DIRS=("mail" "etc" ".ssh" ".cpanel" ".cagefs" ".trash" "logs" "ssl" "tmp")

# Low priority so a mass run does not starve customer sites (LVE/IO).
PRIO_CMD=(nice -n 19 ionice -c2 -n7)

# find predicates for entries whose mode is wrong. Only these are touched,
# so correct entries keep their ctime (matters for ctime-based backups).
FIND_BAD_DIRS=(-type d ! -perm 755)
FIND_BAD_FILES=(-type f ! -name '*.cgi' ! -name '*.pl' ! -perm 644)
FIND_BAD_EXEC=(-type f '(' -name '*.cgi' -o -name '*.pl' ')' ! -perm 755)

# ----------------------------------------------------------
# Runtime state
# ----------------------------------------------------------
ACCOUNT=""
RUN_ALL=false
ASSUME_YES=false
WEB_GROUP="$DEFAULT_WEB_GROUP"
VFLAG=()
ACCT_HOME=""
ACCT_HOME_REAL=""
ACCT_ERROR=""
SAFE_TREE=""
COUNT_OK=0
COUNT_FAILED=0
COUNT_SKIPPED=0

# Function    : show_help
# Description : Prints usage and options
# Arguments   : none
# Returns     : 0
show_help() {
    cat <<EOF
cpanel_perm_fixer ${SCRIPT_VERSION} - Tech Support L3

Fixes ownership and permissions of cPanel account web content to match
the suPHP / FastCGI / LSAPI scheme.

Usage: cpanel_perm_fixer.sh [options] (-a <account> | --all)

Options:
  -a, --account <name>   Fix a single cPanel account
      --all, -all        Fix all cPanel accounts (asks for confirmation)
  -g, --web-group <grp>  Web server group for public_html (default: ${DEFAULT_WEB_GROUP})
  -y, --yes              Skip the confirmation prompt used by --all
      --dry-run          Report what would change, modify nothing
  -v, --verbose          Verbose output (passes -v to chown/chmod)
  -V, --version          Print version and exit
  -h, --help             Print this help and exit

Scheme:
  files 644, directories 755, *.cgi and *.pl 755, owner account:account,
  public_html itself account:<web-group> 750.
EOF
}

# Function    : parse_args
# Description : Parses command line options into global variables
# Arguments   : all command line arguments
# Returns     : 0, or exits with TSL3_EXIT_USAGE on bad input
parse_args() {
    if (( $# == 0 )); then
        show_help
        exit "$TSL3_EXIT_USAGE"
    fi

    while (( $# > 0 )); do
        case "$1" in
            -h|--help)
                show_help
                exit "$TSL3_EXIT_OK"
                ;;
            -V|--version)
                echo "cpanel_perm_fixer ${SCRIPT_VERSION}"
                exit "$TSL3_EXIT_OK"
                ;;
            -a|--account)
                if (( $# < 2 )); then
                    echo_error "Option $1 needs a value"
                    exit "$TSL3_EXIT_USAGE"
                fi
                ACCOUNT=$2
                shift 2
                ;;
            --all|-all)
                RUN_ALL=true
                shift
                ;;
            -g|--web-group)
                if (( $# < 2 )); then
                    echo_error "Option $1 needs a value"
                    exit "$TSL3_EXIT_USAGE"
                fi
                WEB_GROUP=$2
                shift 2
                ;;
            -y|--yes)
                ASSUME_YES=true
                shift
                ;;
            --dry-run)
                TSL3_DRY_RUN=true
                shift
                ;;
            -v|--verbose)
                VFLAG=(-v)
                shift
                ;;
            *)
                echo_error "Unknown option: $1"
                show_help
                exit "$TSL3_EXIT_USAGE"
                ;;
        esac
    done
}

# Function    : validate_args
# Description : Validates option combinations and values
# Arguments   : none
# Returns     : 0, or exits with TSL3_EXIT_USAGE
validate_args() {
    if [[ -n "$ACCOUNT" && "$RUN_ALL" == true ]]; then
        echo_error "Use either --account or --all, not both"
        exit "$TSL3_EXIT_USAGE"
    fi
    if [[ -z "$ACCOUNT" && "$RUN_ALL" != true ]]; then
        echo_error "An account (-a) or --all is required"
        show_help
        exit "$TSL3_EXIT_USAGE"
    fi
    if [[ -n "$ACCOUNT" ]] && ! check_regex "$ACCOUNT" "$ACCOUNT_REGEX"; then
        echo_error "Invalid account name: ${ACCOUNT}"
        exit "$TSL3_EXIT_USAGE"
    fi
    if ! check_regex "$WEB_GROUP" "$GROUP_REGEX"; then
        echo_error "Invalid web group name: ${WEB_GROUP}"
        exit "$TSL3_EXIT_USAGE"
    fi
}

# Function    : validate_environment
# Description : Checks privileges, dependencies, control panel and web group
# Arguments   : none
# Returns     : 0, or exits with the matching TSL3 exit code
validate_environment() {
    local bin

    require_root || exit "$TSL3_EXIT_PERMISSION"

    for bin in find chown chmod runuser flock getent stat readlink awk sort wc nice ionice; do
        check_binary "$bin" || exit "$TSL3_EXIT_DEPENDENCY"
    done

    if ! is_cpanel; then
        echo_error "This script supports cPanel servers only"
        exit "$TSL3_EXIT_DEPENDENCY"
    fi
    if [[ ! -d "$CPANEL_USERS_DIR" ]]; then
        echo_error "Missing directory: ${CPANEL_USERS_DIR}"
        exit "$TSL3_EXIT_DEPENDENCY"
    fi
    if ! getent group "$WEB_GROUP" > /dev/null; then
        echo_error "Web group does not exist: ${WEB_GROUP}"
        exit "$TSL3_EXIT_USAGE"
    fi
}

# Function    : acquire_lock
# Description : Prevents two cpanel_perm_fixer runs from working at the same time
# Arguments   : none
# Returns     : 0, or exits with TSL3_EXIT_ERROR
acquire_lock() {
    local lock_file="${TSL3_TMP_DIR}/cpanel_perm_fixer.lock"

    if ! exec 9> "$lock_file"; then
        echo_error "Cannot open lock file: ${lock_file}"
        exit "$TSL3_EXIT_ERROR"
    fi
    if ! flock -n 9; then
        echo_error "Another cpanel_perm_fixer run is already active"
        exit "$TSL3_EXIT_ERROR"
    fi
}

# Function    : confirm_all
# Description : Asks the operator to confirm a run over all accounts
# Arguments   : $1 - number of accounts
# Returns     : 0 if confirmed or not needed, 1 otherwise
confirm_all() {
    local count=$1 answer=""

    if [[ "$ASSUME_YES" == true || "${TSL3_DRY_RUN:-false}" == "true" ]]; then
        return 0
    fi

    echo_warning "About to reset ownership and permissions on ${count} accounts. This cannot be undone."
    echo_no_log "Type y to continue [y/N]:"
    # Read from the terminal so the prompt also works for curl | bash.
    if ! read -r answer 2> /dev/null < /dev/tty; then
        echo_error "No interactive terminal available. Re-run with --yes"
        return 1
    fi
    [[ "$answer" =~ ^[Yy]$ ]]
}

# Function    : list_cpanel_accounts
# Description : Prints the names of all accounts known to cPanel
# Arguments   : none
# Returns     : account names, one per line
list_cpanel_accounts() {
    local file

    for file in "${CPANEL_USERS_DIR}"/*; do
        [[ -f "$file" ]] && printf '%s\n' "${file##*/}"
    done
}

# Function    : resolve_account
# Description : Validates an account against cPanel and the passwd database
#               and sets ACCT_HOME / ACCT_HOME_REAL (or ACCT_ERROR)
# Arguments   : $1 - account name
# Returns     : 0 if the account is valid, 1 otherwise
resolve_account() {
    local account=$1 entry uid home owner

    ACCT_HOME=""
    ACCT_HOME_REAL=""
    ACCT_ERROR=""

    if [[ ! -f "${CPANEL_USERS_DIR}/${account}" ]]; then
        ACCT_ERROR="not a cPanel account"
        return 1
    fi
    if ! entry=$(getent passwd "$account"); then
        ACCT_ERROR="no passwd entry"
        return 1
    fi
    IFS=: read -r _ _ uid _ _ home _ <<< "$entry"

    # Real cPanel users only: excludes root, system users and nobody.
    if [[ ! "$uid" =~ ^[0-9]+$ ]] || (( uid < MIN_UID || uid >= 65534 )); then
        ACCT_ERROR="uid ${uid} is outside the cPanel account range"
        return 1
    fi
    if [[ -z "$home" || ! -d "$home" ]]; then
        ACCT_ERROR="home directory missing"
        return 1
    fi

    ACCT_HOME=$home
    ACCT_HOME_REAL=$(readlink -f -- "$home") || { ACCT_ERROR="cannot resolve home"; return 1; }

    # Home must be at least two levels deep and owned by the account.
    if [[ ! "$ACCT_HOME_REAL" =~ ^/[^/]+(/[^/]+)+$ ]]; then
        ACCT_ERROR="unexpected home path ${ACCT_HOME_REAL}"
        return 1
    fi
    owner=$(stat -c '%U' -- "$ACCT_HOME_REAL")
    if [[ "$owner" != "$account" ]]; then
        ACCT_ERROR="home is owned by ${owner}, not ${account}"
        return 1
    fi
    return 0
}

# Function    : resolve_safe_tree
# Description : Accepts a directory only if it is a real directory strictly
#               inside the account home, has no symlink below the home and
#               is not a protected home directory. Sets SAFE_TREE.
# Arguments   : $1 - home, $2 - real home, $3 - candidate path
# Returns     : 0 if safe, 1 otherwise
resolve_safe_tree() {
    local home=$1 home_real=$2 path=$3 rel top protected real

    SAFE_TREE=""

    check_regex "$path" "$PATH_REGEX" || return 1
    [[ "$path" == "${home}/"* ]] || return 1
    rel=${path#"${home}/"}

    # Reject . and .. components outright.
    [[ "$rel" =~ (^|/)\.\.?(/|$) ]] && return 1

    top=${rel%%/*}
    for protected in "${PROTECTED_HOME_DIRS[@]}"; do
        [[ "$top" == "$protected" ]] && return 1
    done

    # The user owns everything below home, so any symlink there could point
    # at a system path. The canonical path must equal the expected one.
    real=$(readlink -f -- "$path") || return 1
    [[ "$real" == "${home_real}/${rel}" ]] || return 1
    [[ -d "$real" && ! -L "$real" ]] || return 1

    SAFE_TREE=$real
    return 0
}

# Function    : list_extra_docroots
# Description : Prints document roots of the account from cPanel userdata
#               (SSL duplicates and cache files are ignored)
# Arguments   : $1 - account name
# Returns     : paths, one per line, sorted and unique
list_extra_docroots() {
    local userdata_dir="${CPANEL_USERDATA_DIR}/${1}"

    [[ -d "$userdata_dir" ]] || return 0
    find "$userdata_dir" -maxdepth 1 -type f ! -name '*.cache' ! -name 'cache' ! -name '*_SSL' \
        -exec awk '$1 == "documentroot:" { print $2 }' {} + | sort -u
}

# Function    : report_tree_state
# Description : Dry-run helper, counts entries that would be changed
# Arguments   : $1 - account, $2 - tree root
# Returns     : 0
report_tree_state() {
    local account=$1 root=$2 bad_owner bad_dirs bad_files bad_exec

    bad_owner=$(find "$root" -mindepth 1 '(' ! -user "$account" -o ! -group "$account" ')' -printf '.' 2> /dev/null | wc -c)
    bad_dirs=$(find "$root" -mindepth 1 "${FIND_BAD_DIRS[@]}" -printf '.' 2> /dev/null | wc -c)
    bad_files=$(find "$root" -mindepth 1 "${FIND_BAD_FILES[@]}" -printf '.' 2> /dev/null | wc -c)
    bad_exec=$(find "$root" -mindepth 1 "${FIND_BAD_EXEC[@]}" -printf '.' 2> /dev/null | wc -c)

    echo_info "DRY-RUN ${root}: wrong owner=${bad_owner}, dirs!=755=${bad_dirs}, files!=644=${bad_files}, cgi/pl!=755=${bad_exec}"
}

# Function    : fix_tree
# Description : Applies the standard scheme to one validated tree. chown runs
#               as root (it never follows symlinks), chmod runs as the account
#               user so a swapped-in symlink cannot make root change a system file.
# Arguments   : $1 - account, $2 - tree root
# Returns     : 0 on success, 1 if any step failed
fix_tree() {
    local account=$1 root=$2 rc=0

    echo_info "Fixing ${root}"
    if [[ "${TSL3_DRY_RUN:-false}" == "true" ]]; then
        report_tree_state "$account" "$root"
    fi

    run_or_dry "${PRIO_CMD[@]}" chown -R -h "${VFLAG[@]}" "${account}:${account}" "$root" || rc=1

    # One chmod per directory: a mode 000 directory is fixed before find enters it.
    run_or_dry "${PRIO_CMD[@]}" runuser -u "$account" -- \
        find "$root" "${FIND_BAD_DIRS[@]}" -exec chmod "${VFLAG[@]}" 755 '{}' ';' || rc=1
    run_or_dry "${PRIO_CMD[@]}" runuser -u "$account" -- \
        find "$root" "${FIND_BAD_FILES[@]}" -exec chmod "${VFLAG[@]}" 644 '{}' '+' || rc=1
    run_or_dry "${PRIO_CMD[@]}" runuser -u "$account" -- \
        find "$root" "${FIND_BAD_EXEC[@]}" -exec chmod "${VFLAG[@]}" 755 '{}' '+' || rc=1

    return "$rc"
}

# Function    : fix_public_html
# Description : Fixes public_html and then sets the web server group and 750
#               on public_html itself
# Arguments   : $1 - account, $2 - real path of public_html
# Returns     : 0 on success, 1 if any step failed
fix_public_html() {
    local account=$1 root=$2 rc=0

    fix_tree "$account" "$root" || rc=1

    echo_info "Setting ${account}:${WEB_GROUP} 750 on ${root}"
    run_or_dry chown -h "${VFLAG[@]}" "${account}:${WEB_GROUP}" "$root" || rc=1
    run_or_dry runuser -u "$account" -- chmod "${VFLAG[@]}" 750 "$root" || rc=1

    return "$rc"
}

# Function    : fix_account
# Description : Fixes one account: public_html plus document roots that lie
#               outside it
# Arguments   : $1 - account name
# Returns     : 0 fixed, 1 a step failed, 2 skipped (ACCT_ERROR is set)
fix_account() {
    local account=$1 pub_real docroot rc=0 started=$SECONDS

    if ! resolve_account "$account"; then
        return 2
    fi
    echo_info "Account ${account} (home ${ACCT_HOME_REAL})"

    if ! resolve_safe_tree "$ACCT_HOME" "$ACCT_HOME_REAL" "${ACCT_HOME}/public_html"; then
        ACCT_ERROR="public_html is missing, a symlink, or has a symlink in its path"
        return 2
    fi
    pub_real=$SAFE_TREE

    fix_public_html "$account" "$pub_real" || rc=1

    while IFS= read -r docroot; do
        [[ -n "$docroot" ]] || continue
        if ! resolve_safe_tree "$ACCT_HOME" "$ACCT_HOME_REAL" "$docroot"; then
            echo_warning "Skipping unsafe or unsupported docroot: ${docroot}"
            continue
        fi
        # Anything inside public_html was already handled above.
        if [[ "$SAFE_TREE" == "$pub_real" || "$SAFE_TREE" == "${pub_real}/"* ]]; then
            continue
        fi
        fix_tree "$account" "$SAFE_TREE" || rc=1
    done < <(list_extra_docroots "$account")

    if (( rc == 0 )); then
        echo_success "Finished ${account} in $(( SECONDS - started ))s"
    else
        echo_error "Finished ${account} with errors, check the log"
    fi
    return "$rc"
}

# Function    : main
# Description : Entry point
# Arguments   : all command line arguments
# Returns     : exits with a TSL3 exit code
main() {
    local -a accounts=()
    local account result

    parse_args "$@"
    validate_args
    validate_environment

    # runuser keeps the caller cwd (often /root), which account users cannot
    # enter, so find would fail to chdir. Work from a neutral directory.
    cd / || exit "$TSL3_EXIT_ERROR"

    acquire_lock

    echo_info "cpanel_perm_fixer ${SCRIPT_VERSION} started (web group: ${WEB_GROUP}, dry-run: ${TSL3_DRY_RUN:-false})"

    if [[ "$RUN_ALL" == true ]]; then
        mapfile -t accounts < <(list_cpanel_accounts)
        if (( ${#accounts[@]} == 0 )); then
            echo_error "No cPanel accounts found in ${CPANEL_USERS_DIR}"
            exit "$TSL3_EXIT_ERROR"
        fi
        confirm_all "${#accounts[@]}" || exit "$TSL3_EXIT_USAGE"
    else
        accounts=("$ACCOUNT")
    fi

    for account in "${accounts[@]}"; do
        if [[ "$RUN_ALL" == true ]]; then
            log_separator
            if ! check_regex "$account" "$ACCOUNT_REGEX"; then
                echo_warning "Skipping ${account}: unsupported account name"
                COUNT_SKIPPED=$(( COUNT_SKIPPED + 1 ))
                continue
            fi
        fi

        fix_account "$account"
        result=$?
        case "$result" in
            0) COUNT_OK=$(( COUNT_OK + 1 )) ;;
            2)
                COUNT_SKIPPED=$(( COUNT_SKIPPED + 1 ))
                if [[ "$RUN_ALL" == true ]]; then
                    echo_warning "Skipped ${account}: ${ACCT_ERROR}"
                else
                    echo_error "Cannot fix ${account}: ${ACCT_ERROR}"
                fi
                ;;
            *) COUNT_FAILED=$(( COUNT_FAILED + 1 )) ;;
        esac
    done

    echo_info "Summary: ok=${COUNT_OK} failed=${COUNT_FAILED} skipped=${COUNT_SKIPPED}"

    if (( COUNT_FAILED > 0 )); then
        exit "$TSL3_EXIT_ERROR"
    fi
    # A single requested account that was skipped is a failure of the request.
    if [[ "$RUN_ALL" != true ]] && (( COUNT_SKIPPED > 0 )); then
        exit "$TSL3_EXIT_ERROR"
    fi
    exit "$TSL3_EXIT_OK"
}

main "$@"