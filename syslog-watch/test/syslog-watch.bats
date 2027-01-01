setup() {
    script="$BATS_TEST_DIRNAME/../syslog-watch.sh"
    export SSH="$BATS_TEST_TMPDIR/ssh"
    printf '%s\n' '#!/bin/sh' 'echo "$2" > "$BATS_TEST_TMPDIR/cmd"' 'cat > "$BATS_TEST_TMPDIR/archive"' > "$SSH"
    chmod +x "$SSH"
    args=(--nas target --syslog-host dest --syslog-dir /logs --nodes-file /private/nodes.yml)
    unset SILENCE_MINUTES
}

@test "每個動作都要求四個參數" {
    for action in install check remove; do
        for i in 0 2 4 6; do
            run bash "$script" "$action" "${args[@]:0:i}" "${args[@]:i+2}"
            [ "$status" -eq 2 ]
        done
    done
    [ ! -f "$BATS_TEST_TMPDIR/cmd" ]
}

@test "拒絕無效門檻、本機位址和相對路徑" {
    for value in '' 0 -1 1.5 abc; do
        run env SILENCE_MINUTES="$value" bash "$script" install "${args[@]}"
        [ "$status" -eq 1 ]
    done
    for option in --nodes-file --syslog-dir; do
        run bash "$script" install "${args[@]}" "$option" relative
        [ "$status" -eq 1 ]
    done
    run bash "$script" install "${args[@]}" --syslog-host localhost
    [ "$status" -eq 1 ]
    [ ! -f "$BATS_TEST_TMPDIR/cmd" ]
}

@test "上傳獨立容器、唯讀掛載節點清單目錄與紀錄、遮住機密、重新建立容器" {
    bash "$script" install "${args[@]}"
    cd "$BATS_TEST_TMPDIR"
    tar -xf archive
    grep -Fx "SILENCE_MINUTES='120'" .env
    grep -Fx "NODES_DIR='/private'" .env
    grep -Fx "NODES_NAME='nodes.yml'" .env
    grep -F '${NODES_DIR}:/nodes:ro' compose.yaml
    grep -F 'NODES_NAME: ${NODES_NAME}' compose.yaml
    grep -F 'tmpfs: [/nodes/secrets]' compose.yaml
    grep -F 'user: "65534:0"' compose.yaml
    grep -F 'cap_drop: [ALL]' compose.yaml
    grep -F "test -d '/private/secrets'" cmd
    grep -F 'chgrp 0 /share/Container/syslog-watch/state' cmd
    grep -F 'chmod 770 /share/Container/syslog-watch/state' cmd
    grep -F '${SYSLOG_DIR}:/logs:ro' compose.yaml
    grep -F './state:/state' compose.yaml
    grep -F 'SILENCE_MINUTES: ${SILENCE_MINUTES:-120}' compose.yaml
    grep -F 'COPY syslog_watch.py' Dockerfile
    [ -s syslog_watch.py ]
    grep -F 'docker compose up -d --build --force-recreate' cmd
    SILENCE_MINUTES=7 bash "$script" install "${args[@]}"
    tar -xOf archive .env | grep -Fx "SILENCE_MINUTES='7'"
}

@test "容器內檢查並在移除時保留狀態" {
    bash "$script" check "${args[@]}"
    grep -F 'docker exec syslog-watch' "$BATS_TEST_TMPDIR/cmd"
    grep -F 'syslog_watch.check()' "$BATS_TEST_TMPDIR/cmd"
    bash "$script" remove "${args[@]}"
    grep -F 'docker compose down' "$BATS_TEST_TMPDIR/cmd"
    ! grep -E 'rm .*state' "$BATS_TEST_TMPDIR/cmd"
}
