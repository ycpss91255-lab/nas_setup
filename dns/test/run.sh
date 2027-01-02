#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
WORK="$(mktemp -d "$PWD/.work.XXXXXX")"
export WORK
dc() { docker compose --project-directory . -f ../compose.yaml -f compose.test.yaml "$@"; }
read -r LOCK_IMAGE LOCK_DIGEST LOCK_ID < ../images.lock
PULLED=0
cleanup() {
    dc down -v --rmi local >/dev/null 2>&1 || true
    [ "$PULLED" = 0 ] || docker image rm "$LOCK_IMAGE" "${LOCK_IMAGE%:*}@$LOCK_DIGEST" >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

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

check "compose.yaml 的映像檔和 images.lock 一致" "$LOCK_IMAGE" "$(awk '$1 == "image:" {print $2}' ../compose.yaml)"
check "compose.yaml 不自動拉映像檔" never "$(awk '$1 == "pull_policy:" {print $2}' ../compose.yaml)"
[ "$FAILED" = 0 ] || exit 1
if ! docker image inspect "$LOCK_IMAGE" >/dev/null 2>&1; then
    docker pull -q "${LOCK_IMAGE%:*}@$LOCK_DIGEST" >/dev/null
    docker tag "${LOCK_IMAGE%:*}@$LOCK_DIGEST" "$LOCK_IMAGE"
    PULLED=1
fi
source ../../tools/images-common.sh
docker save "$LOCK_IMAGE" > "$WORK/image.tar"
check "本機的 CoreDNS 映像檔和 images.lock 一致" "$LOCK_ID" "$(tar_image_id "$WORK/image.tar")"
rm -f "$WORK/image.tar"
[ "$FAILED" = 0 ] || exit 1

dig_status() { dc exec -T client dig +tries=1 +time=5 @192.0.2.2 "$@" | sed -n 's/.*status: \([A-Z]*\),.*/\1/p'; }
dig_short() { dc exec -T client dig +short +tries=1 +time=5 @192.0.2.2 "$@"; }
gateway_requests() { local g; for g in 192.0.2.1 192.0.2.3; do dc exec -T client curl -s "$g:9153/metrics"; done | awk '/^coredns_dns_requests_total/ {s += $2} END {print s + 0}'; }

start() {
    rm -rf "$WORK/dns" "$WORK/gateway"
    mkdir -p "$WORK/dns" "$WORK/gateway"
    cp ../Corefile.example "$WORK/dns/Corefile"
    cp ../lab.hosts.example "$WORK/dns/lab.hosts"
    cp ../reverse.db.example "$WORK/dns/reverse.db"
    printf '%s\n' "$1" > "$WORK/gateway/Corefile"
    chmod -R a+rX "$WORK"
    [ -z "${2:-}" ] || chmod "$2" "$WORK/dns/lab.hosts"
    dc up -d --build --force-recreate >"$WORK/up.log" 2>&1 || { cat "$WORK/up.log"; exit 1; }
    sleep 3
}

ANSWERING='. {
    hosts {
        192.0.2.80 example.com
        192.0.2.81 intra.corp.example
        fallthrough
    }
    prometheus 0.0.0.0:9153
}'
LOOPING='. {
    forward . 192.0.2.2
    prometheus 0.0.0.0:9153
}'

start "$ANSWERING"
check "正查" 192.0.2.21 "$(dig_short node-01.lab.internal)"
check "TCP 正查" 192.0.2.21 "$(dig_short +tcp node-01.lab.internal)"
check "反查" node-01.lab.internal. "$(dig_short -x 192.0.2.21)"
check "只有 IPv4 的名稱查 AAAA:狀態" NOERROR "$(dig_status node-01.lab.internal AAAA)"
check "只有 IPv4 的名稱查 AAAA:沒有答案" "" "$(dig_short node-01.lab.internal AAAA)"
check "不存在的名稱" NXDOMAIN "$(dig_status nope.lab.internal)"
check "不存在的反查" NXDOMAIN "$(dig_status -x 192.0.2.99)"
check "不存在的反查帶 SOA(權威回覆)" yes "$(dc exec -T client dig +tries=1 +time=5 @192.0.2.2 -x 192.0.2.98 +noall +authority | grep -q 'IN[[:space:]]*SOA' && echo yes || echo no)"
check "不存在的反查不記錯誤" 0 "$(docker logs nas-setup-dns-test 2>&1 | grep -c 'no next plugin found' || true)"
check "外部名稱轉給閘道" 192.0.2.80 "$(dig_short example.com)"
check "公司網域轉給公司 DNS" 192.0.2.81 "$(dig_short intra.corp.example)"
sh ../set-upstream.sh --corefile "$WORK/dns/Corefile" --upstream 192.0.2.9 --no-restart >/dev/null
dc restart dns >/dev/null 2>&1
sleep 3
check "上游換成不通的位址後，公司網域仍可查" 192.0.2.81 "$(dig_short intra.corp.example)"
check "上游換成不通的位址後，外部名稱回 SERVFAIL" SERVFAIL "$(dc exec -T client dig +tries=1 +time=15 @192.0.2.2 example.com | sed -n 's/.*status: \([A-Z]*\),.*/\1/p')"
check "上游換成不通的位址後，實驗室名稱仍可查" 192.0.2.21 "$(dig_short node-01.lab.internal)"
check "不是用 root 執行" 65532 "$(docker inspect -f '{{.State.Pid}}' nas-setup-dns-test | xargs -I{} awk '/^Uid:/ {print $2}' /proc/{}/status)"

start "$ANSWERING" 000
check "lab.hosts 讀不到時,外部名稱仍可查" 192.0.2.80 "$(dig_short example.com)"

start "$LOOPING"
for i in 1 2 3; do
    check "閘道把查詢轉回來時很快回覆($i)" REFUSED "$(dig_status "loop$i.example.com" || true)"
done
sleep 2
n="$(gateway_requests)"
check "迴圈的查詢數有上限(實際 $n)" yes "$([ "$n" -gt 0 ] && [ "$n" -le 5000 ] && echo yes || echo no)"
check "迴圈時實驗室名稱仍可查" 192.0.2.21 "$(dig_short node-01.lab.internal)"

bash deploy.sh || FAILED=1
exit "$FAILED"
