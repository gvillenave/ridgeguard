#!/usr/bin/env bats
# Execute the real scripts with isolated paths and command mocks.
# Each Bats test has a separate environment.
# shellcheck disable=SC2030,SC2031

setup() {
    PROJECT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
    TEST_TMP="$(mktemp -d)"
    export TEST_TMP NO_COLOR=1 DOCKER_MODE=none
    export INSTALL_DOKPLOY=0 INSTALL_LAZYDOCKER=0 COOLIFY_PREP=0
    unset MOCK_ROOT_FAIL MOCK_PORT_FAIL MOCK_CONFIG_FAIL MOCK_SSH_DISABLED
    unset MOCK_SERVICE_FAIL MOCK_NO_LISTENER MOCK_POLICY_FAIL
    mkdir -p "$TEST_TMP/lib" "$TEST_TMP/modules"
    cp "$PROJECT_DIR/setup.sh" "$TEST_TMP/setup.sh"
    # Patch only filesystem paths. All system commands below are shell mocks.
    sed \
        -e "s|/etc/ufw/after.rules|$TEST_TMP/after.rules|g" \
        -e "s|/etc/sysctl.d/99-server-hardening.conf|$TEST_TMP/sysctl.conf|g" \
        "$PROJECT_DIR/modules/15-verify.sh" > "$TEST_TMP/verify.sh"
    mv "$TEST_TMP/verify.sh" "$TEST_TMP/modules/15-verify.sh"
    cp "$PROJECT_DIR/lib/common.sh" "$TEST_TMP/lib/common.sh"
    cp "$PROJECT_DIR/lib/firewall.sh" "$TEST_TMP/lib/firewall.sh"
    : > "$TEST_TMP/ufw-added"
    cat >> "$TEST_TMP/lib/common.sh" <<'EOF'
require_root() { :; }
check_os() { :; }
id() { if [[ "${1:-}" == -u ]]; then echo 1000; else echo 'uid=1000(docker)'; fi; }
groups() { echo 'docker : docker sudo'; }
systemctl() {
    case "${*: -1}" in
        ssh.socket) [[ "$1" != is-enabled || "${MOCK_SSH_DISABLED:-0}" == 0 ]] ;;
        sshd.socket|ssh.service|sshd.service) return 1 ;;
        *) [[ "${MOCK_SERVICE_FAIL:-0}" == 0 ]] ;;
    esac
}
sshd() {
    [[ "${MOCK_POLICY_FAIL:-0}" == 0 ]] || return 1
    printf '%s\n' 'passwordauthentication no' 'kbdinteractiveauthentication no' \
        'pubkeyauthentication yes' 'usepam yes' 'permitrootlogin prohibit-password'
}
ss() {
    [[ "${MOCK_NO_LISTENER:-0}" == 0 ]] || return 0
    printf '%s\n' 'LISTEN 0 128 0.0.0.0:2222 0.0.0.0:*' \
        'LISTEN 0 128 [::]:2200 [::]:*'
}
ufw() {
    if [[ "$*" == "show added" ]]; then
        cat "$TEST_TMP/ufw-added"
    else
        cat "$TEST_TMP/ufw-status"
    fi
}
fail2ban-client() { return 0; }
dpkg() { return 0; }
curl() { echo unknown; }
docker() { return 0; }
EOF
    cat > "$TEST_TMP/lib/ssh.sh" <<'EOF'
ssh_validate_connection() { return 0; }
ssh_configured_ports() {
    [[ "${MOCK_CONFIG_FAIL:-0}" == 0 ]] || return 1
    printf '%s\n' 2222 2200
}
ssh_required_ports() {
    [[ "${MOCK_PORT_FAIL:-0}" == 0 ]] || return 1
    printf '%s\n' 2222 2200 2022
}
ssh_check_root_access() {
    if [[ "${1:-}" == --hardened ]]; then
        [[ "${MOCK_POLICY_FAIL:-0}" == 0 ]]
    else
        [[ "${MOCK_ROOT_FAIL:-0}" == 0 ]]
    fi
}
EOF
    echo '# BEGIN UFW AND DOCKER' > "$TEST_TMP/after.rules"
    touch "$TEST_TMP/sysctl.conf"
    cat > "$TEST_TMP/ufw-status" <<'EOF'
