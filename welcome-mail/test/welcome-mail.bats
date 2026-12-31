setup() {
    script="$BATS_TEST_DIRNAME/../welcome-mail.sh"
    compose="$BATS_TEST_DIRNAME/../compose.yaml"
    target="n$RANDOM"
    export SSH="$BATS_TEST_TMPDIR/ssh"
    printf '%s\n' '#!/bin/sh' 'printf "%s\n" "$2" > "$BATS_TEST_TMPDIR/cmd"' 'cat > "$BATS_TEST_TMPDIR/stdin"' > "$SSH"
    chmod +x "$SSH"
    unset SHARE_USER SHARE_PASSWORD_FILE SHARE_PATH MAIL_SENDER NAS SYSLOG_HOST LDAP_BASE LDAP_URI LDAP_CA_FILE LDAP_PASSWORD_FILE LDAP_BIND_USER
    bind_user="b$RANDOM"
    args=(--nas "$target" --syslog-host "s$RANDOM" --ldap-base "dc=d$RANDOM"
          --ldap-uri "ldaps://l$RANDOM"
          --ldap-ca-file /vault/ca.pem --ldap-password-file /vault/reader
          --ldap-bind-user "$bind_user" --share-user "u$RANDOM"
          --share-password-file /share/ca/share-pw --share-path "/New Members")
    pw=/share/ZFS23_DATA/nas-backup/vault/secrets/mail-app-pw
    sender=/share/ZFS23_DATA/nas-backup/vault/secrets/mail-sender
}

@test "install 上傳檔案、確認 vault 密碼檔與寄件者檔並建置啟動" {
    run bash "$script" install "${args[@]}"
    [ "$status" -eq 0 ]
    cmd=$(cat "$BATS_TEST_TMPDIR/cmd")
    [[ "$cmd" == *"test -f $pw"* ]]
    [[ "$cmd" == *"test -f $sender"* ]]
    [[ "$cmd" == *"docker compose up -d --build"* ]]
    [[ "$cmd" != *"mail.env"* ]]
    list=$(tar -tf "$BATS_TEST_TMPDIR/stdin")
    for file in welcome.py share_link.py template.txt Dockerfile compose.yaml .env; do
        grep -qx "$file" <<< "$list"
    done
    env_file=$(tar -xOf "$BATS_TEST_TMPDIR/stdin" .env)
    [[ "$env_file" != *MAIL_SENDER* ]]
}

@test "拒絕 --mail-sender" {
    run bash "$script" install "${args[@]}" --mail-sender "m$RANDOM@example.com"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Unknown option --mail-sender"* ]]
    [ ! -e "$BATS_TEST_TMPDIR/cmd" ]
}

@test "compose 唯讀掛載 vault 密碼檔與寄件者檔" {
    grep -qx -- "      - $pw:/run/mail-app-pw:ro" "$compose"
    grep -qx -- "      - $sender:/run/mail-sender:ro" "$compose"
    grep -qx -- "      - \${LDAP_CA_FILE}:/run/ldap-ca.pem:ro" "$compose"
    grep -qx -- "      - \${LDAP_PASSWORD_FILE}:/run/ldap-password:ro" "$compose"
    grep -qx -- "      LDAP_BIND_USER: \${LDAP_BIND_USER}" "$compose"
    [[ "$(< "$compose")" != *MAIL_SENDER* ]]
}

@test "check 驗證狀態檔內容與故障標記" {
    run bash "$script" check --nas "$target"
    [ "$status" -eq 0 ]
    cmd=$(cat "$BATS_TEST_TMPDIR/cmd")
    [[ "$cmd" == *"docker exec welcome-mail"*"load_state"*"/state/notified.json"* ]]
    [[ "$cmd" == *"test ! -e state/fault"* ]]
    [[ "$cmd" == *"test ! -e state/fault-mail"* ]]
}

