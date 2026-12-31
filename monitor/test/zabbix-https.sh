#!/usr/bin/env bash
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
P="${PROJECT:-zbxhttps}"
HTTP_PORT="${HTTP_PORT:-18081}"
HTTPS_PORT="${HTTPS_PORT:-18444}"
NAME=nas.example.test
HTTPD=httpd:2.4-alpine
CURL=curlimages/curl:8.17.0
PY=python:3.13-alpine
ADMIN_PW=Quite-Long-Pw-98765
WORK="${WORK:-$(mktemp -d)}"
Z="$WORK/share/Container/monitor/zabbix"
FAILED=0

for c in docker openssl; do command -v "$c" >/dev/null || { echo "需要 $c" >&2; exit 1; }; done
[ -d "$WORK" ] && [ -z "$(ls -A "$WORK")" ] || { echo "WORK 要是空的資料夾: $WORK" >&2; exit 1; }

compose() { docker compose -p "$P" -f "$WORK/compose.yaml" "$@"; }

cleanup() {
    docker rm -f "$P-proxy" >/dev/null 2>&1 || true
    [ ! -f "$WORK/compose.yaml" ] || compose down -v >/dev/null 2>&1 || true
    docker network rm "$P-lan" >/dev/null 2>&1 || true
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

client() {
    docker run --rm --network "$P-lan" --ip "$CLIENT_IP" -v "$WORK/tls:/tls:ro" --entrypoint sh "$CURL" -c "$1"
}

mkdir -p "$Z/secrets/provision" "$WORK/share/monitor-data/zabbix" "$WORK/tls"
cp "$REPO"/monitor/zabbix/{ldap.conf,zabbix-setup.py,zabbix-provision.py} "$Z/"
cp -r "$REPO/monitor/zabbix/alertscripts" "$Z/"
printf 'admins test-admins super\nlab test-users node-.*\n' > "$Z/access"
printf -- "- targets: ['192.0.2.21:9100']\n  labels:\n    host: node-1\n" > "$Z/nodes.yml"
printf 'test-db-password' > "$Z/secrets/db_password"
printf '%s' "$ADMIN_PW" > "$Z/secrets/admin_password"
printf 'test-bind-password' > "$Z/secrets/ldap_bind_password"
chmod 644 "$Z"/secrets/*_password
sed -e "s#/share/#$WORK/share/#g" -e "s#container_name: zabbix-#container_name: $P-#" \
    -e "s#8081:8080#$HTTP_PORT:8080#" -e 's#LDAP_HOST: ""#LDAP_HOST: "192.0.2.10"#' \
    "$REPO/monitor/zabbix/compose.yaml" > "$WORK/compose.yaml"

for i in "$HTTPD" "$CURL" "$PY"; do docker image inspect "$i" >/dev/null 2>&1 || docker pull -q "$i" >/dev/null; done
docker network create "$P-lan" >/dev/null
SUBNET="$(docker network inspect -f '{{(index .IPAM.Config 0).Subnet}}' "$P-lan")"
docker network rm "$P-lan" >/dev/null
docker network create --subnet "$SUBNET" "$P-lan" >/dev/null
NAS_IP="$(docker network inspect -f '{{(index .IPAM.Config 0).Gateway}}' "$P-lan")"
CLIENT_IP="${NAS_IP%.*}.77"

openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$NAME" -addext "subjectAltName=DNS:$NAME" \
    -keyout "$WORK/tls/key.pem" -out "$WORK/tls/cert.pem" 2>/dev/null
chmod 644 "$WORK/tls/key.pem"
cp "$WORK/tls/cert.pem" "$Z/ldap-ca.pem"
cat > "$WORK/tls/proxy.conf" <<CONF
ServerName $NAME
Listen $NAS_IP:$HTTPS_PORT
LoadModule mpm_event_module modules/mod_mpm_event.so
LoadModule authz_core_module modules/mod_authz_core.so
LoadModule unixd_module modules/mod_unixd.so
LoadModule ssl_module modules/mod_ssl.so
LoadModule proxy_module modules/mod_proxy.so
LoadModule proxy_http_module modules/mod_proxy_http.so
ErrorLog /proc/self/fd/2
<VirtualHost *:$HTTPS_PORT>
    ServerName $NAME
    SSLEngine on
    SSLCertificateFile /tls/cert.pem
    SSLCertificateKeyFile /tls/key.pem
    ProxyPreserveHost on
    ProxyPass / http://localhost:$HTTP_PORT/ connectiontimeout=60 timeout=60
    ProxyPassReverse / http://localhost:$HTTP_PORT/
</VirtualHost>
CONF

compose up -d db server web setup provision >/dev/null 2>&1
docker run -d --name "$P-proxy" --network host -v "$WORK/tls:/tls:ro" "$HTTPD" \
    httpd -DFOREGROUND -f /tls/proxy.conf >/dev/null

check "zabbix-setup 走容器網路，跑得完" wait_log "$P-setup" 'setup done'
docker restart -t 1 "$P-provision" >/dev/null
check "zabbix-provision 走容器網路，呼叫得到 API" wait_log "$P-provision" 'provisioned 0/0'

BASE="https://$NAME:$HTTPS_PORT"
TLS="--resolve $NAME:$HTTPS_PORT:$NAS_IP --cacert /tls/cert.pem"
LOGIN="--data-urlencode name=Admin --data-urlencode password=$ADMIN_PW --data-urlencode enter='Sign in'"

OUT="$(client "
    curl -sS -m 30 $TLS -c /tmp/jar -D /tmp/head -o /dev/null -H 'X-Forwarded-For: 192.0.2.99' $LOGIN $BASE/index.php
    tr -d '\r' < /tmp/head
    echo page=\$(curl -sS -m 30 $TLS -b /tmp/jar '$BASE/zabbix.php?action=dashboard.view' | grep -c 'zabbix.php?action=userprofile')
" 2>&1)" || true

https_login() { grep -q '^HTTP/1.1 302' <<<"$OUT" && grep -Eq '^page=[1-9]' <<<"$OUT"; }
secure_cookie() { grep -i '^set-cookie: zbx_session=' <<<"$OUT" | tail -1 | grep -qi '; *secure'; }
check "經過反向代理用 HTTPS 登入，看得到登入後的頁面" https_login
check "登入 cookie 有 Secure" secure_cookie
[ "$FAILED" = 0 ] || sed 's/^/     /' <<<"$OUT"

HTTP_OUT="$(client "curl -sS -m 10 -o /dev/null -w 'http=%{http_code}' http://$NAS_IP:$HTTP_PORT/index.php" 2>&1)" || true
echo "     其他機器連 HTTP 埠: $HTTP_OUT"
check "其他機器連不到 HTTP 埠" grep -q 'http=000' <<<"$HTTP_OUT"

cat > "$WORK/tls/api.py" <<'PY'
import json, ssl, sys, urllib.request
base, name, password, addr = sys.argv[1:]
ctx = ssl.create_default_context(cafile="/tls/cert.pem")
def call(method, params, token=None):
    headers = {"Content-Type": "application/json-rpc"}
    if token:
        headers["Authorization"] = "Bearer " + token
    body = json.dumps({"jsonrpc": "2.0", "method": method, "params": params, "id": 1}).encode()
    data = json.load(urllib.request.urlopen(urllib.request.Request(base + "/api_jsonrpc.php", body, headers), context=ctx, timeout=30))
    assert "error" not in data, data
    return data["result"]
print("api", call("apiinfo.version", []))
token = call("user.login", {"username": name, "password": password})
rows = call("auditlog.get", {"output": ["ip", "action"], "filter": {"action": 8, "ip": addr}, "limit": 5}, token)
print("audit", len(rows))
print("ips", sorted({r["ip"] for r in call("auditlog.get", {"output": ["ip"], "filter": {"action": 8}}, token)}))
PY
API_OUT="$(docker run --rm --network "$P-lan" --add-host "$NAME:$NAS_IP" -v "$WORK/tls:/tls:ro" "$PY" \
    python /tls/api.py "$BASE" Admin "$ADMIN_PW" "$CLIENT_IP" 2>&1)" || true
sed 's/^/     /' <<<"$API_OUT"
check "經過反向代理呼叫 API 正常" grep -q '^api 8\.' <<<"$API_OUT"
check "稽核紀錄的登入來源是使用者的 IP，偽造的 X-Forwarded-For 沒有用" \
    bash -c 'grep -Eq "^audit [1-9]" <<<"$1" && ! grep -q "192\.0\.2\.99" <<<"$1"' _ "$API_OUT"

exit "$FAILED"
