#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
source tools/test/fake-nas.sh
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

module=monitor/zabbix
for file in "$module/deploy.sh" "$module/zabbix-check.py" tools/nas-deploy.sh; do
    check "有 $file" test -f "$file"
done
[ "$FAILED" = 0 ] || exit 1

work="$(mktemp -d)"
dir=/share/Container/monitor/zabbix
data=/share/monitor-data/zabbix
lock=/share/Container/monitor/.zabbix.deploy-lock
services=(zabbix-db zabbix-server zabbix-web zabbix-agent zabbix-provision)
passwords=(db_password admin_password ldap_bind_password)
cleanup() {
    if [ -n "${FAKE_NAS:-}" ]; then
        docker rm -fv "$FAKE_NAS-node" >/dev/null 2>&1 || true
    fi
    fake_nas_stop
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
trap 'echo "not ok  部署測試在第 $LINENO 行中止" >&2' ERR
fake_nas_start "$work" 192.0.2
images=()
while read -r ref digest id; do
    case "$ref" in ''|'#'*) continue ;; esac
    if [ "$(docker image inspect -f '{{.Id}}' "$ref" 2>/dev/null || true)" != "$id" ]; then
        docker pull -q "${ref%:*}@$digest" >/dev/null
        docker tag "${ref%:*}@$digest" "$ref"
    fi
    images+=("$ref")
    case "$ref" in
        python:*) python_image="$ref" ;;
        postgres:*) postgres_image="$ref"; postgres_id="$id" ;;
        */zabbix-server-pgsql:*) server_image="$ref"; server_id="$id" ;;
    esac
done < "$module/images.lock"
nas_load "${images[@]}"

cat > "$work/metrics" <<'METRICS'
node_exporter_build_info{version="1.9.1"} 1
node_uname_info{sysname="Linux",release="6.1",version="1",machine="x86_64",nodename="node-1",domainname="example.com"} 1
node_memory_MemTotal_bytes 8589934592
node_memory_MemAvailable_bytes 4294967296
node_memory_MemFree_bytes 2147483648
node_memory_SwapTotal_bytes 0
node_memory_SwapFree_bytes 0
node_load1 1.25
node_load5 1.5
node_load15 1.75
node_cpu_seconds_total{cpu="0",mode="idle"} 12345
node_boot_time_seconds 1700000000
node_time_seconds 1700012345
METRICS
docker create --name "$FAKE_NAS-node" --network "$FAKE_NET" --ip 192.0.2.21 \
    "$python_image" python -m http.server 9100 --directory /opt >/dev/null
copy_in "$work/metrics" "$FAKE_NAS-node" /opt/metrics
docker start "$FAKE_NAS-node" >/dev/null

mkdir "$work/input"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=ldap.example.com \
    -addext basicConstraints=critical,CA:TRUE -keyout "$work/key.pem" -out "$work/input/ldap-ca.pem" 2>/dev/null
