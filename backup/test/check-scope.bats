#!/usr/bin/env bats

setup() {
    TMP="$(mktemp -d)"
    mkdir -p "$TMP/bin"
    cat > "$TMP/mounts" <<'EOF'
/dns bind /share/Container/dns
/dns compose /share/ZFS1_DATA/Container/container-station-data/application/dns
/welcome-mail bind /share/Container/welcome-mail/state
/welcome-mail bind /share/ZFS2_DATA/nas-backup/vault/secrets/a
/welcome-mail compose /share/ZFS1_DATA/Container/welcome-mail
/zabbix-db bind /share/monitor-data/zabbix/postgres
/zabbix-db bind /etc/localtime
/zabbix-db compose /share/ZFS1_DATA/Container/container-station-data/application/zabbix
EOF
    printf '%s\n' '{"name":"job","job_type":"backup","enable":true,"schedule":[{"type":"cron","cron_start":"30 2 * * *"}],"backup.source":["nas-backup","Container/dns","Container/welcome-mail","Container/container-station-data/application"],"encrypt.enable":true}' > "$TMP/jobs"
    cat > "$TMP/bin/ssh" <<EOF
#!/bin/bash
[ ! -e "$TMP/ssh.fail" ] || exit 255
echo "\$*" >> "$TMP/ssh.log"
echo '== mounts'
cat "$TMP/mounts"
echo '== jobs'
cat "$TMP/jobs"
EOF
    chmod +x "$TMP/bin/ssh"
}

teardown() { rm -rf "$TMP"; }

scope() { PATH="$TMP/bin:$PATH" run bash /repo/backup/check-scope.sh "$@"; echo "$output"; }

@test "check-scope:全部服務都在備份來源時通過" {
    scope --nas nas
    [ "$status" -eq 0 ]
    [ "$output" = "備份範圍完整，共 3 個容器" ]
}

@test "check-scope:其他排程工作不能補足 USB 工作漏掉的服務" {
    sed -i 's/,"Container\/dns"//' "$TMP/jobs"
    echo '{"name":"other","job_type":"backup","enable":true,"schedule":[{"type":"cron"}],"backup.source":["Container/dns"],"encrypt.enable":true}' >> "$TMP/jobs"
    scope --nas nas
    [ "$status" -eq 1 ]
    [[ "$output" == *"沒有備份 dns：/share/Container/dns"* ]]
}

@test "check-scope:兩個工作都含 nas-backup 時只有一個備份 dns 不通過" {
    sed 's/"job"/"other"/; s|,"Container/dns"||' "$TMP/jobs" > "$TMP/other"
    cat "$TMP/other" >> "$TMP/jobs"
    scope --nas nas
    [ "$status" -eq 1 ]
    [ "$output" = "沒有備份 dns：/share/Container/dns" ]
}

@test "check-scope:其他工作的設定和篩選條件不影響檢查" {
    sed -i 's/}$/,"filter.name.exclude":null}/' "$TMP/jobs"
    echo '{"name":"other","job_type":"backup","enable":true,"schedule":[{"type":"cron"}],"backup.source":["Container/dns"],"encrypt.enable":false,"filter.hidden":true,"filter.name.exclude":["dns"]}' >> "$TMP/jobs"
    scope --nas nas
    [ "$status" -eq 0 ]
    [ "$output" = "備份範圍完整，共 3 個容器" ]
}

@test "check-scope:排除隱藏檔時不通過" {
    sed -i 's/}$/,"filter.hidden":true}/' "$TMP/jobs"
    scope --nas nas
    [ "$status" -eq 1 ]
    [[ "$output" == *"備份工作 job 會略過隱藏檔"* ]]
}

@test "check-scope:可重建的 state 和子路徑被略過時每個路徑只提醒一次" {
    sed -i 's|Container/dns|Container|; s/}$/,"filter.name.exclude":["state"]}/' "$TMP/jobs"
    echo '/welcome-mail bind /share/Container/welcome-mail/state' >> "$TMP/mounts"
    for service in log-forwarder syslog-watch login-watch; do
        echo "/$service bind /share/Container/$service/state/data" >> "$TMP/mounts"
        echo "/$service compose /share/Container/$service" >> "$TMP/mounts"
    done
    scope --nas nas
    [ "$status" -eq 0 ]
    [ "${#lines[@]}" -eq 5 ]
    [[ "$output" == *"提醒 welcome-mail 的 /share/Container/welcome-mail/state 會被篩選條件略過"* ]]
    for service in log-forwarder syslog-watch login-watch; do
        [[ "$output" == *"提醒 $service 的 /share/Container/$service/state/data 會被篩選條件略過"* ]]
    done
    [ "${lines[4]}" = "備份範圍完整，共 6 個容器，另有 4 個提醒" ]
}

