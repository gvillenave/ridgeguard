#!/usr/bin/env bats

setup() {
    PROJECT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
    source "$PROJECT_DIR/lib/common.sh"
    source "$PROJECT_DIR/lib/ssh.sh"
    TEST_TMP="$(mktemp -d)"
    mkdir -p "$TEST_TMP/etc/ssh"
    sed "s|/etc/|$TEST_TMP/etc/|g" "$PROJECT_DIR/lib/ssh-activation.sh" > "$TEST_TMP/activation.sh"
    source "$TEST_TMP/activation.sh"
    SSH_SERVICE=ssh.service
    SOCKET_MODE=1
    SERVICE_ACTIVE=1 SOCKET_ACTIVE=1 SERVICE_ENABLED=disabled SOCKET_ENABLED=enabled
    LISTENS='[::]:22 (Stream)'
    V6ONLY=1 SOCKET_DROPINS="" SERVICE_DROPINS=""
    CONFIG=$'Port 2222\nPermitRootLogin prohibit-password\nMatch LocalPort 22\n    PasswordAuthentication no'
    printf '%s\n' "$CONFIG" > "$TEST_TMP/etc/ssh/sshd_config"
    systemctl() {
        printf '%s\n' "$*" >> "$TEST_TMP/actions"
        case "$1" in
            is-active)
                if [[ "$*" == *ssh.socket* ]]; then [[ "$SOCKET_ACTIVE" == 1 ]]
                else [[ "$SERVICE_ACTIVE" == 1 ]]; fi ;;
            is-enabled)
                if [[ "$2" == ssh.socket ]]; then echo "$SOCKET_ENABLED"
                else echo "$SERVICE_ENABLED"; fi ;;
            show)
                case "$*" in
                    *Listen*) printf '%s\n' "$LISTENS" ;;
                    *MainPID*) echo 123 ;;
                    *ControlGroup*) echo /system.slice/ssh.socket ;;
                    *DropInPaths*)
                        if [[ "$2" == ssh.socket ]]; then echo "$SOCKET_DROPINS"
                        else echo "$SERVICE_DROPINS"; fi ;;
                    *ExecStart*) echo '{ path=/usr/sbin/sshd ; argv[]=/usr/sbin/sshd -D $SSHD_OPTS ; ignore_errors=no ; }' ;;
                esac ;;
        esac
    }
    ssh_unit_installed() { return 0; }
    ssh_check_root_policy() { printf '%s\n' "$*" >> "$TEST_TMP/policies"; return "${POLICY_STATUS:-0}"; }
    ssh_ports_listening() { printf '%s\n' "$1" >> "$TEST_TMP/ports"; }
    sshd() { return 0; }
    ss() {
        if [[ "$SOCKET_ACTIVE" == 1 ]]; then
            echo "LISTEN 0 128 [::]:22 [::]:* users:((\"systemd\",pid=1,fd=3)) cgroup:/system.slice/ssh.socket v6only:$V6ONLY"
        else
            echo 'LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=123,fd=3))'
        fi
    }
    unset SSH_CONNECTION
}

teardown() {
    rm -rf "$TEST_TMP"
}

@test "socket recovery captures old endpoints not the candidate configuration" {
    LISTENS='0.0.0.0:2222 (Stream)'
    ssh_activation_prepare
    [ "$SSH_OLD_ENDPOINTS" = '[::]:22' ]
    ssh_activation_recover
    grep -qx 'ListenStream=\[::\]:22' "$SSH_RECOVERY_SOCKET"
    ! grep -q 2222 "$SSH_RECOVERY_SOCKET"
    grep -qx 'disable ssh.service' "$TEST_TMP/actions"
    grep -qx 'enable ssh.socket' "$TEST_TMP/actions"
    grep -qx '127.0.0.1 ::1 22' "$TEST_TMP/policies"
}

@test "readiness rejects a port held by another process or only one address family" {
    SOCKET_MODE=0 SOCKET_ACTIVE=0
    run ssh_activation_endpoints_ready '0.0.0.0:2222'
    [ "$status" -ne 0 ]
    ss() { echo 'LISTEN 0 128 [::]:2222 [::]:* users:(("sshd",pid=123,fd=3))'; }
    run ssh_activation_endpoints_ready $'0.0.0.0:2222\n[::]:2222'
    [ "$status" -ne 0 ]
}

@test "unsafe old endpoint policy fails before any stop or file change" {
    POLICY_STATUS=1
    run ssh_activation_prepare
    [ "$status" -ne 0 ]
    ! grep -q '^stop ' "$TEST_TMP/actions"
    [ ! -e "$TEST_TMP/etc/ssh/ridgeguard-activation-recovery" ]
}

