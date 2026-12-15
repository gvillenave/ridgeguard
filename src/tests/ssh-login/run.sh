#!/usr/bin/env bash
# Regression: locked root accounts must retain key-only SSH access.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
RUN_ID="$(date +%s)-$$"
IMAGE="ridgeguard-ssh-login-regression:$RUN_ID"
CONTAINER="ridgeguard-ssh-login-regression-$RUN_ID"

cleanup() {
    docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
    docker image rm "$IMAGE" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "REGRESSION: locked root accounts must accept authorized keys after restart."
echo "No host ports, host mounts, or runtime network access."
docker build -t "$IMAGE" -f "$SCRIPT_DIR/Dockerfile" "$REPO_ROOT"
docker run --name "$CONTAINER" --network none "$IMAGE"
