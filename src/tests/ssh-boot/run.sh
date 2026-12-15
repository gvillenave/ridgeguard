#!/usr/bin/env bash
# Test two systemd boots. Containers share the Docker host kernel.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
RUN_ID="$(date +%s)-$$"
IMAGE="ridgeguard-ssh-boot:$RUN_ID"
NETWORK="ridgeguard-ssh-boot-$RUN_ID"
TARGET="ridgeguard-ssh-boot-target-$RUN_ID"
CLIENT="ridgeguard-ssh-boot-client-$RUN_ID"
KEYS="ridgeguard-ssh-boot-keys-$RUN_ID"
cleanup() {
    local status=$?
    if [[ "$status" != 0 ]]; then
        docker logs --tail 80 "$TARGET" >&2 || true
        docker exec "$TARGET" journalctl -b -u ssh.service -u ssh.socket \
            -u fail2ban.service --no-pager -n 80 >&2 || true
        docker exec "$TARGET" systemctl cat ssh.socket ssh.service >&2 || true
    fi
    docker rm -f "$CLIENT" "$TARGET" >/dev/null 2>&1 || true
    docker volume rm "$KEYS" >/dev/null 2>&1 || true
    docker network rm "$NETWORK" >/dev/null 2>&1 || true
    docker image rm "$IMAGE" >/dev/null 2>&1 || true
    exit "$status"
}
trap cleanup EXIT

wait_for_boot() {
    local attempt state
    for ((attempt = 0; attempt < 90; attempt++)); do
        state="$(docker exec "$TARGET" systemctl is-system-running 2>/dev/null || true)"
        if [[ "$state" == running || "$state" == degraded ]]; then
            return 0
        fi
        sleep 1
    done
    docker logs "$TARGET" >&2
    echo "FAIL: systemd did not complete boot" >&2
    return 1
}

login() {
    local port="$1" output
    output="$(docker run --rm --name "$CLIENT" --network "$NETWORK" \
        --mount "type=volume,src=$KEYS,dst=/keys,readonly" \
        --entrypoint ssh "$IMAGE" -4 -F /dev/null -i /keys/id_ed25519 \
        -o BatchMode=yes -o IdentitiesOnly=yes -o IdentityAgent=none \
        -o ControlMaster=no -o ControlPath=none \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR -o ConnectTimeout=10 \
        -p "$port" root@target id -u)"
    [[ "$output" == 0 ]]
}

login_ipv6() {
    local output
    output="$(docker exec "$TARGET" ssh -6 -F /dev/null -i /keys/id_ed25519 \
        -o BatchMode=yes -o IdentitiesOnly=yes -o IdentityAgent=none \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR -o ConnectTimeout=10 -p 22 root@::1 id -u)"
    [[ "$output" == 0 ]]
}

echo "This test needs privileged Docker containers with private cgroup namespaces."
echo "No host ports, host bind mounts, or external runtime network access."
echo "It tests full systemd shutdown/start, not a separate kernel reboot."
docker build -t "$IMAGE" -f "$SCRIPT_DIR/Dockerfile" "$REPO_ROOT"
docker network create --internal "$NETWORK" >/dev/null

for scenario in success collision late-socket late-service; do
for mode in socket service mixed; do
    [[ "$mode" != mixed || "$scenario" == collision ]] || continue
    [[ "$scenario" != late-* || "$mode" == socket ]] || continue
    port=2222
    [[ "$mode" != service ]] || port=2022
    docker volume create "$KEYS" >/dev/null
    docker run -d --name "$TARGET" --hostname target --network "$NETWORK" \
        --network-alias target --privileged --cgroupns private \
        --tmpfs /run --tmpfs /run/lock --tmpfs /tmp \
        --mount "type=volume,src=$KEYS,dst=/keys" "$IMAGE" >/dev/null
    wait_for_boot
    docker exec "$TARGET" bash /opt/prepare-ssh.sh "$mode" "$port" "$scenario"
    login_port="$port"
    [[ "$scenario" == success ]] || login_port=22
    login "$login_port"
    if [[ "$mode" == mixed ]]; then login_ipv6; fi
    echo "PASS: $scenario $mode SSH key login on $login_port before shutdown"
    if [[ "$scenario" == late-* ]]; then
        docker rm -f "$TARGET" >/dev/null
        docker volume rm "$KEYS" >/dev/null
        continue
    fi

    docker stop --time 30 "$TARGET" >/dev/null
    docker start "$TARGET" >/dev/null
    wait_for_boot
    if [[ "$scenario" == success ]]; then
        docker exec "$TARGET" bash -c '
        set -euo pipefail
        cd /opt/ridgeguard
        source lib/common.sh
        source lib/ssh.sh
        ssh_check_root_access
        ufw status | grep -E "^${1}/tcp[[:space:]]+ALLOW"
        fail2ban-client status sshd
        ' bash "$port"
    else
        service_enabled=disabled socket_enabled=enabled
        if [[ "$mode" == service || "$mode" == mixed ]]; then service_enabled=enabled socket_enabled=disabled; fi
        docker exec "$TARGET" bash -c '
            set -euo pipefail
            [[ "$(systemctl is-enabled ssh.service || true)" == "$1" ]]
            [[ "$(systemctl is-enabled ssh.socket || true)" == "$2" ]]
        ' bash "$service_enabled" "$socket_enabled"
    fi
    login "$login_port"
    if [[ "$mode" == mixed ]]; then login_ipv6; fi
    echo "PASS: $scenario $mode SSH key login on $login_port after second boot"
    docker rm -f "$TARGET" >/dev/null
    docker volume rm "$KEYS" >/dev/null
done
done
