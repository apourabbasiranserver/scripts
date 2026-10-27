#!/bin/bash
set -euo pipefail

SEARCH_PATH="/home/lh*/weekly*"
HOSTNAME=$(hostname -s)
OUTFILE="/var/www/html/${HOSTNAME}_lh_backups_$(date +%F).json"

bytes_to_gb() {
    awk -v bytes="$1" 'BEGIN { printf "%.2f", bytes/1024/1024/1024 }'
}

mapfile -t lines < <(find $SEARCH_PATH -type f \( -name "*.tar.gz" -o -name "*.tar.zst" \) -printf "%T@|%s|%p\n" 2>/dev/null | sort -nr)

{
    echo "["
    total=${#lines[@]}
    for i in "${!lines[@]}"; do
        IFS="|" read -r epoch size path <<< "${lines[$i]}"
        date=$(date -d @"$epoch" +"%Y-%m-%d")
        time=$(date -d @"$epoch" +"%H:%M:%S")
        size_gb=$(bytes_to_gb "$size")
        comma=$( [[ $i -lt $((total - 1)) ]] && echo "," || echo "" )
        cat <<EOF
{
  "date": "$date",
  "time": "$time",
  "size_gb": $size_gb,
  "path": "$path"
}${comma}
EOF
    done
    echo "]"
} > "$OUTFILE"

echo "JSON saved to $OUTFILE"