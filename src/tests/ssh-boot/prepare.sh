#!/usr/bin/env bash
# Run only in the disposable systemd test container.
set -euo pipefail

mode="$1"
port="$2"
scenario="${3:-success}"
mkdir -p /root/.ssh /keys
chmod 700 /root/.ssh
ssh-keygen -q -t ed25519 -N '' -f /keys/id_ed25519
cp /keys/id_ed25519.pub /root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys
usermod -p '!' root

# Start with a listener on 22. Change the configured port while it is active.
# Socket mode must replace the stale listener, not only restart ssh.service.
systemctl stop ssh.service ssh.socket
systemctl disable ssh.service ssh.socket
if [[ "$mode" == socket || "$mode" == mixed ]]; then
    if [[ "$mode" == mixed ]]; then
        mkdir -p /etc/systemd/system/ssh.socket.d
        printf '[Socket]\nListenStream=\nListenStream=[::]:22\nBindIPv6Only=both\n' \
            > /etc/systemd/system/ssh.socket.d/90-dual-stack.conf
        systemctl daemon-reload
    fi
    systemctl enable --now ssh.socket
    # Keep inherited descriptors open across later generator reloads.
    systemctl start ssh.service
    if [[ "$mode" == mixed ]]; then
        systemctl disable ssh.socket
        systemctl enable ssh.service
        ss -H -ltnpe | grep ':22 ' | grep -q 'v6only:0'
    fi
else
    # Deliberately leave the service disabled to test boot-persistence repair.
    systemctl start ssh.service
    if [[ "$scenario" == collision ]]; then systemctl enable ssh.service; fi
fi
if [[ "$mode" == socket || "$mode" == mixed ]]; then
    # An explicit ListenAddress port overrides the otherwise unused Port 22.
    printf 'Port 22\nListenAddress 0.0.0.0:%s\nInclude /etc/ssh/sshd_config.d/*.conf\n' \
        "$port" > /etc/ssh/sshd_config
else
    printf 'Port %s\nInclude /etc/ssh/sshd_config.d/*.conf\n' "$port" > /etc/ssh/sshd_config
fi

cd /opt/ridgeguard
bash modules/02-ssh-key-setup.sh
bash modules/03-ssh-hardening.sh
# Model an existing server with its old SSH port allowed.
ufw allow 22/tcp
bash modules/04-ufw-setup.sh
bash modules/06-fail2ban.sh
if [[ "$scenario" == collision || "$scenario" == late-* ]]; then
    # Keep an unrelated process on the candidate port through the failed start.
    ufw allow 22/tcp
    systemd-run --unit=ridgeguard-collision /usr/bin/python3 -c \
        'import socket,time; s=socket.socket(); s.bind(("0.0.0.0",int(__import__("sys").argv[1]))); s.listen(); time.sleep(3600)' "$port"
    for ((attempt=0; attempt<50; attempt++)); do
        if ss -H -ltn | grep -q ":$port "; then break; fi
        sleep 0.1
    done
    ss -H -ltn | grep -q ":$port "
    before_service="$(systemctl is-enabled ssh.service || true)"
    before_socket="$(systemctl is-enabled ssh.socket || true)"
    before_service_active="$(systemctl is-active ssh.service || true)"
    before_socket_active="$(systemctl is-active ssh.socket || true)"
    if [[ "$scenario" == late-* ]]; then
        unit="ssh.${scenario#late-}"
        mkdir -p "/etc/systemd/system/$unit.d"
        if [[ "$unit" == ssh.socket ]]; then
            printf '[Socket]\nListenStream=\nListenStream=0.0.0.0:%s\n' "$port" \
                > "/etc/systemd/system/$unit.d/zzzzz-local.conf"
        else
            printf '[Service]\nExecStart=\nExecStart=/usr/sbin/sshd -D\n' \
                > "/etc/systemd/system/$unit.d/zzzzz-local.conf"
        fi
        # Deliberately omit daemon-reload: preflight must inspect pending files.
    fi
    if bash modules/10-ssh-restart.sh > /tmp/activation.log 2>&1; then
        cat /tmp/activation.log
        echo "FAIL: SSH activation accepted a port collision" >&2
        exit 1
    fi
    cat /tmp/activation.log
    if [[ "$scenario" == late-* ]]; then
        grep -q 'can be superseded' /tmp/activation.log
        if grep -q 'Applying SSH configuration' /tmp/activation.log; then
            echo "FAIL: activation changed SSH units despite a late override" >&2
            exit 1
        fi
        [[ ! -e /etc/ssh/ridgeguard-activation-recovery ]]
        ss -H -ltnp | grep ':22 ' | grep -q sshd
    else
        grep -q 'Prior SSH listeners restored' /tmp/activation.log
    fi
    [[ "$(systemctl is-enabled ssh.service || true)" == "$before_service" ]]
    [[ "$(systemctl is-enabled ssh.socket || true)" == "$before_socket" ]]
    [[ "$(systemctl is-active ssh.service || true)" == "$before_service_active" ]]
    [[ "$(systemctl is-active ssh.socket || true)" == "$before_socket_active" ]]
    systemctl is-active --quiet ridgeguard-collision.service
    ss -H -ltnp | grep ":$port " | grep -q python3
    exit 0
fi
bash modules/10-ssh-restart.sh
bash modules/11-docker-user.sh
source lib/common.sh
source lib/ssh.sh
ssh_check_root_access
ufw status | grep -E "^${port}/tcp[[:space:]]+ALLOW"
fail2ban-client status sshd
