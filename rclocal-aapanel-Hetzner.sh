#!/bin/bash

AAPANEL_USER="adminpanel"   
TECH_dir="/var/log/TECH/"
TECH_LOG="/var/log/TECH/firstbootTECH.log"
EMAIL="coc.create.ticket@iranserver.com"


mkdir -p $TECH_dir

echo "===== FIRST BOOT START =====" >> $TECH_LOG

# 1. update system 
export DEBIAN_FRONTEND=noninteractive
apt update -y >> $TECH_LOG 2>&1
apt upgrade -y >> $TECH_LOG 2>&1

# 2. generate random password
ROOT_PASS=$(openssl rand -base64 12)
AAPANEL_PASS=$(openssl rand -base64 12)

# change root password
echo "root:$ROOT_PASS" | chpasswd

# IP Server
IP=$(curl -s https://api.ipify.org)

AAPANEL_URL=$(bt 14 | grep "aaPanel Internal Address" | awk -F'      ' '{print $2}')

# change password user aapanel
echo -n "$AAPANEL_USER" | bt 6 >> $TECH_LOG 2>&1
echo -n "$AAPANEL_PASS" | bt 5 >> $TECH_LOG 2>&1

# send email
mail -s "HZ_Server $IP password changes!" "$EMAIL" <<EOF
Server IP: $IP

ROOT USER:
username: root
password: $ROOT_PASS

AAPANEL:
URL: $AAPANEL_URL
username: $AAPANEL_USER
password: $AAPANEL_PASS

(Generated on first boot)
EOF

echo "Passwords sent to $EMAIL" >> $TECH_LOG

# rc.local permision 
chmod -x /etc/rc.local

echo "===== FIRST BOOT DONE =====" >> $TECH_LOG

# make sure these files are empty 
echo " " > /etc/postfix/sasl_passwd 
echo " " > /etc/postfix/sasl_passwd.db
echo " " > /etc/rc.local