@test "check-scope:其他 state 或掛載路徑任一層符合排除名稱時不通過" {
    sed -i 's/}$/,"filter.name.exclude":["state","backup-2026*"]}/' "$TMP/jobs"
    echo '/dns bind /share/Container/dns/state' >> "$TMP/mounts"
    echo '/dns bind /share/Container/dns/backup-2026-12/data' >> "$TMP/mounts"
    scope --nas nas
    [ "$status" -eq 1 ]
    [ "${lines[0]}" = "提醒 welcome-mail 的 /share/Container/welcome-mail/state 會被篩選條件略過" ]
    [ "${lines[1]}" = "dns 的 /share/Container/dns/state 會被篩選條件略過" ]
    [ "${lines[2]}" = "dns 的 /share/Container/dns/backup-2026-12/data 會被篩選條件略過" ]
}

@test "check-scope:同一容器使用多個 volume 只算一個提醒" {
    echo '/dns volume /data/a' >> "$TMP/mounts"
    echo '/dns volume /data/b' >> "$TMP/mounts"
    scope --nas nas
    [ "$status" -eq 0 ]
    [ "${#lines[@]}" -eq 2 ]
    [ "${lines[0]}" = "提醒 dns 使用 Docker volume，不在備份範圍" ]
    [ "${lines[1]}" = "備份範圍完整，共 3 個容器，另有 1 個提醒" ]
}

@test "check-scope:新服務沒有加進備份時列出來" {
    echo '/new-service bind /share/Container/new-service/data' >> "$TMP/mounts"
    echo '/other bind /share/Container/monitor/other' >> "$TMP/mounts"
    scope --nas nas
    [ "$status" -eq 1 ]
    [[ "$output" == *"沒有備份 new-service：/share/Container/new-service/data"* ]]
    [[ "$output" == *"沒有備份 other：/share/Container/monitor/other"* ]]
    [[ "$output" != *"沒有備份 dns"* ]]
}

@test "check-scope:名稱開頭相同的服務不算已備份" {
    echo '/dns-new bind /share/Container/dns-new' >> "$TMP/mounts"
    scope --nas nas
    [ "$status" -eq 1 ]
    [[ "$output" == *"沒有備份 dns-new"* ]]
}

@test "check-scope:透過儲存區真實路徑掛載的服務也要檢查" {
    echo '/new-service bind /share/ZFS1_DATA/Container/new-service' >> "$TMP/mounts"
    scope --nas nas
    [ "$status" -eq 1 ]
    [[ "$output" == *"沒有備份 new-service"* ]]
}

@test "check-scope:讀不到容器時不當成通過" {
    : > "$TMP/mounts"
    scope --nas nas
    [ "$status" -eq 1 ]
}

@test "check-scope:備份工作停用或沒有排程時不通過" {
    sed -i 's/"enable":true/"enable":false/' "$TMP/jobs"
    scope --nas nas
    [ "$status" -eq 1 ]
    [[ "$output" == *"停用或沒有排程"* ]]
    sed -i 's/"enable":false/"enable":true/; s/"schedule":\[[^]]*\]/"schedule":[]/' "$TMP/jobs"
    scope --nas nas
    [ "$status" -eq 1 ]
    [[ "$output" == *"停用或沒有排程"* ]]
}

@test "check-scope:來源少了 nas-backup 時不通過" {
    sed -i 's/"nas-backup",//' "$TMP/jobs"
    sed -i '/vault/d' "$TMP/mounts"
    scope --nas nas
    [ "$status" -eq 1 ]
    [[ "$output" == *"沒有備份 nas-backup"* ]]
}

@test "check-scope:掛載 Container 以外的共用資料夾也要檢查" {
    echo '/new-service bind /share/newsvc/data' >> "$TMP/mounts"
    scope --nas nas
    [ "$status" -eq 1 ]
    [[ "$output" == *"沒有備份 new-service：/share/newsvc/data"* ]]
}