openssl rand -hex 24 > "$work/input/ldap_bind_password"
openssl rand -hex 24 > "$work/input/admin_password"
chmod 600 "$work/input/ldap_bind_password"
chmod 400 "$work/input/admin_password"
cat "$work/input/"*_password > "$work/patterns"
cp "$module/access.example" "$work/input/access"
printf -- "- targets: ['192.0.2.21:9100']\n  labels: {host: node-1}\n" > "$work/input/nodes.yml"
echo SYSLOG_HOST=192.0.2.22 > "$work/input/alert.env"
cat > "$work/site" <<'CONF'
LDAP_HOST=ldap.example.com
LDAP_PORT=1636
LDAP_BASE_DN=dc=lab,dc=example,dc=com
LDAP_BIND_USER=reader
DNS_SERVER=192.0.2.53
CONF
cp "$work/site" "$work/full"
cat >> "$work/full" <<'CONF'
LDAP_CA_FILE=/home/nas/input/ldap-ca.pem
LDAP_BIND_PW_FILE=/home/nas/input/ldap_bind_password
ADMIN_PW_FILE=/home/nas/input/admin_password
ACCESS_FILE=/home/nas/input/access
NODES_FILE=/home/nas/input/nodes.yml
ALERT_ENV_FILE=/home/nas/input/alert.env
CONF
sed '/^ADMIN_PW_FILE=/d; /^DNS_SERVER=/d; /^LDAP_PORT=/d' "$work/full" > "$work/defaults"
sed '/^LDAP_/d' "$work/full" > "$work/missing"
cp "$work/full" "$work/unknown"
echo 'BAD=$(touch /home/nas/executed)' >> "$work/unknown"
tar cf - "$module"/*.py "$module"/{deploy.sh,compose.yaml,ldap.conf,images.lock,alertscripts} tools/*.sh \
    -C "$work" input site full defaults missing unknown |
    docker exec -i -u nas -w /home/nas "$FAKE_NAS" tar xf -

deploy() { nas bash "$module/deploy.sh" "$@"; }
run_case() {
    local title="$1" expected="$2" rc=0 start=$SECONDS
    shift 2
    "$@" </dev/null > "$work/output" 2>&1 || rc=$?
    if [ "$2" = here ]; then echo "here 耗時 $((SECONDS-start)) 秒"; fi
    check "$title（預期 $expected，實際 $rc）" test "$rc" = "$expected"
    check "$title 輸出每行不超過 2 KB" env LC_ALL=C awk 'length>2048 {exit 1}' "$work/output"
    check "$title 未輸出密碼或整份設定" clean_output
}
clean_output() {
    local rc=0
    grep -F -f "$work/patterns" -e 'POSTGRES_PASSWORD_FILE:' -e 'LDAP_BIND_PW_FILE=/home/nas/' "$work/output" >/dev/null || rc=$?
    [ "$rc" = 1 ]
}
omits() { check "輸出沒有 $1" test "$(grep -Ec "$1" "$work/output")" = 0; }
mentions() { check "輸出提到 $1" grep -Eq "$1" "$work/output"; }
snapshot() {
    nas_root bash -ec '
        find /share "$@" -exec stat -c "%N %i %a %u %g %y %z" {} + | sort
        find "$@" -type f -exec sha256sum {} + | sort
    ' _ /data/Container "$@"
    nas_docker ps -a --no-trunc --format '{{.ID}} {{.Names}} {{.State}}' | sort
    nas_docker network ls --no-trunc -q | sort
    nas_docker image ls --no-trunc -q | sort
}
unchanged() {
    snapshot /data/monitor-data > "$work/before"
    run_case "$@"
    snapshot /data/monitor-data > "$work/after"
    check "$1 前後檔案、容器、網路與映像檔相同" cmp -s "$work/before" "$work/after"
}
running_ids() { nas_docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.State.Status}}' "${services[@]}"; }
job_state() { nas_docker inspect -f '{{.Id}} {{.State.StartedAt}}' "zabbix-$1"; }
sql() { nas_docker exec "${2:-zabbix-db}" psql -U zabbix -d zabbix -Atq -v ON_ERROR_STOP=1 -c "$1"; }
first_sample() {
    sql "SELECT v.itemid,v.clock,v.ns,v.value FROM history v JOIN items i USING(itemid)
         JOIN hosts h USING(hostid) WHERE h.host='node-1' AND v.value=8589934592
         ORDER BY v.clock,v.ns LIMIT 1" "${1:-}"
}
wait_data() {
    local deadline=$((SECONDS+240))
    while [ "$SECONDS" -lt "$deadline" ]; do
        sample="$(first_sample "${1:-}")" || return 1
        if [ -n "$sample" ]; then return 0; fi
        sleep 5
    done
    return 1
}
finished() {
    for path in "$dir/.deploy-pending" "$dir/.deploy-old" "$lock"; do
        check "已清除 $path" nas test ! -e "$path"
    done
}
permissions() {
    local file
    for file in "$dir" "$dir/alertscripts" "$data" "$data/postgres"; do
        check "$file 權限 755" test "$(nas stat -c %a "$file")" = 755
    done
    for file in compose.yaml compose.site.yaml ldap.conf ldap-ca.pem nodes.yml zabbix-{setup,alert,provision}.py; do
        check "$file 是 644 一般檔案" test "$(nas stat -c '%F:%a' "$dir/$file")" = 'regular file:644'
    done
    for file in access alert.env secrets/{db,admin,ldap_bind}_password; do
        check "$file 權限 640 群組 0" test "$(nas stat -c '%F:%a:%g' "$dir/$file")" = 'regular file:640:0'
    done
    check "secrets 權限 750 群組 0" test "$(nas stat -c %a:%g "$dir/secrets")" = 750:0
    check "provision 權限 700" test "$(nas stat -c %a "$dir/secrets/provision")" = 700
    check "token 由 root 寫入" test "$(nas_root stat -c %u "$dir/secrets/provision/token")" = 0
    check "告警腳本可執行" test "$(nas stat -c %a "$dir/alertscripts/zabbix-syslog.sh")" = 755
}
healthy() {
    local name
    check "常駐容器都在執行" test "$(running_ids | grep -c ' running$')" = 5
    for name in setup alert; do
        check "$name 正常結束" test "$(nas_docker inspect -f '{{.State.Status}}:{{.State.ExitCode}}' "zabbix-$name")" = exited:0
    done
    run_case "檢查 API、主機資料、LDAP 與告警" 0 deploy check --conf full
    mentions ok
    finished
}

unchanged "首次預覽" 0 deploy plan --conf full
mentions '新增|建立'
unchanged "非互動時一次列出缺少的設定" 2 deploy here --conf missing -y
for key in LDAP_HOST LDAP_BASE_DN LDAP_BIND_USER LDAP_CA_FILE LDAP_BIND_PW_FILE; do mentions "$key"; done
unchanged "拒絕未知設定" 2 deploy here --conf unknown -y
check "未執行設定內容" nas test ! -e executed
nas chmod 644 input/ldap_bind_password
unchanged "拒絕其他人可讀的密碼檔" 2 deploy here --conf full -y
nas chmod 600 input/ldap_bind_password
nas mv input/admin_password original
for bad in short abcdefghijklAdMiN abcdefghijklZaBbIx; do
    nas bash -c 'umask 077; echo "$1" > input/admin_password' _ "$bad"
    unchanged "拒絕不合規的管理員密碼" 2 deploy here --conf full -y
done
nas mv -f original input/admin_password
for share in Container monitor-data; do
    nas_root unlink "/share/$share"
    unchanged "缺少 $share 時停止" 1 deploy here --conf full -y
    mentions "$share"
    nas_root install -d -o nas "/share/$share"
    unchanged "$share 落在 tmpfs 時停止" 1 deploy here --conf full -y
    mentions "$share"
    nas_root rmdir "/share/$share"
    nas_root ln -s "/data/$share" "/share/$share"
done
for name in zabbix-server zabbix-legacy; do
    if [ "$name" = zabbix-server ]; then
        args=(run -d)
    else
        args=(create --label com.docker.compose.project=zabbix)
    fi
    managed="$(nas_docker "${args[@]}" --name "$name" --label com.docker.compose.project.config_files=/data/application/zabbix/docker-compose.yml "$python_image" sleep 86400)"
    unchanged "網頁管理的 $name 可預覽" 0 deploy plan --conf full
    unchanged "網頁管理的 $name 可檢查" 1 deploy check --conf full
    mentions NG
    for action in here remove; do
        unchanged "拒絕對網頁管理的 $name 執行 $action" 1 deploy "$action" --conf full -y
        mentions 'Container Station'
        check "原容器 ID 不變" test "$(nas_docker inspect -f '{{.Id}}' "$name")" = "$managed"
    done
    nas_docker rm -f "$name" >/dev/null
done
nas mkdir -p "$data/postgres"
nas touch "$data/postgres/PG_VERSION"
unchanged "已有資料且缺少資料庫密碼時停止" 1 deploy here --conf full -y
mentions db_password
nas rm "$data/postgres/PG_VERSION"

cat > "$work/docker" <<'WRAPPER'
#!/bin/sh
case " $* " in
    *" compose "*" run "*" setup python - "*) touch /home/nas/api-check ;;
    *" exec zabbix-db pg_dump "*)
        if [ -f /home/nas/fail-dump ]; then
            rm /home/nas/fail-dump
            exit 1
        fi ;;
    *" wait zabbix-setup "*)
        if [ -f /home/nas/after-up ]; then
            /opt/docker "$@" >/dev/null
            kill -KILL "$(cat /home/nas/after-up)"
            exit 1
        fi ;;
    *" wait zabbix-alert "*)
        if [ -f /home/nas/fail-alert ]; then
            rm /home/nas/fail-alert
            if [ -f /home/nas/fail-again ]; then mv /home/nas/fail-again /home/nas/fail-alert; fi
            echo 1
            exit 0
        fi ;;
    *" compose -p zabbix "*" up "*)
        case " $* " in
            *" --pull never "*|*" --pull=never "*) ;;
            *) touch /home/nas/unpinned ;;
        esac
        if [ -f /home/nas/deploy.pid ]; then
            kill -KILL "$(cat /home/nas/deploy.pid)"
            exit 1
        fi
        if [ -f /home/nas/disconnect ]; then
            mv /home/nas/disconnect /home/nas/starting
            sleep 5
            exit 1
        fi ;;
esac
exec /opt/docker "$@"
WRAPPER
chmod 755 "$work/docker"
nas_root unlink "$FAKE_DOCKER"
copy_in "$work/docker" "$FAKE_NAS" "$FAKE_DOCKER"
run_case "首次部署" 0 deploy here --conf full -y
permissions
for file in compose.yaml ldap.conf zabbix-{setup,alert,provision}.py alertscripts/zabbix-syslog.sh; do
    check "程式檔 $file 與來源相同" nas cmp -s "$module/$file" "$dir/$file"
done
for file in admin_password ldap_bind_password; do
    check "採用指定的 $file" nas cmp -s "input/$file" "$dir/secrets/$file"
done
nas test -s "$dir/secrets/db_password"
nas cat "$dir/secrets/db_password" | awk 'NF {print}' >> "$work/patterns"
secret_hashes() { nas_root sha256sum "$dir"/secrets/{db_password,admin_password,ldap_bind_password,provision/token}; }
secret_hashes > "$work/secrets"
check "首次部署未輸出產生的資料庫密碼" clean_output
for name in server web; do
    check "$name 使用指定 DNS" test "$(nas_docker inspect -f '{{json .HostConfig.Dns}}' "zabbix-$name")" = '["192.0.2.53"]'
done
nas_docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' zabbix-setup > "$work/env"
while read -r setting; do
    case "$setting" in LDAP_*) check "setup 套用 ${setting%%=*}" grep -Fxq "$setting" "$work/env" ;; esac
done < "$work/site"
for name in "${services[@]}" zabbix-setup zabbix-alert; do
    ref="$(nas_docker inspect -f '{{.Config.Image}}' "$name")"
    check "$name 使用指定映像檔" test "$(nas_docker inspect -f '{{.Image}}' "$name")" = "$(awk -v r="$ref" '$1==r {print $3}' "$module/images.lock")"
    check "$name 屬於 zabbix 專案" test "$(nas_docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$name")" = zabbix
done
check "專案網路" test "$(nas_docker network inspect -f '{{.Name}}' zabbix_default)" = zabbix_default
check "收到 node-1 的記憶體總量" wait_data
[ -n "$sample" ] || exit 1
nas rm -f api-check
healthy
check "透過 setup 的標準輸入檢查 API" nas test -e api-check
snapshot > "$work/before"
run_case "運作中預覽" 0 deploy plan --conf full
snapshot > "$work/after"
check "預覽不改設定、容器、網路與映像檔" cmp -s "$work/before" "$work/after"
ids="$(running_ids)"
setup="$(job_state setup)"
alert="$(job_state alert)"
run_case "原設定重跑" 0 deploy here --conf full -y
check "常駐容器不重建也不重啟" test "$ids" = "$(running_ids)"
check "不重跑 setup" test "$setup" = "$(job_state setup)"
check "不重跑 alert" test "$alert" = "$(job_state alert)"

nas mkdir "$lock"
nas bash -c "echo 1 > $lock/pid"
for action in here remove; do
    run_case "有其他程序持鎖時拒絕 $action" 1 deploy "$action" --conf full -y
done
nas rm -r "$lock"
negative_check() {
    run_case "$1" 1 deploy check --conf full
    mentions NG
}
nas chmod 644 "$dir/access"
negative_check "檢查發現權限不符"
nas chmod 640 "$dir/access"
nas cp "$module/images.lock" saved.lock
nas sed -i "s/$server_id/sha256:$(printf '%064d' 0)/" "$module/images.lock"
negative_check "檢查發現映像檔 ID 不符"
nas mv saved.lock "$module/images.lock"
nas bash -c "sed 's/node-1/node-2/' input/nodes.yml >> $dir/nodes.yml"
negative_check "檢查發現主機數不符"
nas cp input/nodes.yml "$dir/nodes.yml"
sql "UPDATE actions SET name='test-disabled' WHERE name='Lab syslog: DNS, agent, uplink, certificates'"
negative_check "檢查發現告警 action 缺失"
sql "UPDATE actions SET name='Lab syslog: DNS, agent, uplink, certificates' WHERE name='test-disabled'"
sql "UPDATE media_type SET name='test-disabled' WHERE name='Lab syslog'"
negative_check "檢查發現告警 media type 缺失"
sql "UPDATE media_type SET name='Lab syslog' WHERE name='test-disabled'"
sql "UPDATE userdirectory_ldap SET host='ldaps://other.example.com'"
negative_check "檢查發現 LDAP 主機不符"
sql "UPDATE userdirectory_ldap SET host='ldaps://ldap.example.com'"
nas truncate -s 0 "$dir/ldap-ca.pem"
negative_check "檢查發現 LDAP CA 遺失"
nas cp input/ldap-ca.pem "$dir/ldap-ca.pem"
nas_docker stop zabbix-agent >/dev/null
negative_check "檢查發現 agent 停止"
run_case "重跑補啟動 agent" 0 deploy here --conf full -y
healthy

nas bash -c "echo 'ops ops-users node-.*' >> $dir/access; cp $dir/access edited"
run_case "保留人工修改" 0 deploy here --conf full -y
mentions '保留|不同'
check "access 仍含人工修改" nas cmp -s edited "$dir/access"
for file in access nodes.yml alert.env; do
    case "$file" in
        nodes.yml) nas sed -i 's/host: node-1/host: node-1, access: team/' input/nodes.yml ;;
        alert.env) nas bash -c 'echo ALERT_MIN_SEVERITY=high >> input/alert.env' ;;
    esac
    ids="$(running_ids)"
    setup="$(job_state setup)"
    alert="$(job_state alert)"
    run_case "替換 $file" 0 deploy here --conf full --replace -y
    check "$file 內容已更新" nas cmp -s "input/$file" "$dir/$file"
    check "只改 $file 不重建常駐容器" test "$ids" = "$(running_ids)"
    check "重跑 setup" test "$setup" != "$(job_state setup)"
    check "重跑 alert" test "$alert" != "$(job_state alert)"
done
check "人工修改版備份為 600" nas bash -c 'for f in "$1"/access.bak-*; do
    if cmp -s edited "$f" && [ "$(stat -c %a "$f")" = 600 ]; then exit 0; fi
done; exit 1' _ "$dir"
check "setup 讀到新版 nodes.yml" test "$(sql "SELECT count(*) FROM hosts_groups JOIN hosts USING(hostid) JOIN hstgrp USING(groupid) WHERE host='node-1' AND hstgrp.name='Nodes/team'")" = 1
check "alert 讀到新版 alert.env" test "$(sql "SELECT c.value FROM conditions c JOIN actions a USING(actionid) WHERE a.name='Lab syslog: DNS, agent, uplink, certificates' AND c.conditiontype=4")" = 4
secret_hashes > "$work/after"
check "密碼與 token 不變" cmp -s "$work/secrets" "$work/after"

nas cp input/access saved.access
nas sed -i /super/d input/access
run_case "不合規的 access 在換檔前就拒絕" 1 deploy here --conf full --replace -y
mentions "needs one 'super' line"
nas mv saved.access input/access
check "保留原本的 access" nas cmp -s input/access "$dir/access"
healthy
nas cp input/alert.env saved.env
nas sed -i 's/192.0.2.22/127.0.0.1/' input/alert.env
run_case "不合規的 alert.env 在換檔前就拒絕" 1 deploy here --conf full --replace -y
mentions 'SYSLOG_HOST must'
nas mv saved.env input/alert.env
check "保留原本的 alert.env" nas cmp -s input/alert.env "$dir/alert.env"
healthy

for kind in link directory; do
    nas mv "$dir/secrets/ldap_bind_password" saved
    if [ "$kind" = link ]; then
        nas ln -s /home/nas/saved "$dir/secrets/ldap_bind_password"
    else
        nas mkdir "$dir/secrets/ldap_bind_password"
    fi
    run_case "拒絕不安全的密碼目的地 $kind" 1 deploy here --conf full --replace -y
    check "原密碼未改" nas cmp -s saved input/ldap_bind_password
    nas rm -rf "$dir/secrets/ldap_bind_password"
    nas mv saved "$dir/secrets/ldap_bind_password"
done
nas setfacl -m u:65532:rw "$dir/ldap.conf"
nas bash -c 'echo >> monitor/zabbix/ldap.conf'
interrupt_up() {
    nas bash -c 'echo $$ > deploy.pid; exec bash monitor/zabbix/deploy.sh here --conf full -y'
}
ids="$(running_ids)"
run_case "安裝檔案後、啟動前中斷" 137 interrupt_up here
nas rm deploy.pid
check "中斷時常駐容器未動" test "$ids" = "$(running_ids)"
check "新程式檔已就位" nas cmp -s "$module/ldap.conf" "$dir/ldap.conf"
check "額外 ACL 已移除" test -z "$(nas getfacl -sp "$dir/ldap.conf")"
check "保留未完成標記" nas test -f "$dir/.deploy-pending"
check "快照目錄權限 700" test "$(nas stat -c %a "$dir/.deploy-old")" = 700
for file in "${passwords[@]}"; do
    check "$file 快照權限 600" test "$(nas stat -c %a "$dir/.deploy-old/secrets/$file")" = 600
    check "$file 快照內容正確" nas cmp -s "$dir/.deploy-old/secrets/$file" "$dir/secrets/$file"
done
run_case "中斷後重跑完成部署" 0 deploy here --conf full -y
check "重新建立容器以套用新檔" test "$ids" != "$(running_ids)"
healthy

next_image="${server_image%:*}:test-update"
base="$(nas_docker create "$server_image")"
next_id="$(nas_docker commit --change 'LABEL test=update' "$base" "$next_image")"
nas_docker rm -v "$base" >/dev/null
next_server() {
    nas cp "$module/images.lock" saved.lock
    nas cp "$module/compose.yaml" saved.compose
    nas sed -i "s|$server_image|$next_image|g" "$module/compose.yaml" "$module/images.lock"
    nas sed -i "s/$server_id/$next_id/" "$module/images.lock"
}
original_server() {
    nas mv saved.lock "$module/images.lock"
    nas mv saved.compose "$module/compose.yaml"
}
interrupt_before_start() {
    nas bash -c '
        mv() {
            case "${!#}" in */.deploy-old/started) kill -KILL $$ ;; esac
            command mv "$@"
        }
        source "$0" here --conf full --replace -y
    ' "$module/deploy.sh"
}
interrupt_after_start() {
    nas bash -c 'echo $$ > after-up; exec bash monitor/zabbix/deploy.sh here --conf full -y'
}
next_server
nas cp input/nodes.yml saved.nodes
nas bash -c "sed 's/node-1/node-rollback/' saved.nodes >> input/nodes.yml"
run_case "更新 server 在備份後、啟動前中斷" 137 interrupt_before_start here
check "尚未記錄新版啟動" nas test ! -e "$dir/.deploy-old/started"
dump="$(nas awk '$1=="dump" {print $2}' "$dir/.deploy-old/recovery")"
check "中斷前已備份" nas test -s "$data/dump/$dump"
sql "CREATE TABLE deploy_test (id integer); INSERT INTO deploy_test VALUES (703)"
nas touch fail-alert
nas_docker run -d --name live-db --network zabbix_default --label com.docker.compose.project=zabbix-https \
    -v "$dir/secrets:/s:ro" --entrypoint sh "$postgres_image" \
    -c 'export PGPASSWORD="$(cat /s/db_password)"; while :; do psql -h db -U zabbix -c "SELECT pg_sleep(600)"; sleep 1; done' >/dev/null
