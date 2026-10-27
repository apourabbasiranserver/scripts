#!/bin/bash

# ============================================================
# cPanel Account Ownership Audit & Migration
# Create By : Ar.hosseini ( Dont change the owner )
# Logic:
#
#   1. staff itself is NEVER modified.
#   2. owner=staff                  -> NO CHANGE
#   3. owner is a valid reseller    -> NO CHANGE
#   4. owner=root                   -> MOVE TO staff
#   5. owner is invalid/nonexistent -> MOVE TO staff
#
# Package settings are NEVER modified.
# ============================================================

set -u

# ------------------------------------------------------------
# Configuration
# ------------------------------------------------------------

CPAPI="/usr/local/cpanel/bin/whmapi1"
JQ="/usr/bin/jq"

PACKAGES_DIR="/var/cpanel/packages"
RESELLERS_FILE="/var/cpanel/resellers"

RESELLER="staff"

TMP_DIR="/tmp/cpanel_ownership_audit_$$"

mkdir -p "$TMP_DIR"

ACCOUNTS_JSON="$TMP_DIR/accounts.json"
ROOT_MOVE_LIST="$TMP_DIR/root_move_list.tsv"

# ------------------------------------------------------------
# Cleanup
# ------------------------------------------------------------

cleanup() {
    rm -rf "$TMP_DIR"
}

trap cleanup EXIT

# ------------------------------------------------------------
# Basic checks
# ------------------------------------------------------------

if [ "$(id -u)" -ne 0 ]; then
    echo "[ERROR] This script must be run as root."
    exit 1
fi

if [ ! -x "$CPAPI" ]; then
    echo "[ERROR] cPanel WHM API not found:"
    echo "        $CPAPI"
    exit 1
fi

if [ ! -x "$JQ" ]; then
    echo "[ERROR] jq not found:"
    echo "        $JQ"
    exit 1
fi

if [ ! -d "$PACKAGES_DIR" ]; then
    echo "[ERROR] Package directory not found:"
    echo "        $PACKAGES_DIR"
    exit 1
fi

# ------------------------------------------------------------
# Load account list
# ------------------------------------------------------------

echo
echo "============================================================"
echo "        cPanel ACCOUNT OWNERSHIP AUDIT"
echo "============================================================"
echo

echo "[INFO] Retrieving cPanel account list..."

if ! "$CPAPI" --output=json listaccts > "$ACCOUNTS_JSON" 2>/dev/null; then
    echo "[ERROR] Failed to retrieve account list."
    exit 1
fi

if ! "$JQ" -e '.data.acct and (.data.acct | type == "array")' \
    "$ACCOUNTS_JSON" >/dev/null 2>&1; then

    echo "[ERROR] Invalid response from cPanel API."
    exit 1
fi

# ------------------------------------------------------------
# Build valid reseller list
# ------------------------------------------------------------

VALID_RESELLERS_FILE="$TMP_DIR/valid_resellers.txt"

: > "$VALID_RESELLERS_FILE"

if [ -f "$RESELLERS_FILE" ]; then

    awk -F: '
        NF > 0 {
            print $1
        }
    ' "$RESELLERS_FILE" | sort -u > "$VALID_RESELLERS_FILE"

fi

# ------------------------------------------------------------
# Helper function:
# Check whether owner is a valid reseller
# ------------------------------------------------------------

is_valid_reseller() {

    local owner="$1"

    grep -Fxq "$owner" "$VALID_RESELLERS_FILE"

}

# ------------------------------------------------------------
# Statistics
# ------------------------------------------------------------

TOTAL_ACCOUNTS=0
STAFF_ACCOUNTS=0
VALID_RESELLER_ACCOUNTS=0
ROOT_ACCOUNTS=0
INVALID_OWNER_ACCOUNTS=0
MOVE_COUNT=0

# ------------------------------------------------------------
# Prepare movement list
#
# Format:
# username <TAB> domain <TAB> owner <TAB> plan <TAB> reason
# ------------------------------------------------------------

: > "$ROOT_MOVE_LIST"

