#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
UBUNTU="${UBUNTU:-24.04}"
ID="fleet-$$-$RANDOM"
IMAGE="nas-setup-onboard-test:${ID}"
NET="$ID"; VOL="$ID-keys"
HOSTS=(host-a host-b host-c)
cleanup() {
    local h
    for h in "${HOSTS[@]}"; do docker rm -f "$ID-$h" >/dev/null 2>&1 || true; done
    docker network rm "$NET" >/dev/null 2>&1 || true
    docker volume rm "$VOL" >/dev/null 2>&1 || true
    docker image rm "$IMAGE" >/dev/null 2>&1 || true
}
trap cleanup EXIT
docker build -q --build-arg "UBUNTU=${UBUNTU}" -t "$IMAGE" onboard/test >/dev/null
docker network create --internal "$NET" >/dev/null
docker volume create "$VOL" >/dev/null
docker run --rm -v "$VOL:/keys" "$IMAGE" bash -euc '
    for k in login admin other; do ssh-keygen -q -t ed25519 -N "" -C "$k" -f "/keys/$k"; done
    chmod 600 /keys/*'
for h in "${HOSTS[@]}"; do
    v=normal; [ "$h" = host-c ] && v=odd
    docker run -d --name "$ID-$h" --hostname "$h" --network "$NET" --network-alias "$h" \
        -v "$PWD:/repo:ro" -v "$VOL:/keys:ro" "$IMAGE" bash /repo/onboard/test/fleet/host.sh "$v" >/dev/null
done
ready() { [[ "$(docker logs "$ID-$1" 2>&1)" == *"Server listening"* ]]; }
for h in "${HOSTS[@]}"; do
    for _ in $(seq 60); do
        ready "$h" && break
        [ "$(docker inspect -f '{{.State.Running}}' "$ID-$h")" = true ] || break
        sleep 0.5
    done
    ready "$h" || { echo "$h 的 sshd 沒有啟動" >&2; docker logs "$ID-$h"; exit 1; }
done
docker run --rm --network "$NET" -v "$PWD:/repo:ro" -v "$VOL:/keys:ro" -e FLEET_KEY=/keys/login "$IMAGE" \
    bats onboard/test/fleet/hosts.bats
