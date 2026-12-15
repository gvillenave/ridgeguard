#!/usr/bin/env bash
# Run only in the disposable systemd test container.
set -euo pipefail

mode="$1"
port="$2"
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
if [[ "$mode" == socket ]]; then
    systemctl enable --now ssh.socket
else
    # Deliberately leave the service disabled to test boot-persistence repair.
    systemctl start ssh.service
fi
if [[ "$mode" == socket ]]; then
    # An explicit ListenAddress port overrides the otherwise unused Port 22.
    printf 'Port 22\nListenAddress 0.0.0.0:%s\nInclude /etc/ssh/sshd_config.d/*.conf\n' \
        "$port" > /etc/ssh/sshd_config
else
    printf 'Port %s\nInclude /etc/ssh/sshd_config.d/*.conf\n' "$port" > /etc/ssh/sshd_config
fi

cd /opt/ridgeguard
bash modules/02-ssh-key-setup.sh
bash modules/03-ssh-hardening.sh
bash modules/04-ufw-setup.sh
bash modules/06-fail2ban.sh
bash modules/10-ssh-restart.sh
bash modules/11-docker-user.sh
source lib/common.sh
source lib/ssh.sh
ssh_check_root_access
ufw status | grep -E "^${port}/tcp[[:space:]]+ALLOW"
fail2ban-client status sshd
