#!/usr/bin/env bash
# ==========================================
# Backup each MySQL user separately + full settings (No Downtime)
# TechSupp, sh.rahimpour
# ==========================================

BACKUP_DIR="/root/mysql_backups_users_$(date +%F_%H-%M)"
mkdir -p "$BACKUP_DIR"

# List all database users 
MYSQL_USERS=$(mysql -N -B -e "SELECT User, Host FROM mysql.user WHERE User NOT IN ('mysql.infoschema','mysql.session','mysql.sys');")

echo "=== Found users ==="
echo "$MYSQL_USERS"

# backup each database 
while read -r USER HOST; do
    FILENAME="$BACKUP_DIR/${USER}@${HOST}.sql.gz"
    echo "Backing up user: $USER@$HOST → $FILENAME"
    mysqldump mysql user db --where="User='$USER' AND Host='$HOST'" | gzip > "$FILENAME"
done <<< "$MYSQL_USERS"

# backup all in one
echo "=== Backing up MySQL users and privileges (compressed) ==="
mysqldump mysql user db | gzip > "$BACKUP_DIR/mysql_users_db.sql.gz"

# backup configs
echo "=== Backing up MySQL configuration files ==="
cp -a /etc/my.cnf "$BACKUP_DIR/my.cnf"
[ -d /etc/my.cnf.d ] && cp -a /etc/my.cnf.d "$BACKUP_DIR/my.cnf.d"

echo "=== cPanel MySQL config (optional, if exists) ==="
[ -d /var/cpanel/conf/mysql ] && cp -a /var/cpanel/conf/mysql "$BACKUP_DIR/cpanel_mysql_conf"

# show backup size
echo "=== Verifying backup size ==="
du -sh "$BACKUP_DIR"/*

echo "✅ Online backup completed successfully."
echo "📁 Backup path: $BACKUP_DIR"
