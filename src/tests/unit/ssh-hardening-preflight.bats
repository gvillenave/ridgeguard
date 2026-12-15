#!/usr/bin/env bats
# Mocks are called from sourced library functions.
# shellcheck disable=SC2329

setup() {
    PROJECT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
    source "$PROJECT_DIR/lib/common.sh"
    source "$PROJECT_DIR/lib/ssh.sh"
    export SSH_CONNECTION='192.0.2.10 50000 192.0.2.20 22'
    ssh_validate_root_keys() { return 0; }
    getent() { echo 'root:!:20000:0:99999:7:::'; }
    sshd() {
        printf '%s\n' 'port 22' 'listenaddress 0.0.0.0:22' \
            'pubkeyauthentication no' 'permitrootlogin no' 'usepam no'
    }
}

@test "pending hardening checks keys and account without requiring old policy to permit access" {
    run ssh_check_root_access --pending-hardening
    [ "$status" -eq 0 ]
    run ssh_check_root_access
    [ "$status" -ne 0 ]
}

@test "pending hardening still rejects forced password changes" {
    getent() { echo 'root:!:0:0:99999:7:::'; }
    run ssh_check_root_access --pending-hardening
    [ "$status" -ne 0 ]
}

@test "unusable password marker alone does not require PAM" {
    getent() { echo 'root:*:20000:0:99999:7:::'; }
    run ssh_check_root_account no
    [ "$status" -eq 0 ]
}