Status: active
2222/tcp                   ALLOW       Anywhere
2200/tcp                   ALLOW IN    Anywhere
2200/tcp (v6)              ALLOW IN    Anywhere (v6)
2022/tcp                   ALLOW       Anywhere
80/tcp                     ALLOW       Anywhere
443/tcp                    ALLOW       Anywhere
EOF
}

teardown() {
    rm -rf "$TEST_TMP"
}

@test "verification passes with socket boot entrypoint and all dynamic SSH ports" {
    run bash "$TEST_TMP/modules/15-verify.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"SSH boot entrypoint active and enabled"* ]]
    [[ "$output" == *"UFW port 2022 allowed"* ]]
    [[ "$output" == *"ssh -p 2222 root@unknown"* ]]
    [[ "$output" == *"ssh -p 2200 docker@unknown"* ]]
    [[ "$output" != *"UFW port 22 "* ]]
    [[ "$output" == *"Lazydocker (skipped)"* ]]
}

@test "verification rejects DENY, outbound ALLOW, and numeric substring matches" {
    cat > "$TEST_TMP/ufw-status" <<'EOF'
Status: active
2222/tcp DENY Anywhere
2200/tcp ALLOW OUT Anywhere
12022/tcp ALLOW Anywhere
80/tcp ALLOW Anywhere
443/tcp ALLOW Anywhere
EOF
    run bash "$TEST_TMP/modules/15-verify.sh"
    [ "$status" -ne 0 ]
    [[ "$output" == *"UFW port 2222 not allowed"* ]]
    [[ "$output" == *"UFW port 2200 not allowed"* ]]
    [[ "$output" == *"UFW port 2022 not allowed"* ]]
    [[ "$output" == *"Verification failed: 3 check(s)"* ]]
}

@test "verification rejects source deny plus later global allow in active status" {
    printf '%s\n' '2222/tcp DENY IN 192.0.2.10' > "$TEST_TMP/deny"
    cat "$TEST_TMP/ufw-status" >> "$TEST_TMP/deny"
    mv "$TEST_TMP/deny" "$TEST_TMP/ufw-status"
    run bash "$TEST_TMP/modules/15-verify.sh"
    [[ "$status" -ne 0 ]]
    [[ "$output" == *"UFW port 2222 not allowed"* ]]
}

@test "verification rejects saved source deny even when status shows a global allow" {
    echo 'ufw deny from 192.0.2.10 to any port 2222 proto tcp' > "$TEST_TMP/ufw-added"
    run bash "$TEST_TMP/modules/15-verify.sh"
    [[ "$status" -ne 0 ]]
    [[ "$output" == *"UFW port 2222 not allowed"* ]]
}

@test "verification rejects IPv6-only allow for IPv4 listener and current session" {
    sed 's/^2222\/tcp /2222\/tcp (v6) /' "$TEST_TMP/ufw-status" > "$TEST_TMP/v6-status"
    mv "$TEST_TMP/v6-status" "$TEST_TMP/ufw-status"
    export SSH_CONNECTION='192.0.2.10 55000 192.0.2.20 2222'
    run bash "$TEST_TMP/modules/15-verify.sh"
    [[ "$status" -ne 0 ]]
    [[ "$output" == *"UFW port 2222 not allowed"* ]]
}

