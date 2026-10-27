#!/bin/bash
# ==============================================================================
# Script Name   : CP_removeUser.sh
# Logic         : Completely purges orphaned/broken cPanel accounts & DB records
# Author        : Ar.hosseini ( Dont change the owner ) 
# 
# ** WARNING **
# This script performs destructive force-deletion on specified accounts and databases. 
# Ensure you have targeted the correct username  
# before execution.
# ==============================================================================

if [ "$EUID" -ne 0 ]; then
  echo "[!] This script must be run as root."
  exit 1
fi

USERNAME=$1

if [ -z "$USERNAME" ]; then
    read -p "Enter the cPanel username to purge: " USERNAME
fi

if [ -z "$USERNAME" ]; then
    echo "[!] No username provided. Operation cancelled."
    exit 1
fi

echo "=================================================="
echo "Starting full purge for ghost/orphaned account: $USERNAME"
echo "=================================================="

echo "[+] Cleaning cPanel configuration files..."
sed -i "/^${USERNAME}:/d" /etc/trueuserowners
sed -i "/^${USERNAME}:/d" /etc/trueuserdomains

# Clean associated domain directly from /etc/userdomains without subshell expansion
sed -i "/:[[:space:]]*\({USERNAME}\)/d" /etc/userdomains

rm -f /var/cpanel/users/${USERNAME}
rm -f /var/cpanel/databases/${USERNAME}.*

echo "[+] Removing Linux user and home directory..."
userdel -f ${USERNAME} 2>/dev/null
rm -rf /home/${USERNAME}

echo "[+] Cleaning up associated database users..."
DB_USERS=`mysql -Bne "SELECT User FROM mysql.user WHERE User LIKE '${USERNAME}_%';" 2>/dev/null`

for DB_USER in $DB_USERS; do
    echo "  - Removing DB user: $DB_USER"
    mysql -e "DROP USER '$DB_USER'@'localhost';" 2>/dev/null
    mysql -e "DROP USER '$DB_USER'@'%';" 2>/dev/null
    mysql -e "DELETE FROM mysql.db WHERE User='$DB_USER';" 2>/dev/null
    mysql -e "DELETE FROM mysql.tables_priv WHERE User='$DB_USER';" 2>/dev/null
done
mysql -e "FLUSH PRIVILEGES;" 2>/dev/null

echo "[+] Updating cPanel/WHM userdomains cache..."
/usr/local/cpanel/scripts/updateuserdomains

echo "=================================================="
echo "[✓] Account $USERNAME has been successfully purged."
echo "=================================================="
