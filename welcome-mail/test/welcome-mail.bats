setup() {
    script="$BATS_TEST_DIRNAME/../welcome-mail.sh"
    compose="$BATS_TEST_DIRNAME/../compose.yaml"
    target="n$RANDOM"
    export SSH="$BATS_TEST_TMPDIR/ssh"
    printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$2" > "$BATS_TEST_TMPDIR/cmd"' 'cat > "$BATS_TEST_TMPDIR/stdin"' > "$SSH"
    chmod +x "$SSH"
    unset MAIL_SENDER NAS SYSLOG_HOST LDAP_BASE LDAP_URI NAS_URL LDAP_CA_FILE LDAP_PASSWORD_FILE
    args=(--nas "$target" --syslog-host "s$RANDOM" --ldap-base "dc=d$RANDOM"
          --ldap-uri "ldaps://l$RANDOM" --nas-url "https://$target"
          --ldap-ca-file /vault/ca.pem --ldap-password-file /vault/reader
          --mail-sender "m$RANDOM@example.com")
    pw=/share/ZFS23_DATA/nas-backup/vault/secrets/mail-app-pw
}

@test "install 上傳檔案、確認 vault 密碼檔並建置啟動" {
    run bash "$script" install "${args[@]}"
    [ "$status" -eq 0 ]
    cmd=$(cat "$BATS_TEST_TMPDIR/cmd")
    [[ "$cmd" == *"test -f $pw"* ]]
    [[ "$cmd" == *"docker compose up -d --build"* ]]
    [[ "$cmd" != *"mail.env"* ]]
    list=$(tar -tf "$BATS_TEST_TMPDIR/stdin")
    for file in welcome.py template.txt Dockerfile compose.yaml .env; do
        grep -qx "$file" <<< "$list"
    done
    tar -xOf "$BATS_TEST_TMPDIR/stdin" .env | grep -qx "MAIL_SENDER='${args[15]}'"
}

@test "compose 唯讀掛載 vault 密碼檔並固定寄件者" {
    grep -qx -- "      - $pw:/run/mail-app-pw:ro" "$compose"
    grep -qx -- "      - \${LDAP_CA_FILE}:/run/ldap-ca.pem:ro" "$compose"
    grep -qx -- "      - \${LDAP_PASSWORD_FILE}:/run/ldap-password:ro" "$compose"
    grep -qx -- "      MAIL_SENDER: \${MAIL_SENDER}" "$compose"
}

@test "check 驗證狀態檔內容與故障標記" {
    run bash "$script" check --nas "$target"
    [ "$status" -eq 0 ]
    cmd=$(cat "$BATS_TEST_TMPDIR/cmd")
    [[ "$cmd" == *"docker exec welcome-mail"*"load_state"*"/state/notified.json"* ]]
    [[ "$cmd" == *"test ! -e state/fault"* ]]
}

@test "remove 只刪 install 建立的檔案並還原原狀" {
    root="$BATS_TEST_TMPDIR/root"
    mkdir -p "$root/bin" "$root/share/Container/welcome-mail/state"
    printf '#!/bin/sh\n' > "$root/bin/docker"
    chmod +x "$root/bin/docker"
    echo keep > "$root/share/Container/welcome-mail/own.txt"
    echo keep > "$root/share/Container/welcome-mail/state/own.txt"
    before=$(cd "$root/share" && find . | sort)
    cd "$root/share/Container/welcome-mail"
    touch welcome.py template.txt Dockerfile compose.yaml .env state/notified.json state/notified.tmp state/fault
    cd - >/dev/null
    run bash "$script" remove --nas "$target"
    [ "$status" -eq 0 ]
    cmd=$(cat "$BATS_TEST_TMPDIR/cmd")
    [[ "$cmd" == *"docker compose down --rmi local"* ]]
    [[ "$cmd" != *"$pw"* ]]
    [[ "$cmd" != *"rm -rf"* ]]
    PATH="$root/bin:$PATH" bash -c "${cmd//\/share\//$root/share/}"
    [ "$(cd "$root/share" && find . | sort)" == "$before" ]
    rm "$root/share/Container/welcome-mail/own.txt" "$root/share/Container/welcome-mail/state/own.txt"
    PATH="$root/bin:$PATH" bash -c "${cmd//\/share\//$root/share/}"
    [ ! -e "$root/share/Container/welcome-mail" ]
}

@test "沒有 --dry-run" {
    run bash "$script" check --nas "$target" --dry-run
    [ "$status" -eq 2 ]
    [ ! -e "$BATS_TEST_TMPDIR/cmd" ]
}

@test "install 逐一檢查必要參數" {
    for ((i=0; i<${#args[@]}; i+=2)); do
        run bash "$script" install "${args[@]:0:i}" "${args[@]:i+2}"
        [ "$status" -eq 2 ]
        [[ "$output" == *"${args[i]}"* ]]
    done
    [ ! -e "$BATS_TEST_TMPDIR/cmd" ]
}

@test "check 和 remove 要指定 NAS" {
    for action in check remove; do
        run bash "$script" "$action"
        [ "$status" -eq 2 ]
        [[ "$output" == *--nas* ]]
    done
}

@test "拒絕未知指令、未知參數與缺值" {
    run bash "$script" unknown
    [ "$status" -eq 2 ]
    run bash "$script" install "${args[@]}" --unknown
    [ "$status" -eq 2 ]
    run bash "$script" check --nas
    [ "$status" -eq 2 ]
    [ ! -e "$BATS_TEST_TMPDIR/cmd" ]
}

@test "拒絕明文 LDAP 與含換行的設定" {
    args[7]="ldap://l$RANDOM"
    run bash "$script" install "${args[@]}"
    [ "$status" -eq 1 ]
    [[ "$output" == *ldaps* ]]
    args[7]="ldaps://l$RANDOM"
    args[3]+=$'\nX=1'
    run bash "$script" install "${args[@]}"
    [ "$status" -eq 1 ]
    [[ "$output" == *syslog-host* ]]
    [ ! -e "$BATS_TEST_TMPDIR/cmd" ]
}
