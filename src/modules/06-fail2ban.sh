#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/common.sh"
source "$SCRIPT_DIR/../lib/ssh.sh"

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

info "Enabling and starting fail2ban..."
systemctl enable fail2ban
systemctl restart fail2ban

success "fail2ban enabled with SSH protection"