run_case "重跑更新時 alert 失敗，還原最新備份與舊版" 1 deploy here --conf full --replace -y
mentions 'zabbix-alert 執行失敗'
omits 還原失敗
check "還原後保留中斷期間寫入的資料" test "$(sql 'SELECT id FROM deploy_test')" = 703
original_server
nas mv saved.nodes input/nodes.yml
check "dump 目錄權限 700" test "$(nas stat -c %a "$data/dump")" = 700
dump="$(nas find "$data/dump" -name '*.dump' -type f | sort | tail -1)"
check "dump 權限 600" test "$(nas stat -c %a "$dump")" = 600
check "備份是 PostgreSQL 自訂格式" test "$(nas head -c 5 "$dump")" = PGDMP
check "server 已回到原映像檔" test "$(nas_docker inspect -f '{{.Image}}' zabbix-server)" = "$server_id"
check "新版 setup 新增的主機已回復" test "$(sql "SELECT count(*) FROM hosts WHERE host='node-rollback'")" = 0
check "原始歷史資料仍在" test "$sample" = "$(first_sample)"
check "還原原版 compose" nas cmp -s "$module/compose.yaml" "$dir/compose.yaml"
check "還原主機清單" nas cmp -s input/nodes.yml "$dir/nodes.yml"
healthy

