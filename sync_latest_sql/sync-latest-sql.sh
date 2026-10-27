#!/usr/bin/env bash
# ==============================================================================
# Script Name   : sync-latest-sql.sh
# Description   : Rsyncs the latest SQL backups to the central backup server.
# Author        : Ar.hosseini (Don't change the owner)
# Source Hosts  : backup18, backup22
# Destination   : backup17.irandns.com:3131
# Authentication: SSH key-based
#
# WARNING:
#   - Source backups are never deleted or modified.
#   - No rsync --delete option is used.
#   - DRY_RUN=1 simulates transfers; DRY_RUN=0 enables actual transfers.
#   - Verify configuration and dry-run results before execution.
# ==============================================================================

set -u
umask 077

DEST="root@backup17"
SSH_PORT=3131
SSH_KEY="/root/.ssh/backup17_sync"
DEST_BASE="/home/backupeu"

# 1 = Test only, 0 = Perform actual transfer
DRY_RUN=1

LOG="/var/log/sync-latest-sql.log"

SSH_OPTS=(
    -i "$SSH_KEY"
    -p "$SSH_PORT"
    -o BatchMode=yes
    -o ConnectTimeout=15
)

RSYNC_RSH="ssh -i $SSH_KEY -p $SSH_PORT -o BatchMode=yes -o ConnectTimeout=15"

HOST_SHORT=$(hostname -s)

case "$HOST_SHORT" in
    backup18)
        SOURCE_SERVERS=(
            pendar sadra sahab saman sonic03 sonic07 soroush
            wh022 wh026
            lh254 lh264 lh420 lh600 lh700 lh740 lh750 cp10
        )
        ;;
    backup22)
        SOURCE_SERVERS=(
            lh274 lh284 lh490 lh500 lh610 lh620 lh630 lh640
            lh650 lh660 lh670 lh680 lh690 lh710 lh730
            sepidar sonic sonic04 sonic05 sonic06 sonic08
        )
        ;;
    *)
        echo "ERROR: Unsupported source hostname: $HOST_SHORT"
        exit 1
        ;;
esac

mkdir -p "$(dirname "$LOG")"
touch "$LOG"
exec >>"$LOG" 2>&1

SUCCESS=0
FAILED=0
SKIPPED=0

echo
echo "=================================================="
echo "START: $(date '+%F %T')"
echo "SOURCE: $HOST_SHORT"
echo "DESTINATION: $DEST:$DEST_BASE"
echo "DRY_RUN: $DRY_RUN"
echo "=================================================="

# Verify SSH authentication before processing backups.
if ! ssh "${SSH_OPTS[@]}" "$DEST" \
    "mkdir -p '$DEST_BASE'"; then
    echo "FATAL: SSH connection or destination initialization failed."
    exit 1
fi

for server in "${SOURCE_SERVERS[@]}"; do

    # Fixed allowlist is used, but validate before building remote paths.
    if [[ ! "$server" =~ ^[a-zA-Z0-9_-]+$ ]]; then
        echo "ERROR: Invalid server name: $server"
        ((FAILED++))
        continue
    fi

    echo
    echo "----- SERVER: $server -----"

    for sql in sql1 sql2; do

        SRC_BASE="/home/$server/$sql"
        DEST_SERVER="$DEST_BASE/$server"

        if [[ ! -d "$SRC_BASE" ]]; then
            echo "SKIP: Missing directory: $SRC_BASE"
            ((SKIPPED++))
            continue
        fi

        # Windows backup directories contain ZIP files directly,
        # without date-named subdirectories.
        if [[ "$server" == wh* ]]; then

            echo "MODE: Flat ZIP backups"
            echo "SOURCE: $SRC_BASE/"
            echo "DEST: $DEST:$DEST_SERVER/$sql/"

            shopt -s nullglob
            zip_files=("$SRC_BASE"/*.zip "$SRC_BASE"/*.ZIP)
            shopt -u nullglob

            if (( ${#zip_files[@]} == 0 )); then
                echo "SKIP: No ZIP files found in $SRC_BASE"
                ((SKIPPED++))
                continue
            fi

            if ! ssh "${SSH_OPTS[@]}" "$DEST" \
                "mkdir -p '$DEST_SERVER/$sql'"; then
                echo "ERROR: Cannot create destination directory"
                ((FAILED++))
                continue
            fi

            RSYNC_ARGS=(
                -a
                --no-owner
                --no-group
                --partial
                --human-readable
                --info=progress2
                --include='*.zip'
                --include='*.ZIP'
                --exclude='*'
            )

            if [[ "$DRY_RUN" == "1" ]]; then
                RSYNC_ARGS+=(--dry-run)
            fi

            if rsync "${RSYNC_ARGS[@]}" \
                -e "$RSYNC_RSH" \
                "$SRC_BASE/" \
                "$DEST:$DEST_SERVER/$sql/"; then
                echo "SUCCESS: ZIP sync $server/$sql"
                ((SUCCESS++))
            else
                echo "ERROR: ZIP sync failed $server/$sql"
                ((FAILED++))
            fi

            continue
        fi

        # Linux and cPanel: select the latest dated directory.
        # Supported formats: YYYY-MM-DD and YYYY_MM_DD.
        candidates=()

        while IFS= read -r -d '' path; do
            dirname="${path##*/}"

            if [[ "$dirname" =~ ^[0-9]{4}[-_][0-9]{2}[-_][0-9]{2}$ ]]; then
                normalized="${dirname//_/-}"
                candidates+=("$normalized"$'\t'"$dirname")
            fi
        done < <(
            find "$SRC_BASE" -mindepth 1 -maxdepth 1 \
                -type d -print0
        )

        if (( ${#candidates[@]} == 0 )); then
            echo "SKIP: No dated backup directory: $SRC_BASE"
            ((SKIPPED++))
            continue
        fi

        latest_line=$(
            printf '%s\n' "${candidates[@]}" |
                LC_ALL=C sort -t $'\t' -k1,1 |
                tail -n 1
        )

        latest="${latest_line#*$'\t'}"
        SRC="$SRC_BASE/$latest"
        DEST_PATH="$DEST_SERVER/$sql/$latest"

        echo "LATEST BACKUP: $latest"
        echo "SOURCE: $SRC/"
        echo "DEST: $DEST:$DEST_PATH/"

        if ! ssh "${SSH_OPTS[@]}" "$DEST" \
            "mkdir -p '$DEST_PATH'"; then
            echo "ERROR: Cannot create destination: $DEST_PATH"
            ((FAILED++))
            continue
        fi

        RSYNC_ARGS=(
            -a
            --no-owner
            --no-group
            --partial
            --human-readable
            --info=progress2
        )

        if [[ "$DRY_RUN" == "1" ]]; then
            RSYNC_ARGS+=(--dry-run)
        fi

        if rsync "${RSYNC_ARGS[@]}" \
            -e "$RSYNC_RSH" \
            "$SRC/" \
            "$DEST:$DEST_PATH/"; then
            echo "SUCCESS: $server/$sql/$latest"
            ((SUCCESS++))
        else
            echo "ERROR: rsync failed: $server/$sql/$latest"
            ((FAILED++))
        fi

    done
done

echo
echo "=================================================="
echo "FINISHED: $(date '+%F %T')"
echo "SOURCE: $HOST_SHORT"
echo "SUCCESSFUL OPERATIONS: $SUCCESS"
echo "FAILED OPERATIONS: $FAILED"
echo "SKIPPED OPERATIONS: $SKIPPED"
echo "DRY_RUN: $DRY_RUN"
echo "LOG: $LOG"
echo "=================================================="
