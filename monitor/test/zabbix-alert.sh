#!/usr/bin/env bash
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
P="${PROJECT:-zbxalert}"
DNS_IMAGE=coredns/coredns:1.15.0
MAIL_IMAGE=axllent/mailpit:v1.21
PY=python:3.13.18-alpine
ADMIN_PW=Quite-Long-Pw-98765
WORK="$(realpath "${WORK:-$(mktemp -d)}")"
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
LAB_DNS_INTERVAL=${DNS_INTERVAL:-10s}
NAS_ADDRESS=$MAIL_IP
NAS_TCP_PORTS=1025
NAS_INTERVAL=10s
SMTP_SERVER=mail
SMTP_PORT=1025
SMTP_SECURITY=none
SMTP_FROM=zabbix@example.com
ALERT_TO=ops@example.com
${2:-}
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

for i in "$DNS_IMAGE" "$MAIL_IMAGE" "$PY" $(awk 'NF && $1 !~ /^#/ {print $1}' "$REPO/monitor/zabbix/images.lock" 2>/dev/null); do docker image inspect "$i" >/dev/null 2>&1 || docker pull -q "$i" >/dev/null; done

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
zcheck add-iface "Lab DNS" >/dev/null
alert dns >/dev/null
check "主機上別的介面保留" zcheck iface-kept "Lab DNS"
zcheck foreign-add NAS >/dev/null
OUT="$(alert nas || true)"
check "NAS 連了別的範本、有別的 macro 時 nas 仍跑得完" grep -q 'alert done: nas$' <<<"$OUT"
check "別的範本的 item 和別的 macro(含 secret)都保留" zcheck foreign-kept NAS
zcheck untag NAS >/dev/null
zcheck rename-group Services Services-renamed >/dev/null
OUT="$(alert nas || true)"
check "沒有 managed-by tag 的同名主機拒絕接管" grep -q 'error: host NAS exists but has no tag managed-by=zabbix-alert' <<<"$OUT"
check "拒絕接管時不建立任何東西(host group)" zcheck group-absent Services
OUT="$(alert all || true)"
check "all 時先檢查所有主機的 tag,dns 也不動" bash -c "grep -q 'error: host NAS exists but has no tag' <<<\"\$1\" && ! grep -q 'dns: Lab DNS' <<<\"\$1\"" _ "$OUT"
zcheck rename-group Services-renamed Services >/dev/null || true
zcheck retag NAS >/dev/null
check "DNS 的 item 有值(UDP、TCP 都回 1)" zcheck healthy "Lab DNS" 180 \
    'net.dns[{$LAB_DNS_SERVER},{$LAB_DNS_NAME},A,2,2,udp]=1' 'net.dns[{$LAB_DNS_SERVER},{$LAB_DNS_NAME},A,2,2,tcp]=1' \
    'zabbix[host,agent,available]=1'
check "zabbix-agent 只允許 net.dns(agent.ping 被拒)" sh -c "docker exec '$P-agent' zabbix_agent2 -c /etc/zabbix/zabbix_agent2.conf -t agent.ping 2>&1 | grep -q 'Unsupported item key'"
check "NAS 的 item 有值(ping、TCP 都是 1)" zcheck healthy "NAS" 180 \
    'icmpping[{$NAS_ADDRESS},3]=1' 'net.tcp.service[tcp,{$NAS_ADDRESS},1025]=1'
check "DNS 正常時 UDP trigger 為 OK" zcheck trigger "Lab DNS" "Lab DNS: no answer over UDP" 0 120
check "DNS 正常時答案 trigger 為 OK" zcheck trigger "Lab DNS" "Lab DNS: wrong answer" 0 120
check "NAS 檢查為 OK" zcheck trigger "NAS" "NAS: no ICMP reply" 0 120
zcheck items "Lab DNS" | sed 's/^/    /'

