#!/usr/bin/env bash
set -uo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
P="${PROJECT:-zbxsite}"
NAME=zabbix.example.test
WEB="$(awk '{print $1}' "$REPO/monitor/zabbix-https/images.lock")"
FAIL=0
cleanup() { docker rm -fv "$P-nas" "$P-client" >/dev/null 2>&1; docker network rm "$P-lan" >/dev/null 2>&1; }
cleanup
trap cleanup EXIT
check() { local n="$1"; shift; if "$@" >/dev/null 2>&1; then echo "ok   - $n"; else echo "FAIL - $n"; FAIL=1; fi; }
n() { docker exec -i "$P-nas" "$@"; }
c() { docker exec -i "$P-client" "$@"; }
docker network create --subnet 192.0.2.0/24 "$P-lan" >/dev/null
docker run -d --privileged --name "$P-nas" --network "$P-lan" --ip 192.0.2.2 -e DOCKER_TLS_CERTDIR= -e DOCKER_IGNORE_BR_NETFILTER_ERROR=1 docker:27-dind --userland-proxy=false >/dev/null
docker run -d --name "$P-client" --network "$P-lan" --ip 192.0.2.50 --add-host "$NAME:192.0.2.5" --user 0 --entrypoint sleep "$WEB" 100000 >/dev/null
for _ in $(seq 60); do n docker info >/dev/null 2>&1 && break; sleep 1; done
n sh -c 'command -v openssl >/dev/null || apk add -q openssl'
n mkdir -p /vault /z/secrets /s /zabbix
n sh -euc 'cd /vault; openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -subj "/CN=Test CA" -days 3650 -addext keyUsage=critical,keyCertSign 2>/dev/null; cp ca.pem /z/ldap-ca.pem; : > /z/ldap.conf; printf testpw > /z/secrets/db_password; chmod 640 /z/secrets/db_password; chmod 600 ca.key; chmod 700 /vault; chown -R 1000:100 /vault /s'
n sh -euc 'mkdir -p /cs/bin; ln -s "$(command -v docker)" /cs/bin/docker; printf "#!/bin/sh\necho /cs\n" > /usr/local/bin/getcfg; chmod 755 /usr/local/bin/getcfg; chmod 666 /var/run/docker.sock'
W="$(mktemp -d)"
trap 'cleanup; rm -rf "$W"' EXIT
mkdir -p "$W/monitor"
cp -r "$REPO/monitor/zabbix-https" "$W/monitor/"
cp -r "$REPO/tools" "$W/"
n cat /vault/ca.pem > "$W/ca.pem"
cat > "$W/ssh.sh" <<E2
#!/bin/bash
[ -z "\${FAIL_ON:-}" ] || [[ "\${*: -1}" != *"\$FAIL_ON"* ]] || exit 255
exec docker exec -i -u 1000:100 $P-nas sh -c "\${*: -1}"
E2
printf '%s\n' NAS_SSH=nas "SITE_NAME=$NAME" SITE_IP=192.0.2.5 LAN_SUBNET=192.0.2.0/24 LAN_PARENT=eth0 CA_DIR=/vault "CA_FILE=$W/ca.pem" ZABBIX_DIR=/z REMOTE_DIR=/s/zabbix-https > "$W/site.conf"
mkdir "$W/bin"
for t in curl ping; do printf '#!/bin/sh\nexec docker exec %s %s "$@"\n' "$P-client" "$t" > "$W/bin/$t"; done
chmod 755 "$W/bin/"*
c mkdir -p "$W"
c sh -c "cat > '$W/ca.pem'" < "$W/ca.pem"
deploy() { PATH="$W/bin:$PATH" SSH="bash $W/ssh.sh" bash "$W/monitor/zabbix-https/deploy.sh" "$1" --config "$W/site.conf"; }
n sh -c 'cat > /zabbix/compose.yaml' <<E2
name: zabbix
services:
  db:
    image: postgres:17.7-alpine
    restart: unless-stopped
    environment: {POSTGRES_USER: zabbix, POSTGRES_DB: zabbix, POSTGRES_PASSWORD: testpw}
  server:
    image: zabbix/zabbix-server-pgsql:alpine-8.0.0
    restart: unless-stopped
    depends_on: [db]
    environment: {DB_SERVER_HOST: db, POSTGRES_USER: zabbix, POSTGRES_DB: zabbix, POSTGRES_PASSWORD: testpw}
  web:
    image: $WEB
    restart: unless-stopped
    depends_on: [server]
    ports: ["8081:8080"]
    environment: {ZBX_SERVER_HOST: server, DB_SERVER_HOST: db, POSTGRES_USER: zabbix, POSTGRES_DB: zabbix, POSTGRES_PASSWORD: testpw}
