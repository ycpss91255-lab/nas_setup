#!/usr/bin/env bash
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
P="${PROJECT:-zbxalert}"
DNS_IMAGE=coredns/coredns:1.15.0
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

syslog_lines() { docker exec "$P-syslog" sh -c 'cat /tmp/messages 2>/dev/null || true'; }
syslog_clear() { docker exec "$P-syslog" sh -c ': > /tmp/messages'; }
syslog_count() { syslog_lines | grep -cE "$1" || true; }
wait_syslog() {
    local i
    for i in $(seq "$2"); do
        [ "$(syslog_count "$1")" -ge 1 ] && return 0
        sleep 1
    done
    echo "syslog 沒有收到: $1" >&2; syslog_lines | tail -5 >&2; return 1
}
no_syslog() {
    local n; n="$(syslog_count "$1")"
    [ "$n" = 0 ] || { echo "不應收到 $n 行: $1" >&2; syslog_lines | grep -E "$1" >&2; return 1; }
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
NAS_ADDRESS=$SYS_IP
NAS_TCP_PORTS=514
NAS_INTERVAL=10s
CERT_HOST=nas.example.test
CERT_ADDRESS=$TLS_IP
CERT_INTERVAL=10s
SYSLOG_HOST=$SYS_IP
SYSLOG_PORT=514
SYSLOG_TZ=+08:00
${2:-}
ENV
}

mkdir -p "$Z/state" "$Z/secrets/provision" "$WORK/share/monitor-data/zabbix" "$WORK/dns"
cp "$REPO"/monitor/zabbix/{ldap.conf,zabbix_state.py,zabbix-setup.py,zabbix-provision.py,zabbix-alert.py} "$Z/"
mkdir -p "$Z/alertscripts" "$WORK/syslog"
cat > "$WORK/users.py" <<'USERS'
import json
import sys

with open(sys.argv[1]) if sys.argv[1] != "-" else sys.stdin as f:
    for user in json.load(f)["user"]:
        print(user["username"], user["roleid"], user["usrgrps"])
