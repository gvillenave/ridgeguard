#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/common.sh"
source "$SCRIPT_DIR/../lib/ssh.sh"

require_root

# No service or socket changes before the root access preflight.
ssh_check_root_access
SSH_PORTS="$(ssh_configured_ports)"
ssh_required_ports >/dev/null
if ssh_unit_installed ssh.service; then
    SSH_SERVICE="ssh.service"
elif ssh_unit_installed sshd.service; then
    SSH_SERVICE="sshd.service"
else
    error "Could not find SSH service"
    exit 1
fi

SOCKET_MODE=0
if ssh_unit_installed ssh.socket &&
   { systemctl is-active --quiet ssh.socket || systemctl is-enabled --quiet ssh.socket; }; then
    SOCKET_MODE=1
fi

info "Applying SSH configuration..."
# daemon-reload reruns sshd-socket-generator on Ubuntu.
systemctl daemon-reload
if [[ "$SOCKET_MODE" == 1 ]]; then
    systemctl enable ssh.socket
    # The old daemon must release inherited descriptors before socket rebind.
    systemctl stop ssh.socket
    systemctl stop "$SSH_SERVICE"
    systemctl restart ssh.socket
    systemctl start "$SSH_SERVICE"
    systemctl is-enabled --quiet ssh.socket
else
    systemctl enable "$SSH_SERVICE"
    systemctl restart "$SSH_SERVICE"
    systemctl is-enabled --quiet "$SSH_SERVICE"
fi

for ((attempt=0; attempt<20; attempt++)); do
    if systemctl is-active --quiet "$SSH_SERVICE" &&
       { [[ "$SOCKET_MODE" == 0 ]] || systemctl is-active --quiet ssh.socket; } &&
       ssh_ports_listening "$SSH_PORTS"; then
        success "SSH is active on all configured ports with a boot entrypoint enabled"
        info "Keep this session open. Test a fresh root key connection before reboot."
        exit 0
    fi
    sleep 0.5
done
error "SSH did not become ready on all configured ports"
exit 1
