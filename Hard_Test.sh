#!/usr/bin/env bash
# Comprehensive Disk & RAID Health Report
# Version: 6.1

set -euo pipefail

echo "================ Disk & RAID Health Report ================"
echo "Date: $(date)"
echo

# Detect server type
if command -v ssacli &>/dev/null && ssacli ctrl all show status &>/dev/null; then
    SERVER_TYPE="HP Smart Array Server"
    HP_RAID=1
else
    SERVER_TYPE="$(dmidecode -s system-manufacturer 2>/dev/null || echo 'Generic/Asus Server')"
    HP_RAID=0
fi
echo "Server Type: $SERVER_TYPE"
echo

# OS disk
OS_DISK=$(df / | tail -1 | awk '{print $1}')
OS_PART=$(df / | tail -1 | awk '{print $6}')
OS_DEV=$(lsblk -no PKNAME $OS_DISK 2>/dev/null || echo $OS_DISK)
echo "System OS is installed on: $OS_DISK ($OS_DEV) mounted on $OS_PART"
echo

# RAID configuration
declare -A RAID_MAP
if [[ $HP_RAID -eq 1 ]]; then
    echo "HP RAID Configuration:"
    ssacli ctrl all show config | awk 'BEGIN{RS=""} /logicaldrive/ {print $0 "\n----------------"}'
    for drive in $(ssacli ctrl slot=0 pd all show detail | grep -oP 'physicaldrive \K\S+'); do
        RAID_MAP[$drive]="Hardware RAID"
    done
elif cat /proc/mdstat | grep -q md; then
    echo "Software RAID detected (mdadm):"
    cat /proc/mdstat
    echo
    for md in /dev/md*; do
        [[ -b $md ]] || continue
        echo "Details for $md:"
        mdadm --detail $md
        echo "----------------"
        for d in $(mdadm --detail $md | awk '/\/dev\// {print $7}'); do
            RAID_MAP[$d]="Software RAID"
        done
    done
else
    echo "No RAID detected (Hardware or Software)"
fi
echo

# Function to show disk info
disk_info() {
    local disk=$1
    [[ -b $disk ]] || return
    TYPE=$(cat /sys/block/$(basename $disk)/queue/rotational 2>/dev/null || echo 1)
    [[ $TYPE -eq 1 ]] && TYPE="HDD" || TYPE="SSD/NVMe"
    SIZE=$(lsblk -no SIZE $disk)
    RAID_STATUS=${RAID_MAP[$disk]:-Standalone}
    echo "----------------"
    echo "Drive: $disk"
    echo "Type: $TYPE"
    echo "Size: $SIZE"
    echo "RAID: $RAID_STATUS"
    if command -v smartctl &>/dev/null && [[ $HP_RAID -eq 0 ]]; then
        smartctl -a $disk | grep -E "Device Model|SMART overall-health|Temperature_Celsius|Remaining_Lifetime_Perc|Power_On_Hours|Wear_Leveling_Count"
    fi
    echo
}

echo "Physical Drives Info and SMART Health:"
echo "----------------"
if [[ $HP_RAID -eq 1 ]]; then
    for drive in $(ssacli ctrl slot=0 pd all show detail | grep -oP 'physicaldrive \K\S+'); do
        echo "----------------"
        ssacli ctrl slot=0 pd $drive show detail | awk '
            /Model:/ {print $0}
            /Serial Number:/ {print $0}
            /Firmware Version:/ {print $0}
            /Capacity:/ {print $0}
            /Media Error Count:/ {print $0}
            /Predictive Failure Count:/ {print $0}
            /Temperature:/ {print $0}
            /Status:/ {print $0}'
        echo "RAID: Hardware RAID"
    done
else
    for disk in /dev/sd? /dev/nvme?n?; do
        [[ -b $disk ]] || continue
        disk_info $disk
    done
fi

# Software RAID sync
if [[ $HP_RAID -eq 0 && -f /proc/mdstat ]]; then
    echo "----------------"
    echo "RAID Sync Status:"
    cat /proc/mdstat
fi

# Partitions
echo "----------------"
echo "Disks & Partitions:"
for disk in /dev/sd? /dev/nvme?n?; do
    [[ -b $disk ]] || continue
    parted -s $disk print 2>/dev/null
done

echo "===================== End of Report ====================="