broken_image="${postgres_image%:*}:test-broken"
base="$(nas_docker create "$postgres_image")"
broken_id="$(nas_docker commit --change 'ENTRYPOINT ["false"]' "$base" "$broken_image")"
nas_docker rm -v "$base" >/dev/null
nas cp "$module/images.lock" saved.lock
nas cp "$module/compose.yaml" saved.compose
nas sed -i "s|$postgres_image|$broken_image|g" "$module/compose.yaml" "$module/images.lock"
nas sed -i "s/$postgres_id/$broken_id/" "$module/images.lock"
run_case "新版資料庫起不來時自動退回" 1 deploy here --conf full -y
omits 還原失敗
original_server
check "資料庫已回到原映像檔" test "$(nas_docker inspect -f '{{.Image}}' zabbix-db)" = "$postgres_id"
check "退回後資料仍在" test "$(sql 'SELECT id FROM deploy_test')" = 703
healthy

next_server
nas touch fail-alert fail-again
run_case "退回後舊版的 alert 也失敗" 1 deploy here --conf full -y
mentions 還原失敗
original_server
check "資料庫已退回，清除新版啟動記錄" nas test ! -e "$dir/.deploy-old/started"
check "保留未完成標記" nas test -f "$dir/.deploy-pending"
sql "INSERT INTO deploy_test VALUES (704)"
run_case "修復後用原版重跑" 0 deploy here --conf full -y
check "重跑後保留最新資料" test "$(sql 'SELECT max(id) FROM deploy_test')" = 704
sql "DELETE FROM deploy_test WHERE id=704"
healthy
run_case "zabbix-https 專案還有容器時拒絕移除" 1 deploy remove -y
mentions zabbix-https
nas_docker rm -f live-db >/dev/null

