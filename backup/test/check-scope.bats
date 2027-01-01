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
    [[ "$output" == *"備份範圍完整，共 3 個容器"* ]]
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
