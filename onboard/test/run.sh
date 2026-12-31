#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
UBUNTU="${UBUNTU:-24.04}"
SUDO_PKG="${SUDO_PKG:-sudo}"
IMAGE="nas-setup-onboard-test:${UBUNTU}-${SUDO_PKG}"
docker build -q --build-arg "UBUNTU=${UBUNTU}" --build-arg "SUDO_PKG=${SUDO_PKG}" -t "$IMAGE" onboard/test >/dev/null
if [ $# -eq 0 ]; then
    mapfile -t files < <(find onboard/test -name '*.bats' | sort)
else
    files=("$@")
fi
for f in "${files[@]}"; do
    [ -n "$f" ] || { echo "測試檔的參數是空的" >&2; exit 1; }
done
docker run --rm --network none --tmpfs /run:mode=755 -v "$PWD:/repo:ro" "$IMAGE" bash -euc '
    mkdir -p /run/sshd
    n="$(bats --count "$@")"
    [ "$n" -gt 0 ] || { echo "沒有找到任何測試" >&2; exit 1; }
    exec bats "$@"
' bash "${files[@]}"