@test "recovery refuses existing managed paths without overwriting them" {
    mkdir "$TEST_TMP/etc/ssh/ridgeguard-activation-recovery"
    echo preserved > "$TEST_TMP/etc/ssh/ridgeguard-activation-recovery/original"
    run ssh_activation_prepare
    [ "$status" -ne 0 ]
    [ "$(cat "$TEST_TMP/etc/ssh/ridgeguard-activation-recovery/original")" = preserved ]
}

@test "service recovery changes only listeners and preserves Match policy" {
    SOCKET_ACTIVE=0 SOCKET_ENABLED=disabled SERVICE_ENABLED=enabled
    ssh_activation_prepare
    grep -qx 'ListenAddress 0.0.0.0:22' "$SSH_RECOVERY_DIR/sshd_config"
    grep -qx 'Match LocalPort 22' "$SSH_RECOVERY_DIR/sshd_config"
    grep -qx '    PasswordAuthentication no' "$SSH_RECOVERY_DIR/sshd_config"
    ! grep -q 2222 "$SSH_RECOVERY_DIR/sshd_config"
    ssh_activation_recover
    grep -q 'ExecStart=/usr/sbin/sshd -D -f ' "$SSH_RECOVERY_SERVICE"
    grep -qx 'enable ssh.service' "$TEST_TMP/actions"
    grep -qx 'disable ssh.socket' "$TEST_TMP/actions"
    ! grep -qx 'start ssh.socket' "$TEST_TMP/actions"
}

@test "simple Includes retain policy and remove obsolete listener directives" {
    mkdir "$TEST_TMP/etc/ssh/conf.d"
    printf 'ListenAddress 0.0.0.0:2222\nAllowUsers root\n' > "$TEST_TMP/etc/ssh/conf.d/policy.conf"
    printf 'Include %s/etc/ssh/conf.d/*.conf\nMatch LocalPort 22\n    PasswordAuthentication no\n' \
        "$TEST_TMP" > "$TEST_TMP/etc/ssh/sshd_config"
    SOCKET_ACTIVE=0
    ssh_activation_prepare
    grep -qx 'AllowUsers root' "$SSH_RECOVERY_DIR/sshd_config"
    ! grep -q 2222 "$SSH_RECOVERY_DIR/sshd_config"
}

@test "ambiguous Include scope fails before stop" {
    printf 'Match User root\nInclude /etc/ssh/conf.d/*.conf\n' > "$TEST_TMP/etc/ssh/sshd_config"
    SOCKET_ACTIVE=0
    run ssh_activation_prepare
    [ "$status" -ne 0 ]
    [[ "$output" == *'SSH was not stopped'* ]]
    ! grep -q '^stop ' "$TEST_TMP/actions"
}

@test "uncertain Include paths fail before any unit action or recovery write" {
    export SSH_CONNECTION='127.0.0.1 50000 127.0.0.1 22'
    local suffix included
    for suffix in '#saved' ' #suffix' '=saved' '=' "'" '\saved'; do
        included="$TEST_TMP/etc/ssh/policy.conf$suffix"
        printf 'Match Address 127.0.0.2\n    DenyUsers root\n' > "$included"
        printf 'Include "%s"\n' "$included" > "$TEST_TMP/etc/ssh/sshd_config"
        if [[ "$suffix" == '#saved' ]]; then
            printf 'Include %s\n' "$included" > "$TEST_TMP/etc/ssh/sshd_config"
        fi
        cp "$TEST_TMP/etc/ssh/sshd_config" "$TEST_TMP/expected"
        run ssh_activation_prepare
        [ "$status" -ne 0 ]
        [[ "$output" == *'SSH was not stopped'* ]]
        [ ! -e "$TEST_TMP/actions" ]
        [ ! -e "$TEST_TMP/etc/ssh/ridgeguard-activation-recovery" ]
        cmp "$TEST_TMP/expected" "$TEST_TMP/etc/ssh/sshd_config"
        grep -qx '    DenyUsers root' "$included"
    done
}

@test "Include comments and keyword equals keep ordinary absolute glob policy" {
    printf 'AllowUsers root\n' > "$TEST_TMP/etc/ssh/policy.conf"
    printf 'Include = %s/etc/ssh/*.conf # comment with quotes " and =\n' "$TEST_TMP" \
        > "$TEST_TMP/main"
    # Keep the main file outside the glob to prevent recursion.
    run ssh_activation_copy_config "$TEST_TMP/main"
    [ "$status" -eq 0 ]
    [[ "$output" == *'AllowUsers root'* ]]
}

@test "effective recovery policy must equal the original policy on old endpoints" {
    sshd() {
        if [[ "$1" == -T && "$*" == *' -f '* ]]; then
            echo 'permitrootlogin yes'
        elif [[ "$1" == -T ]]; then
            echo 'permitrootlogin prohibit-password'
        fi
    }
    run ssh_activation_prepare
    [ "$status" -ne 0 ]
    [[ "$output" == *'Recovery changes effective SSH policy'* ]]
    ! grep -q '^stop ' "$TEST_TMP/actions"
}

