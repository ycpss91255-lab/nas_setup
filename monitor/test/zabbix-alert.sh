#!/usr/bin/env bash
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
P="${PROJECT:-zbxalert}"
DNS_IMAGE=coredns/coredns:1.15.0
MAIL_IMAGE=axllent/mailpit:v1.21
PY=python:3.13-alpine
ADMIN_PW=Quite-Long-Pw-98765
WORK="${WORK:-$(mktemp -d)}"
Z="$WORK/share/Container/monitor/zabbix"
FAILED=0

command -v docker >/dev/null || { echo "需要 docker" >&2; exit 1; }
[ -d "$WORK" ] && [ -z "$(ls -A "$WORK")" ] || { echo "WORK 要是空的資料夾: $WORK" >&2; exit 1; }

compose() { docker compose -p "$P" -f "$WORK/compose.yaml" -f "$WORK/compose.test.yaml" "$@"; }

cleanup() {
    [ ! -f "$WORK/compose.yaml" ] || compose down -v --remove-orphans >/dev/null 2>&1 || true
    docker run --rm -v "$WORK:/w" "$PY" sh -c 'rm -rf /w/* /w/.[!.]*' >/dev/null 2>&1 || true
    rmdir "$WORK" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM

check() {
    local name="$1"; shift
    if "$@"; then echo "ok   - $name"; else echo "FAIL - $name"; FAILED=1; fi
}

wait_log() {
    local i
    for i in $(seq 100); do
        if docker logs "$1" 2>&1 | grep -q "$2"; then return 0; fi
        [ "$(docker inspect -f '{{.State.ExitCode}}' "$1")" = 0 ] || break
        sleep 3
    done
    echo "沒有等到 $1: $2" >&2
    docker logs --tail 20 "$1" >&2 || true
    return 1
}

alert() { compose run --rm --no-deps alert python -u /opt/zabbix/zabbix-alert.py "$@" 2>&1; }

zcheck() {
    compose run --rm --no-deps -v "$REPO/monitor/test/zabbix-alert-check.py:/check.py:ro" \
        alert python -u /check.py "$@"
}

write_env() {
    cat > "$Z/alert.env" <<ENV
LAB_DNS_SERVER=$DNS_IP
LAB_DNS_NAME=nas.lab.test
LAB_DNS_EXPECT=$1
LAB_DNS_INTERVAL=10s
LAB_DNS_NODATA=1m
NAS_ADDRESS=$MAIL_IP
NAS_TCP_PORTS=1025
NAS_INTERVAL=10s
SMTP_SERVER=mail
SMTP_PORT=1025
SMTP_SECURITY=none
SMTP_FROM=zabbix@example.com
ALERT_TO=ops@example.com
ENV
}

mkdir -p "$Z/secrets/provision" "$WORK/share/monitor-data/zabbix" "$WORK/dns"
cp "$REPO"/monitor/zabbix/{ldap.conf,zabbix-setup.py,zabbix-provision.py,zabbix-alert.py} "$Z/"
printf 'admins test-admins super\nlab test-users node-.*\n' > "$Z/access"
printf -- "- targets: ['192.0.2.21:9100']\n  labels:\n    host: node-1\n" > "$Z/nodes.yml"
printf 'test-db-password' > "$Z/secrets/db_password"
printf '%s' "$ADMIN_PW" > "$Z/secrets/admin_password"
printf 'test-bind-password' > "$Z/secrets/ldap_bind_password"
chmod 644 "$Z"/secrets/*_password
: > "$Z/alert.env"
printf 'lab.test {\n    hosts /etc/coredns/lab.hosts\n}\n' > "$WORK/dns/Corefile"
printf '192.0.2.10 nas.lab.test\n192.0.2.11 other.lab.test\n' > "$WORK/dns/lab.hosts"
sed -e "s#/share/#$WORK/share/#g" -e "s#container_name: zabbix-#container_name: $P-#" \
    -e '/8081:8080/d' -e '/^    ports:$/d' -e 's#LDAP_HOST: ""#LDAP_HOST: "192.0.2.10"#' \
    "$REPO/monitor/zabbix/compose.yaml" > "$WORK/compose.yaml"
cat > "$WORK/compose.test.yaml" <<YAML
services:
  dns:
    image: $DNS_IMAGE
    container_name: $P-dns
    command: ["-conf", "/etc/coredns/Corefile"]
    volumes:
      - $WORK/dns:/etc/coredns:ro
  mail:
    image: $MAIL_IMAGE
    container_name: $P-mail
YAML

for i in "$DNS_IMAGE" "$MAIL_IMAGE" "$PY"; do docker image inspect "$i" >/dev/null 2>&1 || docker pull -q "$i" >/dev/null; done

compose up -d >/dev/null 2>&1
check "zabbix-setup 跑得完" wait_log "$P-setup" 'setup done'
check "設定檔是空的時只做 self、其他略過" wait_log "$P-alert" 'alert done: self (skipped dns, nas, mail)'

DNS_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$P-dns")"
MAIL_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$P-mail")"
write_env 192.0.2.10

OUT="$(alert all || true)"; echo "$OUT" | sed 's/^/    /'
check "zabbix-alert all 跑完四項" grep -q 'alert done: dns, nas, self, mail$' <<<"$OUT"
check "item / trigger / media / action 都建好" zcheck config
BEFORE="$(zcheck snapshot)"
alert all >/dev/null
AFTER="$(zcheck snapshot)"
check "重跑結果不變" test "$BEFORE" = "$AFTER"
OUT="$(alert dns || true)"
check "可以只跑單一項(dns)" grep -q 'alert done: dns$' <<<"$OUT"
check "DNS 的 item 有值(UDP、TCP 都回 1)" zcheck healthy "Lab DNS" 180 \
    'net.dns[{$LAB_DNS_SERVER},{$LAB_DNS_NAME},A,2,2,udp]=1' 'net.dns[{$LAB_DNS_SERVER},{$LAB_DNS_NAME},A,2,2,tcp]=1'
check "NAS 的 item 有值(ping、TCP 都是 1)" zcheck healthy "NAS" 180 \
    'icmpping[{$NAS_ADDRESS},3]=1' 'net.tcp.service[tcp,{$NAS_ADDRESS},1025]=1'
check "DNS 正常時 UDP trigger 為 OK" zcheck trigger "Lab DNS" "Lab DNS: no answer over UDP" 0 120
check "DNS 正常時答案 trigger 為 OK" zcheck trigger "Lab DNS" "Lab DNS: wrong answer" 0 120
check "NAS 檢查為 OK" zcheck trigger "NAS" "NAS: no ICMP reply" 0 120
zcheck items "Lab DNS" | sed 's/^/    /'

write_env 192.0.2.99
alert dns >/dev/null
check "答案不對時 trigger 觸發" zcheck trigger "Lab DNS" "Lab DNS: wrong answer" 1 120
check "觸發後寄出告警信" zcheck mail "Lab DNS: wrong answer" 120
write_env 192.0.2.10
alert dns >/dev/null
check "答案改回後恢復" zcheck trigger "Lab DNS" "Lab DNS: wrong answer" 0 120

docker stop -t 1 "$P-dns" >/dev/null
check "DNS 停掉時 UDP trigger 觸發" zcheck trigger "Lab DNS" "Lab DNS: no answer over UDP" 1 120
check "DNS 停掉時 TCP trigger 觸發" zcheck trigger "Lab DNS" "Lab DNS: no answer over TCP" 1 120

: > "$Z/alert.env"
OUT="$(alert mail || true)"
check "單獨跑 mail 但沒有設定時報錯" grep -q 'error: mail: SMTP_SERVER, SMTP_FROM, ALERT_TO not set' <<<"$OUT"
check "zabbix 沒有掛 docker socket" sh -c "! grep -q docker.sock '$REPO/monitor/zabbix/compose.yaml'"
check "zabbix-agent 不對外開埠" sh -c "! sed -n '/^  agent:/,/^  [a-z]/p' '$REPO/monitor/zabbix/compose.yaml' | grep -q ports"

[ "$FAILED" = 0 ] && echo "全部通過" || { echo "有失敗"; exit 1; }