@test "verification rejects source-restricted allow as proof of general access" {
    sed 's/^2222\/tcp .*$/2222\/tcp ALLOW IN 192.0.2.10/' "$TEST_TMP/ufw-status" > "$TEST_TMP/source-status"
    mv "$TEST_TMP/source-status" "$TEST_TMP/ufw-status"
    run bash "$TEST_TMP/modules/15-verify.sh"
    [[ "$status" -ne 0 ]]
    [[ "$output" == *"UFW port 2222 not allowed"* ]]
}

@test "verification ignores outbound and unrelated inbound denies" {
    printf '%s\n' '2222/tcp DENY OUT Anywhere' '25/tcp DENY IN Anywhere' >> "$TEST_TMP/ufw-status"
    printf '%s\n' 'ufw deny out 2222/tcp' 'ufw deny 25/tcp' > "$TEST_TMP/ufw-added"
    run bash "$TEST_TMP/modules/15-verify.sh"
    [[ "$status" -eq 0 ]]
}

@test "verification aggregates policy, account, service, and listener failures" {
    export MOCK_ROOT_FAIL=1 MOCK_SERVICE_FAIL=1 MOCK_NO_LISTENER=1 MOCK_POLICY_FAIL=1
    run bash "$TEST_TMP/modules/15-verify.sh"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Root SSH keys or account restrictions prevent access"* ]]
    [[ "$output" == *"SSH listener missing on configured port 2222"* ]]
    [[ "$output" == *"SSH listener missing on configured port 2200"* ]]
    [[ "$output" == *"SSH key-only root policy with PAM is not effective"* ]]
    [[ "$output" == *"Fail2ban (not running)"* ]]
    [[ "$output" == *"Auditd (not running)"* ]]
    [[ "$output" == *"Verification failed: 6 check(s)"* ]]
}

@test "verification fails if active SSH entrypoint is not enabled" {
    export MOCK_SSH_DISABLED=1
    run bash "$TEST_TMP/modules/15-verify.sh"
    [ "$status" -ne 0 ]
    [[ "$output" == *"SSH boot entrypoint must be active and enabled"* ]]
}

@test "verification fails closed when port discovery fails and still checks later items" {
    export MOCK_PORT_FAIL=1 MOCK_CONFIG_FAIL=1
    run bash "$TEST_TMP/modules/15-verify.sh"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Cannot determine configured SSH ports"* ]]
    [[ "$output" == *"Cannot determine required SSH firewall ports"* ]]
    [[ "$output" == *"Docker user has sudo"* ]]
}

@test "verification checks requested optional firewall rules as ALLOW only" {
    export COOLIFY_PREP=1
    printf '%s\n' '8000/tcp DENY Anywhere' '6001/tcp ALLOW Anywhere' \
        '6002/tcp ALLOW Anywhere' >> "$TEST_TMP/ufw-status"
    run bash "$TEST_TMP/modules/15-verify.sh"
    [ "$status" -ne 0 ]
    [[ "$output" == *"UFW port 8000 not open (Coolify)"* ]]
}

prepare_setup() {
    (( BASH_VERSINFO[0] >= 4 )) || skip "Setup requires Bash 4 or later"
    rm -f "$TEST_TMP/modules/15-verify.sh"
    printf '%s\n' '#!/usr/bin/env bash' 'exit 1' > "$TEST_TMP/modules/$1"
    printf '%s\n' '#!/usr/bin/env bash' 'echo LATER_MODULE_RAN' \
        > "$TEST_TMP/modules/16-later.sh"
}

mock_terminal() {
    # Replace terminal paths only in the isolated script copy.
    sed "s|/dev/tty|$TEST_TMP/terminal|g" "$TEST_TMP/setup.sh" > "$TEST_TMP/setup-patched.sh"
    mv "$TEST_TMP/setup-patched.sh" "$TEST_TMP/setup.sh"
    # Shell mocks keep a cursor because each read reopens the terminal fixture.
    touch "$TEST_TMP/terminal"
    echo 0 > "$TEST_TMP/read-count"
    cat >> "$TEST_TMP/lib/common.sh" <<'EOF'
read() {
    local count
    count="$(cat "$TEST_TMP/read-count")"
    count=$((count + 1))
    echo "$count" > "$TEST_TMP/read-count"
    case "$count" in
        1) choice=c ;;
        *) choice=a ;;
    esac
}
EOF
}