next_server
run_case "新版 server 啟動後中斷" 137 interrupt_after_start here
nas rm after-up
check "新版 server 已啟動" test "$(nas_docker inspect -f '{{.Image}}' zabbix-server)" = "$next_id"
check "啟動記錄權限 600" test "$(nas stat -c %a "$dir/.deploy-old/started")" = 600
sql "INSERT INTO deploy_test VALUES (704)"
nas touch fail-alert fail-dump
run_case "還原前備份失敗時保留目前資料庫" 1 deploy here --conf full -y
mentions '還原前備份失敗'
check "備份失敗保留 pending" nas test -f "$dir/.deploy-pending"
check "未切換資料庫" test "$(sql 'SELECT max(id) FROM deploy_test')" = 704
nas touch fail-alert
run_case "新版啟動後重跑遇到 alert 失敗" 1 deploy here --conf full -y
mentions 'zabbix-alert 執行失敗'
omits 還原失敗
dump="$(awk '/before-restore.*\.dump$/ {print $NF}' "$work/output")"
check "列出還原前備份且權限 600" test "$(nas stat -c %a "$dump")" = 600
check "還原前備份保留新版寫入的資料" nas bash -c '/opt/docker exec -i zabbix-db pg_restore -a -t deploy_test -f - < "$1" | grep -qx 704' _ "$dump"
check "回到新版啟動前的資料" test "$(sql 'SELECT id FROM deploy_test')" = 703
sql "DROP TABLE deploy_test"
check "中斷後還原原版 server" test "$(nas_docker inspect -f '{{.Image}}' zabbix-server)" = "$server_id"
original_server
healthy

