#!/usr/bin/env bats

setup() {
    local project_dir
    project_dir="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
    source "$project_dir/lib/fail2ban.sh"
    DUMP_HELPER="$project_dir/tests/unit/helpers/fail2ban-dump.py"
    TEST_TMP="$(mktemp -d)"
    DUMP="$TEST_TMP/dump"
}

teardown() {
    rm -rf "$TEST_TMP"
}

write_action() {
    python3 "$DUMP_HELPER" "$1" "${2:-tcp}" "${3:-nftables}" > "$DUMP"
}

set_action_parameter() {
    python3 - "$@" >> "$DUMP" <<'PY'
import sys
key, value = sys.argv[1:3]
name = sys.argv[3] if len(sys.argv) > 3 else "nftables"
print(repr(["set", "sshd", "action", name, key, value]))
PY
}

replace_action_text() {
    python3 - "$DUMP" "$@" <<'PY'
import ast
import sys
path, key, old, new = sys.argv[1:5]
condition = sys.argv[5] if len(sys.argv) > 5 else ""
with open(path, encoding="utf-8") as stream:
    commands = [ast.literal_eval(line) for line in stream]
command = next(c for c in commands if c[:3] == ["multi-set", "sshd", "action"])
value = dict(command[4])[key]
assert old in value
with open(path, "a", encoding="utf-8") as stream:
    print(repr(["set", "sshd", "action", command[3], key + condition,
                value.replace(old, new)]), file=stream)
PY
}

@test "fail2ban checks resolved numeric service and range action ports" {
    local name ports
    for name in nftables iptables-multiport; do
        for ports in '2222,22,2022' '2022,ssh,2222' 'ssh,2000:2300'; do
            write_action "$ports" tcp "$name"
            run fail2ban_check_ssh_ports 22,2022,2222 "$DUMP"
            [ "$status" -eq 0 ]
        done
    done
}

@test "fail2ban rejects a later override that removes the custom SSH port" {
    write_action 22
    run fail2ban_check_ssh_ports 22,2222 "$DUMP"
    [ "$status" -ne 0 ]
    [ -z "$output" ]
}

@test "fail2ban checks every TCP action and respects later parameter updates" {
    write_action 22,2222
    printf "['set', 'sshd', 'action', 'nftables', 'port', '22']\n" >> "$DUMP"
    run fail2ban_check_ssh_ports 2222 "$DUMP"
    [ "$status" -ne 0 ]
    write_action 22,2222
    python3 "$DUMP_HELPER" 22,2222 tcp iptables-multiport >> "$DUMP"
    run fail2ban_check_ssh_ports 2222 "$DUMP"
    [ "$status" -eq 0 ]
    set_action_parameter port 22 iptables-multiport
    run fail2ban_check_ssh_ports 2222 "$DUMP"
    [ "$status" -ne 0 ]
}

@test "fail2ban refuses empty disabled notification-only and UDP-only coverage" {
    : > "$DUMP"
    run fail2ban_check_ssh_ports 22 "$DUMP"
    [ "$status" -ne 0 ]
    write_action 22
    sed '1d' "$DUMP" > "$TEST_TMP/disabled"
    run fail2ban_check_ssh_ports 22 "$TEST_TMP/disabled"
    [ "$status" -ne 0 ]
    printf "['add', 'sshd', 'systemd']\n['multi-set', 'sshd', 'action', 'mail', [['port', '22']]]\n" > "$DUMP"
    run fail2ban_check_ssh_ports 22 "$DUMP"
    [ "$status" -ne 0 ]
    write_action 22 udp
    run fail2ban_check_ssh_ports 22 "$DUMP"
    [ "$status" -ne 0 ]
}

@test "fail2ban checks conditional IPv6 action port and protocol parameters" {
    for parameter in port protocol; do
        write_action 22,2222
        local value=22
        [[ "$parameter" != protocol ]] || value=udp
        printf "['set', 'sshd', 'action', 'nftables', '%s?family=inet6', '%s']\n" \
            "$parameter" "$value" >> "$DUMP"
        run fail2ban_check_ssh_ports 2222 "$DUMP"
        [ "$status" -ne 0 ]
    done
    write_action 22,2222
    printf "['set', 'sshd', 'action', 'nftables', 'port?family=inet6', '2222']\n" >> "$DUMP"
    run fail2ban_check_ssh_ports 2222 "$DUMP"
    [ "$status" -eq 0 ]
}