USERS
cp "$REPO"/monitor/zabbix/alertscripts/* "$Z/alertscripts/" 2>/dev/null || true
cat > "$WORK/syslog/recv.py" <<'RECV'
import socketserver


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        for line in self.rfile:
            with open("/tmp/messages", "ab") as f:
                f.write(line)


socketserver.ThreadingTCPServer.allow_reuse_address = True
socketserver.ThreadingTCPServer(("0.0.0.0", 514), Handler).serve_forever()
RECV
printf 'admins test-admins super\nlab test-users node-.*\n' > "$Z/access"
printf -- "- targets: ['192.0.2.21:9100']\n  labels:\n    host: node-1\n" > "$Z/nodes.yml"
printf 'test-db-password' > "$Z/secrets/db_password"
printf '%s' "$ADMIN_PW" > "$Z/secrets/admin_password"
printf 'test-bind-password' > "$Z/secrets/ldap_bind_password"
mkdir "$WORK/certs"
(
    cd "$WORK"
    for ca in trusted unrelated; do
        openssl req -x509 -newkey rsa:2048 -nodes -days 7 -subj "/CN=$ca" \
            -addext 'basicConstraints=critical,CA:TRUE' -keyout "$ca.key" -out "$ca.pem"
    done
    openssl req -new -newkey rsa:2048 -nodes -subj /CN=ldap.example.test \
        -keyout certs/server.key -out server.csr
    printf '%s\n' 'subjectAltName=DNS:ldap.example.test' 'extendedKeyUsage=serverAuth' > server.ext
    openssl x509 -req -in server.csr -CA trusted.pem -CAkey trusted.key -CAcreateserial \
        -days 2 -extfile server.ext -out certs/server.pem
)
install -m 0644 "$WORK/trusted.pem" "$Z/ldap-ca.pem"
mkdir "$WORK/tls"
openssl req -newkey rsa:2048 -nodes -subj /CN=nas.example.test -keyout "$WORK/tls/server.key" -out "$WORK/server.csr" 2>/dev/null
for variant in trusted unrelated mismatch; do
    ca="$variant"
    name=nas.example.test
    if [ "$variant" = mismatch ]; then ca=trusted; name=other.example.test; fi
    printf 'subjectAltName=DNS:%s\n' "$name" > "$WORK/server.ext"
    openssl x509 -req -in "$WORK/server.csr" -CA "$WORK/$ca.pem" -CAkey "$WORK/$ca.key" -CAcreateserial \
        -days 3 -extfile "$WORK/server.ext" -out "$WORK/tls/$variant.pem"
done
serve_cert() {
    cp "$WORK/tls/$1.pem" "$WORK/tls/next.pem"
    mv "$WORK/tls/next.pem" "$WORK/tls/ldap.pem"
}
serve_cert trusted
expiry() { date -u -d "$(openssl x509 -in "$1" -noout -enddate | cut -d= -f2)" +%s; }
EXPIRES="$(expiry "$WORK/tls/trusted.pem")"
CA_EXPIRES="$(expiry "$WORK/trusted.pem")"
cat > "$WORK/tls/server.py" <<'TLS'
import socket
import ssl
import sys

with socket.create_server(("", int(sys.argv[1]))) as server:
    while True:
        conn, _ = server.accept()
        with conn:
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain("/tls/ldap.pem", "/tls/server.key")
            try:
                context.wrap_socket(conn, server_side=True).close()
            except OSError:
                pass
TLS
chmod 644 "$Z"/secrets/*_password
: > "$Z/alert.env"
printf 'lab.test {\n    hosts /etc/coredns/lab.hosts\n}\n' > "$WORK/dns/Corefile"
printf '192.0.2.10 nas.lab.test\n192.0.2.11 other.lab.test\n' > "$WORK/dns/lab.hosts"
sed -e "s#/share/#$WORK/share/#g" -e "s#container_name: zabbix-#container_name: $P-#" \
    -e '/8081:8080/d' -e '/^    ports:$/d' -e 's#LDAP_HOST: ""#LDAP_HOST: "192.0.2.10"#' \
    "$REPO/monitor/zabbix/compose.yaml" > "$WORK/compose.yaml"
cp "$REPO/radius/test/ldap.sh" "$WORK/ldap.sh"
cat > "$WORK/compose.test.yaml" <<YAML
networks:
  default:
    internal: true
services:
  tls:
    image: $PY
    container_name: $P-tls
    command: ["python", "-u", "/tls/server.py", "636"]
    volumes:
      - $WORK/tls:/tls:ro
  site:
    image: $PY
    container_name: $P-site
    command: ["python", "-u", "/tls/server.py", "443"]
    volumes:
      - $WORK/tls:/tls:ro
    networks:
      default:
        aliases: [nas.example.test]
  ldap:
    build: $REPO/radius/test
    command: ["sh", "/ldap.sh"]
    environment:
      READER_PW: test-bind-password
      QUOTED_PW: quoted-pw
      SPACED_PW: spaced-pw
    volumes:
      - $WORK/ldap.sh:/ldap.sh:ro
      - $WORK/certs:/certs:ro
    networks:
      default:
        aliases: [ldap.example.test, mismatch.example.test]
  dns:
    image: $DNS_IMAGE
    container_name: $P-dns
    command: ["-conf", "/etc/coredns/Corefile"]
    volumes:
      - $WORK/dns:/etc/coredns:ro
  syslog:
    image: $PY
    container_name: $P-syslog
    command: ["python", "-u", "/recv/recv.py"]
    volumes:
      - $WORK/syslog:/recv:ro
YAML

for i in "$DNS_IMAGE" "$PY" $(awk 'NF && $1 !~ /^#/ {print $1}' "$REPO/monitor/zabbix/images.lock" 2>/dev/null); do docker image inspect "$i" >/dev/null 2>&1 || docker pull -q "$i" >/dev/null; done

docker run --rm --network none -v "$REPO/monitor:/monitor:ro" "$PY" python -I /monitor/test/zabbix-cert.py
compose build ldap
compose up -d db server web ldap dns syslog agent >/dev/null 2>&1
zcheck seed > "$WORK/before.json"
compose up -d >/dev/null 2>&1
check "zabbix-setup 跑得完" wait_log "$P-setup" 'setup done'
check "設定檔是空的時只做 self、其他略過" wait_log "$P-alert" 'alert done: self (skipped dns, nas, cert, syslog)'

TLS_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$P-tls")"
replace_ca() {
    install -m 0644 "$WORK/$1.pem" "$Z/ldap-ca.pem"
    compose up -d --no-deps --force-recreate web
}

check "LDAPS 信任簽發憑證的 CA 時登入成功" zcheck ldaps ldap.example.test accept
check "LDAPS 主機名稱不在 SAN 時拒絕登入" zcheck ldaps mismatch.example.test reject
replace_ca unrelated
check "LDAPS 換成其他 CA 時拒絕登入" zcheck ldaps ldap.example.test reject
replace_ca trusted
check "LDAPS 換回原本的 CA 後登入成功" zcheck ldaps ldap.example.test accept

DNS_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$P-dns")"
SYS_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$P-syslog")"
write_env 192.0.2.10 $'CERT_WARN_DAYS=2\nCERT_CRIT_DAYS=1\nCA_WARN_DAYS=5'

OUT="$(alert syslog || true)"; echo "$OUT" | sed 's/^/    /'
check "還沒有 Lab DNS 時 syslog 仍跑得完" grep -q 'alert done: syslog$' <<<"$OUT"
check "還沒有 Lab DNS 時 action 仍建立，只有 host-down 標籤、沒有 uplink 名稱" zcheck action-scope

OUT="$(alert all || true)"; echo "$OUT" | sed 's/^/    /'
check "zabbix-alert all 跑完五項" grep -q 'alert done: dns, nas, cert, self, syslog$' <<<"$OUT"
check "item / trigger / media / action 都建好" zcheck config
BEFORE="$(zcheck alert-snapshot)"
alert cert >/dev/null
check "重跑 cert 結果不變" test "$BEFORE" = "$(zcheck alert-snapshot)"
zcheck legacy-action
alert all >/dev/null
AFTER="$(zcheck alert-snapshot)"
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
check "zabbix-agent 只允許 DNS 和憑證檢查(agent.ping 被拒)" sh -c "docker exec '$P-agent' zabbix_agent2 -c /etc/zabbix/zabbix_agent2.conf -t agent.ping 2>&1 | grep -q 'Unsupported item key'"
check "NAS 的 item 有值(ping、TCP 都是 1)" zcheck healthy "NAS" 180 \
    'icmpping[{$NAS_ADDRESS},3]=1' 'net.tcp.service[tcp,{$NAS_ADDRESS},514]=1'
check "DNS 正常時 no answer trigger 為 OK" zcheck trigger "Lab DNS" "Lab DNS: no answer" 0 120
check "DNS 正常時答案 trigger 為 OK" zcheck trigger "Lab DNS" "Lab DNS: wrong answer" 0 120
check "NAS 檢查為 OK" zcheck trigger "NAS" "NAS: no ICMP reply" 0 120
zcheck items "Lab DNS" | sed 's/^/    /'

check "憑證到期時間與驗證結果正確" zcheck healthy "Lab certificates" 90 "cert.not_after[636]=$EXPIRES" "cert.result[636]=valid"
PREFIX="Lab certificates: nas.example.test:636"
WARN="$PREFIX "'expires in less than {$CERT_WARN_DAYS} days'
CRIT="$PREFIX "'expires in less than {$CERT_CRIT_DAYS} days'
CA_WARN='Lab certificates: CA expires in less than {$CA_WARN_DAYS} days'
INVALID="$PREFIX not valid for the lab CA"
MISSING="$PREFIX has no data"
cert_trigger() { zcheck trigger "Lab certificates" "$1" "$2" 120; }
write_env 192.0.2.10 $'CERT_WARN_DAYS=2\nCERT_CRIT_DAYS=1\nCA_WARN_DAYS=5\nCERT_SITES=nas.example.test'
alert cert >/dev/null
check "CERT_SITES 的網站也檢查到期時間與驗證結果" zcheck healthy "Lab certificates" 90 "cert.not_after[nas.example.test,443]=$EXPIRES" "cert.result[nas.example.test,443]=valid"
write_env 192.0.2.10 $'CERT_WARN_DAYS=2\nCERT_CRIT_DAYS=1\nCA_WARN_DAYS=5'
alert cert >/dev/null
check "拿掉 CERT_SITES 後設定還原" zcheck config
check "CA 到期時間正確" zcheck ca-expiry "$CA_EXPIRES"
check "剩餘超過 2 天不提醒" cert_trigger "$WARN" 0
check "剩餘超過 1 天不提醒" cert_trigger "$CRIT" 0
check "CA 剩餘超過 5 天不提醒" cert_trigger "$CA_WARN" 0
write_env 192.0.2.10 CERT_CRIT_DAYS=1
alert cert >/dev/null
check "到期前 60 天觸發" cert_trigger "$WARN" 1
check "到期提醒送到 syslog" wait_syslog "Certificate expiring: nas.example.test:636 expires in less than 60 days \\(seen " 90
check "CA 到期前 180 天觸發" cert_trigger "$CA_WARN" 1
write_env 192.0.2.10
alert cert >/dev/null
check "到期前 14 天再次觸發" cert_trigger "$CRIT" 1
check "第二次提醒送到 syslog" wait_syslog "Certificate expiring: nas.example.test:636 expires in less than 14 days \\(seen " 90
check "實驗室 CA 簽發的憑證通過驗證" cert_trigger "$INVALID" 0
serve_cert mismatch
check "同一張 CA 但 SAN 不符" zcheck healthy "Lab certificates" 90 "cert.result[636]=invalid"
check "SAN 不符時觸發" cert_trigger "$INVALID" 1
check "憑證驗證失敗送到 syslog" wait_syslog "Certificate invalid: nas.example.test:636 is not signed by the lab CA or has expired since " 60
serve_cert trusted
check "換回正確憑證後恢復" cert_trigger "$INVALID" 0
serve_cert unrelated
check "換成另一個 CA 簽發的憑證時觸發" cert_trigger "$INVALID" 1
docker pause "$P-tls" >/dev/null
check "TLS 伺服器停掉後觸發沒資料" cert_trigger "$MISSING" 1
check "憑證沒資料送到 syslog" wait_syslog "Certificate check failed: no data for nas.example.test:636 since " 90
serve_cert trusted
docker unpause "$P-tls" >/dev/null
check "TLS 伺服器回來後恢復" cert_trigger "$MISSING" 0

write_env 192.0.2.10 LAB_DNS_NODATA=1m
OUT="$(alert dns || true)"
check "LAB_DNS_NODATA 比 agent 判定不可用的時間短時報錯" grep -q 'error: LAB_DNS_NODATA (1m) must be at least' <<<"$OUT"
write_env 2001:db8::10
OUT="$(alert dns || true)"
check "LAB_DNS_EXPECT 不是 IPv4 時報錯" grep -q 'error: LAB_DNS_EXPECT must be an IPv4 address' <<<"$OUT"
write_env 192.0.2.99
alert dns >/dev/null
check "答案不對時 trigger 觸發" zcheck trigger "Lab DNS" "Lab DNS: wrong answer" 1 120
WRONG='Lab DNS wrong answer: incorrect records since '
RESTORED='Lab DNS fixed: correct answers again since '
check "觸發後 syslog 收到 PROBLEM" wait_syslog "$WRONG" 120
LINE="$(syslog_lines | grep -E "$WRONG" || true)"; echo "    $LINE"
check "一個 PROBLEM 只有一行" test "$(syslog_count "$WRONG")" = 1
check "這行是 daemon.err、和其他節點一樣的 RFC 3164、主機名稱 zabbix、tag zabbix-alert:" grep -qE '^<27>[A-Z][a-z]{2} [ 1-3][0-9] [0-9]{2}:[0-9]{2}:[0-9]{2} zabbix zabbix-alert: Lab DNS wrong answer: incorrect records since [0-9]{2}:[0-9]{2}\.$' <<<"$LINE"
HOURS="$(for d in 0 3600; do date -u -d "@$(( $(date +%s) + 28800 - d ))" +%H; done | paste -sd'|')"
check "時間是 SYSLOG_TZ(+08:00)的當地時間" grep -qE "^<27>[A-Z][a-z]{2} [ 1-3][0-9] ($HOURS):" <<<"$LINE"
write_env 192.0.2.10
alert dns >/dev/null
check "答案改回後恢復" zcheck trigger "Lab DNS" "Lab DNS: wrong answer" 0 120
check "恢復時 syslog 收到 DNS 回答恢復正常" wait_syslog "$RESTORED" 120
HHMM="$(grep -oE 'since [0-9]{2}:[0-9]{2}\.$' <<<"$LINE" | cut -c7-11)"
check "恢復信同時有恢復時間和發生時間(與發生信的時間相同)" wait_syslog "${RESTORED}[0-9]{2}:[0-9]{2} \\(problem since [0-9]{4}-[0-9]{2}-[0-9]{2} ${HHMM:-xx}\\)\\.$" 10
write_env 192.0.2.99
alert dns >/dev/null
check "短時間內再次觸發" zcheck trigger "Lab DNS" "Lab DNS: wrong answer" 1 120
sleep 30
write_env 192.0.2.10
alert dns >/dev/null
check "再次恢復" zcheck trigger "Lab DNS" "Lab DNS: wrong answer" 0 120
sleep 30
check "恢復後再發生是新的問題，再送一次 PROBLEM(沒有時間窗口)" test "$(syslog_count "$WRONG")" = 2
check "第二次恢復也送 RECOVERY" test "$(syslog_count "$RESTORED")" = 2
check "所有送出的行都是 daemon.err" bash -c '! grep -vE "^<27>[A-Z]" <<<"$1" | grep -q .' _ "$(syslog_lines)"
write_env 192.0.2.10 SYSLOG_TZ=8
OUT="$(alert syslog || true)"
check "SYSLOG_TZ 格式錯誤時報錯" grep -q 'error: SYSLOG_TZ must look like +08:00' <<<"$OUT"
write_env 192.0.2.10 SYSLOG_HOST=127.0.0.1
OUT="$(alert syslog || true)"
check "SYSLOG_HOST 是本機位址時報錯" grep -q 'error: SYSLOG_HOST must be the NAS LAN address' <<<"$OUT"
write_env 192.0.2.10
alert syslog >/dev/null

UDP_KEY='net.dns[{$LAB_DNS_SERVER},{$LAB_DNS_NAME},A,2,2,udp]'
TCP_KEY='net.dns[{$LAB_DNS_SERVER},{$LAB_DNS_NAME},A,2,2,tcp]'
DNS_INTERVAL=1m write_env 192.0.2.10
alert dns >/dev/null
check "間隔 1m 時設定也正確(availability item 固定 10s)" zcheck config
SINCE="$(date +%s)"
check "改成預設間隔 1m 後 DNS item 有新值" zcheck healthy "Lab DNS" 240 "--since=$SINCE" "$UDP_KEY=1" "$TCP_KEY=1"
zcheck wait-poll "Lab DNS" "$UDP_KEY" 90 || true
syslog_clear
STOPPED=$SECONDS
docker pause "$P-agent" >/dev/null
check "預設值(間隔 1m、nodata 3m)下 agent 一查完就停掉,syslog 收到 checker agent unavailable" wait_syslog 'DNS checker offline: cannot check Lab DNS since ' 240
while [ $((SECONDS - STOPPED)) -lt 270 ]; do sleep 5; done
check "agent 停掉後觸發憑證沒資料告警" cert_trigger "$MISSING" 1
check "預設值下 agent 停掉時不送 no answer(依賴 agent)" no_syslog 'Lab DNS down: no answer'

RESTARTED="$(date +%s)"
docker unpause "$P-agent" >/dev/null
check "agent 回來後 checker agent unavailable 恢復" zcheck trigger "Lab DNS" "Lab DNS: checker agent unavailable" 0 240
check "agent 回來後 DNS item 有新值(晚於重啟)" zcheck healthy "Lab DNS" 240 "--since=$RESTARTED" "$UDP_KEY=1" "$TCP_KEY=1"
sleep 60
check "agent 回來的過程中也不送 no answer" no_syslog 'Lab DNS down: no answer'

write_env 192.0.2.10
alert dns >/dev/null

syslog_clear
docker pause "$P-dns" >/dev/null
check "DNS 停掉時 no answer trigger 觸發" zcheck trigger "Lab DNS" "Lab DNS: no answer" 1 120
check "DNS 停掉時 syslog 收到 no answer 的 PROBLEM" wait_syslog 'Lab DNS down: no answer since ' 120
sleep 90
check "DNS 停掉一次只送一則 PROBLEM(UDP、TCP 合併)" test "$(syslog_count 'Lab DNS down: ')" = 1
docker unpause "$P-dns" >/dev/null
check "DNS 回來後 no answer trigger 恢復" zcheck trigger "Lab DNS" "Lab DNS: no answer" 0 240
check "DNS 回來後 syslog 收到一則帶發生時間的 RECOVERY" wait_syslog 'Lab DNS up: answering again since [0-9]{2}:[0-9]{2} \(problem since ' 120
sleep 90
check "DNS 恢復只送一則 RECOVERY" test "$(syslog_count 'Lab DNS up: ')" = 1
check "DNS 停掉到恢復總共只送一則 PROBLEM" test "$(syslog_count 'Lab DNS down: ')" = 1

SCRIPT=(docker exec -e ZABBIX_SYSLOG_STATE=/tmp/zabbix-syslog-test "$P-server" bash /usr/lib/zabbix/alertscripts/zabbix-syslog.sh "$SYS_IP" 514 +08:00)
syslog_clear
"${SCRIPT[@]}" PROBLEM $'host=h\ntrigger=t9\nseverity=High\nevent=9001\ntrigger_id=9\nsince=0' || true
"${SCRIPT[@]}" PROBLEM $'host=h\ntrigger=t9\nseverity=High\nevent=9001\ntrigger_id=9\nsince=0' || true
sleep 2
check "同一個問題還沒恢復前不重送 PROBLEM" test "$(syslog_count 'unclassified problem \(event 9001\)')" = 1
check "把 event 檔改成 7 天前" docker exec "$P-server" sh -c 'f=/tmp/zabbix-syslog-test/event-9001; touch -c -t 202001010000 "$f" && test -f "$f" && test -n "$(find "$f" -mmin +10080)"'
"${SCRIPT[@]}" PROBLEM $'host=h\ntrigger=t9\nseverity=High\nevent=9001\ntrigger_id=9\nsince=0' || true
sleep 2
check "問題持續超過 7 天仍不重送 PROBLEM" test "$(syslog_count 'unclassified problem \(event 9001\)')" = 1
"${SCRIPT[@]}" RECOVERY $'host=h\ntrigger=t9\nseverity=High\nevent=9001\ntrigger_id=9\nsince=0\nrecovered=60' || true
check "問題持續超過 7 天，恢復時仍送 RECOVERY,帶發生時間(SYSLOG_TZ 當地時間)" wait_syslog 'problem \(event 9001\) resolved at 08:01 \(problem since 1970-01-01 08:00\)\.$' 10
OLD=(docker exec -e ZABBIX_SYSLOG_STATE=/tmp/zabbix-syslog-test "$P-server" bash /usr/lib/zabbix/alertscripts/zabbix-syslog.sh "$SYS_IP" 514 600 +08:00)
"${OLD[@]}" PROBLEM $'host=h\ntrigger=t7\nseverity=High\nevent=9004\ntrigger_id=7' || true
check "舊版六參數格式仍送 PROBLEM" wait_syslog 'unclassified problem \(event 9004\)' 10
"${OLD[@]}" RECOVERY $'host=h\ntrigger=t7\nseverity=High\nevent=9004\ntrigger_id=7' || true
check "舊版六參數格式仍送 RECOVERY" wait_syslog 'problem \(event 9004\) resolved at ' 10
docker exec "$P-server" rm -rf /tmp/zabbix-syslog-test || true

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
OUT="$(alert cert || true)"
check "單獨跑 cert 但沒有設定時報錯" grep -q 'error: cert: CERT_HOST not set' <<<"$OUT"
OUT="$(alert syslog || true)"
check "單獨跑 syslog 但沒有設定時報錯" grep -q 'error: syslog: SYSLOG_HOST not set' <<<"$OUT"
check "alert remove 執行成功" alert remove
check "provision remove 執行成功" compose run --rm --no-deps provision python -u /opt/zabbix/zabbix-provision.py remove
check "setup remove 執行成功" compose run --rm --no-deps setup python -u /opt/zabbix/zabbix-setup.py remove
zcheck snapshot > "$WORK/after.json"
check "移除後完整設定與首次套用前相同" diff -u "$WORK/before.json" "$WORK/after.json"

zsetup() { compose run --rm --no-deps -e LDAP_HOST=ldap.example.test -e LDAP_BIND_USER=reader setup python -u /opt/zabbix/zabbix-setup.py "$@" 2>&1; }
compose stop provision >/dev/null 2>&1
printf 'admins test-admins super\nlab lab-wifi node-.*\n' > "$Z/access"
check "LDAP 還原：用實際的 LDAP 套用舊設定" zsetup
docker run --rm -v "$Z:/z" "$PY" rm /z/state/setup.json
check "LDAP 還原：兩個假帳號登入後由 LDAP 群組得到權限" zcheck ldap-login member:member-pw quoted:quoted-pw
zcheck snapshot > "$WORK/ldap-before.json"
printf 'admins lab-wifi super\nlab test-users node-.*\n' > "$Z/access"
check "LDAP 還原：套用新的群組對應" zsetup
check "LDAP 還原：同步後帳號改成新的角色" zcheck provision-all
zcheck snapshot > "$WORK/ldap-applied.json"
check "LDAP 還原：帳號的角色和群組確實改變" bash -c '! diff -q <(python3 "$1" "$2") <(python3 "$1" "$3") >/dev/null' _ "$WORK/users.py" "$WORK/ldap-before.json" "$WORK/ldap-applied.json"
same_users() { diff <(python3 "$WORK/users.py" "$WORK/ldap-applied.json") <(zcheck snapshot | python3 "$WORK/users.py" -); }
remove_fails() {
    local out
    if out="$(zsetup remove)"; then echo "remove 應該失敗" >&2; return 1; fi
    grep -qF "$1" <<<"$out" && docker run --rm -v "$Z:/z:ro" "$PY" test -s /z/state/setup.json || { echo "$out" >&2; return 1; }
}
sed 's/^access to \* by users/access to dn.subtree="ou=group,dc=example,dc=com" by * none\n&/' "$REPO/radius/test/ldap.sh" > "$WORK/ldap.sh"
compose restart ldap >/dev/null 2>&1
check "LDAP 還原：能登入但查不到群組時停止並保留狀態檔" remove_fails "LDAP lookup returned no user"
check "LDAP 還原：查不到群組時帳號沒有改變" same_users
compose stop ldap >/dev/null 2>&1
check "LDAP 還原：LDAP 停止時停止並保留狀態檔" remove_fails "cannot restore LDAP users"
check "LDAP 還原：LDAP 停止時帳號沒有改變" same_users
cat "$REPO/radius/test/ldap.sh" > "$WORK/ldap.sh"
compose start ldap >/dev/null 2>&1
check "LDAP 還原：LDAP 恢復後重跑成功" zsetup remove
zcheck snapshot > "$WORK/ldap-after.json"
check "LDAP 還原：帳號重新同步，完整設定與套用前相同" diff -u "$WORK/ldap-before.json" "$WORK/ldap-after.json"
check "不需要任何帳密(程式、範例、README 都沒有 SMTP 帳密)" bash -c "! grep -rqE 'SMTP_(USER|PASSWORD)' '$REPO/monitor/zabbix'"
check "server 掛載 alertscripts(唯讀)" bash -c "sed -n '/^  server:/,/^  [a-z]/p' '$REPO/monitor/zabbix/compose.yaml' | grep -q 'alertscripts:/usr/lib/zabbix/alertscripts:ro'"
check "zabbix 沒有掛 docker socket" sh -c "! grep -q docker.sock '$REPO/monitor/zabbix/compose.yaml'"
agent_conf() { sed -n '/^  agent:/,/^  [a-z]/p' "$REPO/monitor/zabbix/compose.yaml"; }
check "zabbix-agent 拿掉所有 capability、不能提權" bash -c "$(declare -f agent_conf); REPO='$REPO'; agent_conf | grep -q 'cap_drop: \[ALL\]' && agent_conf | grep -q 'no-new-privileges:true'"
check "alert、agent 不拉映像檔(pull_policy: never)" sh -c "for s in alert agent; do sed -n \"/^  \$s:/,/^  [a-z]/p\" '$REPO/monitor/zabbix/compose.yaml' | grep -q 'pull_policy: never' || exit 1; done"
check "alert、agent 的映像檔都在 images.lock" sh -c "for s in alert agent; do img=\$(sed -n \"/^  \$s:/,/^  [a-z]/p\" '$REPO/monitor/zabbix/compose.yaml' | awk '/image:/ {print \$2}'); grep -q \"^\$img \" '$REPO/monitor/zabbix/images.lock' || exit 1; done"
check "zabbix-agent 不對外開埠" sh -c "! sed -n '/^  agent:/,/^  [a-z]/p' '$REPO/monitor/zabbix/compose.yaml' | grep -q ports"

[ "$FAILED" = 0 ] && echo "全部通過" || { echo "有失敗"; exit 1; }