ids="$(running_ids)"
nas_docker run -d --name zabbix-https "$python_image" sleep 86400 >/dev/null
run_case "有 zabbix-https 時拒絕移除" 1 deploy remove -y
mentions zabbix-https
check "拒絕移除後服務不變" test "$ids" = "$(running_ids)"
nas_docker rm -f zabbix-https >/dev/null
for round in 1 2; do
    run_case "第 $round 次移除" 0 deploy remove -y
    mentions "$dir"
    mentions "$data"
    check "移除所有專案容器" test -z "$(nas_docker ps -aq --filter label=com.docker.compose.project=zabbix)"
    check "移除專案網路" test -z "$(nas_docker network ls -q --filter name=^zabbix_default$)"
    check "保留 PostgreSQL 資料" nas_root test -s "$data/postgres/pgdata/PG_VERSION"
    secret_hashes > "$work/after"
    check "保留密碼與 token" cmp -s "$work/secrets" "$work/after"
    for file in nodes.yml access alert.env ldap-ca.pem; do
        check "保留 $file" nas cmp -s "input/$file" "$dir/$file"
    done
    finished
done
nas mv "$dir/secrets/db_password" saved.db
unchanged "移除後資料仍在，缺密碼時不可重設" 1 deploy here --conf full -y
mentions db_password
nas mv saved.db "$dir/secrets/db_password"
nas mv "$dir/secrets/admin_password" saved.admin
unchanged "移除後資料仍在，缺管理員密碼時不可重設" 1 deploy here --conf defaults -y
mentions admin_password
nas mv saved.admin "$dir/secrets/admin_password"

