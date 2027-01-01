#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
source tools/test/fake-nas.sh
unset READER_PW RADIUS_SECRET QUOTED_PW SPACED_PW COMPOSE_PROJECT_NAME CLIENT_IP
FAILED=0
check() {
    local title="$1"
    shift
    if "$@"; then
        echo "ok      $title"
    else
        echo "not ok  $title"
        FAILED=1
    fi
}

for file in radius/deploy.sh tools/nas-deploy.sh; do
    check "有 $file" test -f "$file"
done
[ "$FAILED" = 0 ] || exit 1

umask 077
work="$(mktemp -d "$PWD/radius/test/.work.XXXXXX")"
dir=/share/Container/wifi-radius
lock=/share/Container/.wifi-radius.deploy-lock
tools="${1:-nas-setup-radius-deploy-$$}"
read -r image digest image_id < radius/images.lock
cleanup() {
    if [ -n "${FAKE_NAS:-}" ]; then
        docker rm -fv "$FAKE_NAS-router" "$FAKE_NAS-ldap" >/dev/null 2>&1 || true
    fi
    fake_nas_stop
    if [ "$built" = 1 ]; then docker image rm "$tools" >/dev/null 2>&1 || true; fi
    rm -rf "$work"
}
built=0
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
trap 'echo "not ok  部署測試在第 $LINENO 行中止" >&2' ERR
if [ $# = 0 ]; then
    docker build -q -t "$tools" radius/test >/dev/null
    built=1
fi
docker image inspect "$image" >/dev/null 2>&1 || {
    docker pull -q "${image%:*}@$digest" >/dev/null
    docker tag "${image%:*}@$digest" "$image"
}
fake_nas_start "$work" 192.0.2
nas_load "$image" "$tools"
bash ldap/make-ldap-ca.sh --out "$work/ldap" --dns ldap.example.com --ip 192.0.2.3 >/dev/null
bash radius/make-certs.sh --out "$work/local" >/dev/null
openssl req -new -key "$work/local/server.key" -subj /CN=radius.wifi.lan -out "$work/short.csr"
printf 'subjectAltName=DNS:radius.wifi.lan\nextendedKeyUsage=serverAuth\n' > "$work/short.ext"
openssl x509 -req -in "$work/short.csr" -CA "$work/local/ca.pem" -CAkey "$work/local/ca.key" \
    -set_serial 42 -days 20 -extfile "$work/short.ext" -out "$work/short.pem" 2>/dev/null
mkdir -p "$work/input/certs" "$work/slapd"
cp "$work/local"/{ca.pem,server.pem,server.key} "$work/input/certs/"
cp "$work/ldap/ca.pem" "$work/input/ldap-ca.pem"
cp "$work/ldap"/{server.pem,server.key} "$work/slapd/"
openssl rand -hex 24 > "$work/input/ldap_bind_pw"
openssl rand -base64 24 > "$work/input/radius_secret"
cat "$work/input/"{ldap_bind_pw,radius_secret} > "$work/patterns"
printf 'MAC,名稱,使用者,類別\n02-00-00-00-00-01,測試裝置,member,個人裝置\n' > "$work/input/macs.csv"
docker run -d --name "$FAKE_NAS-ldap" --network "$FAKE_NET" --ip 192.0.2.3 \
    -v "$PWD/radius/test/ldap.sh:/ldap.sh:ro" -v "$work/slapd:/certs:ro" \
    -v "$work/input/ldap_bind_pw:/reader:ro" "$tools" sh -ec '
        read -r READER_PW < /reader
        QUOTED_PW=quoted SPACED_PW=spaced
        . /ldap.sh
    ' >/dev/null
docker run -d --name "$FAKE_NAS-router" --network "$FAKE_NET" --ip 192.0.2.4 \
    "$tools" socat -u TCP-LISTEN:1514,fork,reuseaddr STDOUT >/dev/null

cat > "$work/site" <<'CONF'
LDAP_HOST=192.0.2.3
LDAP_BASE_DN=dc=example,dc=com
LDAP_BIND_USER=reader
WIFI_GROUP=lab-wifi
CLIENT_IP=192.0.2.4
SYSLOG_HOST=192.0.2.4
SYSLOG_PORT=1514
TZ=Asia/Taipei
CONF
settings() {
    cat "$work/site"
    echo "CERT_DIR=$1/certs"
    echo "LDAP_CA_FILE=$1/ldap-ca.pem"
    echo "LDAP_BIND_PW_FILE=$1/ldap_bind_pw"
    echo "RADIUS_SECRET_FILE=$1/radius_secret"
    echo "MAC_CSV=$1/macs.csv"
    echo MAC_MODE=enforce
}
settings /home/nas/input > "$work/full"
settings "$work/input" > "$work/remote"
sed '/^LDAP_BASE_DN=/d; /^CLIENT_IP=/d; /^SYSLOG_HOST=/d' "$work/full" > "$work/missing"
cp "$work/full" "$work/unknown"
echo 'BAD=$(touch /home/nas/executed)' >> "$work/unknown"
sed 's/^SYSLOG_HOST=.*/SYSLOG_HOST=127.0.0.1/' "$work/full" > "$work/loopback"
sed 's/^SYSLOG_PORT=.*/SYSLOG_PORT=1515/' "$work/full" > "$work/changed"
sed '/^RADIUS_SECRET_FILE=/d; /^MAC_/d' "$work/full" > "$work/defaults"
tar cf - radius/{deploy.sh,make-certs.sh,compose.yaml,images.lock,conf} tools/*.sh \
    -C "$work" input full site missing unknown loopback changed defaults short.pem |
    docker exec -i -u nas -w /home/nas "$FAKE_NAS" tar xf -

ldap_ready() {
    nas bash -c 'openssl s_client -connect 192.0.2.3:636 -CAfile input/ldap-ca.pem -verify_ip 192.0.2.3 -verify_return_error </dev/null' >/dev/null 2>&1
}
wait_ldap() {
    for _ in {1..30}; do
        if ldap_ready; then return 0; fi
        sleep 1
    done
    return 1
}
wait_ldap

deploy() { nas bash radius/deploy.sh "$@"; }
clean_output() {
    local rc=0
    grep -aF -f "$work/patterns" -e 'BEGIN PRIVATE KEY' -e 'LDAP_BIND_PW_FILE=/home/nas/' -e 'entrypoint: ["sh", "/opt/wifi/start.sh"]' "$@" >/dev/null || rc=$?
    [ "$rc" = 1 ]
}
run_case() {
    local title="$1" expected="$2" rc=0 start=$SECONDS
    shift 2
    "$@" </dev/null > "$work/output" 2>&1 || rc=$?
    if [ "$2" = here ]; then echo "here 耗時 $((SECONDS-start)) 秒"; fi
    check "$title（預期 $expected，實際 $rc）" test "$rc" = "$expected"
    check "$title 不輸出密碼、私鑰或整份設定" clean_output "$work/output"
    check "$title 每行不超過 2 KB" env LC_ALL=C awk 'length>2048 {exit 1}' "$work/output"
}
mentions() { check "輸出提到 $1" grep -Eq "$1" "$work/output"; }
state() { nas_docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.State.Status}} {{.RestartCount}}' wifi-radius; }
snapshot() {
    nas_root bash -ec '
        find /share /data/Container -exec stat -c "%N %i %a %u %g %y %z" {} + | sort
        find /share /data/Container -type f -exec sha256sum {} + | sort
    '
    nas_docker ps -a --no-trunc --format '{{.ID}} {{.Names}} {{.State}}' | sort
    nas_docker network ls --no-trunc -q | sort
    nas_docker image ls --no-trunc -q | sort
}
unchanged() {
    snapshot > "$work/before"
    run_case "$@"
    snapshot > "$work/after"
    check "$1 前後檔案、容器、網路與映像檔相同" cmp -s "$work/before" "$work/after"
}
login() {
    local rc=0
    { cat "$work/input/radius_secret"; printf '%s\n' "$2"; } |
        RADIUS_TOOLS_IMAGE="$tools" bash radius/test-login.sh --network "container:$FAKE_NAS-router" \
            --server "$FAKE_IP" --user "$1" --ca "$work/client.pem" > "$work/login" 2>&1 || rc=$?
    if [ "$3" = SUCCESS ]; then
        [ "$rc" = 0 ] && grep -qx SUCCESS "$work/login"
    else
        [ "$rc" != 0 ] && grep -qx FAILURE "$work/login" && grep -Eq 'Access-Reject|EAP-FAILURE' "$work/login"
    fi
}
healthy() {
    check "容器穩定執行" test "$(state | awk '{print $3,$4}')" = 'running 0'
    check "映像檔符合 images.lock" test "$(nas_docker inspect -f '{{.Image}}' wifi-radius)" = "$image_id"
    check "已就緒" grep -q 'Ready to process requests' <<<"$(nas_docker logs wifi-radius 2>&1)"
    unchanged "檢查部署" 0 deploy check --conf site
    mentions ok
    for path in "$dir/.deploy-pending" "$dir/.deploy-old" "$lock"; do
        check "已清除 $path" nas test ! -e "$path"
    done
    check "假路由器 EAP-TTLS 群組成員登入" login member member-pw SUCCESS
}
permissions() {
    check "資料夾權限都是 700" test "$(nas find "$dir" -type d -printf '%m\n' | sort -u)" = 700
    check "檔案權限都是 600" test "$(nas find "$dir" -type f -printf '%m\n' | sort -u)" = 600
    check "沒有符號連結" test -z "$(nas find "$dir" -type l)"
}
no_ca_key() {
    check "NAS 沒有 CA 私鑰" test -z "$(nas_root find /data /home/nas /tmp /var/tmp -name ca.key)"
}
unchanged "首次預覽" 0 deploy plan --conf full
mentions '建立|新增'
unchanged "一次列出缺少的設定" 2 deploy here --conf missing -y
for key in LDAP_BASE_DN CLIENT_IP SYSLOG_HOST; do mentions "$key"; done
unchanged "拒絕未知設定" 2 deploy here --conf unknown -y
check "沒有執行設定檔" nas test ! -e executed
unchanged "拒絕本機 syslog" 2 deploy here --conf loopback -y
nas mv input/certs/server.key saved.key
unchanged "NAS 不自行產生缺少的憑證" 2 deploy here --conf full -y
nas bash -c 'umask 077; openssl genpkey -algorithm RSA -out input/certs/server.key' 2>/dev/null
unchanged "拒絕不配對的私鑰" 2 deploy here --conf full -y
nas mv saved.key input/certs/server.key
nas mv input/certs/ca.pem saved.ca
nas cp input/ldap-ca.pem input/certs/ca.pem
unchanged "拒絕非本站 CA 簽發的伺服器憑證" 2 deploy here --conf full -y
nas mv saved.ca input/certs/ca.pem
nas mv input/ldap-ca.pem saved.ldap
nas cp input/certs/ca.pem input/ldap-ca.pem
unchanged "LDAP 憑證驗證失敗時停止" 1 deploy here --conf full -y
nas mv saved.ldap input/ldap-ca.pem
nas_root unlink /share/Container
unchanged "缺少 Container 時停止" 1 deploy here --conf full -y
mentions Container
nas_root install -d -o nas /share/Container
unchanged "Container 落在 tmpfs 時停止" 1 deploy here --conf full -y
nas_root rmdir /share/Container
nas_root ln -s /data/Container /share/Container
cat > "$work/getcfg" <<'GETCFG'
#!/bin/sh
case "$*" in
    *[Rr][Aa][Dd][Ii][Uu][Ss]*) echo TRUE ;;
    *) exec /usr/bin/getcfg.original "$@" ;;
esac
GETCFG
chmod 755 "$work/getcfg"
nas_root mkdir -p /etc/config
nas_root touch /etc/config/radius_global.conf
nas_root mv /usr/bin/getcfg /usr/bin/getcfg.original
copy_in "$work/getcfg" "$FAKE_NAS" /usr/bin/getcfg
unchanged "QTS 內建 RADIUS 開啟時停止" 1 deploy here --conf full -y
mentions '內建|QTS'
nas_root mv -f /usr/bin/getcfg.original /usr/bin/getcfg
nas_root rm /etc/config/radius_global.conf
managed="$(nas_docker run -d --name wifi-radius --label com.docker.compose.project.config_files=/data/application/wifi-radius/docker-compose.yml "$tools" sleep infinity)"
unchanged "網頁管理時可以預覽" 0 deploy plan --conf full
unchanged "網頁管理時仍執行檢查" 1 deploy check --conf full
mentions NG
for action in here remove; do
    unchanged "拒絕對網頁管理的容器執行 $action" 1 deploy "$action" --conf full -y
    mentions 'Container Station'
    check "網頁管理的容器 ID 不變" test "$(nas_docker inspect -f '{{.Id}}' wifi-radius)" = "$managed"
done
nas_docker rm -f wifi-radius >/dev/null
for port in 1812 1813; do
    nas_docker run -d --name occupied --network host "$tools" socat -u "UDP4-RECV:$port" STDOUT >/dev/null
    for _ in {1..20}; do
        if nas netstat -lnu | grep -E ":$port " >/dev/null; then break; fi
        sleep 0.2
    done
    nas netstat -lnu | grep -E ":$port " >/dev/null
    unchanged "UDP $port 被占用時停止" 1 deploy here --conf full -y
    mentions "$port"
    nas_docker rm -f occupied >/dev/null
done

cat > "$work/docker" <<'WRAPPER'
#!/bin/sh
set -eu
d=/share/Container/wifi-radius
h=/home/nas
case " $* " in
    " logs "*)
        if [ -f "$h/rotated" ]; then
            /opt/docker "$@" 2>&1 | sed '/Ready to process requests/d'
            exit 0
        fi ;;
    *" compose -p wifi-radius "*" up "*)
        if [ -f "$h/fault" ] && [ -f "$d/.deploy-pending" ]; then
            fault="$(cat "$h/fault")"
            mv "$h/fault" "$h/triggered"
            case "$fault" in
                kill) kill -KILL "$(cat "$h/deploy.pid")" ;;
                fail|first)
                    /opt/docker "$@"
                    /opt/docker inspect -f '{{.Id}}' wifi-radius > "$h/failed.id"
                    cp "$d/compose.site.yaml" "$h/failed.site"
                    cp "$d/wifi-macs.csv" "$h/failed.csv"
                    if [ "$fault" = fail ]; then /opt/docker rm -f wifi-radius >/dev/null; fi ;;
                disconnect)
                    touch "$h/starting"
                    sleep 5 ;;
            esac
            exit 1
        fi ;;
esac
exec /opt/docker "$@"
WRAPPER
chmod 755 "$work/docker"
nas_root unlink "$FAKE_DOCKER"
copy_in "$work/docker" "$FAKE_NAS" "$FAKE_DOCKER"
cp "$work/local/ca.pem" "$work/client.pem"
run_case "首次部署" 0 deploy here --conf full -y
permissions
no_ca_key
for file in radius/compose.yaml radius/conf/*.* radius/conf/*/*; do
    name="${file#radius/}"
    check "程式檔 $name 與來源一致" nas cmp -s "$file" "$dir/${name#conf/}"
done
for file in certs/{ca.pem,server.pem,server.key}; do
    check "採用指定的 $file" nas cmp -s "input/$file" "$dir/$file"
done
check "採用 LDAP CA" nas cmp -s input/ldap-ca.pem "$dir/certs/ldap-ca.pem"
for file in ldap_bind_pw radius_secret; do
    check "採用指定的 $file" nas cmp -s "input/$file" "$dir/secrets/$file"
done
check "套用白名單" nas cmp -s input/macs.csv "$dir/wifi-macs.csv"
check "啟用白名單" nas grep -qx WIFI_MAC_MODE=enforce "$dir/wifi-mode.conf"
check "專案名稱" test "$(nas_docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' wifi-radius)" = wifi-radius
nas_docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' wifi-radius > "$work/env"
while read -r setting; do
    check "套用 ${setting%%=*}" grep -Fxq "$setting" "$work/env"
done < "$work/site"
nas_docker logs wifi-radius > "$work/log" 2>&1
check "容器設定和紀錄沒有密碼" clean_output "$work/env" "$work/log"
healthy
check "假路由器 EAP-TTLS 密碼錯誤遭拒" login member nope FAILURE
check "假路由器 EAP-TTLS 非群組成員遭拒" login outsider outsider-pw FAILURE
unchanged "運作中預覽" 0 deploy plan --conf full
old="$(state)"
run_case "原設定重跑" 0 deploy here --conf full -y
check "容器 ID 與啟動時間不變" test "$old" = "$(state)"
check "沿用 CA" nas cmp -s input/certs/ca.pem "$dir/certs/ca.pem"
nas touch rotated
unchanged "紀錄輪替後仍能檢查服務" 0 deploy check --conf full
run_case "紀錄輪替後原設定重跑" 0 deploy here --conf full -y
check "紀錄輪替後容器 ID 與啟動時間不變" test "$old" = "$(state)"
nas rm rotated
nas_root touch /etc/config/radius_global.conf
unchanged "getcfg 讀取 QTS 設定失敗時檢查不通過" 1 deploy check --conf full
mentions 'NG  QTS'
unchanged "getcfg 讀取 QTS 設定失敗時停止" 1 deploy here --conf full -y
mentions '無法確認 QTS'
nas_root rm /etc/config/radius_global.conf
nas mkdir "$lock"
nas bash -c 'echo 1 > "$1/pid"' _ "$lock"
for action in here remove; do
    unchanged "其他程序持鎖時拒絕 $action" 1 deploy "$action" --conf full -y
done
nas rm -r "$lock"
nas chmod 644 "$dir/secrets/radius_secret"
unchanged "檢查發現密碼權限錯誤" 1 deploy check --conf full
mentions NG
nas chmod 600 "$dir/secrets/radius_secret"
nas cp short.pem "$dir/certs/server.pem"
unchanged "檢查發現伺服器憑證剩不到 30 天" 1 deploy check --conf site
mentions NG
nas cp input/certs/server.pem "$dir/certs/server.pem"
for kind in link directory; do
    nas mv "$dir/secrets/ldap_bind_pw" saved.pw
    if [ "$kind" = link ]; then
        nas ln -s /home/nas/saved.pw "$dir/secrets/ldap_bind_pw"
    else
        nas mkdir "$dir/secrets/ldap_bind_pw"
    fi
    run_case "拒絕不安全的密碼目的地 $kind" 1 deploy here --conf full --replace -y
    check "原密碼不變" nas cmp -s saved.pw input/ldap_bind_pw
    nas rm -rf "$dir/secrets/ldap_bind_pw"
    nas mv saved.pw "$dir/secrets/ldap_bind_pw"
done
unchanged "檢查發現環境值不同" 1 deploy check --conf changed
mentions NG
docker stop "$FAKE_NAS-ldap" >/dev/null
unchanged "檢查發現 LDAP 離線" 1 deploy check --conf full
mentions NG
docker start "$FAKE_NAS-ldap" >/dev/null
wait_ldap
nas bash -ec '
    umask 077
    cd "$1"
    mkdir backup
    echo keep > backup/other
    echo legacy > wifi-macs.txt
    echo "02-00-00-00-00-02,人工新增,member,個人裝置" >> wifi-macs.csv
    cp wifi-macs.csv /home/nas/edited
' _ "$dir"
nas setfacl -m u:65532:r "$dir/backup/other"
other_state() { nas stat -c '%i %a %z' "$dir/backup/other" "$dir/wifi-macs.txt"; nas sha256sum "$dir/backup/other" "$dir/wifi-macs.txt"; }
other="$(other_state)"
run_case "保留人工修改" 0 deploy here --conf full -y
mentions '保留|不同'
check "人工修改的名單未被覆蓋" nas cmp -s edited "$dir/wifi-macs.csv"
nas setfacl -m u:65532:rwx "$dir" "$dir/mods"
nas setfacl -m u:65532:r "$dir/mods/ldap"
run_case "替換名單並修正權限" 0 deploy here --conf full --replace -y
check "名單已換回" nas cmp -s input/macs.csv "$dir/wifi-macs.csv"
backup_ok() {
    nas bash -c 'for f in "$1".bak-*; do
        if cmp -s "$2" "$f" && [ "$(stat -c %a "$f")" = 600 ]; then exit 0; fi
    done; exit 1' _ "$dir/$1" "$2"
}
check "人工名單有 600 備份" backup_ok wifi-macs.csv edited
check "部署檔案移除額外 ACL" test -z "$(nas getfacl -sp "$dir/mods/ldap")"
check "資料夾封閉其他帳號存取" test "$(nas stat -c %a "$dir" "$dir/mods" | sort -u)" = 700
check "其他工具的檔案與 ACL 不變" test "$other" = "$(other_state)"

old="$(state)"
nas cp input/macs.csv saved.csv
nas bash -c 'echo DEFAULT,x,, >> input/macs.csv'
run_case "錯誤的名單在換檔前被拒絕" 2 deploy here --conf full --replace -y
check "仍在執行原容器" test "$old" = "$(state)"
check "仍是原名單" nas cmp -s saved.csv "$dir/wifi-macs.csv"
nas mv saved.csv input/macs.csv
nas cp "$dir/compose.site.yaml" original.site
nas cp input/macs.csv saved.csv
nas cp edited input/macs.csv
nas bash -c 'echo fail > fault'
run_case "換檔並啟動新版後失敗" 1 deploy here --conf changed --replace -y
check "觸發失敗時已套用新環境" nas grep -q 1515 failed.site
check "觸發失敗時已換名單" nas cmp -s edited failed.csv
check "觸發失敗時已建立新容器" nas test -s failed.id
check "新版容器 ID 與舊版不同" test "$(nas cat failed.id)" != "${old%% *}"
check "還原原環境" nas cmp -s original.site "$dir/compose.site.yaml"
check "還原原名單" nas cmp -s saved.csv "$dir/wifi-macs.csv"
nas mv saved.csv input/macs.csv
healthy
interrupt_up() {
    nas bash -c 'echo kill > fault; echo $$ > deploy.pid; exec bash radius/deploy.sh here --conf full -y'
}
old="$(state)"
nas cp radius/conf/mods/ldap original.ldap
nas bash -c 'echo >> radius/conf/mods/ldap'
run_case "安裝後啟動前中斷" 137 interrupt_up here
check "中斷時服務未重啟" test "$old" = "$(state)"
check "新程式檔已就位" nas cmp -s radius/conf/mods/ldap "$dir/mods/ldap"
check "保留未完成標記" nas test -f "$dir/.deploy-pending"
check "快照目錄權限 700" test "$(nas stat -c %a "$dir/.deploy-old")" = 700
check "快照檔案權限 600" test "$(nas find "$dir/.deploy-old" -type f -printf '%m\n' | sort -u)" = 600
check "快照保留舊版" nas cmp -s "$dir/.deploy-old/mods/ldap" /home/nas/original.ldap
run_case "中斷後重跑" 0 deploy here --conf full -y
check "重建容器套用已就位的新檔" test "${old%% *}" != "$(nas_docker inspect -f '{{.Id}}' wifi-radius)"
healthy
check "其他工具的檔案與 ACL 仍不變" test "$other" = "$(other_state)"

files() { nas bash -ec 'cd "$1"; find . -type f -exec sha256sum {} + | sort' _ "$dir"; }
files > "$work/kept"
for round in 1 2; do
    run_case "第 $round 次移除" 0 deploy remove -y
    mentions "$dir"
    check "已移除容器" test -z "$(nas_docker ps -aq --filter name=^/wifi-radius$)"
    check "已移除專案網路" test -z "$(nas_docker network ls -q --filter label=com.docker.compose.project=wifi-radius)"
    files > "$work/after"
    check "設定、憑證、密碼與資料保留" cmp -s "$work/kept" "$work/after"
done
nas_root mv "$dir" /data/previous
nas cp original.ldap radius/conf/mods/ldap

cat > "$work/ssh" <<'SSH_WRAPPER'
#!/bin/sh
set -eu
base=${0%/*}
case "$*" in
    *"tar -xf -"*)
        echo $$ > "$base/ssh.pid"
        bundle="$(mktemp "$base/bundle.XXXXXX")"
        cat > "$bundle"
        tar -tf "$bundle" >> "$base/members"
        if [ -s "$base/input/certs/ca.key" ]; then
            sed -n '3p' "$base/input/certs/ca.key" >> "$base/key-lines"
        fi
        if grep -Eq '(^|/)ca\.key$' "$base/members" || grep -aFqf "$base/key-lines" "$bundle"; then
            touch "$base/sent-key"
            exit 1
        fi
        exec ssh "$@" < "$bundle" ;;
esac
exec ssh "$@"
SSH_WRAPPER
chmod 700 "$work/ssh"
SSH="$work/ssh ${SSH#ssh }"
mv "$work/input/certs" "$work/prepared"
openssl rand -base64 24 > "$work/input/radius_secret"
cat "$work/input/radius_secret" >> "$work/patterns"
awk 'FNR==3' "$work/local/ca.key" "$work/ldap/ca.key" > "$work/key-lines"
temporaries() { nas_root find /tmp /var/tmp /home/nas -mindepth 1 | sort; }
remote_deploy() {
    local pid rc=0 deadline=$((SECONDS+90))
    shift
    bash radius/deploy.sh here --nas nas@127.0.0.1 -y "$@" &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if { ps -eww -o args=; nas_root ps -eww -o args=; } | grep -Ff "$work/patterns" >/dev/null; then
            touch "$work/leak"
        fi
        if [ -f "$work/disconnect" ]; then
            if nas test -e starting; then
                kill -KILL "$(cat "$work/ssh.pid")" || return 2
                rm "$work/disconnect"
            elif [ "$SECONDS" -ge "$deadline" ]; then
                kill "$pid" || true
                wait "$pid" || true
                return 2
            fi
        fi
        sleep 0.2
    done
    wait "$pid" || rc=$?
    return "$rc"
}
ssh_clean() {
    check "SSH 暫存已清除" test "$before" = "$(temporaries)"
    check "部署期間兩端程序參數沒有密碼" test ! -e "$work/leak"
    check "SSH 傳輸包含伺服器私鑰" grep -Eq '/server\.key$' "$work/members"
    check "SSH 封包沒有 CA 私鑰" test ! -e "$work/sent-key"
    no_ca_key
}
before="$(temporaries)"
nas mkdir -p "$dir/certs" "$dir/secrets"
run_case "經 sshd 首次部署並自動產生憑證" 0 remote_deploy here --conf "$work/remote"
check "管理端有 CA 私鑰" test -s "$work/input/certs/ca.key"
ssh_clean
cp "$work/input/certs/ca.pem" "$work/client.pem"
ca="$(sha256sum "$work/input/certs/"ca.*)"
old="$(state)"
run_case "經 SSH 重跑沿用 CA" 0 remote_deploy here --conf "$work/remote"
check "CA 與私鑰不變" test "$ca" = "$(sha256sum "$work/input/certs/"ca.*)"
check "遠端重跑不重建、不重啟" test "$old" = "$(state)"
ssh_clean
healthy
nas cp "$dir/certs/ca.pem" saved.remote.ca
nas cp "$dir/secrets/radius_secret" saved.remote.secret
before="$(temporaries)"
run_case "來源不同仍沿用已部署的憑證和密碼" 0 deploy here --conf full -y
check "已部署 CA 未換掉" nas cmp -s saved.remote.ca "$dir/certs/ca.pem"
check "已部署密碼未換掉" nas cmp -s saved.remote.secret "$dir/secrets/radius_secret"
check "仍能使用原 CA 登入" login member member-pw SUCCESS

sed 's/SYSLOG_PORT=1514/SYSLOG_PORT=1515/' "$work/remote" > "$work/next"
nas bash -c 'echo fail > fault'
nas truncate -s 0 failed.id
run_case "SSH 換檔後失敗" 1 remote_deploy here --conf "$work/next"
check "SSH 已執行新版啟動" nas test -s failed.id
ssh_clean
healthy
nas bash -c 'echo disconnect > fault'
touch "$work/disconnect"
run_case "啟動前 SSH 斷線" 1 remote_deploy here --conf "$work/next"
check "在啟動時中斷 SSH" test ! -e "$work/disconnect"
nas rm -f starting fault
deadline=$((SECONDS+120))
while nas test -d "$lock" || [ "$before" != "$(temporaries)" ]; do
    [ "$SECONDS" -lt "$deadline" ] || break
    sleep 1
done
ssh_clean
healthy

restore="$work/restore"
mkdir -p "$restore/certs" "$restore/secrets"
sites=(wifi-macs.csv wifi-mode.conf certs/{ca.pem,server.pem,server.key,ldap-ca.pem} secrets/{ldap_bind_pw,radius_secret})
for file in "${sites[@]}"; do
    nas cat "/data/previous/$file" > "$restore/$file"
done
cp "$work/local/ca.key" "$restore/certs/ca.key"
chmod 755 "$restore" "$restore/certs" "$restore/secrets"
chmod 640 "$restore"/{wifi-*,certs/*,secrets/*}
run_case "經 SSH 從備份替換站點檔" 0 remote_deploy here --conf "$work/site" --from "$restore" --replace
ssh_clean
for file in "${sites[@]}"; do
    check "還原 $file" nas cmp -s "/data/previous/$file" "$dir/$file"
done
check "替換 CA 前有 600 備份" backup_ok certs/ca.pem saved.remote.ca
check "替換密碼前有 600 備份" backup_ok secrets/radius_secret saved.remote.secret
cp "$restore/secrets/radius_secret" "$work/input/radius_secret"
cp "$work/local/ca.pem" "$work/client.pem"
permissions
healthy
run_case "移除還原後的服務" 0 deploy remove -y
nas_root mv "$dir" /data/restored
nas rm -f triggered failed.id
nas bash -c 'echo first > fault'
run_case "首次部署啟動失敗" 1 deploy here --conf defaults -y
check "首次失敗前確實已建立容器" nas test -s failed.id
check "首次失敗後沒有執行中的容器" test -z "$(nas_docker ps -q --filter name=^/wifi-radius$)"
check "保留設定供重跑" nas test -s "$dir/compose.site.yaml"
nas cat "$dir/secrets/radius_secret" > "$work/generated"
cat "$work/generated" >> "$work/patterns"
check "首次產生的密碼未印出" clean_output "$work/output"
check "自動產生 24 位元組的 RADIUS 密碼" test "$(base64 -d < "$work/generated" | wc -c)" -eq 24
check "預設名單只有表頭" test "$(nas cat "$dir/wifi-macs.csv")" = 'MAC,名稱,使用者,類別'
nas cp -a "$dir/.deploy-old" saved.snapshot
run_case "首次失敗後重跑" 0 deploy here --conf defaults -y
nas cat "$dir/secrets/radius_secret" > "$work/retry"
check "重跑保留已產生的密碼" cmp -s "$work/generated" "$work/retry"
run_case "移除自動產生密碼的服務" 0 deploy remove -y
nas_root mv "$dir" /data/generated
nas mkdir -p "$dir/certs" "$dir/secrets"
run_case "首次建好資料夾尚無 pending 時省略密碼重跑" 0 deploy here --conf defaults -y
nas cat "$dir/secrets/radius_secret" >> "$work/patterns"
check "新密碼未印出" clean_output "$work/output"
mentions 'secrets/radius_secret'
mentions '路由器'
run_case "移除服務以重現首次部署中斷" 0 deploy remove -y
nas rm "$dir/secrets/radius_secret"
unchanged "曾部署且沒有 pending 時拒絕產生新密碼" 2 deploy here --conf defaults -y
nas cp -a saved.snapshot "$dir/.deploy-old"
nas touch "$dir/.deploy-pending"
check "快照記錄尚未寫入密碼" nas grep -Fxq 'secrets/radius_secret site missing' "$dir/.deploy-old/files"
run_case "已有 pending 但尚未寫入密碼時省略密碼重跑" 0 deploy here --conf defaults -y
check "重跑已產生密碼" nas test -s "$dir/secrets/radius_secret"
nas cat "$dir/secrets/radius_secret" >> "$work/patterns"
check "重跑產生的密碼未印出" clean_output "$work/output"
no_ca_key

production="$(state)"
files > "$work/production"
run_case "只給實例名稱" 2 deploy plan --conf full --instance test-1
run_case "只給埠號" 2 deploy remove --port 11812 -y
for name in Test a_b a.b -test 123456789012345678901; do
    run_case "拒絕實例名稱 $name" 2 deploy check --instance "$name" --port 11812
done
for port in 1023 1812 1813 65536 11812x; do
    run_case "拒絕實例埠 $port" 2 deploy here --conf full --instance test-1 --port "$port"
done

instance() { bash radius/deploy.sh "$1" --nas nas@127.0.0.1 --instance test-1 --port 11812 "${@:2}"; }
instance_reply() {
    docker exec -i "$FAKE_NAS-router" sh -ec '
        secret="$(mktemp)"
        trap '\''rm -f "$secret"'\'' EXIT
        cat > "$secret"
        printf "%s\n" User-Name=member Message-Authenticator=0x00 |
            radclient -S "$secret" -t 10 -r 1 "$1:11812" auth || true
    ' _ "$FAKE_IP" < "$work/input/radius_secret" 2>&1 | grep '^Received Access-Reject' >/dev/null
}
sed 's/^SYSLOG_HOST=.*/SYSLOG_HOST=192.0.2.254/' "$work/remote" > "$work/instance"
run_case "遠端部署並存實例" 0 instance here --conf "$work/instance"
instance_id="$(nas_docker inspect -f '{{.Id}}' wifi-radius-test-1)"
check "實例限制 0.5 CPU 和 256 MiB" test "$(nas_docker inspect -f '{{.HostConfig.NanoCpus}} {{.HostConfig.Memory}}' wifi-radius-test-1)" = '500000000 268435456'
run_case "遠端檢查實例" 0 instance check --conf "$work/instance"
run_case "實例不能改用正式埠" 1 deploy here --conf full --instance test-1 --port 1812 -y
run_case "重跑實例" 0 instance here --conf "$work/instance"
check "重跑實例不重建" test "$instance_id" = "$(nas_docker inspect -f '{{.Id}}' wifi-radius-test-1)"
check "假路由器在 UDP 11812 收到非 EAP 請求的拒絕回應" instance_reply
run_case "遠端移除實例" 0 instance remove -y
check "已移除實例容器" test -z "$(nas_docker ps -aq --filter name=^/wifi-radius-test-1$)"
check "保留實例密碼" nas test -s "$dir-test-1/secrets/radius_secret"
check "正式容器 ID、StartedAt 和執行狀態不變" test "$production" = "$(state)"
files > "$work/after"
check "正式資料夾內容不變" cmp -s "$work/production" "$work/after"
exit "$FAILED"
