#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/common.sh"
source "$SCRIPT_DIR/../lib/ssh.sh"
source "$SCRIPT_DIR/../lib/firewall.sh"

require_root

info "Setting up UFW firewall..."

# Resolve every SSH port before any firewall change.
if ! SSH_PORTS="$(ssh_required_ports)" || [[ -z "$SSH_PORTS" ]]; then
    error "Cannot determine required SSH ports; leaving UFW unchanged"
    exit 1
fi

if ! ssh_check_root_access; then
    error "Cannot verify root SSH access; leaving UFW unchanged"
    exit 1
fi

# Install ufw if not present
if ! command_exists ufw; then
    apt_install ufw
fi

ufw_check_ssh_conflicts "$SSH_PORTS" || exit 1

# Allow all configured, current-session, and socket ports before default deny.
while IFS= read -r port; do
    info "Allowing port ${port}/tcp (SSH)..."
    ufw allow "${port}/tcp"
done <<< "$SSH_PORTS"

info "Allowing port 80/tcp (HTTP)..."
ufw allow 80/tcp

info "Allowing port 443/tcp (HTTPS)..."
ufw allow 443/tcp

# Coolify serves its dashboard on 8000 and its realtime/terminal services on
# 6001 and 6002 until a domain is set up. Close them again afterwards:
#   ufw delete allow 8000/tcp (and 6001, 6002)
if [[ "${COOLIFY_PREP:-0}" == "1" ]]; then
    for port in 8000 6001 6002; do
        info "Allowing port ${port}/tcp (Coolify)..."
        ufw allow "${port}/tcp"
    done
fi

info "Setting default policies..."
ufw default deny incoming
ufw default allow outgoing

# Enable UFW (--force skips interactive confirmation)
info "Enabling UFW..."
ufw --force enable

success "UFW enabled with all required SSH ports, HTTP, and HTTPS allowed"
ufw status verbose