next_server
nas cp input/nodes.yml saved.nodes
nas bash -c "sed 's/node-1/node-after-remove/' saved.nodes >> input/nodes.yml"
nas touch fail-alert
run_case "移除後換新版 server，alert 失敗時還原資料庫並移除容器" 1 deploy here --conf full --replace -y
mentions 'zabbix-alert 執行失敗'
mentions '用原本版本的 repo 重跑即可'
dump="$(awk '/\.dump$/ && !/before-restore/ {print $NF; exit}' "$work/output")"
check "保留本次更新前的備份" nas test -s "$dump"
check "還原後移除容器" test -z "$(nas_docker ps -aq --filter label=com.docker.compose.project=zabbix)"
finished
original_server
nas mv saved.nodes input/nodes.yml
run_case "移除後升級失敗，用原版重新部署" 0 deploy here --conf full -y
check "已復原移除後新版 setup 的寫入" test "$(sql "SELECT count(*) FROM hosts WHERE host='node-after-remove'")" = 0
check "原版讀到同一筆歷史資料" test "$sample" = "$(first_sample)"
healthy
run_case "切換掛載方式前移除" 0 deploy remove -y

if grep -q '/secrets:/run/zabbix/secrets:ro' "$module/compose.yaml"; then
    variant=file
else
    variant=directory
fi
awk -v variant="$variant" -v dir="$dir" '
    /^  [a-z]+:$/ {service=$1; seen=0}
    /^ +- .*\/secrets[:\/]/ && service ~ /^(db|server|web|setup):$/ {
        if (seen++) next
        path="      - " dir "/secrets"
        target=":/run/zabbix/secrets"
        if (variant=="directory") print path target (service=="setup:" ? "" : ":ro")
        else if (service=="setup:") {
            print path "/admin_password" target "/admin_password:ro"
            print path "/ldap_bind_password" target "/ldap_bind_password:ro"
            print path "/provision" target "/provision"
        } else print path "/db_password" target "/db_password:ro"
        next
    }
    /8081:8080/ {$0=variant=="file" ? "      - \"127.0.0.1:8081:8080\"" : "      - \"8081:8080\""}
    {print}
' "$module/compose.yaml" > "$work/variant"
copy_in "$work/variant" "$FAKE_NAS" /opt/variant
nas cp /opt/variant "$module/compose.yaml"
nas bash -c 'openssl rand -hex 24 > input/ldap_bind_password'
nas cat input/ldap_bind_password >> "$work/patterns"
run_case "切換 secrets 掛載方式後重新部署" 0 deploy here --conf full --replace -y
check "使用另一種掛載方式" nas cmp -s /opt/variant "$dir/compose.yaml"
secret_hashes > "$work/after"
check "即使指定替換也保留既有密碼與 token" cmp -s "$work/secrets" "$work/after"
check "重新部署後保留同一筆歷史資料" test "$sample" = "$(first_sample)"
permissions
healthy
run_case "移除後準備從備份還原" 0 deploy remove -y
tar cf - "$module/compose.yaml" "$module/ldap.conf" |
    docker exec -i -u nas -w /home/nas "$FAKE_NAS" tar xf -
nas cp "$dir/secrets/ldap_bind_password" input/ldap_bind_password

restore="$work/restore"
mkdir -p "$restore/secrets"
for file in nodes.yml access alert.env ldap-ca.pem secrets/{db_password,admin_password,ldap_bind_password}; do
    nas cat "$dir/$file" > "$restore/$file"
done
chmod -R 755 "$restore"
nas_root mv "$dir" /data/previous
temporaries() { nas_root find /tmp /var/tmp /home/nas -mindepth 1 | sort; }
remote_deploy() {
    local pid rc=0
    bash "$module/deploy.sh" here --nas nas@127.0.0.1 --conf "$work/site" --from "$restore" --replace -y &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if { ps -eww -o args=; nas_root ps -eww -o args=; } | grep -Ff "$work/patterns" >/dev/null; then
            touch "$work/leak"
        fi
        sleep 0.2
    done
    wait "$pid" || rc=$?
    return "$rc"
}
before="$(temporaries)"
run_case "經 sshd 從權限錯誤的備份還原" 0 remote_deploy here
check "SSH 成功後暫存已清除" test "$before" = "$(temporaries)"
check "SSH 程序參數沒有密碼" test ! -e "$work/leak"
for file in "${passwords[@]}"; do
    check "從備份還原 $file" nas cmp -s "/data/previous/secrets/$file" "$dir/secrets/$file"
done
check "還原後保留同一筆歷史資料" test "$sample" = "$(first_sample)"
permissions
healthy
sed -i '/super/d' "$restore/access"
run_case "SSH 更新時不合規的 access 在換檔前就拒絕" 1 remote_deploy here
mentions "needs one 'super' line"
check "SSH 失敗後暫存已清除" test "$before" = "$(temporaries)"
check "SSH 失敗時程序參數沒有密碼" test ! -e "$work/leak"
check "SSH 更新失敗保留原本的 access" nas cmp -s /data/previous/access "$dir/access"
healthy

