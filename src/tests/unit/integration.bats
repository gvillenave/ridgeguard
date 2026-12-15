#!/usr/bin/env bats

setup() {
    local project_dir
    project_dir="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
    TEST_TMP="$(mktemp -d)"
    export MOCK_MODULE_STATUS=0
    mkdir -p "$TEST_TMP/jail.d"
    printf '[sshd]\nenabled = true\n' > "$TEST_TMP/jail.local"
    printf '[sshd]\nport = 22\n' > "$TEST_TMP/jail.d/99-ridgeguard-ssh.local"
    cat > "$TEST_TMP/check.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; exit 1; }
# shellcheck disable=SC2329
bash() { return "$MOCK_MODULE_STATUS"; }
EOF
    awk '/^# --- Module 06:/ {copy=1} /^# --- Module 07:/ {copy=0} copy' \
        "$project_dir/tests/integration/run.sh" |
        sed "s|/etc/fail2ban|$TEST_TMP|g" >> "$TEST_TMP/check.sh"
}

teardown() {
    rm -rf "$TEST_TMP"
}

@test "fail2ban integration requires both correct configuration files" {
    run command bash "$TEST_TMP/check.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == *"PASS:"* ]]
}

@test "fail2ban integration fails when the port override is missing" {
    rm "$TEST_TMP/jail.d/99-ridgeguard-ssh.local"
    run command bash "$TEST_TMP/check.sh"
    [ "$status" -ne 0 ]
    [[ "$output" != *"PASS:"* ]]
}

@test "fail2ban integration fails when the port override is incorrect" {
    printf '[sshd]\nport = 2222\n' > "$TEST_TMP/jail.d/99-ridgeguard-ssh.local"
    run command bash "$TEST_TMP/check.sh"
    [ "$status" -ne 0 ]
    [[ "$output" != *"PASS:"* ]]
}

@test "fail2ban integration cannot pass a failed module with an existing jail" {
    export MOCK_MODULE_STATUS=1
    run command bash "$TEST_TMP/check.sh"
    [ "$status" -ne 0 ]
    [[ "$output" != *"PASS:"* ]]
}
