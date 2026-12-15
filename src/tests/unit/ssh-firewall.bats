#!/usr/bin/env bats
# Run real module copies with mock libraries and temporary config paths.
# Each Bats test gets fresh mock variables from setup.
# shellcheck disable=SC2030,SC2031

setup() {
    local project_dir
    project_dir="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
    TEST_TMP="$(mktemp -d)"
    export TEST_TMP
    export COMMAND_LOG="$TEST_TMP/commands"
    export MOCK_PORTS=$'2222\n2200\n2022\n22222'
    export MOCK_PORT_STATUS=0 MOCK_MISSING_COMMAND=0 MOCK_UFW_FAIL_PORT=""
    export MOCK_ROOT_ACCESS_STATUS=0
    export MOCK_UFW_ADDED=$'Added user rules (see \'ufw status\' for running firewall):\n(None)'
    export MOCK_UFW_INSPECT_FAIL=0
    export COOLIFY_PREP=0
    export MOCK_F2B_PORTS="" MOCK_F2B_STATUS=0 MOCK_RESTART_STATUS=0
    mkdir -p "$TEST_TMP/modules" "$TEST_TMP/lib" "$TEST_TMP/etc/fail2ban"
    : > "$COMMAND_LOG"
    cp "$project_dir/modules/04-ufw-setup.sh" "$TEST_TMP/modules/"
    cp "$project_dir/lib/firewall.sh" "$TEST_TMP/lib/"
    cp "$project_dir/lib/fail2ban.sh" "$TEST_TMP/lib/"
    cp "$project_dir/tests/unit/helpers/fail2ban-dump.py" "$TEST_TMP/lib/"
    sed "s|/etc/fail2ban|$TEST_TMP/etc/fail2ban|g" \
        "$project_dir/modules/06-fail2ban.sh" > "$TEST_TMP/modules/06-fail2ban.sh"
    cat > "$TEST_TMP/lib/common.sh" << 'EOF'
require_root() { :; }
info() { :; }
success() { :; }
error() { echo "$*" >&2; }
command_exists() { [[ "$MOCK_MISSING_COMMAND" == 0 ]]; }
apt_install() { echo "apt_install $*" >> "$COMMAND_LOG"; }
ufw() {
    echo "ufw $*" >> "$COMMAND_LOG"
    if [[ "$*" == "show added" ]]; then
        printf '%s\n' "$MOCK_UFW_ADDED"
        return "$MOCK_UFW_INSPECT_FAIL"
    fi
    [[ -z "$MOCK_UFW_FAIL_PORT" || "$*" != "allow $MOCK_UFW_FAIL_PORT/tcp" ]]
}
systemctl() {
    echo "systemctl $*" >> "$COMMAND_LOG"
    [[ "$1" != restart ]] || return "$MOCK_RESTART_STATUS"
}
fail2ban-client() {
    echo "fail2ban-client $*" >> "$COMMAND_LOG"
    local ports="${MOCK_F2B_PORTS:-${MOCK_PORTS//$'\n'/,}}"
    python3 "$TEST_TMP/lib/fail2ban-dump.py" "$ports"
    return "$MOCK_F2B_STATUS"
}
EOF
    cat > "$TEST_TMP/lib/ssh.sh" << 'EOF'
ssh_required_ports() {
    echo resolve >> "$COMMAND_LOG"
    printf '%s' "$MOCK_PORTS"
    return "$MOCK_PORT_STATUS"
}
ssh_check_root_access() {
    echo check-root-access >> "$COMMAND_LOG"
    return "$MOCK_ROOT_ACCESS_STATUS"
}
EOF
}

teardown() {
    rm -rf "$TEST_TMP"
}

@test "UFW allows custom configured, current, and socket ports before default deny" {
    # The resolver contract returns the union. No port 22 is present.
    run bash "$TEST_TMP/modules/04-ufw-setup.sh"
    [[ "$status" -eq 0 ]]
    local expected
    expected=$'resolve\ncheck-root-access\nufw show added\nufw allow 2222/tcp\nufw allow 2200/tcp\nufw allow 2022/tcp\nufw allow 22222/tcp\nufw allow 80/tcp\nufw allow 443/tcp\nufw default deny incoming\nufw default allow outgoing\nufw --force enable\nufw status verbose'
    [[ "$(cat "$COMMAND_LOG")" == "$expected" ]]
}

