#!/usr/bin/env bash
# Run real UFW checks in a disposable systemd container.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
RUN_ID="$(date +%s)-$$"
IMAGE="ridgeguard-ssh-firewall:$RUN_ID"
CONTAINER="ridgeguard-ssh-firewall-$RUN_ID"
cleanup() {
    local status=$?
    if [[ "$status" != 0 ]]; then
        docker logs --tail 80 "$CONTAINER" >&2 || true
    fi
    docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
    docker image rm "$IMAGE" >/dev/null 2>&1 || true
    exit "$status"
}
trap cleanup EXIT

docker build -t "$IMAGE" -f "$REPO_ROOT/src/tests/ssh-boot/Dockerfile" "$REPO_ROOT"
docker run -d --name "$CONTAINER" --network none \
    --privileged --cgroupns private --tmpfs /run --tmpfs /run/lock --tmpfs /tmp \
    "$IMAGE" >/dev/null
ready=0
for ((attempt = 0; attempt < 90; attempt++)); do
    state="$(docker exec "$CONTAINER" systemctl is-system-running 2>/dev/null || true)"
    if [[ "$state" == running || "$state" == degraded ]]; then
        ready=1
        break
    fi
    sleep 1
done
[[ "$ready" == 1 ]]
docker exec "$CONTAINER" bash /opt/ridgeguard/tests/ssh-firewall/check.sh
