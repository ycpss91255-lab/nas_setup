#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
WORK="$(mktemp -d "$PWD/.work.XXXXXX")"
READER_PW='reader "pw" \ $HOME %{User-Name} # '"'"'test'
RADIUS_SECRET='radius "secret" \ $HOME %{User-Name} # '"'"'test'
QUOTED_PW='p"w \ $HOME %{User-Name} # '"'"'q'
SPACED_PW='  sp pw  '
COMPOSE_PROJECT_NAME="nas-setup-radius-test-$$"
RADIUS_TOOLS_IMAGE="$COMPOSE_PROJECT_NAME-login"
export WORK READER_PW RADIUS_SECRET QUOTED_PW SPACED_PW COMPOSE_PROJECT_NAME RADIUS_TOOLS_IMAGE
dc() { docker compose --project-directory . -f ../compose.yaml -f compose.test.yaml "$@"; }
read -r LOCK_IMAGE LOCK_DIGEST LOCK_ID < ../images.lock
PULLED=0
cleanup() {
    dc down -v >/dev/null 2>&1 || true
    [ "$PULLED" = 0 ] || docker image rm "$LOCK_IMAGE" "${LOCK_IMAGE%:*}@$LOCK_DIGEST" >/dev/null 2>&1 || true
    docker image rm "$COMPOSE_PROJECT_NAME-tools" "$RADIUS_TOOLS_IMAGE" >/dev/null 2>&1 || true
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

if ! docker image inspect "$LOCK_IMAGE" >/dev/null 2>&1; then
    docker pull -q "${LOCK_IMAGE%:*}@$LOCK_DIGEST" >/dev/null
    docker tag "${LOCK_IMAGE%:*}@$LOCK_DIGEST" "$LOCK_IMAGE"
    PULLED=1
fi
source ../../tools/images-common.sh
docker save "$LOCK_IMAGE" > "$WORK/image.tar"
check "本機的 FreeRADIUS 映像檔和 images.lock 一致" "$LOCK_ID" "$(tar_image_id "$WORK/image.tar")"
rm -f "$WORK/image.tar"
mkdir -p "$WORK/client" "$WORK/other"
cp -r ../conf "$WORK/conf"
bash ../make-certs.sh --out "$WORK/certs" >/dev/null
bash ../make-certs.sh --out "$WORK/other" >/dev/null
cp "$WORK/certs/ca.pem" "$WORK/client/ca.pem"
RENEWED="$(bash ../make-certs.sh --out "$WORK/certs" --renew)"
check "換發沿用原本的伺服器名稱" yes "$([[ "$RENEWED" == *radius.wifi.lan* ]] && echo yes || echo no)"
mkdir "$WORK/conf/certs"
cp "$WORK/certs/ca.pem" "$WORK/certs/server.pem" "$WORK/certs/server.key" "$WORK/conf/certs/"
bash ../../ldap/make-ldap-ca.sh --out "$WORK/ldap-ca" --dns ldap >/dev/null
check "憑證私鑰屬於執行者、權限 600" "$(id -u):$(id -g) 600 $(id -u):$(id -g) 600" "$(stat -c '%u:%g %a' "$WORK/certs/server.key" "$WORK/ldap-ca/server.key" 2>&1 | tr '\n' ' ' | sed 's/ $//')"
bash ../../ldap/make-ldap-ca.sh --out "$WORK/ldap-other" --dns ldap >/dev/null
mkdir "$WORK/ldap-certs"
cp "$WORK/ldap-ca/server.pem" "$WORK/ldap-ca/server.key" "$WORK/ldap-certs/"
cp "$WORK/ldap-ca/ca.pem" "$WORK/conf/certs/ldap-ca.pem"
mkdir "$WORK/conf/secrets"
printf '%s\n' "$READER_PW" > "$WORK/conf/secrets/ldap_bind_pw"
printf '%s\r\n' "$RADIUS_SECRET" > "$WORK/conf/secrets/radius_secret"
printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-01,eapol_test,,\r\n02-00-00-00-00-77,unknown-test,,\r\n02-00-00-00-00-B1,"測試, ""筆電""\r\n第二行",quoted,個人裝置\r\n02-00-00-00-00-B2,listed-no-user,,\r\n' > "$WORK/conf/wifi-macs.csv"
printf 'WIFI_MAC_MODE=enforce\n' > "$WORK/conf/wifi-mode.conf"
chmod 700 "$WORK/conf/secrets"
chmod 600 "$WORK/conf/secrets/"*
cp "$WORK/other/ca.pem" "$WORK/client/other.pem"

supplicant() {
    cat > "$WORK/client/$1.conf" <<EOF
network={
    ssid="test"
    key_mgmt=WPA-EAP
    eap=TTLS
    identity="$2"
    password="$3"
    anonymous_identity="anonymous"
    ca_cert="/client/$4"
    domain_match="$5"
    phase2="auth=PAP"
}
EOF
}
supplicant member member member-pw ca.pem radius.wifi.lan
supplicant wrong-password member nope ca.pem radius.wifi.lan
supplicant quoted-wrong quoted nope ca.pem radius.wifi.lan
supplicant outsider outsider outsider-pw ca.pem radius.wifi.lan
supplicant unknown nobody nobody-pw ca.pem radius.wifi.lan
supplicant empty-password member "" ca.pem radius.wifi.lan
supplicant wildcard 'mem*' member-pw ca.pem radius.wifi.lan
supplicant injection 'member)(uid=member' member-pw ca.pem radius.wifi.lan
supplicant other-case Member member-pw ca.pem radius.wifi.lan
supplicant other-ca member member-pw other.pem radius.wifi.lan
supplicant other-name member member-pw ca.pem radius.example.com
chmod -R a+rX "$WORK/client"

up() { dc up -d "$@" >"$WORK/up.log" 2>&1 || { cat "$WORK/up.log"; exit 1; }; }
ip_of() { docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$(dc ps -q "$1")"; }
start_radius() {
    up --force-recreate radius
    RADIUS="$(dc ps -aq radius)"
    for _ in $(seq 20); do
        grep -q 'Ready to process requests' <<<"$(docker logs "$RADIUS" 2>&1)" && break
        sleep 1
    done
    grep -q 'Ready to process requests' <<<"$(docker logs "$RADIUS" 2>&1)" \
        || { echo "not ok  容器啟動"; docker logs "$RADIUS" 2>&1 | tail -5; exit 1; }
    RADIUS_IP="$(ip_of radius)"
}
up --build ldap router syslog
CLIENT_IP="$(ip_of router)"
export CLIENT_IP
start_radius

wifi() { dc exec -T router sh -c "eapol_test -t 8 -c /client/$1.conf -a $RADIUS_IP -s \"\$RADIUS_SECRET\"" 2>&1 | tail -1; }
wifi_from() { dc exec -T router sh -c "eapol_test -t 8 -c /client/$1.conf -a $RADIUS_IP -s \"\$RADIUS_SECRET\" -M $2" 2>&1 | tail -1; }
pap() {
    dc exec -T -e RADIUS_IP="$RADIUS_IP" router sh -c 'printf "User-Name=member\nUser-Password=member-pw\nMessage-Authenticator=0x00\n" | radclient -t 3 -r 1 "$RADIUS_IP" auth "$RADIUS_SECRET"' 2>&1 \
        | sed -n 's/^Received \(Access-[A-Za-z]*\).*/\1/p'
}
udp_ports() { docker exec "$RADIUS" cat /proc/net/udp | awk 'NR > 1 {split($2, a, ":"); print a[2]}'; }

check "EAP-TTLS:帳密正確、在群組(伺服器憑證換發過，裝置用原本的 CA)" SUCCESS "$(wifi member)"
check "EAP-TTLS:密碼錯誤" FAILURE "$(wifi wrong-password)"
check "EAP-TTLS:不在群組" FAILURE "$(wifi outsider)"
check "EAP-TTLS:空密碼(LDAP 允許沒有密碼的登入時)" FAILURE "$(wifi empty-password)"
check "EAP-TTLS:帳號用萬用字元 mem*" FAILURE "$(wifi wildcard)"
check "EAP-TTLS:帳號夾帶 LDAP 查詢條件" FAILURE "$(wifi injection)"
check "EAP-TTLS:帳號大小寫不同" FAILURE "$(wifi other-case)"
check "EAP-TTLS:CA 不對" FAILURE "$(wifi other-ca)"
check "EAP-TTLS:伺服器名稱不對" FAILURE "$(wifi other-name)"
check "沒有 EAP 的 PAP 請求，帳密正確也拒絕" Access-Reject "$(pap || true)"
leaked() { grep -qF -e "$READER_PW" -e "$RADIUS_SECRET" -e member-pw && echo yes || echo no; }
syslog_log() { dc logs --no-log-prefix syslog 2>/dev/null; }
syslog_count() {
    local n=0
    for _ in $(seq 10); do
        n="$(syslog_log | grep -cF -- "$1" || true)"
        [ "$n" -ge "${2:-1}" ] && break
        sleep 1
    done
    echo "$n"
}
check "syslog:登入成功送到 NAS(帳號、路由器、裝置 MAC)" 1 "$(syslog_count 'wifi-radius: Login OK: [member] (client ')"
check "syslog:密碼錯誤、空密碼、沒有 EAP 的請求各記一筆" 3 "$(syslog_count 'wifi-radius: Login incorrect: [member] (client ' 3)"
check "syslog:不在群組只記一筆" 1 "$(syslog_count 'wifi-radius: Login incorrect: [outsider] (client ' 2)"
check "syslog:CA 不對、伺服器名稱不對的拒絕也送到 NAS" 2 "$(syslog_count 'wifi-radius: Login incorrect: [anonymous] (client ' 2)"
forged() {
    dc exec -T -e RADIUS_IP="$RADIUS_IP" router sh -c 'printf "%s\n" "User-Name=\"x\\nwifi-radius: Login OK: [forged]\"" User-Password=x Message-Authenticator=0x00 | radclient -t 3 -r 1 "$RADIUS_IP" auth "$RADIUS_SECRET"' >/dev/null 2>&1 || true
    syslog_count 'wifi-radius: Login incorrect: [<invalid>] (client ' >/dev/null
    syslog_log | grep -cF 'Login OK: [forged]' || true
}
check "syslog:帳號含換行時不會多出偽造的一行" 0 "$(forged)"
check "syslog:帳號含無法顯示的字元時改記 <invalid>" 1 "$(syslog_count 'wifi-radius: Login incorrect: [<invalid>] (client ')"
check "syslog:送到 NAS 的紀錄裡看不到密碼" no "$(syslog_log | leaked)"
trailing() {
    dc exec -T -e RADIUS_IP="$RADIUS_IP" router sh -c 'printf "%s\n" "User-Name=\"trailer\\n\"" User-Password=x Message-Authenticator=0x00 | radclient -t 3 -r 1 "$RADIUS_IP" auth "$RADIUS_SECRET"' >/dev/null 2>&1 || true
    syslog_count 'wifi-radius: Login incorrect: [<invalid>] (client ' 2 >/dev/null
    syslog_log | grep -c 'trailer' || true
}
check "syslog:帳號結尾有換行時改記 <invalid>" 0 "$(trailing)"
check "syslog:每一行都是完整的紀錄" 0 "$(syslog_log | grep -vc '^<' || true)"
local_time() {
    local ts
    ts="$(syslog_log | grep -F 'Login OK: [member]' | head -1 | sed -n 's/^<[0-9]*>\([A-Z][a-z][a-z] [ 0-9][0-9] [0-9:]*\) .*/\1/p')"
    [ -n "$ts" ] || { echo none; return; }
    local diff=$(( $(date +%s) - $(TZ=Asia/Taipei date -d "$ts" +%s) ))
    [ "${diff#-}" -le 600 ] && echo yes || echo "no($ts)"
}
check "syslog:時間是台北時間" yes "$(local_time)"
pri() { syslog_count "$1" >/dev/null; syslog_log | grep -F -- "$1" | cut -c1-4 | sort -u | tr '\n' ' '; }
check "syslog:成功是 info、失敗是 notice" "<86> <85> " "$(pri 'Login OK: [member]')$(pri 'Login incorrect: [outsider]')"
check "syslog:同一台裝置連續失敗超過 5 次，送一筆 err" "<83> " "$(pri 'Wi-Fi login failures: device ')"
wifi member >/dev/null || true
check "syslog:裝置登入成功，送一筆恢復的 err" "<83> " "$(pri 'Wi-Fi login recovered at ')"
for _ in 1 2 3 4 5; do wifi outsider >/dev/null || true; done
check "syslog:同一帳號連續失敗第 6 次，送一筆 err" "<83> " "$(pri 'wifi-radius: Wi-Fi login failures: account outsider failed 6 times in 10 min (AP ')"
wifi outsider >/dev/null || true
sleep 2
check "syslog:之後的失敗不再送 err" 1 "$(syslog_log | grep -cF 'Wi-Fi login failures: account outsider')"
wifi member >/dev/null || true
for _ in 1 2 3 4 5; do wifi wrong-password >/dev/null || true; done
wifi member >/dev/null || true
wifi wrong-password >/dev/null || true
sleep 2
check "syslog:成功登入後重新計算，不送 err" 0 "$(syslog_log | grep -cF 'Wi-Fi login failures: account member' || true)"
check "EAP-TTLS:不存在的帳號連續 7 次都是 FAILURE" "FAILURE FAILURE FAILURE FAILURE FAILURE FAILURE FAILURE " "$(for _ in 1 2 3 4 5 6 7; do wifi_from unknown 02:00:00:00:00:77; done | tr '\n' ' ')"
syslog_count 'Wi-Fi login failures: device 02-00-00-00-00-77 failed 6 times in 10 min, last account nobody (AP ' >/dev/null
sleep 2
unknown_log="$(syslog_log)"
check "syslog:不存在的帳號用 EAP-TTLS 連續失敗 7 次，每次都記一筆(含裝置 MAC)" 7 "$(grep -F 'wifi-radius: Login incorrect: [nobody] (client ' <<<"$unknown_log" | grep -cF 'cli 02-00-00-00-00-77)'; true)"
check "syslog:不存在的帳號連續失敗 7 次，送一筆裝置的 err" "<83> " "$(grep -F 'wifi-radius: Wi-Fi login failures: device 02-00-00-00-00-77 failed 6 times in 10 min, last account nobody (AP ' <<<"$unknown_log" | cut -c1-4 | sort -u | tr '\n' ' ')"
check "syslog:同一份紀錄裡裝置的 err 只有一筆、沒有帳號的 err" "1 0" "$(grep -cF 'Wi-Fi login failures: device 02-00-00-00-00-77' <<<"$unknown_log"; true) $(grep -cF 'Wi-Fi login failures: account nobody' <<<"$unknown_log"; true)"
check "MAC 白名單:不在名單的裝置，帳密正確也拒絕" FAILURE "$(wifi_from member 02:00:00:00:00:e1)"
check "MAC 白名單:MAC 用小寫冒號送來也認得" SUCCESS "$(wifi_from member 02:00:00:00:00:01)"
check "syslog:不在名單的拒絕記一筆 notice" "<85> " "$(pri 'Login rejected, device not in Wi-Fi allowlist: [anonymous] (client wifi_ap cli 02-00-00-00-00-E1)')"
check "syslog:不在名單的拒絕只有一筆、沒有帳密失敗" "1 0" "$(syslog_log | grep -cF 'cli 02-00-00-00-00-E1'; true) $(syslog_log | grep -F 'cli 02-00-00-00-00-E1' | grep -cF 'Login incorrect'; true)"
check "MAC 白名單:名單上記錄的使用者是別人，其他有效帳號也能連(只看 MAC)" SUCCESS "$(wifi_from member 02:00:00:00:00:b1)"
check "MAC 白名單:沒記錄使用者的 MAC,有效帳號能連" SUCCESS "$(wifi_from member 02:00:00:00:00:b2)"
check "MAC 白名單:名單上的 MAC,密碼錯誤仍拒絕" FAILURE "$(wifi_from wrong-password 02:00:00:00:00:b1)"
check "MAC 白名單:名單上的 MAC,不在 Wi-Fi 群組仍拒絕" FAILURE "$(wifi_from outsider 02:00:00:00:00:b2)"
check "MAC 白名單:不在名單的 MAC,帳密正確也拒絕(CSV 含跨行名稱)" FAILURE "$(wifi_from member 02:00:00:00:00:e3)"
check "syslog:沒有「綁別的帳號」的紀錄" 0 "$(syslog_log | grep -cF 'bound to another user'; true)"
check "容器紀錄:不在名單的拒絕寫明原因" yes "$(grep -q 'device not in Wi-Fi allowlist.*cli 02-00-00-00-00-E1' <<<"$(docker logs "$RADIUS" 2>&1)" && echo yes || echo no)"
check "沒有開測試用的 18120 埠" "" "$(udp_ports | grep -i 46C8 || true)"
check "計數放在有大小限制的 tmpfs" "tmpfs root:freerad 770 yes" "$(docker exec "$RADIUS" sh -c 'printf "%s %s " "$(stat -f -c %T /run/wifi-radius)" "$(stat -c "%U:%G %a" /run/wifi-radius)"; grep " /run/wifi-radius " /proc/mounts | grep -q "size=8192k.*nr_inodes=2048" && echo yes || echo no')"
wifi member >/dev/null || true
wifi quoted-wrong >/dev/null || true
sleep 2
docker exec "$RADIUS" sh -c 'cd /run/wifi-radius && i=0; while [ $i -lt 2100 ]; do true 2>/dev/null > "d-fill-$i" || break; i=$((i + 1)); done' 2>/dev/null || true
for _ in 1 2 3 4 5; do wifi quoted-wrong >/dev/null || true; done
check "計數檔塞滿時，存在的帳號仍會送 err" 1 "$(syslog_count 'wifi-radius: Wi-Fi login failures: account quoted on device 02-00-00-00-00-01 failed 6 times in 10 min (AP ')"
proc() { docker exec "$RADIUS" awk -v key="$1:" '$1 == key {print $2}' /proc/1/status; }
check "服務用一般使用者執行" 101 "$(proc Uid)"
check "服務不能再取得其他權限" 1 "$(proc NoNewPrivs)"
check "容器只保留啟動需要的權限" 00000000000000c3 "$(proc CapBnd)"
check "容器設定裡看不到密碼" no "$(docker inspect -f '{{json .Config}}' "$RADIUS" | python3 -c 'import json,sys; print("\n".join(json.load(sys.stdin)["Env"]))' | leaked)"
check "容器紀錄裡看不到密碼" no "$(docker logs "$RADIUS" 2>&1 | leaked)"

tester() { bash ../test-login.sh --network "container:$(dc ps -q router)" --server "$RADIUS_IP" --ca "$WORK/client/ca.pem" "$@"; }
result() {
    local out rc=0
    out="$("$@" 2>&1)" || rc=$?
    printf '%s %s' "$(printf '%s\n' "$out" | tr -d '\r' | tail -1)" "$([ "$rc" = 0 ] && echo 0 || echo 非0)"
}
login() { printf '%s\n%s\n' "$RADIUS_SECRET" "$2" | result tester --user "$1"; }
check "test-login.sh:帳密正確" "SUCCESS 0" "$(login member member-pw)"
check "test-login.sh:密碼錯誤" "FAILURE 非0" "$(login member nope)"
check "test-login.sh:密碼含引號、反斜線、\$、%、#、空白" "SUCCESS 0" "$(login quoted "$QUOTED_PW")"
check "test-login.sh:伺服器名稱不對" "FAILURE 非0" "$(printf '%s\n%s\n' "$RADIUS_SECRET" member-pw | result tester --name radius.example.com --user member)"
tty_login() {
    local cmd
    cmd="$(printf '%q ' bash ../test-login.sh --network "container:$(dc ps -q router)" --server "$RADIUS_IP" --ca "$WORK/client/ca.pem" --user "$1")"
    { sleep 3; printf '%s\r' "$RADIUS_SECRET"; sleep 1; printf '%s\r' "$2"; sleep 30; } | result script -qec "$cmd" /dev/null
}
check "test-login.sh:從終端機輸入，密碼前後的空白保留" "SUCCESS 0" "$(tty_login spaced "$SPACED_PW")"
check "test-login.sh:伺服器名稱含引號時停止" "伺服器名稱不能含引號、反斜線或換行 非0" "$(printf 'x\ny\n' | result tester --name 'radius.wifi.lan" phase2="auth=MSCHAPV2' --user member)"

cp "$WORK/ldap-other/ca.pem" "$WORK/conf/certs/ldap-ca.pem"
start_radius
check "EAP-TTLS:LDAP 的憑證不是 LDAP CA 簽的" FAILURE "$(wifi member)"
cp "$WORK/ldap-ca/ca.pem" "$WORK/conf/certs/ldap-ca.pem"
start_radius
check "EAP-TTLS:換回 LDAP CA 後可以登入" SUCCESS "$(wifi member)"
dc stop ldap >/dev/null 2>&1
check "EAP-TTLS:LDAP 連不上" FAILURE "$(wifi member)"
dc start ldap >/dev/null 2>&1
printf 'wrong-reader-pw\n' > "$WORK/conf/secrets/ldap_bind_pw"
start_radius
check "EAP-TTLS:查詢帳號的密碼錯誤" FAILURE "$(wifi member)"
printf '%s\n' "$READER_PW" > "$WORK/conf/secrets/ldap_bind_pw"
dc stop syslog >/dev/null 2>&1
start_radius
check "EAP-TTLS:恢復後可以登入(NAS syslog 停止時也可以)" SUCCESS "$(wifi member)"
dc start syslog >/dev/null 2>&1
printf 'WIFI_MAC_MODE=report\n' > "$WORK/conf/wifi-mode.conf"
start_radius
check "MAC 白名單 report 模式:不在名單也放行" SUCCESS "$(wifi_from member 02:00:00:00:00:e2)"
check "syslog:report 模式記一筆 notice" "<85> " "$(pri 'Device not in Wi-Fi allowlist (report only, allowed): [anonymous] (client wifi_ap cli 02-00-00-00-00-E2)')"
check "MAC 白名單 report 模式:帳密錯誤仍拒絕" FAILURE "$(wifi_from wrong-password 02:00:00:00:00:e2)"
printf 'MAC,名稱,使用者,類別\nDEFAULT,x,,\n' > "$WORK/conf/wifi-macs.csv"
up --force-recreate radius
sleep 3
check "白名單格式錯誤時容器停下並說明" yes "$(grep -q '第 2 行' <<<"$(docker logs "$(dc ps -aq radius)" 2>&1)" && echo yes || echo no)"
exit "$FAILED"
