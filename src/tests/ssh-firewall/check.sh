#!/usr/bin/env bash
# This fixture changes only the disposable container's firewall and keys.
# These globals are read by firewall.sh.
# shellcheck disable=SC2034
set -euo pipefail

cd /opt/ridgeguard
source lib/common.sh
source lib/ssh.sh
source lib/firewall.sh
mkdir -p /root/.ssh /probe
chmod 700 /root/.ssh
ssh-keygen -q -t ed25519 -N '' -f /probe/key
cp /probe/key.pub /root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys
printf 'Port 2222\nInclude /etc/ssh/sshd_config.d/*.conf\n' > /etc/ssh/sshd_config
bash modules/03-ssh-hardening.sh

ufw show added | grep -qx '(None)'
bash modules/04-ufw-setup.sh
echo "PASS: fresh UFW empty-rules marker permits SSH setup."
ufw --force disable
for fixture_port in 22 2222 80 443; do
    ufw --force delete allow "$fixture_port/tcp"
done
ufw deny from 192.0.2.0/24 to any port 2222 proto tcp
ufw allow 2222/tcp
for state in inactive active; do
    if [[ "$state" == active ]]; then
        ufw --force enable
    fi
    cp /etc/ufw/user.rules /probe/user.rules
    cp /etc/ufw/user6.rules /probe/user6.rules
    cp /etc/ufw/ufw.conf /probe/ufw.conf
    if bash modules/04-ufw-setup.sh > /probe/firewall.out 2>&1; then
        echo "FAIL: overlapping deny passed $state firewall setup" >&2
        exit 1
    fi
    cat /probe/firewall.out
    grep -q 'manual review' /probe/firewall.out
    cmp /probe/user.rules /etc/ufw/user.rules
    cmp /probe/user6.rules /etc/ufw/user6.rules
    cmp /probe/ufw.conf /etc/ufw/ufw.conf
    ufw status | grep -qx "Status: $state"
    echo "PASS: $state UFW conflict stops setup without firewall changes."
done

UFW_STATUS="$(LC_ALL=C ufw status)"
UFW_ADDED="$(LC_ALL=C ufw show added)"
UFW_ADDED_OK=1
LISTENERS="$(ss -H -ltn)"
if ufw_allows_port 2222; then
    echo "FAIL: verification ignored a source-specific deny before an allow" >&2
    exit 1
fi
echo "PASS: verification rejects a real source-specific deny plus global allow."

# Remove only this disposable fixture's rules. Production code never resets
# or removes a caller's deny policy.
ufw --force reset
ufw deny out 2222/tcp
ufw deny 9999/tcp
bash modules/04-ufw-setup.sh
UFW_STATUS="$(LC_ALL=C ufw status)"
UFW_ADDED="$(LC_ALL=C ufw show added)"
LISTENERS="$(ss -H -ltn)"
ufw_allows_port 2222
echo "PASS: unrelated and outbound deny rules do not block inbound SSH setup."

ufw allow 2222/tcp comment 'allow admin deny scans reject attempts'
bash modules/04-ufw-setup.sh
UFW_STATUS="$(LC_ALL=C ufw status)"
UFW_ADDED="$(LC_ALL=C ufw show added)"
ufw_allows_port 2222
echo "PASS: deny and reject words in allow comments do not block setup or verification."

# A later local file must not silently replace the resolved SSH ports.
mkdir -p /etc/fail2ban/jail.d
late_jail=/etc/fail2ban/jail.d/sshd.local
printf '[sshd]\nport = 22,2222\nbanaction = iptables-multiport\n' > "$late_jail"
bash modules/06-fail2ban.sh
wait_for_jail() {
    local attempt
    for ((attempt = 0; attempt < 30; attempt++)); do
        if fail2ban-client status sshd >/dev/null 2>&1; then return 0; fi
        sleep 1
    done
    echo "FAIL: fail2ban SSH jail did not become ready" >&2
    return 1
}
wait_for_jail
fail2ban_pid="$(systemctl show fail2ban --property=MainPID --value)"
cp /etc/fail2ban/jail.local /probe/jail.expected
cp /etc/fail2ban/jail.d/99-ridgeguard-ssh.local /probe/managed.expected
for policy in \
    $'[sshd]\nport = 22\nbanaction = iptables-multiport' \
    $'[sshd]\nport = 22,2222\naction = iptables-multiport[port=22]' \
    $'[sshd]\nport = 22,2222\naction = iptables-multiport[protocol=udp]' \
    $'[sshd]\nport = 22,2222\nbanaction = sendmail-whois' \
    $'[sshd]\nport = 22,2222\naction = ufw[application=OpenSSH,port="22,2222",protocol=tcp]' \
    $'[sshd]\nport = 22,2222\naction = nftables[port="22,2222",type=custom,rule_match-custom="tcp dport 22"]' \
    $'[sshd]\nport = 22,2222\naction = nftables[port="22,2222",chain_hook=output]' \
    $'[sshd]\nport = 22,2222\naction = iptables-multiport[port="22,2222",chain=OUTPUT]' \
    $'[sshd]\nport = 22,2222\naction = iptables-multiport[port="22,2222",pre-rule="-i lo"]' \
    $'[sshd]\nport = 22,2222\naction = iptables-multiport[port="22,2222",blocktype=RETURN]'; do
    printf '%s\n' "$policy" > "$late_jail"
    cp "$late_jail" /probe/late.expected
    # An unrelated syntax error must not satisfy an action-coverage test.
    fail2ban-client -d > /probe/policy.dump
    if bash modules/06-fail2ban.sh > /probe/fail2ban.out 2>&1; then
        echo "FAIL: conflicting effective fail2ban action passed setup" >&2
        exit 1
    fi
    grep -q 'Cannot prove fail2ban TCP coverage' /probe/fail2ban.out
    cmp /probe/jail.expected /etc/fail2ban/jail.local
    cmp /probe/managed.expected /etc/fail2ban/jail.d/99-ridgeguard-ssh.local
    cmp /probe/late.expected "$late_jail"
    [[ "$(systemctl show fail2ban --property=MainPID --value)" == "$fail2ban_pid" ]]
    [[ "$(fail2ban-client get sshd action iptables-multiport port)" == 22,2222 ]]
done
echo "PASS: effective fail2ban port and protocol conflicts preserve policy and the running jail."

printf '[sshd]\nport = 22,2222\nbanaction = iptables-multiport\n' > "$late_jail"
bash modules/06-fail2ban.sh
wait_for_jail
[[ "$(fail2ban-client get sshd action iptables-multiport port)" == 22,2222 ]]
fail2ban-client set sshd banip 192.0.2.10
for ((attempt = 0; attempt < 30; attempt++)); do
    if iptables-save | grep -q '192.0.2.10/32'; then break; fi
    sleep 1
done
iptables-save > /probe/ban.rules
grep -q -- '--dports 22,2222 -j f2b-sshd' /probe/ban.rules
grep -q -- '-s 192.0.2.10/32 -j REJECT' /probe/ban.rules
echo "PASS: the resolved fail2ban action installs a real ban for both SSH ports."
