#!/bin/bash
CYAN='\033[0;36m'
GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'
CRED_FILE="/root/.backup_ftp.cred"
LOG_DIR="/home/iolog/cluster_bck_log"
KEEP_DAYS=35

echo -e "${CYAN}[$(date)] operation started${NC}"

# ---------- Credentials ----------
if [ ! -f "$CRED_FILE" ]; then
    echo "ERROR: credential file not found: $CRED_FILE" >&2
    exit 1
fi
if [ "$(stat -c %a "$CRED_FILE")" != "600" ]; then
    echo "ERROR: $CRED_FILE must have permission 600" >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$CRED_FILE"
if [ -z "${FTP_HOST:-}" ] || [ -z "${FTP_USER:-}" ] || [ -z "${FTP_PASS:-}" ]; then
    echo "ERROR: FTP_HOST / FTP_USER / FTP_PASS missing in $CRED_FILE" >&2
    exit 1
fi

current_host=$(hostname -s)
WORKDIR=$(mktemp -d) || exit 1
trap 'rm -rf "$WORKDIR"' EXIT

BODY="$WORKDIR/body.txt"
FINAL="$WORKDIR/backuplist.txt"
: > "$BODY"

# ---------- DirectAdmin ----------
ls -lha --time-style=long-iso /home/*/weekly*/*.tar* 2>/dev/null | while read -r perms links owner group size date time path; do
    [ -z "$path" ] && continue
    filename=$(basename "$path")
    name_no_ext=${filename%%.tar*}
    username=$(echo "$name_no_ext" | awk -F'.' '{print $NF}')
    owner_server=$(echo "$path" | awk -F'/' '{print $3}')
    echo "$username | $current_host | $owner_server | $size | $date $time | DirectAdmin | $path" >> "$BODY"
done