@test "UFW resolves ports before package install and preserves optional Coolify ports" {
    export COOLIFY_PREP=1 MOCK_MISSING_COMMAND=1 MOCK_PORTS=2222
    run bash "$TEST_TMP/modules/04-ufw-setup.sh"
    [[ "$status" -eq 0 ]]
    local expected
    expected=$'resolve\ncheck-root-access\napt_install ufw\nufw show added\nufw allow 2222/tcp\nufw allow 80/tcp\nufw allow 443/tcp\nufw allow 8000/tcp\nufw allow 6001/tcp\nufw allow 6002/tcp\nufw default deny incoming\nufw default allow outgoing\nufw --force enable\nufw status verbose'
    [[ "$(cat "$COMMAND_LOG")" == "$expected" ]]
}

@test "UFW empty-rules marker cannot hide a later conflicting rule" {
    MOCK_UFW_ADDED+=$'\nufw deny 2222/tcp'
    export MOCK_UFW_ADDED
    run bash "$TEST_TMP/modules/04-ufw-setup.sh"
    [[ "$status" -ne 0 ]]
    [[ "$(cat "$COMMAND_LOG")" == $'resolve\ncheck-root-access\nufw show added' ]]
}

@test "UFW makes no changes when SSH config resolution fails after partial output" {
    export MOCK_PORT_STATUS=1 MOCK_PORTS=2222 MOCK_MISSING_COMMAND=1
    run bash "$TEST_TMP/modules/04-ufw-setup.sh"
    [[ "$status" -ne 0 ]]
    [[ "$(cat "$COMMAND_LOG")" == resolve ]]
}

@test "UFW makes no changes when SSH resolution returns no ports" {
    export MOCK_PORTS=""
    run bash "$TEST_TMP/modules/04-ufw-setup.sh"
    [[ "$status" -ne 0 ]]
    [[ "$(cat "$COMMAND_LOG")" == resolve ]]
}

@test "UFW stops before default deny if any SSH allow fails" {
    export MOCK_UFW_FAIL_PORT=2200
    run bash "$TEST_TMP/modules/04-ufw-setup.sh"
    [[ "$status" -ne 0 ]]
    [[ "$(cat "$COMMAND_LOG")" == $'resolve\ncheck-root-access\nufw show added\nufw allow 2222/tcp\nufw allow 2200/tcp' ]]
}

@test "UFW makes no changes when root SSH access check fails" {
    export MOCK_ROOT_ACCESS_STATUS=1 MOCK_MISSING_COMMAND=1
    run bash "$TEST_TMP/modules/04-ufw-setup.sh"
    [[ "$status" -ne 0 ]]
    [[ "$(cat "$COMMAND_LOG")" == $'resolve\ncheck-root-access' ]]
}

@test "UFW refuses saved source deny before a later global allow while inactive" {
    export MOCK_UFW_ADDED=$'Added user rules (see ufw status for running firewall):\nufw deny from 192.0.2.10 to any port 2222 proto tcp\nufw allow 2222/tcp'
    run bash "$TEST_TMP/modules/04-ufw-setup.sh"
    [[ "$status" -ne 0 ]]
    [[ "$output" == *"manual review; leaving UFW unchanged"* ]]
    [[ "$(cat "$COMMAND_LOG")" == $'resolve\ncheck-root-access\nufw show added' ]]
}

@test "UFW refuses general, range, interface, and unknown-profile inbound blocks" {
    local rule
    for rule in \
        'ufw reject from 192.0.2.0/24' \
        'ufw deny in on eth0 to any port 2200:2300 proto tcp' \
        'ufw deny 2000:3000/tcp' \
        'ufw deny OpenSSH' \
        'ufw deny from 2001:db8::/32 to any port 2222 proto tcp'; do
        : > "$COMMAND_LOG"
        export MOCK_UFW_ADDED="$rule"
        run bash "$TEST_TMP/modules/04-ufw-setup.sh"
        [[ "$status" -ne 0 ]]
        [[ "$(cat "$COMMAND_LOG")" == $'resolve\ncheck-root-access\nufw show added' ]]
    done
}

