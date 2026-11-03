#!/usr/bin/env bash

# Set this to the script filename without the .sh suffix.
# shellcheck disable=SC2034 # Consumed by loader.sh after it is sourced.
TSL3_SCRIPT_NAME="cpanel_reseller_fixer"
TSL3_LOADER_URL="https://git.greenweb.ir/tsl3/scripts/-/raw/main/lib/loader.sh"
TSL3_LOADER_SRC=$(curl -fsS --connect-timeout 10 --max-time 30 "$TSL3_LOADER_URL") \
    || { echo "ERROR: cannot download the TSL3 loader" >&2; exit 3; }
# shellcheck disable=SC1090,SC1091 # The loader is downloaded at runtime and cannot be followed statically.
source /dev/stdin <<< "$TSL3_LOADER_SRC"
log_start

# ==========================================================
# Script      : cpanel_reseller_fixer.sh
# Description : cPanel account ownership audit & migration.
#               1. staff itself is NEVER modified.
#               2. owner=staff                  -> NO CHANGE
#               3. owner is a valid reseller    -> NO CHANGE
#               4. owner=root                   -> MOVE TO staff
#               5. owner is invalid/nonexistent -> MOVE TO staff
#               Package settings are NEVER modified.
# Team        : Tech Support L3
# Author      : Ar.hosseini 
# Version     : 1.0.0
# Usage       : cpanel_reseller_fixer.sh [--dry-run] [--yes] [-h|--help] [-V|--version]
# Options     : --dry-run      Audit only; show the transfers without changing owners
#               --yes          Transfer without asking for confirmation
#               -h, --help     Show usage
#               -V, --version  Show script version
# Requires    : root, cPanel (whmapi1), jq, awk, sort, grep
# Exit codes  : 0 OK, 1 error, 2 usage, 3 dependency, 4 permission
# Files       : none
# ==========================================================

# Deliberate: catch typos in variable names; failures are checked explicitly.
set -u

SCRIPT_VERSION="1.0.0"

# ------------------------------------------------------------
# Configuration
# ------------------------------------------------------------

CPAPI="/usr/local/cpanel/bin/whmapi1"

PACKAGES_DIR="/var/cpanel/packages"
RESELLERS_FILE="/var/cpanel/resellers"

RESELLER="staff"

SKIP_CONFIRMATION="false"
TMP_DIR=""
ACCOUNTS_JSON=""
ROOT_MOVE_LIST=""
VALID_RESELLERS_FILE=""

# Statistics
TOTAL_ACCOUNTS=0
STAFF_ACCOUNTS=0
VALID_RESELLER_ACCOUNTS=0
ROOT_ACCOUNTS=0
INVALID_OWNER_ACCOUNTS=0
MOVE_COUNT=0
TRANSFER_FAILED=0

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
  --dry-run          Audit only; show the transfers without changing owners
  --yes              Transfer without asking for confirmation
  -h, --help         Show this help message
  -V, --version      Show script version

Accounts owned by root or by a non-existent reseller are moved to '${RESELLER}'.
'${RESELLER}' itself, its accounts, reseller accounts and packages are never changed.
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
            --yes) SKIP_CONFIRMATION="true" ;;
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

# ------------------------------------------------------------
# Cleanup
# ------------------------------------------------------------

# Function    : cleanup_and_log
# Description : Removes the temporary directory and keeps the loader's EXIT logging.
# Arguments   : None
# Returns     : Original script exit status
cleanup_and_log() {
    local exit_code=$?
    if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
        rm -rf -- "$TMP_DIR"
    fi
    log_end "$exit_code"
    return "$exit_code"
}
trap cleanup_and_log EXIT

# Function    : print_row
# Description : printf-style formatting sent through the loader (MESSAGE level).
# Arguments   : $1 - printf format, $2.. - values
# Returns     : 0
print_row() {
    local fmt="$1"
    local line
    shift
    # shellcheck disable=SC2059 # The format is always a literal passed by this script.
    printf -v line "$fmt" "$@"
    echo_message "$line"
}

# Function    : print_title
# Description : Prints a section title between separator lines.
# Arguments   : $1 - title
# Returns     : 0
print_title() {
    echo_message "============================================================"
    echo_message " $1"
    echo_message "============================================================"
}