@test "socket-only recovery does not start a previously inactive daemon" {
    SERVICE_ACTIVE=0
    ssh_activation_prepare
    ssh_activation_recover
    grep -qx 'start ssh.socket' "$TEST_TMP/actions"
    ! grep -qx 'start ssh.service' "$TEST_TMP/actions"
}

@test "runtime enable state is restored without a persistent enable" {
    SOCKET_ENABLED=enabled-runtime
    ssh_activation_prepare
    ssh_activation_recover
    grep -qx 'enable --runtime ssh.socket' "$TEST_TMP/actions"
    ! grep -qx 'enable ssh.socket' "$TEST_TMP/actions"
}

@test "late socket and service drop-ins fail before stop or recovery file creation" {
    for kind in socket service; do
        SOCKET_DROPINS="" SERVICE_DROPINS=""
        if [[ "$kind" == socket ]]; then
            SOCKET_DROPINS=/etc/systemd/system/ssh.socket.d/zzzzz-local.conf
        else
            SERVICE_DROPINS=/etc/systemd/system/ssh.service.d/zzzzz-local.conf
        fi
        run ssh_activation_prepare
        [ "$status" -ne 0 ]
        [[ "$output" == *'can be superseded'* ]]
        ! grep -q '^stop ' "$TEST_TMP/actions"
        [ ! -e "$TEST_TMP/etc/ssh/ridgeguard-activation-recovery" ]
    done
}

@test "ordinary and earlier managed drop-ins permit recovery" {
    SOCKET_DROPINS='/run/systemd/generator/ssh.socket.d/addresses.conf /etc/systemd/system/ssh.socket.d/override.conf'
    SERVICE_DROPINS=/etc/systemd/system/ssh.service.d/90-ridgeguard.conf
    ssh_activation_prepare
    ssh_activation_recover
}

@test "pending drop-ins are reloaded before precedence proof" {
    eval "$(declare -f systemctl | sed '1s/systemctl/original_systemctl/')"
    systemctl() {
        if [[ "$1" == daemon-reload ]]; then
            SOCKET_DROPINS=/etc/systemd/system/ssh.socket.d/zzzzz-local.conf
        fi
        original_systemctl "$@"
    }
    run ssh_activation_prepare
    [ "$status" -ne 0 ]
    [[ "$output" == *'can be superseded'* ]]
    ! grep -q '^stop ' "$TEST_TMP/actions"
}

@test "dual-stack socket recovery retains IPv4 at a service-only boot" {
    V6ONLY=0 SERVICE_ENABLED=enabled SOCKET_ENABLED=disabled
    ssh_activation_prepare
    [ "$SSH_OLD_ENDPOINTS" = '[::]:22' ]
    grep -qx 'ListenAddress \[::\]:22' "$SSH_RECOVERY_DIR/sshd_config"
    grep -qx 'ListenAddress 0.0.0.0:22' "$SSH_RECOVERY_DIR/sshd_config"
    grep -qx '127.0.0.1 127.0.0.1 22' "$TEST_TMP/policies"
    ssh_activation_recover
    grep -qx 'BindIPv6Only=both' "$SSH_RECOVERY_SOCKET"
    grep -qx 'enable ssh.service' "$TEST_TMP/actions"
    grep -qx 'disable ssh.socket' "$TEST_TMP/actions"
}

@test "IPv6-only socket recovery does not add IPv4" {
    ssh_activation_prepare
    ! grep -q 'ListenAddress 0.0.0.0' "$SSH_RECOVERY_DIR/sshd_config"
    ssh_activation_recover
    grep -qx 'BindIPv6Only=ipv6-only' "$SSH_RECOVERY_SOCKET"
}

@test "unknown and mixed IPv6 socket semantics fail before stop" {
    V6ONLY=unknown
    run ssh_activation_prepare
    [ "$status" -ne 0 ]
    ! grep -q '^stop ' "$TEST_TMP/actions"
    ss() {
        echo 'LISTEN 0 128 [::]:22 [::]:* cgroup:/system.slice/ssh.socket v6only:0'
        echo 'LISTEN 0 128 [::1]:23 [::]:* cgroup:/system.slice/ssh.socket v6only:1'
    }
    run ssh_activation_prepare
    [ "$status" -ne 0 ]
    ! grep -q '^stop ' "$TEST_TMP/actions"
}

@test "existing managed unit overrides remain untouched" {
    for kind in socket service; do
        mkdir -p "$TEST_TMP/etc/systemd/system/ssh.$kind.d"
        path="$TEST_TMP/etc/systemd/system/ssh.$kind.d/zzzz-ridgeguard-recovery.conf"
        echo preserved > "$path"
        run ssh_activation_prepare
        [ "$status" -ne 0 ]
        [ "$(cat "$path")" = preserved ]
        rm "$path"
    done
}