write_env 192.0.2.10 LAB_DNS_NODATA=1m
OUT="$(alert dns || true)"
check "LAB_DNS_NODATA 比 agent 判定不可用的時間短時報錯" grep -q 'error: LAB_DNS_NODATA (1m) must be at least' <<<"$OUT"
write_env 2001:db8::10
OUT="$(alert dns || true)"
check "LAB_DNS_EXPECT 不是 IPv4 時報錯" grep -q 'error: LAB_DNS_EXPECT must be an IPv4 address' <<<"$OUT"
write_env 192.0.2.99
alert dns >/dev/null
check "答案不對時 trigger 觸發" zcheck trigger "Lab DNS" "Lab DNS: wrong answer" 1 120
check "觸發後寄出告警信" zcheck mail "Lab DNS: wrong answer" 120
zcheck rename-media Email Email-renamed >/dev/null
OUT="$(alert mail || true)"
zcheck rename-media Email-renamed Email >/dev/null
check "內建 Email media type 不在時報錯" grep -q 'error: built-in media type Email not found' <<<"$OUT"
write_env 192.0.2.99 $'SMTP_USER=zabbix@example.com\nSMTP_PASSWORD=test-smtp-pw'
alert mail >/dev/null
AUTH="$(zcheck media-auth)"
check "設了 SMTP_USER 時開認證" grep -q '"smtp_authentication": "1".*"username": "zabbix@example.com"' <<<"$AUTH"
write_env 192.0.2.99
alert mail >/dev/null
AUTH="$(zcheck media-auth)"; echo "    $AUTH"
check "拿掉 SMTP_USER 後清掉帳密" grep -q '"smtp_authentication": "0".*"username": ""' <<<"$AUTH"
write_env 192.0.2.10
alert dns >/dev/null
check "答案改回後恢復" zcheck trigger "Lab DNS" "Lab DNS: wrong answer" 0 120

UDP_KEY='net.dns[{$LAB_DNS_SERVER},{$LAB_DNS_NAME},A,2,2,udp]'
TCP_KEY='net.dns[{$LAB_DNS_SERVER},{$LAB_DNS_NAME},A,2,2,tcp]'
DNS_INTERVAL=1m write_env 192.0.2.10
alert dns >/dev/null
check "間隔 1m 時設定也正確(availability item 固定 10s)" zcheck config
SINCE="$(date +%s)"
check "改成預設間隔 1m 後 DNS item 有新值" zcheck healthy "Lab DNS" 240 "--since=$SINCE" "$UDP_KEY=1" "$TCP_KEY=1"
zcheck wait-poll "Lab DNS" "$UDP_KEY" 90 || true
zcheck mail-clear >/dev/null
STOPPED=$SECONDS
docker stop -t 1 "$P-agent" >/dev/null
check "預設值(間隔 1m、nodata 3m)下 agent 一查完就停掉，寄出 checker agent unavailable" zcheck mail "Lab DNS: checker agent unavailable" 240
while [ $((SECONDS - STOPPED)) -lt 270 ]; do sleep 5; done
check "預設值下 agent 停掉時不寄 no answer(依賴 agent)" zcheck no-mail "Lab DNS: no answer"
RESTARTED="$(date +%s)"
docker start "$P-agent" >/dev/null
check "agent 回來後 checker agent unavailable 恢復" zcheck trigger "Lab DNS" "Lab DNS: checker agent unavailable" 0 240
check "agent 回來後 DNS item 有新值(晚於重啟)" zcheck healthy "Lab DNS" 240 "--since=$RESTARTED" "$UDP_KEY=1" "$TCP_KEY=1"
sleep 60
check "agent 回來的過程中也不寄 no answer" zcheck no-mail "Lab DNS: no answer"
write_env 192.0.2.10
alert dns >/dev/null

docker stop -t 1 "$P-dns" >/dev/null
check "DNS 停掉時 UDP trigger 觸發" zcheck trigger "Lab DNS" "Lab DNS: no answer over UDP" 1 120
check "DNS 停掉時 TCP trigger 觸發" zcheck trigger "Lab DNS" "Lab DNS: no answer over TCP" 1 120

