#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/common.sh"
source "$SCRIPT_DIR/../lib/ssh.sh"
source "$SCRIPT_DIR/../lib/fail2ban.sh"

require_root

JAIL_LOCAL="/etc/fail2ban/jail.local"
SSH_JAIL="/etc/fail2ban/jail.d/99-ridgeguard-ssh.local"

info "Setting up fail2ban..."

if ! SSH_PORTS="$(ssh_required_ports)" || [[ -z "$SSH_PORTS" ]]; then
    error "Cannot determine required SSH ports; leaving fail2ban unchanged"
    exit 1
fi
SSH_PORT_LIST="${SSH_PORTS//$'\n'/,}"

# Install fail2ban
if ! command_exists fail2ban-client; then
    apt_install fail2ban
fi

WORK_DIR="$(mktemp -d)"
FILES=("$JAIL_LOCAL" "$SSH_JAIL")
EXISTED=()
WRITES_STARTED=0
COMMITTED=0
cleanup() {
    local status=$? index
    trap - EXIT
    if [[ "$WRITES_STARTED" == 1 && "$COMMITTED" == 0 ]]; then
        for index in "${!FILES[@]}"; do
            if [[ "${EXISTED[$index]}" == 1 ]]; then
                cp -p "$WORK_DIR/$index" "${FILES[$index]}" || status=1
            else
                rm -f "${FILES[$index]}" || status=1
            fi
        done
    fi
    for index in "${!FILES[@]}"; do rm -f "$WORK_DIR/$index"; done
    rm -f "$WORK_DIR/effective-config"
    rmdir "$WORK_DIR" || status=1
    exit "$status"
}
trap cleanup EXIT
for index in "${!FILES[@]}"; do
    file="${FILES[$index]}"
    EXISTED+=("0")
    if [[ -e "$file" || -L "$file" ]]; then
        [[ -f "$file" && ! -L "$file" ]] || {
            error "Unsafe fail2ban configuration path; no configuration changed"
            exit 1
        }
        cp -p "$file" "$WORK_DIR/$index"
        EXISTED[index]=1
    fi
done

WRITES_STARTED=1
# Create jail.local (never edit jail.conf — it gets overwritten on update)
if [[ -f "$JAIL_LOCAL" ]] && grep -q '\[sshd\]' "$JAIL_LOCAL" 2>/dev/null; then
    info "Keeping existing fail2ban jail.local settings"
else
    info "Creating $JAIL_LOCAL with SSH jail..."
    cat > "$JAIL_LOCAL" << 'EOF'
[DEFAULT]
bantime = 1h
findtime = 10m
# OpenSSH 10 throttles repeat offenders itself (PerSourcePenalties) after about
# three failures, so a higher value may never trigger.
maxretry = 3

[sshd]
enabled = true
# Key-only servers log failed attempts as "Connection closed by authenticating
# user ... [preauth]". Only aggressive mode matches those lines.
filter = sshd[mode=aggressive]
backend = systemd
# OpenSSH 9.8+ logs from sshd-session. Ubuntu's defaults-debian.conf only
# matches sshd, so list both.
journalmatch = _SYSTEMD_UNIT=ssh.service + _COMM=sshd + _COMM=sshd-session
EOF
fi

# Override ports even when an existing jail.local keeps its other settings.
mkdir -p "$(dirname "$SSH_JAIL")"
cat > "$SSH_JAIL" << EOF
[sshd]
port = $SSH_PORT_LIST
EOF

# Later .local files and explicit action parameters can override this file.
# Validate the complete resolved configuration before any service change.
if ! fail2ban-client -d > "$WORK_DIR/effective-config" ||
   ! fail2ban_check_ssh_ports "$SSH_PORT_LIST" "$WORK_DIR/effective-config"; then
    error "Cannot prove fail2ban TCP coverage for every SSH port; configuration restored and service unchanged"
    exit 1
fi

info "Enabling and starting fail2ban..."
systemctl enable fail2ban
systemctl restart fail2ban
COMMITTED=1

success "fail2ban enabled with SSH protection"