# Function    : list_accounts_tsv
# Description : Prints user, domain, owner and plan of every account as TSV.
# Arguments   : None
# Returns     : jq exit status
list_accounts_tsv() {
    jq -r '
        .data.acct[]
        | [
            (.user // ""),
            (.domain // ""),
            (.owner // ""),
            (.plan // "")
          ]
        | @tsv
    ' "$ACCOUNTS_JSON"
}

# ------------------------------------------------------------
# Basic checks
# ------------------------------------------------------------

# Function    : preflight
# Description : Checks privileges, panel, dependencies and paths.
# Arguments   : None
# Returns     : 0 on success, otherwise a TSL3 exit code
preflight() {
    local bin
    require_root || return "$TSL3_EXIT_PERMISSION"
    if ! is_cpanel; then
        echo_error "This script requires a cPanel server."
        return "$TSL3_EXIT_ERROR"
    fi
    if [[ ! -x "$CPAPI" ]]; then
        echo_error "cPanel WHM API not found: ${CPAPI}"
        return "$TSL3_EXIT_DEPENDENCY"
    fi
    for bin in jq awk sort grep mktemp; do
        if ! check_binary "$bin"; then
            echo_error "Required dependency not found: ${bin}"
            return "$TSL3_EXIT_DEPENDENCY"
        fi
    done
    if [[ ! -d "$PACKAGES_DIR" ]]; then
        echo_error "Package directory not found: ${PACKAGES_DIR}"
        return "$TSL3_EXIT_ERROR"
    fi

    if ! TMP_DIR=$(mktemp -d "${TSL3_TMP_DIR}/${SCRIPT_NAME}.XXXXXX"); then
        echo_error "Cannot create a temporary directory in ${TSL3_TMP_DIR}"
        return "$TSL3_EXIT_ERROR"
    fi
    ACCOUNTS_JSON="${TMP_DIR}/accounts.json"
    ROOT_MOVE_LIST="${TMP_DIR}/root_move_list.tsv"
    VALID_RESELLERS_FILE="${TMP_DIR}/valid_resellers.txt"
    return 0
}

# ------------------------------------------------------------
# Load account list
# ------------------------------------------------------------

# Function    : load_accounts
# Description : Saves the WHM account list as JSON and validates its structure.
# Arguments   : None
# Returns     : 0 on success, 1 on API or format failure
load_accounts() {
    if ! "$CPAPI" --output=json listaccts > "$ACCOUNTS_JSON" 2>/dev/null; then
        echo_error "Failed to retrieve account list."
        return 1
    fi
    if ! jq -e '.data.acct and (.data.acct | type == "array")' \
        "$ACCOUNTS_JSON" >/dev/null 2>&1; then
        echo_error "Invalid response from cPanel API."
        return 1
    fi
    return 0
}

# ------------------------------------------------------------
# Build valid reseller list
# ------------------------------------------------------------

# Function    : build_reseller_list
# Description : Writes the sorted reseller names (first field of /var/cpanel/resellers).
# Arguments   : None
# Returns     : 0
build_reseller_list() {
    : > "$VALID_RESELLERS_FILE"
    if [[ -f "$RESELLERS_FILE" ]]; then
        awk -F: '
            NF > 0 {
                print $1
            }
        ' "$RESELLERS_FILE" | sort -u > "$VALID_RESELLERS_FILE"
    fi
    return 0
}

# Function    : is_valid_reseller
# Description : Checks whether owner is a valid reseller.
# Arguments   : $1 - owner name
# Returns     : 0 if the owner is a reseller, 1 otherwise
is_valid_reseller() {
    local owner="$1"
    grep -Fxq -- "$owner" "$VALID_RESELLERS_FILE"
}

# ------------------------------------------------------------
# Prepare movement list
#
# Format:
# username <TAB> domain <TAB> owner <TAB> plan <TAB> reason
# ------------------------------------------------------------

# Function    : classify_accounts
# Description : Counts accounts per owner type and writes the transfer list.
# Arguments   : None
# Returns     : 0
classify_accounts() {
    local user domain owner plan
    : > "$ROOT_MOVE_LIST"

    while IFS=$'\t' read -r user domain owner plan; do

        TOTAL_ACCOUNTS=$((TOTAL_ACCOUNTS + 1))

        # NEVER touch staff itself
        if [[ "$user" == "$RESELLER" ]]; then
            STAFF_ACCOUNTS=$((STAFF_ACCOUNTS + 1))
            continue
        fi

        # owner = staff
        if [[ "$owner" == "$RESELLER" ]]; then
            STAFF_ACCOUNTS=$((STAFF_ACCOUNTS + 1))
            continue
        fi

        # owner = root
        if [[ "$owner" == "root" ]]; then
            ROOT_ACCOUNTS=$((ROOT_ACCOUNTS + 1))
            MOVE_COUNT=$((MOVE_COUNT + 1))
            printf '%s\t%s\t%s\t%s\t%s\n' \
                "$user" "$domain" "$owner" "$plan" "DIRECT ROOT OWNER" \
                >> "$ROOT_MOVE_LIST"
            continue
        fi

        # owner = valid reseller
        if is_valid_reseller "$owner"; then
            VALID_RESELLER_ACCOUNTS=$((VALID_RESELLER_ACCOUNTS + 1))
            continue
        fi

        # Invalid / nonexistent reseller owner
        INVALID_OWNER_ACCOUNTS=$((INVALID_OWNER_ACCOUNTS + 1))
        MOVE_COUNT=$((MOVE_COUNT + 1))
        printf '%s\t%s\t%s\t%s\t%s\n' \
            "$user" "$domain" "$owner" "$plan" "INVALID / NONEXISTENT OWNER" \
            >> "$ROOT_MOVE_LIST"

    done < <(list_accounts_tsv)
    return 0
}

# ------------------------------------------------------------
# Account summary, reseller list and transfer list
# ------------------------------------------------------------

# Function    : print_summary
# Description : Prints the account statistics, the reseller list and the transfer list.
# Arguments   : None
# Returns     : 0
print_summary() {
    local reseller user domain owner plan reason

    log_separator
    echo_info "ACCOUNT SUMMARY"
    log_separator
    print_row "%-35s : %s" "Total accounts" "$TOTAL_ACCOUNTS"
    print_row "%-35s : %s" "Accounts owned by staff" "$STAFF_ACCOUNTS"
    print_row "%-35s : %s" "Accounts under valid resellers" "$VALID_RESELLER_ACCOUNTS"
    print_row "%-35s : %s" "Direct root-owned accounts" "$ROOT_ACCOUNTS"
    print_row "%-35s : %s" "Invalid/nonexistent owners" "$INVALID_OWNER_ACCOUNTS"
    print_row "%-35s : %s" "Accounts selected for transfer" "$MOVE_COUNT"

    log_separator
    echo_info "VALID RESELLERS"
    log_separator
    if [[ ! -s "$VALID_RESELLERS_FILE" ]]; then
        echo_info "No reseller found."
    else
        while IFS= read -r reseller; do
            [[ -z "$reseller" ]] && continue
            echo_message "$reseller"
        done < "$VALID_RESELLERS_FILE"
    fi

    print_title "ACCOUNTS SELECTED FOR TRANSFER"
    if [[ "$MOVE_COUNT" -eq 0 ]]; then
        echo_success "No accounts require ownership migration."
    else
        print_row "%-20s %-35s %-25s %-25s %-30s" \
            "USERNAME" "DOMAIN" "CURRENT OWNER" "PACKAGE" "REASON"
        print_row "%-20s %-35s %-25s %-25s %-30s" \
            "--------------------" \
            "-----------------------------------" \
            "-------------------------" \
            "-------------------------" \
            "------------------------------"
        while IFS=$'\t' read -r user domain owner plan reason; do
            print_row "%-20s %-35s %-25s %-25s %-30s" \
                "$user" "$domain" "$owner" "$plan" "$reason"
        done < "$ROOT_MOVE_LIST"
    fi
    return 0
}

# ------------------------------------------------------------
# Package validation
# ------------------------------------------------------------

# Function    : validate_packages
# Description : Reports accounts whose package is empty or does not exist.
# Arguments   : None
# Returns     : 0
validate_packages() {
    local user domain owner plan
    local invalid_package_count=0

    print_title "PACKAGE VALIDATION"

    while IFS=$'\t' read -r user domain owner plan; do
        if [[ -z "$plan" ]]; then
            echo_warning "[INVALID] ${user} -> empty package"
            invalid_package_count=$((invalid_package_count + 1))
            continue
        fi
        if [[ ! -f "${PACKAGES_DIR}/${plan}" ]]; then
            echo_warning "[INVALID] ${user} -> package '${plan}' not found"
            invalid_package_count=$((invalid_package_count + 1))
        fi
    done < <(list_accounts_tsv)

    if [[ "$invalid_package_count" -eq 0 ]]; then
        echo_success "All account packages exist."
    else
        echo_warning "Invalid/missing packages: ${invalid_package_count}"
    fi
    return 0
}

# ------------------------------------------------------------
# Ownership migration
# ------------------------------------------------------------

# Function    : ask_confirmation
# Description : Asks on the controlling terminal whether to transfer the accounts.
# Arguments   : None
# Returns     : 0 for yes, 1 for no / invalid answer / no terminal
ask_confirmation() {
    local answer=""
    [[ "$SKIP_CONFIRMATION" == "true" ]] && return 0

    # /dev/tty also works when the script itself is piped into bash.
    if ! read -r -p \
        "Transfer ALL ${MOVE_COUNT} selected account(s) to ${RESELLER}? [yes/no]: " \
        answer </dev/tty 2>/dev/null; then
        echo_warning "No terminal available for confirmation (use --yes)."
        echo_info "No ownership changes were made."
        return 1
    fi

    case "$answer" in
        yes|YES|Yes) return 0 ;;
        no|NO|No)
            echo_info "[SKIPPED] No ownership changes were made."
            return 1
            ;;
        *)
            echo_warning "[SKIPPED] Invalid answer."
            echo_info "No ownership changes were made."
            return 1
            ;;
    esac
}

# Function    : transfer_accounts
# Description : Moves every account in the transfer list to RESELLER.
# Arguments   : None
# Returns     : 0; sets TRANSFER_FAILED
transfer_accounts() {
    local user domain owner plan reason api_result
    local transferred=0

    log_separator
    echo_notice "STARTING OWNERSHIP MIGRATION"
    log_separator

    while IFS=$'\t' read -r user domain owner plan reason; do

        [[ -z "$user" ]] && continue

        # Absolute safety check: NEVER modify staff itself.
        if [[ "$user" == "$RESELLER" ]]; then
            echo_warning "[SKIPPED] ${user} -> protected account"
            continue
        fi

        echo_info "Transferring: ${user} | Domain: ${domain} | Owner: ${owner} | Reason: ${reason}"

        if [[ "$TSL3_DRY_RUN" == "true" ]]; then
            run_or_dry "$CPAPI" modifyacct user="$user" owner="$RESELLER" --output=json
            transferred=$((transferred + 1))
            continue
        fi

        # </dev/null keeps whmapi1 from reading the transfer list this loop reads.
        api_result=$(
            "$CPAPI" modifyacct \
                user="$user" \
                owner="$RESELLER" \
                --output=json 2>&1 < /dev/null
        )

        if echo "$api_result" | jq -e '.metadata.result == 1' >/dev/null 2>&1; then
            echo_success "[OK] ${user} -> ${RESELLER}"
            transferred=$((transferred + 1))
        else
            echo_error "[FAILED] ${user}: $(echo "$api_result" | jq -r '.metadata.reason // "unknown reason"' 2>/dev/null)"
            echo_log_only "modifyacct response for ${user}: ${api_result}"
            TRANSFER_FAILED=$((TRANSFER_FAILED + 1))
        fi

    done < "$ROOT_MOVE_LIST"

    log_separator
    echo_info "TRANSFER SUMMARY"
    log_separator
    print_row "%-20s : %s" "Requested" "$MOVE_COUNT"
    print_row "%-20s : %s" "Transferred" "$transferred"
    print_row "%-20s : %s" "Failed" "$TRANSFER_FAILED"
    return 0
}

# Function    : migrate_ownership
# Description : Explains, confirms and runs the ownership migration.
# Arguments   : None
# Returns     : 0
migrate_ownership() {
    if [[ "$MOVE_COUNT" -eq 0 ]]; then
        echo_success "No ownership migration is required."
        return 0
    fi

    print_title "OWNERSHIP MIGRATION"
    echo_message "Selected accounts : ${MOVE_COUNT}"
    echo_message "Current owners    : root / invalid owners"
    echo_message "New owner         : ${RESELLER}"
    echo_notice "IMPORTANT:"
    echo_message "- The user 'staff' itself will NEVER be modified."
    echo_message "- Accounts already owned by staff will NOT be modified."
    echo_message "- Accounts owned by valid resellers will NOT be modified."
    echo_message "- Package settings will NOT be modified."
    echo_message "- Only account ownership will be changed."

    if [[ "$TSL3_DRY_RUN" != "true" ]] && ! ask_confirmation; then
        return 0
    fi
    transfer_accounts
}

# ------------------------------------------------------------
# FINAL VERIFICATION
# ------------------------------------------------------------

# Function    : final_verification
# Description : Reloads the account list and reports accounts still under root or an invalid owner.
# Arguments   : None
# Returns     : 0 on success, 1 if the account list cannot be refreshed
final_verification() {
    local user domain owner plan status final_total final_staff final_problem_list
    local final_root=0
    local final_invalid=0

    print_title "FINAL OWNERSHIP VERIFICATION"
    echo_info "Refreshing account information..."

    if ! load_accounts; then
        echo_error "Failed to refresh account list."
        return 1
    fi

    final_total=$(jq '[.data.acct[]] | length' "$ACCOUNTS_JSON")
    final_staff=$(jq --arg r "$RESELLER" '[.data.acct[] | select(.owner == $r)] | length' "$ACCOUNTS_JSON")

    final_problem_list="${TMP_DIR}/final_problem_list.tsv"
    : > "$final_problem_list"

    while IFS=$'\t' read -r user domain owner plan; do

        # NEVER consider staff itself as a problem
        [[ "$user" == "$RESELLER" ]] && continue

        # staff-owned = OK
        [[ "$owner" == "$RESELLER" ]] && continue

        # Valid reseller-owned = OK
        is_valid_reseller "$owner" && continue

        # Anything else is still under root/orphaned hierarchy
        if [[ "$owner" == "root" ]]; then
            final_root=$((final_root + 1))
            printf '%s\t%s\t%s\t%s\t%s\n' \
                "$user" "$domain" "$owner" "$plan" "ROOT OWNER" \
                >> "$final_problem_list"
        else
            final_invalid=$((final_invalid + 1))
            printf '%s\t%s\t%s\t%s\t%s\n' \
                "$user" "$domain" "$owner" "$plan" "INVALID OWNER" \
                >> "$final_problem_list"
        fi

    done < <(list_accounts_tsv)

    print_row "%-35s : %s" "Total accounts" "$final_total"
    print_row "%-35s : %s" "Accounts owned by staff" "$final_staff"
    print_row "%-35s : %s" "Remaining root-owned accounts" "$final_root"
    print_row "%-35s : %s" "Remaining invalid owners" "$final_invalid"

    if [[ "$final_root" -eq 0 && "$final_invalid" -eq 0 ]]; then
        echo_success "All accounts are correctly assigned."
        echo_success "No root-owned or invalid-owner accounts remain."
        echo_success "staff account was protected from modification."
    else
        echo_warning "The following accounts still require review:"
        print_row "%-20s %-35s %-25s %-25s %-25s" \
            "USERNAME" "DOMAIN" "OWNER" "PACKAGE" "STATUS"
        print_row "%-20s %-35s %-25s %-25s %-25s" \
            "--------------------" \
            "-----------------------------------" \
            "-------------------------" \
            "-------------------------" \
            "-------------------------"
        while IFS=$'\t' read -r user domain owner plan status; do
            print_row "%-20s %-35s %-25s %-25s %-25s" \
                "$user" "$domain" "$owner" "$plan" "$status"
        done < "$final_problem_list"
    fi
    return 0
}

# Function    : main
# Description : Runs the audit, the optional migration and the final verification.
# Arguments   : $@ - Script arguments
# Returns     : Standard TSL3 exit code
main() {
    local rc

    parse_arguments "$@" || return "$TSL3_EXIT_USAGE"
    echo_info "Version: ${SCRIPT_VERSION}"

    preflight
    rc=$?
    [[ "$rc" -ne 0 ]] && return "$rc"

    print_title "       cPanel ACCOUNT OWNERSHIP AUDIT"
    echo_info "Retrieving cPanel account list..."
    load_accounts || return "$TSL3_EXIT_ERROR"

    build_reseller_list
    classify_accounts
    print_summary
    validate_packages
    migrate_ownership
    final_verification || return "$TSL3_EXIT_ERROR"

    print_title "                   AUDIT COMPLETE"
    echo_info "Package settings were NOT modified."
    echo_info "The 'staff' account was protected from ownership changes."

    if [[ "$TRANSFER_FAILED" -gt 0 ]]; then
        echo_error "${TRANSFER_FAILED} account transfer(s) failed."
        return "$TSL3_EXIT_ERROR"
    fi
    return "$TSL3_EXIT_OK"
}

main "$@"
