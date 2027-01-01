#!/usr/bin/env bats

setup() {
    TMP="$(mktemp -d)"
    mkdir -p "$TMP/bin"
    printf '/%s\n' 'dns /share/Container/dns' 'welcome-mail /share/Container/welcome-mail/state' \
        'zabbix-https /share/Container/monitor/zabbix-https/certs' 'zabbix-db /share/monitor-data/zabbix/postgres' > "$TMP/mounts"
    printf '%s\n' '{"name":"job","backup":{"source":["nas-backup","Container/dns","Container/welcome-mail","Container/monitor/zabbix-https"]},"encrypt":{"enable":true}}' > "$TMP/jobs"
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
    echo '/new-service /share/Container/new-service/data' >> "$TMP/mounts"
    echo '/other /share/Container/monitor/other' >> "$TMP/mounts"
    scope --nas nas
    [ "$status" -eq 1 ]
    [[ "$output" == *"沒有備份 new-service：/share/Container/new-service/data"* ]]
    [[ "$output" == *"沒有備份 other：/share/Container/monitor/other"* ]]
    [[ "$output" != *"沒有備份 dns"* ]]
}

@test "check-scope:名稱開頭相同的服務不算已備份" {
    echo '/dns-new /share/Container/dns-new' >> "$TMP/mounts"
    scope --nas nas
    [ "$status" -eq 1 ]
    [[ "$output" == *"沒有備份 dns-new"* ]]
}

@test "check-scope:透過儲存區真實路徑掛載的服務也要檢查" {
    echo '/new-service /share/ZFS1_DATA/Container/new-service' >> "$TMP/mounts"
    scope --nas nas
    [ "$status" -eq 1 ]
    [[ "$output" == *"沒有備份 new-service"* ]]
}

@test "check-scope:讀不到容器時不當成通過" {
    : > "$TMP/mounts"
    scope --nas nas
    [ "$status" -eq 1 ]
}

@test "check-scope:沒有加密時不通過" {
    sed -i 's/true/false/' "$TMP/jobs"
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
