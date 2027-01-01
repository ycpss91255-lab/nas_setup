#!/usr/bin/env bats

setup() {
    M="$BATS_TEST_DIRNAME/../zabbix-https"
    T="$(mktemp -d)"
    mkdir -p "$T/ca" "$T/certs"
    export CA_PATH="$T/ca" CERT_PATH="$T/certs" SITE_NAME=zabbix.example.test
}

teardown() { rm -rf "$T"; }

make_ca() {
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days "${1:-3650}" -subj "/CN=Test CA" \
        -keyout "$T/ca/ca.key" -out "$T/ca/ca.pem" -addext "keyUsage=critical,keyCertSign" 2>/dev/null
}

sum() { sha256sum < "$T/certs/site.pem"; }

@test "zabbix-https:第一次簽發憑證，名稱與權限正確" {
    make_ca
    run sh "$M/cert.sh" once
    [ "$status" -eq 0 ]
    [[ "$output" == *"已簽發 zabbix.example.test"* ]]
    [ "$(stat -c %a "$T/certs/site.pem")" = 600 ]
    openssl verify -CAfile "$T/ca/ca.pem" -purpose sslserver -verify_hostname zabbix.example.test "$T/certs/site.pem"
    openssl x509 -in "$T/certs/site.pem" -noout -checkend $((396 * 86400))
    run openssl x509 -in "$T/certs/site.pem" -noout -checkend $((398 * 86400))
    [ "$status" -ne 0 ]
    sh "$M/cert.sh" check
    [ "$(ls -A "$T/certs")" = site.pem ]
}

@test "zabbix-https:憑證還久時不換發" {
    make_ca
    sh "$M/cert.sh" once
    before="$(sum)"
    sh "$M/cert.sh" once
    [ "$before" = "$(sum)" ]
}

@test "zabbix-https:快到期時自動換發" {
    make_ca
    sh "$M/cert.sh" once
    before="$(sum)"
    RENEW_DAYS=398 sh "$M/cert.sh" once
    [ "$before" != "$(sum)" ]
    sh "$M/cert.sh" check
}

@test "zabbix-https:換了名稱或 CA 時重新簽發" {
    make_ca
    sh "$M/cert.sh" once
    SITE_NAME=other.example.test sh "$M/cert.sh" once
    SITE_NAME=other.example.test sh "$M/cert.sh" check
    run sh "$M/cert.sh" check
    [ "$status" -ne 0 ]
    before="$(sum)"
    make_ca
    SITE_NAME=other.example.test sh "$M/cert.sh" once
    [ "$before" != "$(sum)" ]
}

@test "zabbix-https:讀不到 CA 私鑰時保留舊憑證並報錯" {
    make_ca
    sh "$M/cert.sh" once
    before="$(sum)"
    rm "$T/ca/ca.key"
    RENEW_DAYS=398 run sh "$M/cert.sh" once
    [ "$status" -ne 0 ]
    [[ "$output" == *"ERROR:"* ]]
    [ "$before" = "$(sum)" ]
    [ "$(ls -A "$T/certs")" = site.pem ]
}

@test "zabbix-https:CA 快到期時憑證不會比 CA 晚到期，剩不到 100 天就報錯" {
    make_ca 250
    sh "$M/cert.sh" once
    run openssl x509 -in "$T/certs/site.pem" -noout -checkend $((201 * 86400))
    [ "$status" -ne 0 ]
    rm "$T/certs/site.pem"
    make_ca 50
    run sh "$M/cert.sh" once
    [ "$status" -ne 0 ]
    [ ! -e "$T/certs/site.pem" ]
}

@test "zabbix-https:loop 定期檢查並換發，收到 TERM 會結束" {
    make_ca
    RENEW_DAYS=398 CHECK_SECONDS=1 sh "$M/cert.sh" loop > "$T/log" 3>&- &
    pid=$!
    for _ in $(seq 50); do [ "$(grep -c 已簽發 "$T/log")" -lt 2 ] || break; sleep 0.2; done
    kill "$pid"
    wait "$pid"
    [ "$(grep -c 已簽發 "$T/log")" -ge 2 ]
}

@test "zabbix-https:compose 不和原本的 Zabbix 服務同名，CA 私鑰只給不連網的 cert" {
    python3 - "$M/compose.yaml" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
body = s.split("services:\n")[1].split("\nnetworks:\n")[0]
parts = re.split(r"(?m)^  ([a-z]+):\n", body)[1:]
svc = dict(zip(parts[::2], parts[1::2]))
assert set(svc) == {"cert", "frontend", "https"}, set(svc)
assert [n for n, b in svc.items() if "ca.key" in b] == ["cert"]
assert "network_mode: none" in svc["cert"]
assert all("pull_policy: never" in b and "restart: unless-stopped" in b for b in svc.values())
assert "ports:" not in s
assert "proxy_set_header X-Forwarded-For $remote_addr;" in open(sys.argv[1].replace("compose.yaml", "nginx.conf")).read()
PY
    read -r image _ < "$M/images.lock"
    grep -qF "image: &image $image" "$M/compose.yaml"
}

conf() {
    printf '%s\n' NAS_SSH=nas SITE_NAME=zabbix.example.test SITE_IP=192.0.2.5 LAN_SUBNET=192.0.2.0/24 LAN_PARENT=eth0 \
        CA_DIR=/vault "CA_FILE=$T/ca/ca.pem" > "$T/site.conf"
}

