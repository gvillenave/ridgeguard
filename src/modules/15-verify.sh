#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/common.sh"
source "$SCRIPT_DIR/../lib/ssh.sh"

require_root
DOCKER_UID="$(id -u "$DOCKER_USER" 2>/dev/null || echo "")"
PASS="${GREEN}✓${RESET}"
FAIL="${RED}✗${RESET}"
failures=0

fail() {
    echo -e "  $FAIL $*"
    failures=$((failures + 1))
}

ufw_allows_port() {
    awk -v port="$1/tcp" '
        $1 == port && (($2 == "ALLOW" && $3 != "OUT") ||
            ($2 == "(v6)" && $3 == "ALLOW" && $4 != "OUT")) { allowed = 1 }
        END { exit !allowed }
    ' <<< "$UFW_STATUS"
}

echo ""
echo -e "${BOLD}========================================${RESET}"
echo -e "${BOLD}  Verification Report${RESET}"
echo -e "${BOLD}========================================${RESET}"
echo ""

check_service() {
    local name="$1" service="$2"
    if systemctl is-active --quiet "$service" 2>/dev/null; then
        echo -e "  $PASS $name"
    else
        fail "$name (not running)"
    fi
}

# SSH
ssh_entrypoint_ok=0
for unit in ssh.socket sshd.socket ssh.service sshd.service; do
    if systemctl is-active --quiet "$unit" 2>/dev/null &&
       systemctl is-enabled --quiet "$unit" 2>/dev/null; then
        ssh_entrypoint_ok=1
    fi
done
if [[ "$ssh_entrypoint_ok" == 1 ]]; then
    echo -e "  $PASS SSH boot entrypoint active and enabled"
else
    fail "SSH boot entrypoint must be active and enabled"
fi

if SSH_PORTS="$(ssh_configured_ports)" && [[ -n "$SSH_PORTS" ]]; then
    if LISTENERS="$(ss -H -ltn 2>/dev/null)"; then
        while IFS= read -r port; do
            if awk -v port="$port" '
                { address = $4; sub(/^.*:/, "", address); if (address == port) found = 1 }
                END { exit !found }
            ' <<< "$LISTENERS"; then
                echo -e "  $PASS SSH listener on port $port"
            else
                fail "SSH listener missing on configured port $port"
            fi
        done <<< "$SSH_PORTS"
    else
        fail "Cannot inspect SSH listeners"
    fi
else
    SSH_PORTS=""
    fail "Cannot determine configured SSH ports"
fi

if ssh_check_root_access; then
    echo -e "  $PASS Root SSH keys and account restrictions checked (login not tested)"
else
    fail "Root SSH keys or account restrictions prevent access"
fi

# SSH hardening
SSH_CLIENT_ADDR="${SSH_CONNECTION:-127.0.0.1}"
SSH_CLIENT_ADDR="${SSH_CLIENT_ADDR%% *}"
SSH_EFFECTIVE="$(sshd -T -C "user=root,host=localhost,addr=${SSH_CLIENT_ADDR:-127.0.0.1}" 2>/dev/null || true)"
if grep -qx 'passwordauthentication no' <<< "$SSH_EFFECTIVE" && \
   grep -qx 'kbdinteractiveauthentication no' <<< "$SSH_EFFECTIVE" && \
   grep -qx 'pubkeyauthentication yes' <<< "$SSH_EFFECTIVE" && \
   grep -qx 'usepam yes' <<< "$SSH_EFFECTIVE" && \
   grep -qxE 'permitrootlogin (prohibit-password|without-password)' <<< "$SSH_EFFECTIVE"; then
    echo -e "  $PASS SSH key-only root policy with PAM"
else
    fail "SSH key-only root policy with PAM is not effective"
fi

# UFW
UFW_STATUS="$(ufw status 2>/dev/null || true)"
if grep -qx "Status: active" <<< "$UFW_STATUS"; then
    echo -e "  $PASS UFW active"
else
    fail "UFW not active"
fi

# UFW ports
REQUIRED_PORTS=""
if ! REQUIRED_PORTS="$(ssh_required_ports)" || [[ -z "$REQUIRED_PORTS" ]]; then
    fail "Cannot determine required SSH firewall ports"
fi
while IFS= read -r port; do
    [[ -n "$port" ]] || continue
    if ufw_allows_port "$port"; then
        echo -e "  $PASS UFW port $port allowed"
    else
        fail "UFW port $port not allowed"
    fi
done < <(printf '%s\n' "$REQUIRED_PORTS" 80 443 | sort -nu)

# UFW Docker rules
if grep -q "BEGIN UFW AND DOCKER" /etc/ufw/after.rules 2>/dev/null; then
    echo -e "  $PASS UFW Docker rules"
else
    fail "UFW Docker rules missing"
fi

# Fail2ban
check_service "Fail2ban" "fail2ban"

if fail2ban-client status sshd &>/dev/null; then
    echo -e "  $PASS Fail2ban SSH jail"
else
    fail "Fail2ban SSH jail not active"
fi

