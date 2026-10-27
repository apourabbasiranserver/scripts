#!/bin/bash
# Script to comment out '-session     optional      pam_systemd.so' in /etc/pam.d/*

for file in $(grep -lir "pam_systemd.so" /etc/pam.d/); do
    if grep -q "^-session[[:space:]]\+optional[[:space:]]\+pam_systemd.so" "$file"; then
        echo "Updating: $file"
        sed -i 's/^-session[[:space:]]\+optional[[:space:]]\+pam_systemd.so/#&/' "$file"
    fi
done