fake() {
    mkdir -p "$T/bin"
    lock="$(awk '{print $3}' "$M/images.lock")"
    cat > "$T/bin/ssh" <<SH
#!/bin/bash
echo "\${*: -1}" >> "$T/calls"
case "\${*: -1}" in
    *getcfg*) echo /cs/bin/docker ;;
    *'inspect zabbix-https'*) echo "${STATE:-new}"; echo id=1000:100; echo "ip=${OLD_IP:-}"; echo "ca=\$(sha256sum < "$T/ca/ca.pem" | cut -d' ' -f1)" ;;
    *'ping -c'*) printf '%s' "${SEEN:-}" ;;
    *'image inspect'*) echo "$lock" ;;
    *'cat > '*) cat >> "$T/uploaded"; echo changed ;;
    *'compose up'*) exit ${UP_RC:-0} ;;
esac
exit 0
SH
    printf '#!/bin/sh\nexit %s\n' "${PING_RC:-1}" > "$T/bin/ping"
    printf '#!/bin/sh\necho %s\n' "'<input name=\"password\">'" > "$T/bin/curl"
    chmod +x "$T/bin/"*
    : > "$T/calls"
}

deploy() { PATH="$T/bin:$PATH" SSH=ssh bash "$M/deploy.sh" "$@"; }

@test "zabbix-https deploy:dry-run 不改 NAS" {
    make_ca; conf; fake
    run deploy install --config "$T/site.conf" --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"MAC 02:42:c0:00:02:05"* ]]
    [[ "$(cat "$T/calls")" != *"compose up"* ]]
    [ ! -e "$T/uploaded" ]
}

@test "zabbix-https deploy:IP 有人用時停止，不上傳" {
    make_ca; conf
    PING_RC=0 fake
    run deploy install --config "$T/site.conf"
    [ "$status" -eq 1 ]
    [[ "$output" == *"已經有人用"* ]]
    SEEN="arp 00:11:22:33:44:55" fake
    run deploy install --config "$T/site.conf"
    [ "$status" -eq 1 ]
    [[ "$output" == *"已經有人用"* ]]
    [ ! -e "$T/uploaded" ]
}

@test "zabbix-https deploy:第一次啟動失敗會移除，已安裝的更新失敗不移除" {
    make_ca; conf
    UP_RC=1 fake
    run deploy install --config "$T/site.conf"
    [ "$status" -eq 1 ]
    [[ "$(cat "$T/calls")" == *"label=com.docker.compose.project=zabbix-https"*"rm -rf '/share/Container/monitor/zabbix-https'"* ]]
    STATE=installed UP_RC=1 fake
    run deploy install --config "$T/site.conf"
    [ "$status" -eq 1 ]
    [[ "$(cat "$T/calls")" != *"rm -rf"* ]]
}

@test "zabbix-https deploy:安裝成功會上傳設定並檢查網址" {
    make_ca; conf; fake
    run deploy install --config "$T/site.conf"
    [ "$status" -eq 0 ]
    [[ "$output" == *"完成:https://zabbix.example.test"* ]]
    grep -q '^SITE_MAC=02:42:c0:00:02:05$' "$T/uploaded"
    ! grep -q 'PRIVATE KEY' "$T/uploaded"
}

@test "zabbix-https deploy:CA_FILE 可以用相對路徑" {
    make_ca; conf; fake
    sed -i 's#^CA_FILE=.*#CA_FILE=ca/ca.pem#' "$T/site.conf"
    cd "$T"
    run deploy install --config "$T/site.conf"
    [ "$status" -eq 0 ]
}

@test "zabbix-https deploy:設定值有特殊字元或缺欄位時停止" {
    make_ca; conf; fake
    echo 'LAN_PARENT=eth0;reboot' >> "$T/site.conf"
    run deploy install --config "$T/site.conf"
    [ "$status" -eq 1 ]
    printf 'NAS_SSH=nas\n' > "$T/site.conf"
    run deploy install --config "$T/site.conf"
    [ "$status" -eq 1 ]
    [ ! -s "$T/calls" ]
}

@test "zabbix-https deploy:已有資料夾但沒有容器時停止，不刪既有檔案" {
    make_ca; conf
    STATE=leftover fake
    run deploy install --config "$T/site.conf"
    [ "$status" -eq 1 ]
    [[ "$output" == *"已經有"* ]]
    [[ "$(cat "$T/calls")" != *"rm -rf"* ]]
    [ ! -e "$T/uploaded" ]
}

@test "zabbix-https deploy:已安裝後換 IP 也先確認沒人用，沒換就不檢查" {
    make_ca; conf
    STATE=installed OLD_IP=192.0.2.9 PING_RC=0 fake
    run deploy install --config "$T/site.conf"
    [ "$status" -eq 1 ]
    [[ "$output" == *"已經有人用"* ]]
    STATE=installed OLD_IP=192.0.2.5 PING_RC=0 fake
    run deploy install --config "$T/site.conf"
    [ "$status" -eq 0 ]
}

@test "zabbix-https deploy:換 CA 後重跑會改變設定，讓容器重建" {
    make_ca; conf; fake
    deploy install --config "$T/site.conf"
    first="$(grep '^CA_ID=' "$T/uploaded")"
    rm "$T/uploaded"
    make_ca
    deploy install --config "$T/site.conf"
    [ "$first" != "$(grep '^CA_ID=' "$T/uploaded")" ]
}

@test "zabbix:網頁的 HTTP 埠只聽 NAS 本機" {
    run sed -n '/^  web:/,/^  setup:/{/^    ports:/,/^    environment:/p}' "$M/../zabbix/compose.yaml"
    [ "$output" = $'    ports:\n      - "127.0.0.1:8081:8080"\n    environment:' ]
}
