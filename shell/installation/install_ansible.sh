#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# ---------- Configuration ----------
ANSIBLE_USER="ansible-tech"
SEMAPHORE_IP="45.159.115.45"
SSH_PUBLIC_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBmBZm5GFcwPOX0OCug5qOnaHa82uvdBebN0uPwyhNkK ansible-tech"

DISABLE_SECCHECK="yes"

BACKUP_DIR="/root/semaphore-setup-backup-$(date +%Y%m%d-%H%M%S)-$$"
SSH_CONFIG="/etc/ssh/sshd_config"
SSH_CHANGED=0
# -----------------------------------

log() {
    printf '\n[INFO] %s\n' "$*"
}

die() {
    printf '\n[ERROR] %s\n' "$*" >&2
    exit 1
}

[[ "$EUID" -eq 0 ]] || die "Run this script as root."

mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"

trap 'printf "\n[ERROR] Failed at line %s. Backups: %s\n" "$LINENO" "$BACKUP_DIR" >&2' ERR

backup() {
    local file="$1"
    if [[ -e "$file" || -L "$file" ]]; then
        cp -a --parents -- "$file" "$BACKUP_DIR/"
    fi
}

append_unique() {
    local file="$1"
    local line="$2"

    touch "$file"

    if ! grep -Fqx -- "$line" "$file"; then
        # A leading newline also handles files without a final newline.
        printf '\n%s\n' "$line" >> "$file"
    fi
}

# Identify the operating system.
[[ -r /etc/os-release ]] || die "/etc/os-release not found."
. /etc/os-release

case "${ID:-}" in
    ubuntu)
        ADMIN_GROUP="sudo"
        ;;
    almalinux|cloudlinux)
        ADMIN_GROUP="wheel"
        ;;
    *)
        die "Supported systems: Ubuntu, AlmaLinux, CloudLinux. Detected: ${ID:-unknown}"
        ;;
esac

log "Detected OS: ${PRETTY_NAME:-$ID}"

# Install sudo only if needed.
if ! command -v sudo >/dev/null 2>&1 ||
   ! command -v visudo >/dev/null 2>&1; then
    log "Installing sudo..."

    if command -v apt-get >/dev/null 2>&1; then
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y sudo
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y sudo
    elif command -v yum >/dev/null 2>&1; then
        yum install -y sudo
    else
        die "No supported package manager found."
    fi
fi

SSHD_BIN="$(command -v sshd || true)"
[[ -n "$SSHD_BIN" ]] || SSHD_BIN="/usr/sbin/sshd"
[[ -x "$SSHD_BIN" ]] || die "OpenSSH server is not installed."
[[ -f "$SSH_CONFIG" ]] || die "$SSH_CONFIG not found."

# Stop before making changes if existing SSH/sudo configuration is invalid.
"$SSHD_BIN" -t

# Detect the active SSH service.
SSH_SERVICE=""
for service in ssh.service sshd.service; do
    if systemctl is-active --quiet "$service"; then
        SSH_SERVICE="$service"
        break
    fi
done

[[ -n "$SSH_SERVICE" ]] || die "No active ssh/sshd systemd service found."

# Create or reuse the account.
log "Preparing user: $ANSIBLE_USER"

getent group "$ANSIBLE_USER" >/dev/null ||
    groupadd "$ANSIBLE_USER"

getent group "$ADMIN_GROUP" >/dev/null ||
    groupadd "$ADMIN_GROUP"

if ! id "$ANSIBLE_USER" >/dev/null 2>&1; then
    useradd -m -g "$ANSIBLE_USER" -s /bin/bash "$ANSIBLE_USER"
fi

[[ "$(id -u "$ANSIBLE_USER")" -ne 0 ]] ||
    die "Refusing to configure an account with UID 0."

usermod -aG "$ADMIN_GROUP" "$ANSIBLE_USER"

USER_HOME="$(getent passwd "$ANSIBLE_USER" | cut -d: -f6)"
[[ -n "$USER_HOME" && "$USER_HOME" != "/" ]] ||
    die "Invalid home directory for $ANSIBLE_USER."

PRIMARY_GROUP="$(id -gn "$ANSIBLE_USER")"
SSH_DIR="$USER_HOME/.ssh"
AUTHORIZED_KEYS="$SSH_DIR/authorized_keys"

# Avoid writing through unexpected symlinks.
[[ ! -L "$SSH_DIR" && ! -L "$AUTHORIZED_KEYS" ]] ||
    die "SSH directory or authorized_keys is a symlink; inspect it manually."

install -d -m 700 -o "$ANSIBLE_USER" -g "$PRIMARY_GROUP" "$SSH_DIR"

backup "$AUTHORIZED_KEYS"
append_unique "$AUTHORIZED_KEYS" "$SSH_PUBLIC_KEY"

chown "$ANSIBLE_USER:$PRIMARY_GROUP" "$AUTHORIZED_KEYS"
chmod 600 "$AUTHORIZED_KEYS"

# Passwordless sudo for Semaphore.
log "Configuring passwordless sudo..."

SUDO_FILE="/etc/sudoers.d/$ANSIBLE_USER"
SUDO_TEMP="$BACKUP_DIR/sudoers-candidate"

