#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/common.sh"
source "$SCRIPT_DIR/../lib/ssh.sh"
source "$SCRIPT_DIR/../lib/ssh-activation.sh"

require_root

# No service or socket changes before the root access preflight.
ssh_check_root_access
SSH_PORTS="$(ssh_configured_ports)"
SSH_ENDPOINTS="$(ssh_configured_endpoints)"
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

if ! ssh_activation_prepare; then
    error "Cannot establish safe SSH recovery. No SSH unit was stopped."
    exit 1
fi

# shellcheck disable=SC2329 # Called by the traps below.
ssh_activation_failed() {
    trap - EXIT HUP INT TERM
    if ! ssh_activation_recover; then
        error "CRITICAL: SSH recovery failed. Keep this session open and use console access."
    fi
    exit 1
}
trap ssh_activation_failed EXIT HUP INT TERM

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
        ssh_ports_listening "$SSH_PORTS" &&
        ssh_activation_endpoints_ready "$SSH_ENDPOINTS"; then
        success "SSH is active on all configured ports with a boot entrypoint enabled"
        info "Keep this session open. Test a fresh root key connection before reboot."
        trap - EXIT HUP INT TERM
        ssh_activation_discard
        exit 0
    fi
    sleep 0.5
done
error "SSH did not become ready on all configured ports"
exit 1
