#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
ID="par-$$-$RANDOM"
PFX="lftest-$ID"
export LF_TEST_NET=$((RANDOM % 48))
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

FAILED=0
check() {
    if [ "$2" = "$3" ]; then
        echo "ok      $1"
    else
        echo "not ok  $1"
        echo "        預期:$2"
        echo "        實際:$3"
        FAILED=1
    fi
}

LF_TEST_ID="$ID-a" bash run.sh >"$tmp/a" 2>&1 &
pid_a=$!
LF_TEST_ID="$ID-b" bash run.sh >"$tmp/b" 2>&1 &
pid_b=$!

check_run() {
    local rc=0 count
    wait "$2" || rc=$?
    count="$(grep -c '^ok ' "$tmp/$1" || true)"
    check "第 $1 份 run.sh 的結束碼" 0 "$rc"
    check "第 $1 份通過的項目超過 50 項" yes "$([ "$count" -gt 50 ] && echo yes || echo no)"
    if ((rc != 0 || count <= 50)); then
        grep -A2 '^not ok ' "$tmp/$1" || tail -n 20 "$tmp/$1"
    fi
}
check_run a "$pid_a"
check_run b "$pid_b"

containers="$(docker ps -a --format '{{.Names}}')"
networks="$(docker network ls --format '{{.Name}}')"
volumes="$(docker volume ls --format '{{.Name}}')"
check "沒留下測試容器" "" "$(grep -F "$PFX" <<<"$containers" || true)"
check "沒留下測試網路" "" "$(grep -F "$PFX" <<<"$networks" || true)"
check "沒留下測試 volume" "" "$(grep -F "$PFX" <<<"$volumes" || true)"

exit "$FAILED"
