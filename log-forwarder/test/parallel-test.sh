#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
TAG="lfpar-$$-$RANDOM"
WORK="$(mktemp -d "$PWD/.par.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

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

render() {
    LF_TEST_PROJECT="$1" INCLUDE_PROJECTS=x docker compose --project-directory . -f ../compose.yaml -f compose.test.yaml config --format json 2>/dev/null || echo '{}'
}
A="$(render "$TAG-a")"
B="$(render "$TAG-b")"
fwd_name() { jq -r '.services.forwarder.container_name // (.name + "-forwarder-1")' <<<"$1"; }

check "compose 專案名跟著 LF_TEST_PROJECT" "$TAG-a $TAG-b" "$(jq -r .name <<<"$A") $(jq -r .name <<<"$B")"
check "轉送容器名稱不寫死" null "$(jq -r .services.forwarder.container_name <<<"$A")"
check "兩份測試的轉送容器名稱不同" yes "$([ "$(fwd_name "$A")" != "$(fwd_name "$B")" ] && echo yes || echo no)"
check "測試網路不寫死網段" "" "$(jq -r '[.networks[]?.ipam.config[]?.subnet // empty] | join(" ")' <<<"$A")"
check "測試容器不寫死 IP" "" "$(jq -r '[.services[].networks // {} | .[]? | select(. != null) | .ipv4_address // empty] | join(" ")' <<<"$A")"
check "run.sh 不寫死轉送容器名稱" 0 "$(grep -c 'nas-setup-log-forwarder-test' run.sh || true)"
check "run.sh 的專案名可用 LF_TEST_PROJECT 指定" yes "$(grep -q 'LF_TEST_PROJECT' run.sh && echo yes || echo no)"

if [ "$FAILED" -ne 0 ]; then
    echo "名稱檢查沒過，不實際並行(避免刪到別的測試的容器)"
    exit 1
fi

LF_TEST_PROJECT="$TAG-a" bash run.sh > "$WORK/run-a.log" 2>&1 & pa=$!
LF_TEST_PROJECT="$TAG-b" bash run.sh > "$WORK/run-b.log" 2>&1 & pb=$!
bash deploy-test.sh > "$WORK/deploy-a.log" 2>&1 & da=$!
bash deploy-test.sh > "$WORK/deploy-b.log" 2>&1 & db=$!
ra=0; wait "$pa" || ra=$?
rb=0; wait "$pb" || rb=$?
rda=0; wait "$da" || rda=$?
rdb=0; wait "$db" || rdb=$?

for x in run-a run-b deploy-a deploy-b; do
    grep -a '^not ok' -A2 "$WORK/$x.log" | sed "s/^/[$x] /" || true
done
check "同時跑兩份 run.sh:第一份通過" 0 "$ra"
check "同時跑兩份 run.sh:第二份通過" 0 "$rb"
check "同時跑兩份 deploy-test.sh:第一份通過" 0 "$rda"
check "同時跑兩份 deploy-test.sh:第二份通過" 0 "$rdb"
check "兩份都有實際檢查" yes "$([ "$(grep -c '^ok' "$WORK/run-a.log")" -gt 50 ] && [ "$(grep -c '^ok' "$WORK/run-b.log")" -gt 50 ] && echo yes || echo no)"
check "跑完不留容器" "" "$(docker ps -aq --filter "name=$TAG" | tr '\n' ' ' | sed 's/ $//')"
check "跑完不留網路" "" "$(docker network ls -q --filter "name=$TAG" | tr '\n' ' ' | sed 's/ $//')"
check "跑完不留 volume" "" "$(docker volume ls -q --filter "name=$TAG" | tr '\n' ' ' | sed 's/ $//')"

exit "$FAILED"
