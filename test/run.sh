#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
UBUNTU="${UBUNTU:-26.04}"
IMAGE="nas-setup-test:${UBUNTU}"
if [ $# -eq 0 ] || [ "$1" = --list ]; then
    mapfile -t files < <(find . \( -path ./.git -o -path ./onboard -o -path ./jump -o -path ./gateway -o -path ./welcome-mail -o -path ./port-policy -o -path ./login-watch -o -path ./syslog-watch \) -prune -o -name '*.bats' -print | sort)
else
    files=("$@")
fi
if [ "${1:-}" = --list ]; then
    printf '%s\n' "${files[@]}"
    exit 0
fi
docker build -q --build-arg "UBUNTU=${UBUNTU}" -t "$IMAGE" test >/dev/null
for f in "${files[@]}"; do
    [ -n "$f" ] || { echo "測試檔的參數是空的" >&2; exit 1; }
done
docker run --rm --network none -v "$PWD:/repo:ro" "$IMAGE" bash -euc '
    n="$(bats --count "$@")"
    [ "$n" -gt 0 ] || { echo "沒有找到任何測試" >&2; exit 1; }
    exec bats "$@"
' bash "${files[@]}"