@test "setup refuses Continue for every safety-critical module" {
    local step
    for step in 02 03 04 10 15; do
        rm -f "$TEST_TMP/modules/"*.sh
        prepare_setup "$step-critical.sh"
        mock_terminal
        run bash "$TEST_TMP/setup.sh"
        [ "$status" -ne 0 ]
        [[ "$output" == *"Safety-critical modules cannot be skipped"* ]]
        [[ "$output" != *"[C] Continue"* ]]
        [[ "$output" != *"LATER_MODULE_RAN"* ]]
        [[ "$output" != *"Setup complete!"* ]]
    done
}

@test "setup returns nonzero and reports incomplete after noncritical Continue" {
    prepare_setup "07-noncritical.sh"
    mock_terminal
    run bash "$TEST_TMP/setup.sh"
    [ "$status" -ne 0 ]
    [[ "$output" == *"LATER_MODULE_RAN"* ]]
    [[ "$output" == *"Setup Summary"* ]]
    [[ "$output" == *"Setup incomplete: 1 failed module(s) were skipped"* ]]
    [[ "$output" != *"Setup complete!"* ]]
}

@test "setup fails closed without a terminal" {
    prepare_setup "07-noncritical.sh"
    sed "s|/dev/tty|$TEST_TMP/missing/terminal|g" "$TEST_TMP/setup.sh" > "$TEST_TMP/setup-no-tty.sh"
    run bash "$TEST_TMP/setup-no-tty.sh"
    [ "$status" -ne 0 ]
    [[ "$output" == *"No terminal available"* ]]
    [[ "$output" != *"LATER_MODULE_RAN"* ]]
    [[ "$output" != *"Setup complete!"* ]]
}

@test "setup resume refuses UFW activation without safe root access or SSH ports" {
    prepare_setup "04-firewall.sh"
    echo 'echo FIREWALL_ACTIVATED' > "$TEST_TMP/modules/04-firewall.sh"
    sed "s|/dev/tty|$TEST_TMP/missing/terminal|g" "$TEST_TMP/setup.sh" > "$TEST_TMP/setup-no-tty.sh"
    export MOCK_ROOT_FAIL=1
    run bash "$TEST_TMP/setup-no-tty.sh" --from 4
    [ "$status" -ne 0 ]
    [[ "$output" == *"Root SSH access preflight failed"* ]]
    [[ "$output" != *"FIREWALL_ACTIVATED"* ]]
    export MOCK_ROOT_FAIL=0 MOCK_PORT_FAIL=1
    run bash "$TEST_TMP/setup-no-tty.sh" --from 4
    [ "$status" -ne 0 ]
    [[ "$output" == *"Cannot determine safe SSH ports"* ]]
    [[ "$output" != *"FIREWALL_ACTIVATED"* ]]
}

@test "setup resume checks root access before SSH hardening and restart" {
    local step
    export MOCK_ROOT_FAIL=1
    for step in 03 10; do
        rm -f "$TEST_TMP/modules/"*.sh
        prepare_setup "$step-ssh.sh"
        echo 'echo SSH_CHANGED' > "$TEST_TMP/modules/$step-ssh.sh"
        sed "s|/dev/tty|$TEST_TMP/missing/terminal|g" "$TEST_TMP/setup.sh" > "$TEST_TMP/setup-no-tty.sh"
        run bash "$TEST_TMP/setup-no-tty.sh" --from "$step"
        [ "$status" -eq 1 ]
        [[ "$output" == *"Root SSH access preflight failed"* ]]
        [[ "$output" != *"SSH_CHANGED"* ]]
    done
}