@test "check-scope:只用 volume 的服務要檢查 compose 資料夾" {
    echo '/new-service volume /share/ZFS3_DATA/.qpkg/x/_data' >> "$TMP/mounts"
    echo '/new-service compose /share/ZFS1_DATA/Container/new-service' >> "$TMP/mounts"
    scope --nas nas
    [ "$status" -eq 1 ]
    [[ "$output" == *"提醒 new-service 使用 Docker volume"* ]]
    [[ "$output" == *"沒有備份 new-service：/share/ZFS1_DATA/Container/new-service"* ]]
}

@test "check-scope:找不到 compose 資料夾時不通過" {
    echo '/new-service compose ' >> "$TMP/mounts"
    scope --nas nas
    [ "$status" -eq 1 ]
    [[ "$output" == *"找不到 new-service 的 compose 資料夾"* ]]
}

@test "check-scope:有掛載卻缺少 compose 資料時不通過" {
    echo '/new-service bind /share/nas-backup/vault/x' >> "$TMP/mounts"
    scope --nas nas
    [ "$status" -eq 1 ]
    [[ "$output" == *"查不到 new-service 的 compose 資料夾"* ]]
}

@test "check-scope:沒有加密時不通過" {
    sed -i 's/"encrypt.enable":true/"encrypt.enable":false/' "$TMP/jobs"
    scope --nas nas
    [ "$status" -eq 1 ]
    [[ "$output" == *"沒有開啟加密"* ]]
}

@test "check-scope:連不上或讀不到備份工作時不當成通過" {
    : > "$TMP/jobs"
    scope --nas nas
    [ "$status" -eq 1 ]
    touch "$TMP/ssh.fail"
    scope --nas nas
    [ "$status" -eq 1 ]
    [[ "$output" == *"讀不到 NAS"* ]]
}

@test "check-scope:缺少或不合法的 --nas 拒絕" {
    scope
    [ "$status" -eq 2 ]
    scope --nas -oProxyCommand=x
    [ "$status" -eq 2 ]
    [ ! -e "$TMP/ssh.log" ]
}

remote_setup() {
    export TMP
    mkdir -p "$TMP/CloudConnector3/bin" "$TMP/Container/dns"
    echo "$TMP/Container/dns" > "$TMP/label"
    cat > "$TMP/bin/ssh" <<'EOF'
#!/bin/sh
sh -c "$4" > "$TMP/result" || exit 1
sed "s|$TMP/Container|/share/Container|g" "$TMP/result"
EOF
    cat > "$TMP/bin/getcfg" <<'EOF'
#!/bin/sh
echo "$TMP"
EOF
    cat > "$TMP/bin/docker" <<'EOF'
#!/bin/sh
[ ! -e "$TMP/$1.fail" ] || exit 1
case "$1 $3" in
    ps*) echo id ;;
    inspect*Mounts*) echo '/dns bind /share/Container/dns' ;;
    inspect*working_dir*) echo "/dns $(cat "$TMP/label")" ;;
    *) exit 1 ;;
esac
EOF
    cat > "$TMP/CloudConnector3/bin/sqlite3" <<'EOF'
#!/bin/sh
cat "$TMP/jobs"
[ ! -e "$TMP/sqlite3.fail" ]
EOF
    chmod +x "$TMP/bin/"* "$TMP/CloudConnector3/bin/sqlite3"
}

@test "check-scope:遠端指令讀到容器和備份工作時通過" {
    remote_setup
    scope --nas nas
    [ "$status" -eq 0 ]
    [ "$output" = "備份範圍完整，共 1 個容器" ]
}

@test "check-scope:遠端 docker ps、inspect 或 sqlite3 失敗時回報讀不到" {
    remote_setup
    for cmd in ps inspect sqlite3; do
        touch "$TMP/$cmd.fail"
        scope --nas nas
        [ "$status" -eq 1 ]
        [[ "$output" == *"讀不到 NAS 的容器或備份工作"* ]]
        rm "$TMP/$cmd.fail"
    done
}

@test "check-scope:遠端 compose 資料夾不存在或 label 空白時回報找不到" {
    remote_setup
    rmdir "$TMP/Container/dns"
    scope --nas nas
    [ "$status" -eq 1 ]
    [ "$output" = "找不到 dns 的 compose 資料夾" ]
    : > "$TMP/label"
    scope --nas nas
    [ "$status" -eq 1 ]
    [ "$output" = "找不到 dns 的 compose 資料夾" ]
}