install -d -m 750 /etc/sudoers.d
backup "$SUDO_FILE"

printf '%s ALL=(ALL) NOPASSWD: ALL\n' "$ANSIBLE_USER" > "$SUDO_TEMP"
chmod 440 "$SUDO_TEMP"

visudo -cf "$SUDO_TEMP"
install -o root -g root -m 440 "$SUDO_TEMP" "$SUDO_FILE"
visudo -cf "$SUDO_FILE"

# Preserve existing global AllowUsers entries and append this user.
# No AllowUsers directive is added when none exists.
update_allowusers() {
    local file="$1"
    local temp

    temp="$(mktemp "$BACKUP_DIR/sshd-candidate.XXXXXX")"

    awk -v user="$ANSIBLE_USER" '
        BEGIN { in_match = 0 }

        /^[[:space:]]*#/ {
            print
            next
        }

        tolower($1) == "match" {
            in_match = 1
        }

        !in_match && tolower($1) == "allowusers" {
            present = 0

            for (i = 2; i <= NF; i++) {
                if ($i ~ /^#/) break
                if ($i == user) present = 1
            }

            if (!present) {
                # Insert before any trailing comment.
                sub(/[[:space:]]*#.*/, "", $0)
                $0 = $0 " " user
            }
        }

        { print }
    ' "$file" > "$temp"

    if ! cmp -s "$file" "$temp"; then
        backup "$file"
        # Preserve the existing file ownership and mode.
        cat "$temp" > "$file"
        SSH_CHANGED=1
    fi
}

log "Checking SSH AllowUsers rules..."

update_allowusers "$SSH_CONFIG"

shopt -s nullglob
for file in /etc/ssh/sshd_config.d/*.conf; do
    [[ -f "$file" ]] && update_allowusers "$file"
done
shopt -u nullglob

if ! "$SSHD_BIN" -t; then
    die "SSH validation failed. SSH was NOT reloaded. Restore files from $BACKUP_DIR."
fi

# Legacy TCP Wrappers support, where applicable.
log "Adding the Semaphore IP without replacing existing allowlists..."

backup /etc/hosts.allow
append_unique /etc/hosts.allow "sshd: $SEMAPHORE_IP"

# CSF is optional.
if command -v csf >/dev/null 2>&1; then
    if [[ -f /etc/csf/csf.allow ]]; then
        backup /etc/csf/csf.allow
    fi

    # CSF handles adding the allow rule; do not overwrite csf.allow.
    csf -a "$SEMAPHORE_IP" "ansible_tech"
    if csf -r &>/dev/null; then
        echo "CSF restarted successfully"
    else
        echo "CSF restart failed with an error"
    fi
else
    log "CSF not installed; no CSF changes made."
fi

# Restore SELinux labels on AlmaLinux/CloudLinux if available.
if command -v restorecon >/dev/null 2>&1; then
    restorecon -RF "$SSH_DIR" "$SUDO_FILE"
fi

if [[ "$SSH_CHANGED" -eq 1 ]]; then
    log "Reloading $SSH_SERVICE..."
    systemctl reload "$SSH_SERVICE"
fi

# Disable SecCheck as requested.
if [[ "$DISABLE_SECCHECK" == "yes" ]]; then
    log "Disabling SecCheck..."

    if systemctl cat SecCheck.service >/dev/null 2>&1; then
        systemctl disable --now SecCheck.service
    fi

    if [[ -e /etc/SecCheck ]]; then
        if [[ ! -e /etc/SecCheck-old ]]; then
            mv /etc/SecCheck /etc/SecCheck-old
        else
            log "/etc/SecCheck-old already exists; keeping /etc/SecCheck unchanged."
        fi
    fi

    if command -v crontab >/dev/null 2>&1; then
        if crontab -l > "$BACKUP_DIR/root.crontab" \
            2> "$BACKUP_DIR/crontab.stderr"; then

            sed -E \
                -e '/^[[:space:]]*0[[:space:]]+\*\/12[[:space:]]+\*[[:space:]]+\*[[:space:]]+\*[[:space:]]+.*SecCheck_Installer\.sh/s/^/# disabled by semaphore setup: /' \
                -e '/^[[:space:]]*0[[:space:]]+\*\/9[[:space:]]+\*[[:space:]]+\*[[:space:]]+\*[[:space:]]+.*SecCheck\.service/s/^/# disabled by semaphore setup: /' \
                "$BACKUP_DIR/root.crontab" > "$BACKUP_DIR/root.crontab.updated"

            if ! cmp -s "$BACKUP_DIR/root.crontab" "$BACKUP_DIR/root.crontab.updated"; then
                crontab "$BACKUP_DIR/root.crontab.updated"
            fi
        else
            log "Could not read root crontab; no cron changes made."
            cat "$BACKUP_DIR/crontab.stderr" >&2
        fi
    fi
fi

log "Setup completed."
printf 'User: %s\nSemaphore IP: %s\nBackups: %s\n' \
    "$ANSIBLE_USER" "$SEMAPHORE_IP" "$BACKUP_DIR"

printf '\nTest SSH and sudo from the Semaphore host before closing this session.\n'
printf 'Custom Match/AllowGroups/DenyUsers rules and non-CSF firewalls may still restrict access.\n'
