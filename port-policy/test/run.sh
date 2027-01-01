#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
UBUNTU="${UBUNTU:-26.04}"
ID="$(date +%s)-$$-${RANDOM}"
IMAGE="nas-setup-port-policy-test:${UBUNTU}-${ID}"
NET="port-policy-test-${ID}"
NAME="port-policy-test-${ID}"
cleanup() {
    docker rm -f "$NAME" >/dev/null 2>&1 || true
    docker network rm "$NET" >/dev/null 2>&1 || true
    docker image rm "$IMAGE" >/dev/null 2>&1 || true
}
trap cleanup EXIT
docker build -q --build-arg "UBUNTU=${UBUNTU}" -t "$IMAGE" port-policy/test >/dev/null
docker network create --internal "$NET" >/dev/null
if [ $# -eq 0 ]; then
    mapfile -t files < <(find port-policy/test -name '*.bats' | sort)
else
    files=("$@")
fi
for f in "${files[@]}"; do
    [ -n "$f" ] || { echo "測試檔的參數是空的" >&2; exit 1; }
done
docker run --rm --name "$NAME" --network "$NET" \
    --cap-add NET_ADMIN --cap-add SYS_ADMIN --security-opt apparmor=unconfined \
    --sysctl net.ipv4.ip_forward=1 --sysctl net.ipv6.conf.all.forwarding=1 \
    -v "$PWD:/repo:ro" "$IMAGE" bash -euc '
    n="$(bats --count "$@")"
    [ "$n" -gt 0 ] || { echo "沒有找到任何測試" >&2; exit 1; }
    exec bats "$@"
' bash "${files[@]}"