@test "UFW preserves unrelated inbound, outbound, routed, and UDP denies" {
    export MOCK_UFW_ADDED=$'ufw deny 25/tcp\nufw deny out 2222/tcp\nufw route deny to any port 2222\nufw deny 2222/udp\nufw deny from 192.0.2.1 to any port 53 proto udp'
    run bash "$TEST_TMP/modules/04-ufw-setup.sh"
    [[ "$status" -eq 0 ]]
    grep -q '^ufw --force enable$' "$COMMAND_LOG"
}

@test "UFW ignores deny and reject words in allow and limit comments" {
    export MOCK_UFW_ADDED=$'ufw allow 2222/tcp comment \'allow admin deny scans reject attempts\'\nufw limit 2200/tcp comment \'deny reject scans\''
    run bash "$TEST_TMP/modules/04-ufw-setup.sh"
    [[ "$status" -eq 0 ]]
    grep -q '^ufw --force enable$' "$COMMAND_LOG"
}

@test "UFW still rejects a real deny with a misleading allow comment" {
    export MOCK_UFW_ADDED="ufw deny 2222/tcp comment 'allow admin'"
    run bash "$TEST_TMP/modules/04-ufw-setup.sh"
    [[ "$status" -ne 0 ]]
    [[ "$(cat "$COMMAND_LOG")" == $'resolve\ncheck-root-access\nufw show added' ]]
}

@test "UFW verification ignores action words after the status comment marker" {
    source "$TEST_TMP/lib/firewall.sh"
    run ufw_rules_conflict 2222 status <<< '2222/tcp ALLOW IN Anywhere # allow admin DENY REJECT scans'
    [[ "$status" -eq 1 ]]
    run ufw_rules_conflict 2222 status <<< '2222/tcp DENY IN Anywhere # allow admin'
    [[ "$status" -eq 0 ]]
}

@test "UFW refuses unreadable saved rules without rule changes" {
    export MOCK_UFW_INSPECT_FAIL=1
    run bash "$TEST_TMP/modules/04-ufw-setup.sh"
    [[ "$status" -ne 0 ]]
    [[ "$(cat "$COMMAND_LOG")" == $'resolve\ncheck-root-access\nufw show added' ]]
}

@test "fail2ban creates SSH jail with the complete resolved port override" {
    run bash "$TEST_TMP/modules/06-fail2ban.sh"
    [[ "$status" -eq 0 ]]
    [[ "$(cat "$TEST_TMP/etc/fail2ban/jail.d/99-ridgeguard-ssh.local")" == $'[sshd]\nport = 2222,2200,2022,22222' ]]
    grep -q '^enabled = true$' "$TEST_TMP/etc/fail2ban/jail.local"
    grep -q '^filter = sshd\[mode=aggressive\]$' "$TEST_TMP/etc/fail2ban/jail.local"
    [[ "$(cat "$COMMAND_LOG")" == $'resolve\nfail2ban-client -d\nsystemctl enable fail2ban\nsystemctl restart fail2ban' ]]
}

@test "fail2ban overrides an existing SSH jail port and preserves all other settings" {
    cat > "$TEST_TMP/etc/fail2ban/jail.local" << 'EOF'
[DEFAULT]
bantime = 2h
[sshd]
enabled = true
port = 22
maxretry = 7
filter = sshd
[other]
enabled = true
EOF
    cp "$TEST_TMP/etc/fail2ban/jail.local" "$TEST_TMP/original"
    mkdir -p "$TEST_TMP/etc/fail2ban/jail.d"
    printf '[sshd]\nport = 9999\n' > "$TEST_TMP/etc/fail2ban/jail.d/99-ridgeguard-ssh.local"
    export MOCK_PORTS=$'2222\n2022'
    run bash "$TEST_TMP/modules/06-fail2ban.sh"
    [[ "$status" -eq 0 ]]
    cmp "$TEST_TMP/original" "$TEST_TMP/etc/fail2ban/jail.local"
    [[ "$(cat "$TEST_TMP/etc/fail2ban/jail.d/99-ridgeguard-ssh.local")" == $'[sshd]\nport = 2222,2022' ]]
}