zcheck lock >/dev/null
OUT="$(compose run --rm --no-deps setup 2>&1 || true)"; echo "$OUT" | tail -3 | sed 's/^/    /'
check "Admin 被鎖住時 zabbix-setup 會等鎖定解除再登入" grep -q 'setup done' <<<"$OUT"
POLICY="$(zcheck reset-admin-default | tail -1 || true)"
zcheck lock >/dev/null
OUT="$(compose run --rm --no-deps -e LOGIN_TRIES=6 setup 2>&1 || true)"; echo "$OUT" | tail -3 | sed 's/^/    /'
check "Admin 還是預設密碼且已失敗 5 次以上時 zabbix-setup 仍能改密碼" grep -q 'Admin password changed from the default' <<<"$OUT"
zcheck restore-policy "$POLICY" >/dev/null || true
OUT="$(compose run --rm --no-deps -e SECRETS_DIR=/tmp/s alert sh -c 'mkdir -p /tmp/s/admin_password && python -u /opt/zabbix/zabbix-alert.py self' 2>&1 || true)"
check "admin_password 是資料夾時報錯" grep -q 'error: /tmp/s/admin_password is a directory' <<<"$OUT"
OUT="$(compose run --rm --no-deps -e SECRETS_DIR=/tmp/s setup sh -c 'mkdir -p /tmp/s/admin_password && python -u /opt/zabbix/zabbix-setup.py' 2>&1 || true)"
check "zabbix-setup 的 admin_password 是資料夾時報錯" grep -q 'error: /tmp/s/admin_password is a directory' <<<"$OUT"
OUT="$(compose run --rm --no-deps -e ALERT_CONFIG=/tmp alert python -u /opt/zabbix/zabbix-alert.py self 2>&1 || true)"
check "alert.env 是資料夾時警告但繼續" bash -c "grep -q 'warning: /tmp is a directory' <<<\"\$1\" && grep -q 'alert done: self\$' <<<\"\$1\"" _ "$OUT"

: > "$Z/alert.env"
OUT="$(alert mail || true)"
check "單獨跑 mail 但沒有設定時報錯" grep -q 'error: mail: SMTP_SERVER, SMTP_FROM, ALERT_TO not set' <<<"$OUT"
check "zabbix 沒有掛 docker socket" sh -c "! grep -q docker.sock '$REPO/monitor/zabbix/compose.yaml'"
agent_conf() { sed -n '/^  agent:/,/^  [a-z]/p' "$REPO/monitor/zabbix/compose.yaml"; }
check "zabbix-agent 拿掉所有 capability、不能提權" bash -c "$(declare -f agent_conf); REPO='$REPO'; agent_conf | grep -q 'cap_drop: \[ALL\]' && agent_conf | grep -q 'no-new-privileges:true'"
check "alert、agent 不拉映像檔(pull_policy: never)" sh -c "for s in alert agent; do sed -n \"/^  \$s:/,/^  [a-z]/p\" '$REPO/monitor/zabbix/compose.yaml' | grep -q 'pull_policy: never' || exit 1; done"
check "alert、agent 的映像檔都在 images.lock" sh -c "for s in alert agent; do img=\$(sed -n \"/^  \$s:/,/^  [a-z]/p\" '$REPO/monitor/zabbix/compose.yaml' | awk '/image:/ {print \$2}'); grep -q \"^\$img \" '$REPO/monitor/zabbix/images.lock' || exit 1; done"
check "zabbix-agent 不對外開埠" sh -c "! sed -n '/^  agent:/,/^  [a-z]/p' '$REPO/monitor/zabbix/compose.yaml' | grep -q ports"

[ "$FAILED" = 0 ] && echo "全部通過" || { echo "有失敗"; exit 1; }