cat > "$work/ssh" <<'SSH_WRAPPER'
#!/bin/sh
echo $$ > "$0.pid"
exec ssh "$@"
SSH_WRAPPER
chmod 700 "$work/ssh"
disconnect() {
    local pid rc=0 deadline=$((SECONDS+90))
    SSH="$work/ssh ${SSH#ssh }" bash "$module/deploy.sh" here --nas nas@127.0.0.1 \
        --conf "$work/site" --from "$restore" --replace -y &
    pid=$!
    while ! nas test -e starting; do
        if [ "$SECONDS" -ge "$deadline" ] || ! kill -0 "$pid" 2>/dev/null; then
            wait "$pid" || true
            return 2
        fi
        sleep 0.2
    done
    kill -KILL "$(cat "$work/ssh.pid")" || return 2
    wait "$pid" || rc=$?
    return "$rc"
}
nas cat /data/previous/access > "$restore/access"
echo >> "$restore/access"
nas touch disconnect
run_case "管理端 SSH 在啟動前斷線" 1 disconnect here
nas rm -f starting disconnect
deadline=$((SECONDS+120))
while nas test -d "$lock" || [ "$before" != "$(temporaries)" ]; do
    [ "$SECONDS" -lt "$deadline" ] || break
    sleep 1
done
check "SSH 斷線後暫存已清除" test "$before" = "$(temporaries)"
check "SSH 斷線後還原 access" nas cmp -s /data/previous/access "$dir/access"
healthy

project_state() {
    nas_docker inspect -f '{{.Id}} {{.State.StartedAt}}' zabbix-{db,server,web,agent,provision,setup,alert}"$1"
}
production_files() { nas_root find "$dir" -type f -exec sha256sum {} + | sort; }
production_unchanged() {
    check "$1 後正式容器 ID 與 StartedAt 不變" test "$production" = "$(project_state '')"
    check "$1 後正式資料夾內容不變" test "$files" = "$(production_files)"
}
production="$(project_state '')"
files="$(production_files)"
run_case "只給實例名稱" 2 deploy plan --conf full --instance test-1
run_case "只給埠號" 2 deploy remove --port 18081 -y
for name in Test a_b a.b -test https 123456789012345678901; do
    run_case "拒絕實例名稱 $name" 2 deploy check --instance "$name" --port 18081
done
for port in 1023 65536 8081 18081x; do
    run_case "拒絕實例埠 $port" 2 deploy here --conf full --instance test-1 --port "$port"
done
instance=(--instance test-1 --port 18081)
run_case "並存部署實例" 0 deploy here --conf full "${instance[@]}"
production_unchanged 部署
check "實例網頁只綁定本機" test "$(nas_docker port zabbix-web-test-1 8080/tcp)" = 127.0.0.1:18081
check "實例各服務限制一顆 CPU 與 1 GiB 記憶體" test "$(nas_docker inspect -f '{{.HostConfig.NanoCpus}} {{.HostConfig.Memory}}' \
    zabbix-{db,server,web,agent,provision,setup,alert}-test-1 | grep -cx '1000000000 1073741824')" = 7
check "實例已收到主機資料" wait_data zabbix-db-test-1
run_case "遠端檢查實例" 0 bash "$module/deploy.sh" check --nas nas@127.0.0.1 --conf "$work/site" "${instance[@]}"
mentions 'zabbix-web-test-1 狀態'
production_unchanged 檢查
ids="$(project_state -test-1)"
run_case "重跑實例" 0 deploy here --conf full "${instance[@]}"
check "實例不重建也不重啟" test "$ids" = "$(project_state -test-1)"
production_unchanged 重跑
nas_docker run -d --name zabbix-https "$python_image" sleep 86400 >/dev/null
run_case "有正式 zabbix-https 時仍可移除實例" 0 deploy remove "${instance[@]}" -y
check "實例容器已移除" test -z "$(nas_docker ps -aq --filter label=com.docker.compose.project=zabbix-test-1)"
check "實例網路已移除" test -z "$(nas_docker network ls -q --filter name=zabbix-test-1_default)"
check "保留實例設定" nas test -f "$dir-test-1/compose.yaml"
check "保留實例資料庫" nas_root test -f "$data-test-1/postgres/pgdata/PG_VERSION"
production_unchanged 移除
nas_docker rm -f zabbix-https >/dev/null

run_case "移除還原的服務" 0 deploy remove -y
nas_root mv "$data" "$data.saved"
nas_root mv "$dir" /data/restored
nas sed -i /super/d input/access
run_case "第一次部署 setup 失敗" 1 deploy here --conf defaults -y
mentions "needs one 'super' line"
nas awk 'NF {print}' "$dir"/secrets/{db_password,admin_password} >> "$work/patterns"
check "首次失敗時未輸出產生的密碼" clean_output
check "首次失敗後沒有執行中的服務" test -z "$(nas_docker ps -q --filter label=com.docker.compose.project=zabbix)"
check "保留失敗時的設定" nas cmp -s input/access "$dir/access"
check "自動產生合規的管理員密碼" nas awk 'length>=16 && tolower($0)!~/admin|zabbix/ {ok=1} END {exit !ok}' "$dir/secrets/admin_password"
check "每次 compose up 都禁止拉取" nas test ! -e unpinned
exit "$FAILED"