@test "fail2ban leaves config and services unchanged on SSH resolution error" {
    printf '[sshd]\nport = 2222\n' > "$TEST_TMP/etc/fail2ban/jail.local"
    cp "$TEST_TMP/etc/fail2ban/jail.local" "$TEST_TMP/original"
    export MOCK_PORT_STATUS=1 MOCK_MISSING_COMMAND=1
    run bash "$TEST_TMP/modules/06-fail2ban.sh"
    [[ "$status" -ne 0 ]]
    cmp "$TEST_TMP/original" "$TEST_TMP/etc/fail2ban/jail.local"
    [[ ! -e "$TEST_TMP/etc/fail2ban/jail.d" ]]
    [[ "$(cat "$COMMAND_LOG")" == resolve ]]
}

@test "fail2ban makes no changes when SSH resolution returns no ports" {
    export MOCK_PORTS=""
    run bash "$TEST_TMP/modules/06-fail2ban.sh"
    [[ "$status" -ne 0 ]]
    [[ ! -e "$TEST_TMP/etc/fail2ban/jail.local" ]]
    [[ ! -e "$TEST_TMP/etc/fail2ban/jail.d" ]]
    [[ "$(cat "$COMMAND_LOG")" == resolve ]]
}

@test "fail2ban refuses a resolved late override and preserves existing policy and managed files" {
    mkdir -p "$TEST_TMP/etc/fail2ban/jail.d"
    printf '[sshd]\nport = 22\n' > "$TEST_TMP/etc/fail2ban/jail.d/sshd.local"
    printf '[sshd]\nport = 2022\nmaxretry = 7\n' > "$TEST_TMP/etc/fail2ban/jail.local"
    printf '[sshd]\nport = 2022\n' > "$TEST_TMP/etc/fail2ban/jail.d/99-ridgeguard-ssh.local"
    cp "$TEST_TMP/etc/fail2ban/jail.local" "$TEST_TMP/original"
    cp "$TEST_TMP/etc/fail2ban/jail.d/99-ridgeguard-ssh.local" "$TEST_TMP/managed"
    export MOCK_F2B_PORTS=22 MOCK_PORTS=2222
    run bash "$TEST_TMP/modules/06-fail2ban.sh"
    [[ "$status" -ne 0 ]]
    [[ "$output" == *"configuration restored and service unchanged"* ]]
    cmp "$TEST_TMP/original" "$TEST_TMP/etc/fail2ban/jail.local"
    cmp "$TEST_TMP/managed" "$TEST_TMP/etc/fail2ban/jail.d/99-ridgeguard-ssh.local"
    grep -qx 'port = 22' "$TEST_TMP/etc/fail2ban/jail.d/sshd.local"
    ! grep -q '^systemctl ' "$COMMAND_LOG"
}

@test "fail2ban removes only its new configuration on dump or port validation failure" {
    for mode in dump ports; do
        if [[ "$mode" == dump ]]; then
            export MOCK_F2B_STATUS=1 MOCK_F2B_PORTS=""
        else
            export MOCK_F2B_STATUS=0 MOCK_F2B_PORTS=22
        fi
        run bash "$TEST_TMP/modules/06-fail2ban.sh"
        [[ "$status" -ne 0 ]]
        [[ ! -e "$TEST_TMP/etc/fail2ban/jail.local" ]]
        [[ ! -e "$TEST_TMP/etc/fail2ban/jail.d/99-ridgeguard-ssh.local" ]]
        ! grep -q '^systemctl ' "$COMMAND_LOG"
    done
}

@test "fail2ban restores configuration if restart fails" {
    export MOCK_RESTART_STATUS=1
    run bash "$TEST_TMP/modules/06-fail2ban.sh"
    [[ "$status" -ne 0 ]]
    [[ ! -e "$TEST_TMP/etc/fail2ban/jail.local" ]]
    [[ ! -e "$TEST_TMP/etc/fail2ban/jail.d/99-ridgeguard-ssh.local" ]]
}