# Sysctl hardening
if [[ -f /etc/sysctl.d/99-server-hardening.conf ]]; then
    echo -e "  $PASS Sysctl hardening"
else
    fail "Sysctl hardening missing"
fi

# Unattended upgrades
if dpkg -l unattended-upgrades &>/dev/null 2>&1; then
    echo -e "  $PASS Unattended upgrades"
else
    fail "Unattended upgrades not installed"
fi

# Auditd
check_service "Auditd" "auditd"

# Docker user
if id "$DOCKER_USER" &>/dev/null; then
    echo -e "  $PASS Docker user exists"
    if groups "$DOCKER_USER" | grep -q sudo; then
        echo -e "  $PASS Docker user has sudo"
    else
        fail "Docker user lacks sudo"
    fi
else
    fail "Docker user not found"
fi

# Lazydocker (optional)
if [[ "${INSTALL_LAZYDOCKER:-0}" == "1" ]]; then
    if command -v lazydocker &>/dev/null; then
        lzd_ver=$(lazydocker --version 2>/dev/null | grep -oP 'Version:\s*\K[\d.]+' || echo "unknown")
        echo -e "  $PASS Lazydocker installed ($lzd_ver)"
    else
        fail "Lazydocker not installed"
    fi
else
    echo -e "  ${YELLOW}–${RESET} Lazydocker (skipped)"
fi

# Coolify preparation (optional)
if [[ "${COOLIFY_PREP:-0}" == "1" ]]; then
    for port in 8000 6001 6002; do
        if ufw_allows_port "$port"; then
            echo -e "  $PASS UFW port $port allowed (Coolify)"
        else
            fail "UFW port $port not open (Coolify)"
        fi
    done
    if grep -qxE 'permitrootlogin (prohibit-password|without-password)' <<< "$SSH_EFFECTIVE" && \
       grep -qx 'pubkeyauthentication yes' <<< "$SSH_EFFECTIVE" && \
        ssh_check_root_access; then
        echo -e "  $PASS Root SSH key configuration (Coolify; login not tested)"
    else
        fail "Root SSH key configuration incomplete (Coolify)"
    fi
fi

# Dokploy (optional)
if [[ "${INSTALL_DOKPLOY:-0}" == "1" ]]; then
    if docker service ls 2>/dev/null | grep -q dokploy; then
        echo -e "  $PASS Dokploy service running"
    else
        fail "Dokploy service not found"
    fi
    if ufw_allows_port 3000; then
        echo -e "  $PASS UFW port 3000 allowed (Dokploy)"
    else
        fail "UFW port 3000 not open (Dokploy)"
    fi
else
    echo -e "  ${YELLOW}–${RESET} Dokploy (skipped)"
fi

# Docker
case "${DOCKER_MODE:-rootful}" in
    rootful)
        check_service "Docker daemon" "docker"
        if docker run --rm hello-world &>/dev/null; then
            echo -e "  $PASS Docker rootful (hello-world passed)"
        else
            fail "Docker rootful (hello-world failed)"
        fi
        ;;
    rootless)
        if [[ -n "$DOCKER_UID" ]]; then
            info "Running Docker hello-world test..."
            if sudo -u "$DOCKER_USER" \
                XDG_RUNTIME_DIR="/run/user/$DOCKER_UID" \
                DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$DOCKER_UID/bus" \
                docker run --rm hello-world &>/dev/null; then
                echo -e "  $PASS Docker rootless (hello-world passed)"
            else
                fail "Docker rootless (hello-world failed)"
            fi
        else
            fail "Docker rootless (user not found)"
        fi
        ;;
    *)
        echo -e "  ${YELLOW}–${RESET} Docker (skipped)"
        ;;
esac

echo ""
echo -e "${BOLD}========================================${RESET}"

# Show server IP
SERVER_IP="$(curl -s --max-time 5 ifconfig.me 2>/dev/null || echo "unknown")"
echo -e "  Server IP: ${BOLD}$SERVER_IP${RESET}"
while IFS= read -r port; do
    [[ -n "$port" ]] || continue
    ssh_port_option=""
    [[ "$port" == 22 ]] || ssh_port_option="-p $port "
    echo -e "  SSH:       ${BOLD}ssh ${ssh_port_option}root@$SERVER_IP${RESET}"
    echo -e "  SSH:       ${BOLD}ssh ${ssh_port_option}$DOCKER_USER@$SERVER_IP${RESET}"
done <<< "$SSH_PORTS"
if [[ "${INSTALL_DOKPLOY:-0}" == "1" ]]; then
    echo -e "  Dokploy:   ${BOLD}http://$SERVER_IP:3000${RESET}"
fi
if [[ "${COOLIFY_PREP:-0}" == "1" ]]; then
    echo -e "  Coolify:   install it now, then open ${BOLD}http://$SERVER_IP:8000${RESET}"
fi

echo -e "${BOLD}========================================${RESET}"
echo ""
if (( failures > 0 )); then
    error "Verification failed: $failures check(s)"
    exit 1
fi
success "All requested verification checks passed"
