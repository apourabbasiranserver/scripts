#!/usr/bin/env bash
# checks old backup file in DA servers weekly directories. by sh.rahimpour

files=$(find /home/lh*/weekly* \
    -type f \
    \( -name "*.tar.gz" -o -name "*.tar.zst" \) \
    -mtime +60 \
    -print)

[ -z "$files" ] && { echo "nothing found"; exit 0; }

echo "===== File Sizes With Age ====="

while IFS= read -r file; do
    size=$(du -sh "$file" | awk '{print $1}')
    mtime_epoch=$(stat -c %Y "$file")
    now_epoch=$(date +%s)
    diff_months=$(( (now_epoch - mtime_epoch) / 60 / 60 / 24 / 30 ))

    printf "%-8s %-3s months ago  %s\n" "$size" "$diff_months" "$file"
done <<< "$files"

total=$(du -sch $files | grep total)
echo "$total"
echo

echo "===== Count per Home Folder ====="
echo "$files" | awk -F'/' '{print $3}' | sed 's/^lh//' | sort | uniq -c | while read count id; do
    echo "lh$id    $count"
done