# ---------- cPanel ----------
ls -lha --time-style=long-iso /home/*/weekly*/*/cpmove-*.tar* 2>/dev/null | while read -r perms links owner group size date time path; do
    [ -z "$path" ] && continue
    filename=$(basename "$path")
    name_no_ext=${filename%%.tar*}
    username=${name_no_ext#cpmove-}
    owner_server=$(echo "$path" | awk -F'/' '{print $3}')
    echo "$username | $current_host | $owner_server | $size | $date $time | CPanel | $path" >> "$BODY"
done

# ---------- Plesk ----------
ls -lha --time-style=long-iso /home/*/weekly*/*.zip 2>/dev/null | while read -r perms links owner group size date time path; do
    [ -z "$path" ] && continue
    filename=$(basename "$path")
    username=${filename%%.zip*}
    owner_server=$(echo "$path" | awk -F'/' '{print $3}')
    echo "$username | $current_host | $owner_server | $size | $date $time | Plesk | $path" >> "$BODY"
done

ENTRIES=$(wc -l < "$BODY")

# Safety: never replace a good list with an empty one (e.g. disk not mounted)
if [ "$ENTRIES" -eq 0 ]; then
    echo "ERROR: no backups found, aborting upload to keep the previous list" >&2
    exit 1
fi

# ---------- Latest cluster user log per server ----------
LATEST_LOGS=$(ls -t "$LOG_DIR"/cluster_user_sizes-*.log 2>/dev/null | awk '
{
    filepath = $0
    n = split(filepath, a, "/")
    filename = a[n]
    tmp = filename
    sub(/^cluster_user_sizes-/, "", tmp)
    sub(/-[0-9]{4}-[a-zA-Z]{3}-[0-9]{2}\.log$/, "", tmp)
    if (tmp != "" && !seen[tmp]++) print filepath "|" tmp
}')

LFTP_CMDS="$WORKDIR/lftp.cmds"
chmod 600 "$WORKDIR"
USERS_META=""
UPLOAD_CMDS=""

if [ -n "$LATEST_LOGS" ]; then
    while IFS='|' read -r filepath server_name; do
        [ -z "$server_name" ] && continue
        fname=$(basename "$filepath")

        # real date of the log, taken from its own name (e.g. 2026-Oct-14)
        raw_date=$(echo "$fname" | grep -oE '[0-9]{4}-[a-zA-Z]{3}-[0-9]{2}\.log$' | sed 's/\.log$//')
        log_date=""
        date_src="name"
        if [ -n "$raw_date" ]; then
            log_date=$(date -d "${raw_date:9:2} ${raw_date:5:3} ${raw_date:0:4}" +%F 2>/dev/null)
        fi
        if [ -z "$log_date" ]; then
            log_date=$(date -r "$filepath" +%F)
            date_src="mtime"
        fi

        USERS_META+="#USERS | $server_name | log_date=$log_date | src=$date_src"$'\n'

        dated="${server_name}_users_${log_date}.txt"
        stable="${server_name}_users.txt"
        # dated copy (idempotent: a stale log keeps overwriting the same dated name)
        UPLOAD_CMDS+="put \"$filepath\" -o \".$dated.tmp\""$'\n'
        UPLOAD_CMDS+="rm -f \"$dated\""$'\n'
        UPLOAD_CMDS+="mv \".$dated.tmp\" \"$dated\""$'\n'
        # stable copy for the current panel
        UPLOAD_CMDS+="put \"$filepath\" -o \".$stable.tmp\""$'\n'
        UPLOAD_CMDS+="rm -f \"$stable\""$'\n'
        UPLOAD_CMDS+="mv \".$stable.tmp\" \"$stable\""$'\n'
    done <<< "$LATEST_LOGS"
fi

# ---------- Final backuplist with metadata header ----------
{
    echo "#META | generated_at=$(date '+%Y-%m-%d %H:%M:%S') | host=$current_host | entries=$ENTRIES"
    [ -n "$USERS_META" ] && printf '%s' "$USERS_META"
    cat "$BODY"
} > "$FINAL"

# ---------- Remove dated user files older than KEEP_DAYS ----------
LFTP_BASE="set net:max-retries 2
set net:timeout 20
open -u \"$FTP_USER\",\"$FTP_PASS\" \"$FTP_HOST\""

echo "Checking old dated files on FTP..."
cat > "$LFTP_CMDS" <<EOF
$LFTP_BASE
set cmd:fail-exit no
mkdir "$current_host" 2>/dev/null
set cmd:fail-exit yes
cd "$current_host"
cls -1
quit
EOF
REMOTE_LIST=$(lftp -f "$LFTP_CMDS" 2>/dev/null)

CUTOFF=$(date -d "$KEEP_DAYS days ago" +%F)
PRUNE_CMDS=""
while read -r rname; do
    [[ "$rname" =~ _users_([0-9]{4}-[0-9]{2}-[0-9]{2})\.txt$ ]] || continue
    if [[ "${BASH_REMATCH[1]}" < "$CUTOFF" ]]; then
        PRUNE_CMDS+="rm -f \"$rname\""$'\n'
    fi
done <<< "$REMOTE_LIST"

# ---------- Upload (temp name -> rename) ----------
echo "Uploading list and logs to FTP..."
cat > "$LFTP_CMDS" <<EOF
$LFTP_BASE
set cmd:fail-exit no  2>/dev/null
mkdir "$current_host"
set cmd:fail-exit yes
cd "$current_host"
put "$FINAL" -o ".backuplist.txt.tmp"
rm -f "backuplist.txt"
mv ".backuplist.txt.tmp" "backuplist.txt"
$UPLOAD_CMDS
$PRUNE_CMDS
quit
EOF

if lftp -f "$LFTP_CMDS"; then
    echo -e "${GREEN}Done! Uploaded to FTP directory: $current_host/${NC}"
else
    echo -e "${RED}ERROR: FTP upload failed${NC}" >&2
    exit 1
fi
echo -e "${CYAN}========= END OF SCRIPT =========${NC}"