E2
n sh -c 'cd /zabbix && docker compose up -d --quiet-pull' >/dev/null 2>&1
for _ in $(seq 120); do c curl -s -m3 http://192.0.2.2:8081/index.php | grep -q 'name="password"' && break; sleep 3; done
check "原本的網頁已啟動" c curl -fs -m5 http://192.0.2.2:8081/index.php
ids() { n docker ps --filter label=com.docker.compose.project=zabbix --format '{{.Names}} {{.ID}}' | sort; }
BEFORE="$(ids)"
n sh -c "printf 'name: victim\nservices: {a: {image: %s, entrypoint: [sleep, \"100000\"]}}\n' '$WEB' > /s/compose.yaml; cd /s && docker compose up -d" >/dev/null 2>&1
failed_install() { ! FAIL_ON=.compose.yaml.new deploy install; }
check "上傳中斷時安裝失敗" failed_install
check "中斷後不留資料夾" n sh -c '! [ -e /s/zabbix-https ]'
check "中斷後沒有動到上層的其他專案" test -n "$(n docker ps -aq --filter label=com.docker.compose.project=victim)"
c sh -c 'for i in $(seq 150); do curl -s -m2 -o /dev/null -w "%{http_code}\n" http://192.0.2.2:8081/; sleep 0.2; done > /tmp/poll' &
POLL=$!
deploy install 2>&1 | tail -3
wait "$POLL"
check "安裝期間舊網址沒有中斷" test "$(c sort -u /tmp/poll)" = 200
check "原本的容器沒有重建" test "$BEFORE" = "$(ids)"
n cat /vault/ca.pem | c sh -c 'cat > /tmp/ca.pem'
get() { c curl -sS -m10 --cacert /tmp/ca.pem "$@"; }
check "新網址憑證正確" get -f -o /dev/null "https://$NAME/index.php"
check "沒有 CA 的電腦不信任" bash -c "! docker exec $P-client curl -sS -m10 https://$NAME/"
check "http 轉到 https" test "$(get -o /dev/null -w '%{redirect_url}' "http://$NAME/a?b=1")" = "https://$NAME/a?b=1"
login() { c rm -f /tmp/j /tmp/h; get -c /tmp/j -D /tmp/h -o /dev/null -w '%{http_code}' --data 'name=Admin&password=zabbix&enter=Sign+in&autologin=0' "$1/index.php"; }
audit() { n sh -c 'cd /zabbix && docker compose exec -T db psql -U zabbix -Atc "select ip from auditlog where action=8 order by clock desc, auditid desc limit 1"'; }
check "新網址登入成功" test "$(login "https://$NAME")" = 302
check "登入後看得到儀表板" bash -c "docker exec $P-client curl -sS -m10 --cacert /tmp/ca.pem -b /tmp/j 'https://$NAME/zabbix.php?action=dashboard.view' | grep -q '<title>.*Dashboard'"
check "登入 cookie 只走 HTTPS" c grep -qi 'set-cookie:.*secure' /tmp/h
check "稽核紀錄是使用者的 IP" test "$(audit)" = 192.0.2.50
check "偽造來源 IP 沒有用" bash -c "docker exec $P-client curl -sS -m10 --cacert /tmp/ca.pem -H 'X-Forwarded-For: 1.2.3.4' -o /dev/null --data 'name=Admin&password=zabbix&enter=Sign+in&autologin=0' https://$NAME/index.php"
check "偽造後紀錄仍是使用者的 IP" test "$(audit)" = 192.0.2.50
sleep 1
check "舊網址照常登入" test "$(login http://192.0.2.2:8081)" = 302
peer() { n docker run --rm --network zabbix_default --entrypoint sh -v /vault/ca.pem:/ca.pem:ro "$WEB" -c "$1"; }
check "容器名稱 web 仍只有原本的網頁" test "$(peer 'getent ahostsv4 web | awk "{print \$1}" | sort -u | wc -l')" = 1
check "NAS 上的容器用名稱連得到新入口" peer "curl -fsS -m10 --cacert /ca.pem -o /dev/null https://$NAME/index.php"
check "私鑰只有擁有者讀得到" test "$(n stat -c '%a %u' /s/zabbix-https/certs/site.pem)" = "600 1000"
check "代理和網頁容器沒有 CA 私鑰" bash -c "! docker exec $P-nas docker inspect zabbix-https zabbix-https-frontend | grep -q ca.key"
served() { c sh -c "echo | openssl s_client -connect 192.0.2.5:443 -servername $NAME 2>/dev/null | openssl x509 -noout -serial"; }
OLD="$(served)"
n rm /s/zabbix-https/certs/site.pem
n docker restart zabbix-https-cert >/dev/null
for _ in $(seq 50); do NEW="$(served)"; [ "$NEW" = "$OLD" ] || break; sleep 2; done
check "換發後自動載入新憑證" test -n "$NEW" -a "$NEW" != "$OLD"
n docker restart zabbix-https >/dev/null
up() { for _ in $(seq 60); do get -f -o /dev/null "https://$NAME/index.php" 2>/dev/null && return 0; sleep 2; done; return 1; }
check "容器重啟後恢復" up
docker restart -t 30 "$P-nas" >/dev/null
check "docker 重啟後自動起來" up
old_up() { for _ in $(seq 30); do c curl -fs -m5 -o /dev/null http://192.0.2.2:8081/index.php && return 0; sleep 2; done; return 1; }
check "docker 重啟後舊網址也恢復" old_up
check "重啟後 IP 與網卡號碼不變" test "$(n docker inspect -f '{{with index .NetworkSettings.Networks "zabbix-https_lan"}}{{.IPAddress}} {{.MacAddress}}{{end}}' zabbix-https)" = "192.0.2.5 02:42:c0:00:02:05"
n chmod 666 /var/run/docker.sock
printf 'server_names_hash_bucket_size 128;\n' > "$W/line"
sed -i "/server_tokens off;/r $W/line" "$W/monitor/zabbix-https/nginx.conf"
failed_update() { ! FAIL_ON='compose up' deploy install; }
check "更新時啟動失敗會回報" failed_update
check "重跑更新成功" deploy install
check "重跑後容器用的是新設定" n docker exec zabbix-https grep -q server_names_hash_bucket_size /opt/nginx.conf
started() { n docker inspect -f '{{.Id}}' zabbix-https; }
ID="$(started)"
check "設定沒變時重跑成功" deploy install
check "設定沒變時不重建容器" test "$ID" = "$(started)"
check "移除成功" deploy remove
check "移除後沒有資料夾" n sh -c '! [ -e /s/zabbix-https ]'
check "移除後其他專案的容器還在" test -n "$(n docker ps -aq --filter label=com.docker.compose.project=victim)"
check "移除後沒有殘留" test -z "$(n sh -c 'docker ps -aq --filter label=com.docker.compose.project=zabbix-https; docker network ls -q --filter name=zabbix-https')"
check "移除後舊網址正常" old_up
[ "$FAIL" = 0 ] || { n sh -c 'docker logs --tail 20 zabbix-https; docker logs --tail 20 zabbix-https-cert; docker logs --tail 20 zabbix-https-frontend' 2>&1 | tail -60; }
exit "$FAIL"