while IFS=$'\t' read -r user domain owner plan; do

    TOTAL_ACCOUNTS=$((TOTAL_ACCOUNTS + 1))

    # --------------------------------------------------------
    # NEVER touch staff itself
    # --------------------------------------------------------

    if [ "$user" = "$RESELLER" ]; then
        STAFF_ACCOUNTS=$((STAFF_ACCOUNTS + 1))
        continue
    fi

    # --------------------------------------------------------
    # owner = staff
    # --------------------------------------------------------

    if [ "$owner" = "$RESELLER" ]; then
        STAFF_ACCOUNTS=$((STAFF_ACCOUNTS + 1))
        continue
    fi

    # --------------------------------------------------------
    # owner = root
    # --------------------------------------------------------

    if [ "$owner" = "root" ]; then

        ROOT_ACCOUNTS=$((ROOT_ACCOUNTS + 1))
        MOVE_COUNT=$((MOVE_COUNT + 1))

        printf '%s\t%s\t%s\t%s\t%s\n' \
            "$user" \
            "$domain" \
            "$owner" \
            "$plan" \
            "DIRECT ROOT OWNER" \
            >> "$ROOT_MOVE_LIST"

        continue
    fi

    # --------------------------------------------------------
    # owner = valid reseller
    # --------------------------------------------------------

    if is_valid_reseller "$owner"; then

        VALID_RESELLER_ACCOUNTS=$((VALID_RESELLER_ACCOUNTS + 1))
        continue

    fi

    # --------------------------------------------------------
    # Invalid / nonexistent reseller owner
    # --------------------------------------------------------

    INVALID_OWNER_ACCOUNTS=$((INVALID_OWNER_ACCOUNTS + 1))
    MOVE_COUNT=$((MOVE_COUNT + 1))

    printf '%s\t%s\t%s\t%s\t%s\n' \
        "$user" \
        "$domain" \
        "$owner" \
        "$plan" \
        "INVALID / NONEXISTENT OWNER" \
        >> "$ROOT_MOVE_LIST"