@test "fail2ban rejects unknown ports malformed dumps and never prints action credentials" {
    local ports
    for ports in SECRET unknown-service-name-xyz 0 65536 2222:22 '<port>'; do
        write_action "$ports"
        run fail2ban_check_ssh_ports 22 "$DUMP"
        [ "$status" -ne 0 ]
        [ -z "$output" ]
    done
    printf '%s\n' 'SECRET invalid configuration' > "$DUMP"
    run fail2ban_check_ssh_ports 22 "$DUMP"
    [ "$status" -ne 0 ]
    [ -z "$output" ]
}

@test "notification and application-profile actions cannot prove SSH port coverage" {
    local action
    for action in sendmail-whois ufw; do
        printf "['add', 'sshd', 'systemd']\n" > "$DUMP"
        printf "['multi-set', 'sshd', 'action', '%s', [['actname', '%s'], ['port', '22,2222'], ['protocol', 'tcp'], ['application', 'OpenSSH']]]\n" \
            "$action" "$action" >> "$DUMP"
        run fail2ban_check_ssh_ports 22,2222 "$DUMP"
        [ "$status" -ne 0 ]
    done
}

@test "fail2ban rejects unsupported modes and selector parameters" {
    local name
    for name in nftables iptables-multiport; do
        write_action 22,2222 tcp "$name"
        set_action_parameter type custom "$name"
        run fail2ban_check_ssh_ports 2222 "$DUMP"
        [ "$status" -ne 0 ]
        write_action 22,2222 tcp "$name"
        set_action_parameter application OpenSSH "$name"
        run fail2ban_check_ssh_ports 2222 "$DUMP"
        [ "$status" -ne 0 ]
    done
}

@test "fail2ban checks expanded nftables selectors and input hook without Init selectors" {
    write_action 22,2222
    replace_action_text actionstart "\$proto dport" 'tcp sport'
    run fail2ban_check_ssh_ports 2222 "$DUMP"
    [ "$status" -ne 0 ]
    write_action 22,2222
    replace_action_text actionstart "echo '22,2222'" "echo '22'"
    run fail2ban_check_ssh_ports 2222 "$DUMP"
    [ "$status" -ne 0 ]
    write_action 22,2222
    replace_action_text actionstart 'hook input' 'hook output'
    run fail2ban_check_ssh_ports 2222 "$DUMP"
    [ "$status" -ne 0 ]
    write_action 22,2222
    set_action_parameter chain_hook output
    run fail2ban_check_ssh_ports 2222 "$DUMP"
    [ "$status" -ne 0 ]
}

@test "fail2ban rejects expanded iptables output chains interface selectors and stale ports" {
    local replacement
    for replacement in 'OUTPUT -p' 'INPUT -i eth0 -p'; do
        write_action 22,2222 tcp iptables-multiport
        replace_action_text actionstart 'INPUT -p' "$replacement"
        run fail2ban_check_ssh_ports 2222 "$DUMP"
        [ "$status" -ne 0 ]
    done
    write_action 22,2222 tcp iptables-multiport
    replace_action_text actionstart '--dports 22,2222' '--dports 22'
    run fail2ban_check_ssh_ports 2222 "$DUMP"
    [ "$status" -ne 0 ]
}

@test "fail2ban checks expanded protocol loops even when Init says TCP" {
    local name
    for name in nftables iptables-multiport; do
        write_action 22,2222 tcp "$name"
        replace_action_text actionstart "echo 'tcp'" "echo 'udp'"
        run fail2ban_check_ssh_ports 2222 "$DUMP"
        [ "$status" -ne 0 ]
    done
}

@test "fail2ban rejects nonblocking verdicts and selector overrides for each family" {
    local name condition
    for name in nftables iptables-multiport; do
        for condition in '' '?family=inet6'; do
            write_action 22,2222 tcp "$name"
            set_action_parameter "blocktype$condition" ACCEPT "$name"
            run fail2ban_check_ssh_ports 2222 "$DUMP"
            [ "$status" -ne 0 ]
            [ -z "$output" ]
            write_action 22,2222 tcp "$name"
            if [[ "$name" == iptables-multiport ]]; then
                replace_action_text actionstart '--dports 22,2222' '--dports 22' "$condition"
            else
                replace_action_text actionstart "echo '22,2222'" "echo '22'" "$condition"
            fi
            run fail2ban_check_ssh_ports 2222 "$DUMP"
            [ "$status" -ne 0 ]
        done
    done
}

@test "fail2ban permits extra unknown actions only with supported firewall coverage" {
    write_action 22,2222
    printf "['multi-set', 'sshd', 'action', 'custom', [['port', '22'], ['protocol', 'tcp']]]\n" >> "$DUMP"
    run fail2ban_check_ssh_ports 2222 "$DUMP"
    [ "$status" -eq 0 ]
}
