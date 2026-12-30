setup() {
    script="$BATS_TEST_DIRNAME/../welcome-mail.sh"
    target="n$RANDOM"
    export SSH="$BATS_TEST_TMPDIR/ssh"
    printf '%s\n' '#!/bin/sh' 'touch "$BATS_TEST_TMPDIR/contacted"' 'exit 99' > "$SSH"
    chmod +x "$SSH"
    export PATH="$BATS_TEST_TMPDIR:$PATH"
    unset NAS SYSLOG_HOST LDAP_BASE LDAP_URI NAS_URL LDAP_CA_FILE LDAP_PASSWORD_FILE
    args=(--nas "$target" --syslog-host "s$RANDOM" --ldap-base "dc=d$RANDOM"
          --ldap-uri "ldaps://l$RANDOM" --nas-url "https://$target"
          --ldap-ca-file /vault/ca.pem --ldap-password-file /vault/reader)
}

teardown() {
    [ ! -e "$BATS_TEST_TMPDIR/contacted" ]
}

@test "install 預覽上傳檔案、建置映像並啟動" {
    run bash "$script" install "${args[@]}" --dry-run
    [ "$status" -eq 0 ]
    for file in welcome.py template.txt Dockerfile compose.yaml; do
        [[ "$output" == *"$file"* ]]
    done
    [[ "$output" == *"docker compose"*"up"* ]]
    [[ "$output" == *build* ]]
}

@test "check 預覽容器、狀態 JSON 與密碼檔權限" {
    run bash "$script" check --nas "$target" --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"welcome-mail"* ]]
    [[ "$output" == *"notified.json"* ]]
    [[ "$output" == *"mail-app-pw"* ]]
    [[ "$output" == *600* ]]
}

@test "remove 預覽停止容器與刪除部署檔案，保留密碼檔" {
    run bash "$script" remove --nas "$target" --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"docker compose"*"down"* ]]
    [[ "$output" == *"rm "*"welcome-mail"* ]]
    [[ "$output" != *"mail-app-pw"* ]]
}

@test "install 逐一檢查必要參數" {
    for ((i=0; i<${#args[@]}; i+=2)); do
        run bash "$script" install "${args[@]:0:i}" "${args[@]:i+2}" --dry-run
        [ "$status" -eq 2 ]
        [[ "$output" == *"${args[i]}"* ]]
    done
}

@test "check 和 remove 要指定 NAS" {
    for action in check remove; do
        run bash "$script" "$action" --dry-run
        [ "$status" -eq 2 ]
        [[ "$output" == *--nas* ]]
    done
}

@test "拒絕未知指令、未知參數與缺值" {
    run bash "$script" unknown --dry-run
    [ "$status" -eq 2 ]
    run bash "$script" install "${args[@]}" --dry-run --unknown
    [ "$status" -eq 2 ]
    run bash "$script" check --dry-run --nas
    [ "$status" -eq 2 ]
}

@test "拒絕明文 LDAP 與含換行的設定" {
    args[7]="ldap://l$RANDOM"
    run bash "$script" install "${args[@]}" --dry-run
    [ "$status" -eq 1 ]
    [[ "$output" == *ldaps* ]]
    args[7]="ldaps://l$RANDOM"
    args[3]+=$'\nX=1'
    run bash "$script" install "${args[@]}" --dry-run
    [ "$status" -eq 1 ]
    [[ "$output" == *syslog-host* ]]
}