@test "check 在狀態目錄唯讀時失敗" {
    root="$BATS_TEST_TMPDIR/root"
    state="$root/share/Container/welcome-mail/state"
    mkdir -p "$root/bin" "$root/app" "$state"
    cp "$BATS_TEST_DIRNAME/../welcome.py" "$root/app/"
    cp "$BATS_TEST_DIRNAME/../../radius/share_link.py" "$root/app/"
    echo '{}' > "$state/notified.json"
    run bash "$script" check --nas "$target"
    [ "$status" -eq 0 ]
    cmd=$(cat "$BATS_TEST_TMPDIR/cmd")
    cmd=${cmd//\/share\//$root/share/}
    drop=
    if [ "$(id -u)" -eq 0 ]; then
        drop="setpriv --reuid=65534 --regid=65534 --clear-groups"
        chown -R 65534:65534 "$state" "$root/app"
        p=$root
        while [ "$p" != / ]; do chmod o+x "$p"; p=$(dirname "$p"); done
    fi
    cat > "$root/bin/docker" <<EOF
#!/bin/sh
[ "\$1 \$2 \$3 \$4" = "exec welcome-mail python3 -c" ] || exit 1
code=\$(printf %s "\$5" | sed "s#/state#$state#g")
PYTHONPATH="$root/app" PYTHONDONTWRITEBYTECODE=1 exec $drop python3 -c "\$code"
EOF
    chmod +x "$root/bin/docker"
    PATH="$root/bin:$PATH" bash -c "$cmd"
    [ "$(ls -A "$state")" = notified.json ]
    chmod 555 "$state"
    run env PATH="$root/bin:$PATH" bash -c "$cmd"
    chmod 755 "$state"
    [ "$status" -ne 0 ]
    [ "$(ls -A "$state")" = notified.json ]
}

@test "remove 只刪 install 建立的檔案並還原原狀" {
    root="$BATS_TEST_TMPDIR/root"
    mkdir -p "$root/bin" "$root/share/Container/welcome-mail/state"
    printf '#!/bin/sh\n' > "$root/bin/docker"
    chmod +x "$root/bin/docker"
    dir="$root/share/Container/welcome-mail"
    echo keep > "$dir/own.txt"
    echo keep > "$dir/state/own.txt"
    touch "$dir/state/"{notified.json,notified.tmp,fault,fault-mail}
    before=$(cd "$root/share" && find . | sort)
    touch "$dir/"{welcome.py,share_link.py,template.txt,Dockerfile,compose.yaml,.env}
    run bash "$script" remove --nas "$target"
    [ "$status" -eq 0 ]
    cmd=$(cat "$BATS_TEST_TMPDIR/cmd")
    [[ "$cmd" == *"docker compose down --rmi local"* ]]
    [[ "$cmd" != *"$pw"* ]]
    [[ "$cmd" != *"$sender"* ]]
    [[ "$cmd" != *"rm -rf"* ]]
    PATH="$root/bin:$PATH" bash -c "${cmd//\/share\//$root/share/}"
    [ "$(cd "$root/share" && find . | sort)" == "$before" ]
    rm "$dir/own.txt" "$dir/state/"{own.txt,notified.json,notified.tmp,fault,fault-mail}
    touch "$dir/"{welcome.py,share_link.py,template.txt,Dockerfile,compose.yaml,.env}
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

@test "同名環境變數不能取代必填參數" {
    for ((i=0; i<${#args[@]}; i+=2)); do
        key=${args[i]#--}
        key=${key^^}
        run env "${key//-/_}=${args[i+1]}" bash "$script" install "${args[@]:0:i}" "${args[@]:i+2}"
        [ "$status" -eq 2 ]
        [[ "$output" == "Missing ${args[i]}" ]]
    done
    [ ! -e "$BATS_TEST_TMPDIR/cmd" ]
}

@test "check、remove 和 send 拒絕 install 專用參數" {
    for action in check remove send; do
        base=(--nas "$target")
        if [[ $action == send ]]; then base+=(--user alice); fi
        for ((i=2; i<${#args[@]}; i+=2)); do
            run bash "$script" "$action" "${base[@]}" "${args[@]:i:2}"
            [ "$status" -eq 2 ]
            [[ "$output" == "Unknown option ${args[i]}" ]]
        done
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
    run bash "$script" install "${args[@]}" --nas-url "https://$target"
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

@test "install 要求 vault 寄件者檔與密碼檔權限為 600" {
    root="$BATS_TEST_TMPDIR/root"
    vault="$root$(dirname "$pw")"
    mkdir -p "$root/bin" "$vault" "$root/share/ca"
    printf '#!/bin/sh\n' > "$root/bin/docker"
    chmod +x "$root/bin/docker"
    touch "$vault/mail-app-pw" "$vault/mail-sender" "$root/share/ca/ca.pem" "$root/share/ca/reader"
    touch "$root/share/ca/share-pw"
    chmod 600 "$root/share/ca/share-pw"
    args[9]=/share/ca/ca.pem
    args[11]=/share/ca/reader
    run bash "$script" install "${args[@]}"
    [ "$status" -eq 0 ]
    cmd=$(cat "$BATS_TEST_TMPDIR/cmd")
    for file in "$vault/mail-app-pw" "$vault/mail-sender" "$root/share/ca/share-pw"; do
        chmod 600 "$vault/mail-app-pw" "$vault/mail-sender" "$root/share/ca/share-pw"
        run env PATH="$root/bin:$PATH" bash -c "${cmd//\/share\//$root/share/}" < "$BATS_TEST_TMPDIR/stdin"
        [ "$status" -eq 0 ]
        chmod 644 "$file"
        run env PATH="$root/bin:$PATH" bash -c "${cmd//\/share\//$root/share/}" < "$BATS_TEST_TMPDIR/stdin"
        [ "$status" -ne 0 ]
    done
    rm "$root/share/ca/share-pw"
    run env PATH="$root/bin:$PATH" bash -c "${cmd//\/share\//$root/share/}" < "$BATS_TEST_TMPDIR/stdin"
    [ "$status" -ne 0 ]
}

@test "send 在容器內對指定帳號寄信並去除重複" {
    run bash "$script" send --nas "$target" --user alice --user bob.lee --user alice
    [ "$status" -eq 0 ]
    cmd=$(cat "$BATS_TEST_TMPDIR/cmd")
    [[ "$cmd" == *"cd /share/Container/welcome-mail"* ]]
    [[ "$cmd" == *"docker exec welcome-mail python3 -B welcome.py send -- 'alice' 'bob.lee'" ]]
}

@test "send --dry-run 傳給容器" {
    run bash "$script" send --dry-run --nas "$target" --user alice
    [ "$status" -eq 0 ]
    cmd=$(cat "$BATS_TEST_TMPDIR/cmd")
    [[ "$cmd" == *"welcome.py send --dry-run -- 'alice'" ]]
}

@test "send 回傳容器內的結束碼" {
    printf '%s\n' '#!/bin/sh' 'exit 3' > "$SSH"
    run bash "$script" send --nas "$target" --user alice
    [ "$status" -eq 3 ]
}

@test "send 至少要一個 --user 並拒絕不合法帳號" {
    run bash "$script" send --nas "$target"
    [ "$status" -eq 2 ]
    [[ "$output" == *--user* ]]
    for bad in "a;id" '$(id)' "-x" "a b" "a'b" ""; do
        run bash "$script" send --nas "$target" --user alice --user "$bad"
        [ "$status" -eq 2 ]
    done
    [ ! -e "$BATS_TEST_TMPDIR/cmd" ]
}

@test "--user 只能用在 send" {
    for action in check remove; do
        run bash "$script" "$action" --nas "$target" --user alice
        [ "$status" -eq 2 ]
    done
    run bash "$script" install "${args[@]}" --user alice
    [ "$status" -eq 2 ]
    [ ! -e "$BATS_TEST_TMPDIR/cmd" ]
}

@test "install 把查詢帳號寫進 NAS 端設定" {
    run bash "$script" install "${args[@]}"
    [ "$status" -eq 0 ]
    env_file=$(tar -xOf "$BATS_TEST_TMPDIR/stdin" .env)
    grep -qx "LDAP_BIND_USER='$bind_user'" <<< "$env_file"
}

@test "install 拒絕不合法的查詢帳號" {
    for bad in "a;id" '$(id)' "-x" "a b" "a,ou=x" "a=b"; do
        args[13]=$bad
        run bash "$script" install "${args[@]}"
        [ "$status" -ne 0 ]
        [[ "$output" == *"Invalid --ldap-bind-user"* ]]
    done
    [ ! -e "$BATS_TEST_TMPDIR/cmd" ]
}

@test "install 的 docker 設定目錄用暫存目錄並在結束後刪除" {
    root="$BATS_TEST_TMPDIR/root"
    vault="$root$(dirname "$pw")"
    mkdir -p "$root/bin" "$vault" "$root/share/ca"
    cat > "$root/bin/docker" <<EOF2
#!/bin/sh
[ -n "\$DOCKER_CONFIG" ] && [ -d "\$DOCKER_CONFIG" ] && touch "\$DOCKER_CONFIG/x" || exit 1
echo "\$DOCKER_CONFIG" >> "$BATS_TEST_TMPDIR/config"
EOF2
    chmod +x "$root/bin/docker"
    touch "$vault/mail-app-pw" "$vault/mail-sender" "$root/share/ca/ca.pem" "$root/share/ca/reader"
    touch "$root/share/ca/share-pw"
    chmod 600 "$root/share/ca/share-pw"
    chmod 600 "$vault/mail-app-pw" "$vault/mail-sender"
    args[9]=/share/ca/ca.pem
    args[11]=/share/ca/reader
    run bash "$script" install "${args[@]}"
    [ "$status" -eq 0 ]
    cmd=$(cat "$BATS_TEST_TMPDIR/cmd")
    run env HOME=/nonexistent PATH="$root/bin:$PATH" bash -c "${cmd//\/share\//$root/share/}" < "$BATS_TEST_TMPDIR/stdin"
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$BATS_TEST_TMPDIR/config")" -eq 1 ]
    while read -r d; do [ ! -e "$d" ]; done < "$BATS_TEST_TMPDIR/config"
}

@test "install 上傳共用模組並寫入分享設定" {
    run bash "$script" install "${args[@]}"
    [ "$status" -eq 0 ]
    tar -xOf "$BATS_TEST_TMPDIR/stdin" share_link.py | cmp - "$BATS_TEST_DIRNAME/../../radius/share_link.py"
    env_file=$(tar -xOf "$BATS_TEST_TMPDIR/stdin" .env)
    grep -Fxq "SHARE_USER='${args[15]}'" <<< "$env_file"
    grep -Fxq "SHARE_PASSWORD_FILE='${args[17]}'" <<< "$env_file"
    grep -Fxq "SHARE_PATH='${args[19]}'" <<< "$env_file"
}

@test "install 拒絕不合法的分享帳號與相對路徑" {
    for bad in "-x" "a b" "a;id" '$(id)'; do
        run bash "$script" install "${args[@]:0:15}" "$bad" "${args[@]:16}"
        [ "$status" -eq 1 ]
        [[ "$output" == *--share-user* ]]
    done
    for i in 17 19; do
        for bad in relative $'/path\nX=1' "/a'b"; do
            run bash "$script" install "${args[@]:0:i}" "$bad" "${args[@]:i+1}"
            [ "$status" -eq 1 ]
        done
    done
    [ ! -e "$BATS_TEST_TMPDIR/cmd" ]
}

@test "容器使用主機網路、本地時區、共用模組與唯讀分享密碼檔" {
    grep -Fxq '    network_mode: host' "$compose"
    grep -Fxq '      TZ: CST-8' "$compose"
    grep -Fxq '      SHARE_USER: ${SHARE_USER}' "$compose"
    grep -Fxq '      SHARE_PATH: ${SHARE_PATH}' "$compose"
    grep -Fxq '      - ${SHARE_PASSWORD_FILE}:/run/share-password:ro' "$compose"
    run grep -Eq '/secrets/?:|\$\{SHARE_PASSWORD_FILE\}[^:]+:' "$compose"
    [ "$status" -eq 1 ]
    dockerfile="$BATS_TEST_DIRNAME/../Dockerfile"
    grep -E 'apt-get install .*curl' "$dockerfile"
    grep -E '^COPY .*share_link\.py .*\./$' "$dockerfile"
}
