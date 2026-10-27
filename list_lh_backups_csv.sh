#!/bin/bash
set -euo pipefail

HOSTNAME=$(hostname -s)
OUTFILE="/var/www/html/${HOSTNAME}_lh_backups_$(date +%F).csv"

echo "date,time,size_gb,path" > "$OUTFILE"

find /home/lh*/weekly* -type f \( -name "*.tar.gz" -o -name "*.tar.zst" \) \
    -printf "%T@|%p|%s\n" 2>/dev/null \
| sort -nr \
| while IFS="|" read -r epoch path size; do
    date=$(date -d @"$epoch" +"%Y-%m-%d")
    time=$(date -d @"$epoch" +"%H:%M:%S")
    size_gb=$(awk -v s="$size" 'BEGIN { printf "%.2f", s/1024/1024/1024 }')
    safe_path=$(echo "$path" | sed 's/,/\\,/g')
    echo "$date,$time,$size_gb,$safe_path"
done >> "$OUTFILE"

echo "CSV saved to $OUTFILE"