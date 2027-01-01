setup() {
    script="$BATS_TEST_DIRNAME/../login-watch.sh"
    export SSH="$BATS_TEST_TMPDIR/ssh"
    printf '%s\n' '#!/bin/sh' 'echo "$2" > "$BATS_TEST_TMPDIR/cmd"' 'cat > "$BATS_TEST_TMPDIR/archive"' > "$SSH"
    chmod +x "$SSH"
    args=(--nas target --syslog-host dest --syslog-dir /logs --dhcp-conf-dir /conf --dhcp-leases-dir /leases)
}

@test "安裝不需要 --count-closed，也不傳入連線關閉設定" {
    bash "$script" install "${args[@]}"
    run tar -xOf "$BATS_TEST_TMPDIR/archive" .env
    [ "$status" -eq 0 ]
    [[ "$output" != *COUNT_CLOSED* ]]
    ! grep -F COUNT_CLOSED "$BATS_TEST_DIRNAME/../compose.yaml"
}

@test "安裝拒絕 --count-closed" {
    run bash "$script" install "${args[@]}" --count-closed yes
    [ "$status" -eq 2 ]
    [ "$output" = "Unknown option --count-closed" ]
    [ ! -f "$BATS_TEST_TMPDIR/cmd" ]
}

@test "安裝前要求每個來源目錄都是絕對路徑" {
    for option in --syslog-dir --dhcp-conf-dir --dhcp-leases-dir; do
        run bash "$script" install "${args[@]}" "$option" relative
        [ "$status" -eq 1 ]
    done
    run bash "$script" install "${args[@]:0:6}"
    [ "$status" -eq 2 ]
    [ ! -f "$BATS_TEST_TMPDIR/cmd" ]
}

@test "上傳設定、唯讀掛載來源並啟動容器" {
    bash "$script" install "${args[@]}" --devices-file '/data/device list'
    grep -q 'docker compose up -d --build' "$BATS_TEST_TMPDIR/cmd"
    tar -xOf "$BATS_TEST_TMPDIR/archive" .env | grep -Fx "DEVICES_FILE='/data/device list'"
    for mount in 'SYSLOG_DIR}:/logs' 'DHCP_CONF_DIR}:/conf' 'DHCP_LEASES_DIR}:/leases' 'DEVICES_FILE}:/devices.txt'; do
        grep -F "$mount:ro" "$BATS_TEST_DIRNAME/../compose.yaml"
    done
}

@test "檢查容器並在移除時保留狀態" {
    bash "$script" check --nas target
    grep -q 'docker exec login-watch' "$BATS_TEST_TMPDIR/cmd"
    bash "$script" remove --nas target
    grep -q 'docker compose down' "$BATS_TEST_TMPDIR/cmd"
    ! grep -E 'rm .*state' "$BATS_TEST_TMPDIR/cmd"
}

@test "拒絕本機 Syslog 位址且不連線" {
    for host in 127.0.0.1 127.255.255.254 localhost LOCALHOST ::1; do
        run bash "$script" install "${args[@]}" --syslog-host "$host"
        [ "$status" -eq 1 ]
        [ ! -f "$BATS_TEST_TMPDIR/cmd" ]
    done
}

@test "安裝時傳入告警上限" {
    ALERT_MAX=5 bash "$script" install "${args[@]}"
    tar -xOf "$BATS_TEST_TMPDIR/archive" .env | grep -Fx "ALERT_MAX='5'"
    grep -F 'ALERT_MAX: ${ALERT_MAX:-3}' "$BATS_TEST_DIRNAME/../compose.yaml"
}
