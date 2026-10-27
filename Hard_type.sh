#!/bin/bash

host=$(hostname)
declare -A count=( ["NVMe SSD"]=0 ["SATA SSD"]=0 ["HDD"]=0 )
details=""

for d in /sys/block/*; do
  dev=$(basename "$d")
  [[ $dev =~ ^(loop|ram|dm|md) ]] && continue

  rota=$(cat "$d/queue/rotational" 2>/dev/null)

  if [[ $dev == nvme* ]]; then
    type="NVMe SSD"
  elif [[ $rota -eq 0 ]]; then
    type="SATA SSD"
  else
    type="HDD"
  fi

  count["$type"]=$(( ${count["$type"]} + 1 ))
  model=$(cat "/sys/block/$dev/device/model" 2>/dev/null || echo "Unknown")
  details+="${dev} → ${type} (${model})\n"
done

total=$(( ${count["NVMe SSD"]} + ${count["SATA SSD"]} + ${count["HDD"]} ))

echo -e "Physical disk details for ${host}:\n"
echo -e "$details"
echo "────────────────────────────────────────"
echo "${host} has ${total} physical disks: ${count["NVMe SSD"]} NVMe SSD, ${count["SATA SSD"]} SATA SSD, ${count["HDD"]} HDD"