done < <(
    "$JQ" -r '
        .data.acct[]
        | [
            (.user // ""),
            (.domain // ""),
            (.owner // ""),
            (.plan // "")
          ]
        | @tsv
    ' "$ACCOUNTS_JSON"
)

# ------------------------------------------------------------
# Account summary
# ------------------------------------------------------------

echo
echo "------------------------------------------------------------"
echo "ACCOUNT SUMMARY"
echo "------------------------------------------------------------"

printf "%-35s : %s\n" \
    "Total accounts" \
    "$TOTAL_ACCOUNTS"

printf "%-35s : %s\n" \
    "Accounts owned by staff" \
    "$STAFF_ACCOUNTS"

printf "%-35s : %s\n" \
    "Accounts under valid resellers" \
    "$VALID_RESELLER_ACCOUNTS"

printf "%-35s : %s\n" \
    "Direct root-owned accounts" \
    "$ROOT_ACCOUNTS"

printf "%-35s : %s\n" \
    "Invalid/nonexistent owners" \
    "$INVALID_OWNER_ACCOUNTS"

printf "%-35s : %s\n" \
    "Accounts selected for transfer" \
    "$MOVE_COUNT"

# ------------------------------------------------------------
# Valid reseller list
# ------------------------------------------------------------

echo
echo "------------------------------------------------------------"
echo "VALID RESELLERS"
echo "------------------------------------------------------------"

if [ ! -s "$VALID_RESELLERS_FILE" ]; then

    echo "[INFO] No reseller found."

else

    while IFS= read -r reseller; do

        [ -z "$reseller" ] && continue

        echo "$reseller"

    done < "$VALID_RESELLERS_FILE"

fi

# ------------------------------------------------------------
# Accounts that will be transferred
# ------------------------------------------------------------

echo
echo "============================================================"
echo " ACCOUNTS SELECTED FOR TRANSFER"
echo "============================================================"

if [ "$MOVE_COUNT" -eq 0 ]; then

    echo
    echo "[OK] No accounts require ownership migration."

else

    echo
    printf "%-20s %-35s %-25s %-25s %-30s\n" \
        "USERNAME" \
        "DOMAIN" \
        "CURRENT OWNER" \
        "PACKAGE" \
        "REASON"

    printf "%-20s %-35s %-25s %-25s %-30s\n" \
        "--------------------" \
        "-----------------------------------" \
        "-------------------------" \
        "-------------------------" \
        "------------------------------"

    while IFS=$'\t' read -r user domain owner plan reason; do

        printf "%-20s %-35s %-25s %-25s %-30s\n" \
            "$user" \
            "$domain" \
            "$owner" \
            "$plan" \
            "$reason"

    done < "$ROOT_MOVE_LIST"

fi

# ------------------------------------------------------------
# Package validation
# ------------------------------------------------------------

echo
echo "============================================================"
echo " PACKAGE VALIDATION"
echo "============================================================"

INVALID_PACKAGE_COUNT=0

while IFS=$'\t' read -r user domain owner plan; do

    if [ -z "$plan" ]; then

        echo "[INVALID] $user -> empty package"
        INVALID_PACKAGE_COUNT=$((INVALID_PACKAGE_COUNT + 1))
        continue

    fi

    PACKAGE_FILE="$PACKAGES_DIR/$plan"

    if [ ! -f "$PACKAGE_FILE" ]; then

        echo "[INVALID] $user -> package '$plan' not found"

        INVALID_PACKAGE_COUNT=$((INVALID_PACKAGE_COUNT + 1))

    fi

done < <(
    "$JQ" -r '
        .data.acct[]
        | [
            (.user // ""),
            (.domain // ""),
            (.owner // ""),
            (.plan // "")
          ]
        | @tsv
    ' "$ACCOUNTS_JSON"
)

if [ "$INVALID_PACKAGE_COUNT" -eq 0 ]; then

    echo
    echo "[OK] All account packages exist."

else

    echo
    echo "[WARNING] Invalid/missing packages: $INVALID_PACKAGE_COUNT"

fi

# ------------------------------------------------------------
# Ownership migration
# ------------------------------------------------------------

if [ "$MOVE_COUNT" -gt 0 ]; then

    echo
    echo "============================================================"
    echo " OWNERSHIP MIGRATION"
    echo "============================================================"
    echo
    echo "Selected accounts : $MOVE_COUNT"
    echo "Current owners    : root / invalid owners"
    echo "New owner         : $RESELLER"
    echo
    echo "IMPORTANT:"
    echo "- The user 'staff' itself will NEVER be modified."
    echo "- Accounts already owned by staff will NOT be modified."
    echo "- Accounts owned by valid resellers will NOT be modified."
    echo "- Package settings will NOT be modified."
    echo "- Only account ownership will be changed."
    echo

    read -r -p \
        "Transfer ALL $MOVE_COUNT selected account(s) to $RESELLER? [yes/no]: " \
        ANSWER </dev/tty

    case "$ANSWER" in

        yes|YES|Yes)

            echo
            echo "------------------------------------------------------------"
            echo "STARTING OWNERSHIP MIGRATION"
            echo "------------------------------------------------------------"
            echo

            TRANSFERRED=0
            FAILED=0

            while IFS=$'\t' read -r user domain owner plan reason; do

                [ -z "$user" ] && continue

                # ------------------------------------------------
                # Absolute safety check:
                # NEVER modify staff itself.
                # ------------------------------------------------

                if [ "$user" = "$RESELLER" ]; then

                    echo "[SKIPPED] $user -> protected account"
                    continue

                fi

                echo "[INFO] Transferring: $user"
                echo "       Domain : $domain"
                echo "       Owner  : $owner"
                echo "       Reason : $reason"

                API_RESULT=$(
                    "$CPAPI" modifyacct \
                        user="$user" \
                        owner="$RESELLER" \
                        --output=json 2>&1
                )

                if echo "$API_RESULT" | \
                    "$JQ" -e '.metadata.result == 1' \
                    >/dev/null 2>&1; then

                    echo "[OK] $user -> $RESELLER"
                    TRANSFERRED=$((TRANSFERRED + 1))

                else

                    echo "[FAILED] $user"
                    echo
                    echo "$API_RESULT"
                    echo

                    FAILED=$((FAILED + 1))

                fi

                echo

            done < "$ROOT_MOVE_LIST"

            echo "------------------------------------------------------------"
            echo "TRANSFER SUMMARY"
            echo "------------------------------------------------------------"

            printf "%-20s : %s\n" "Requested" "$MOVE_COUNT"
            printf "%-20s : %s\n" "Transferred" "$TRANSFERRED"
            printf "%-20s : %s\n" "Failed" "$FAILED"

            ;;

        no|NO|No)

            echo
            echo "[SKIPPED] No ownership changes were made."

            ;;

        *)

            echo
            echo "[SKIPPED] Invalid answer."
            echo "[INFO] No ownership changes were made."

            ;;

    esac

else

    echo
    echo "[OK] No ownership migration is required."

fi

# ------------------------------------------------------------
# FINAL VERIFICATION
# ------------------------------------------------------------

echo
echo "============================================================"
echo " FINAL OWNERSHIP VERIFICATION"
echo "============================================================"
echo

echo "[INFO] Refreshing account information..."

if ! "$CPAPI" --output=json listaccts > "$ACCOUNTS_JSON" 2>/dev/null; then

    echo "[ERROR] Failed to refresh account list."
    exit 1

fi

FINAL_TOTAL=$(
    "$JQ" '[.data.acct[]] | length' "$ACCOUNTS_JSON"
)

FINAL_STAFF=$(
    "$JQ" '[.data.acct[] | select(.owner == "staff")] | length' \
    "$ACCOUNTS_JSON"
)

FINAL_ROOT=0
FINAL_INVALID=0

FINAL_PROBLEM_LIST="$TMP_DIR/final_problem_list.tsv"

: > "$FINAL_PROBLEM_LIST"

while IFS=$'\t' read -r user domain owner plan; do

    # NEVER consider staff itself as a problem
    if [ "$user" = "$RESELLER" ]; then
        continue
    fi

    # staff-owned = OK
    if [ "$owner" = "$RESELLER" ]; then
        continue
    fi

    # Valid reseller-owned = OK
    if is_valid_reseller "$owner"; then
        continue
    fi

    # Anything else is still under root/orphaned hierarchy
    if [ "$owner" = "root" ]; then

        FINAL_ROOT=$((FINAL_ROOT + 1))

        printf '%s\t%s\t%s\t%s\t%s\n' \
            "$user" \
            "$domain" \
            "$owner" \
            "$plan" \
            "ROOT OWNER" \
            >> "$FINAL_PROBLEM_LIST"

    else

        FINAL_INVALID=$((FINAL_INVALID + 1))

        printf '%s\t%s\t%s\t%s\t%s\n' \
            "$user" \
            "$domain" \
            "$owner" \
            "$plan" \
            "INVALID OWNER" \
            >> "$FINAL_PROBLEM_LIST"

    fi

done < <(
    "$JQ" -r '
        .data.acct[]
        | [
            (.user // ""),
            (.domain // ""),
            (.owner // ""),
            (.plan // "")
          ]
        | @tsv
    ' "$ACCOUNTS_JSON"
)

echo
printf "%-35s : %s\n" "Total accounts" "$FINAL_TOTAL"
printf "%-35s : %s\n" "Accounts owned by staff" "$FINAL_STAFF"
printf "%-35s : %s\n" "Remaining root-owned accounts" "$FINAL_ROOT"
printf "%-35s : %s\n" "Remaining invalid owners" "$FINAL_INVALID"

if [ "$FINAL_ROOT" -eq 0 ] && [ "$FINAL_INVALID" -eq 0 ]; then

    echo
    echo "[OK] All accounts are correctly assigned."
    echo "[OK] No root-owned or invalid-owner accounts remain."
    echo "[OK] staff account was protected from modification."

else

    echo
    echo "[WARNING] The following accounts still require review:"
    echo

    printf "%-20s %-35s %-25s %-25s %-25s\n" \
        "USERNAME" \
        "DOMAIN" \
        "OWNER" \
        "PACKAGE" \
        "STATUS"

    printf "%-20s %-35s %-25s %-25s %-25s\n" \
        "--------------------" \
        "-----------------------------------" \
        "-------------------------" \
        "-------------------------" \
        "-------------------------"

    while IFS=$'\t' read -r user domain owner plan status; do

        printf "%-20s %-35s %-25s %-25s %-25s\n" \
            "$user" \
            "$domain" \
            "$owner" \
            "$plan" \
            "$status"

    done < "$FINAL_PROBLEM_LIST"

fi

echo
echo "============================================================"
echo "                    AUDIT COMPLETE"
echo "============================================================"
echo
echo "Package settings were NOT modified."
echo "The 'staff' account was protected from ownership changes."
echo