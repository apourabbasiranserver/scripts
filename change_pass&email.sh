#!/bin/bash

generate_password() {
    local first last middle pass
    local upper lower digit special filler

    upper=$(tr -dc 'A-Z' </dev/urandom | head -c 1)
    lower=$(tr -dc 'a-z' </dev/urandom | head -c 1)
    digit=$(tr -dc '0-9' </dev/urandom | head -c 1)
    special=$(tr -dc '!@#$%^&*()_+=' </dev/urandom | head -c 1)
    filler=$(tr -dc 'a-zA-Z0-9!@#$%^&*()_+=' </dev/urandom | head -c 12)

    middle=$(echo "$upper$lower$digit$special$filler" | fold -w1 | shuf | tr -d '\n' | head -c 16)
    first=$(tr -dc 'a-zA-Z' </dev/urandom | head -c 1)
    last=$(tr -dc 'a-zA-Z' </dev/urandom | head -c 1)

    pass="${first}${middle}${last}"
    echo "$pass"
}

ADMIN_PASS=$(generate_password)
ROOT_PASS=$(generate_password)
STAFF_PASS=$(generate_password)

EMAIL_BODY="New passwords:\n"

if [[ -d /usr/local/cpanel/ ]]; then
    echo "Changing password for user 'staff' (cPanel detected)..."
    echo "staff:${STAFF_PASS}" | chpasswd
    EMAIL_BODY+="\nStaff: ${STAFF_PASS}"

elif [[ -d /usr/local/directadmin ]]; then
    echo "Changing password for user 'admin' (DirectAdmin detected)..."
    echo "admin:${ADMIN_PASS}" | chpasswd
    EMAIL_BODY+="\nAdmin: ${ADMIN_PASS}"

else
    echo "No supported control panel found. Exiting."
    exit 0
fi

echo "root:${ROOT_PASS}" | chpasswd
EMAIL_BODY+="\nRoot: ${ROOT_PASS}"

HOSTNAME=$(hostname)
EMAIL_SUBJECT="[$HOSTNAME] New Passwords for Admin and Root"

# change email address here
echo -e "$EMAIL_BODY" | mail -s "$EMAIL_SUBJECT" email@mail.com

echo "Passwords changed and email sent."