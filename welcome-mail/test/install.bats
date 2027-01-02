setup() {
    export T="$BATS_TEST_TMPDIR" SSH="$BATS_TEST_TMPDIR/ssh"
    export PATH="$T/bin:$PATH"
    export BATS_TEST_DIRNAME
    unset DOCKER
    script="$BATS_TEST_DIRNAME/../welcome-mail.sh"
    conf="$T/conf"
    dir="$T/share/Container/welcome-mail"
    vault="$T/share/ZFS23_DATA/nas-backup/vault/secrets"
    mkdir -p "$T/bin" "$T/vault" "$vault"
    touch "$T/vault/ca"
    printf 'AdminPass!\n' > "$T/password"
    chmod 600 "$T/password"
    args=(--nas ops@nas --syslog-host log --ldap-base dc=test --ldap-uri ldaps://server
          --ldap-ca-file /vault/ca --ldap-password-file /vault/query --ldap-bind-user reader
          --share-user bot --share-password-file /vault/bot --share-path "/Docs/New Members" --admin-user manager77)
    cat > "$SSH" <<'EOF'
#!/bin/bash
set -eu
printf '%s\n' "$@" >> "$T/log"
env >> "$T/log"
cmd=${!#}
cmd=${cmd//\/share\//$T/share/}
cmd=${cmd//\'\/vault\//\'$T/vault/}
cmd=${cmd//\/usr\/local\/Python3\/bin\/python3/$T/bin/account}
NAS_SIDE=1 bash -c "$cmd"
EOF
    cat > "$T/bin/account" <<'EOF'
#!/bin/bash
set -eu
printf '%s\n' "$@" >> "$T/log"
env >> "$T/log"
shift 2
exec python3 "$T/account.py" "$@"
EOF
    cat > "$T/account.py" <<'EOF'
import os
import sys
from pathlib import Path

root = Path(os.environ["T"])
assert sys.argv[1] == "install"
assert sys.argv[sys.argv.index("--admin-user") + 1] == "manager77"
assert sys.stdin.buffer.readline() == b"AdminPass!\n"
assert (root / "vault/query").exists()
assert (root / "share/ZFS23_DATA/nas-backup/vault/secrets/mail-sender").exists()
if (root / "fail").exists():
    sys.exit(7)
if not (root / "vault/bot").exists():
    (root / "vault/bot").write_text("SharePass")
    with (root / "accounts").open("a") as out:
        print("created", file=out)
EOF
    cat > "$T/bin/docker" <<'EOF'
#!/bin/bash
set -eu
printf '%s %s\n' "${NAS_SIDE:-local}" "$*" >> "$T/log"
env >> "$T/log"
case "${NAS_SIDE:-local} $*" in
    "local build --platform linux/amd64 "*)
        ctx=${!#}
        cmp "$ctx/share_link.py" "$BATS_TEST_DIRNAME/../../radius/share_link.py"
        [[ $(ls -A "$ctx" | wc -l) == 4 ]]
        echo build >> "$T/builds" ;;
    "local save "*)
        printf '{"Config":"%064d.json"}' 1 > "$T/manifest.json"
        tar -cf - -C "$T" manifest.json ;;
    "1 image inspect "*)
        cat "$T/id" ;;
    "1 load")
        tar -tf - | grep -qx manifest.json
        printf 'sha256:%064d\n' "${ID:-1}" > "$T/id" ;;
    "1 compose up -d"|"1 compose up -d --force-recreate")
        if [[ $* == *--force-recreate ]]; then echo recreate >> "$T/recreates"; rm -f "$T/up"; fi
        test -d "$DOCKER_CONFIG"
        echo "$DOCKER_CONFIG" > "$T/config"
        if [[ ! -e "$T/up" ]]; then
            date -u +%Y-%m-%dT%H:%M:%S.123456789Z > "$T/up"
            [[ -e state/notified.json ]] || echo '{}' > state/notified.json
            if [[ ! -e "$T/stale" ]]; then touch state/notified.json; fi
        fi ;;
    "1 inspect "*) cat "$T/up" ;;
    "1 exec welcome-mail python3 -c "*StartedAt*)
        printf -v code %s "${5//\/state/$PWD/state}"
        python3 -c "$code" "$6" ;;
    "1 exec welcome-mail python3 -c "*)
        test -s state/notified.json
        test ! -e "$T/timeout" ;;
    "1 compose down --rmi local") rm -f "$T/up" ;;
    "1 image ls "*) printf '%s\n' welcome-mail:123456789abc welcome-mail-welcome-mail:latest other:latest ;;
    "1 image rm welcome-mail-welcome-mail:latest") rm "$T/legacy" ;;
    "1 image rm welcome-mail:"*) rm "$T/id" ;;
    *) echo "$*" >> "$T/unexpected"; exit 1 ;;
esac
EOF
    printf '#!/bin/sh\necho "$T"\n' > "$T/bin/getcfg"
    printf '#!/bin/sh\necho "$1" >> "$T/sleeps"\n' > "$T/bin/sleep"
    chmod +x "$SSH" "$T/bin/"*
}

prepare() {
    touch "$T/vault/query" "$vault/mail-app-pw" "$vault/mail-sender"
    chmod 600 "$T/vault/query" "$vault/mail-app-pw" "$vault/mail-sender"
}

install_cli() {
    run setsid --wait bash "$script" install --config "$conf" --admin-password-file "$T/password" "${args[@]}" "$@"
}

@test "從零開始，終端機重問不合法答案，離線啟動後可無人重跑並移除" {
    query=" QueryPass'\$\\! "
    app='AppPass $() " *'
    {
        printf '%s\n' ops@nas log dc=test ldap://bad ldaps://server /vault/ca /vault/query reader 'bad user' bot /vault/bot "/Docs/New Members" manager77
        printf '%s\n' "$query" "$app" sender@example.org AdminPass!
    } > "$T/answers"
    mkdir "$T/module"
    cp "$BATS_TEST_DIRNAME"/../{welcome-mail.sh,share-account.sh,share_account.py,Dockerfile,welcome.py,template.txt,compose.yaml} "$T/module/"
    ln -s "$BATS_TEST_DIRNAME/../../radius" "$T/radius"
    ln -s "$BATS_TEST_DIRNAME/../../tools" "$T/tools"
    script="$T/module/welcome-mail.sh"
    conf="$T/module/welcome-mail.conf"
    run timeout 15 script -qec "bash '$script' install" -E never /dev/null < "$T/answers"
    [ "$status" -eq 0 ]
    [[ "$output" == *ldaps* && "$output" == *share-user* ]]
    [ "$(stat -c %a "$conf")" = 600 ]
    [ "$(cat "$T/vault/query")" = "$query" ]
    [ "$(cat "$vault/mail-app-pw")" = "$app" ]
    [ "$(cat "$vault/mail-sender")" = sender@example.org ]
    [ "$(ls -A "$dir")" = $'.env\ncompose.yaml\nstate' ]
    grep -Fxq "LDAP_BIND_USER='reader'" "$dir/.env"
    grep -Fxq "SHARE_USER='bot'" "$dir/.env"
    grep -Fxq "SHARE_PASSWORD_FILE='/vault/bot'" "$dir/.env"
    grep -Fxq "SHARE_PATH='/Docs/New Members'" "$dir/.env"
    hash=$(cat "$T/module/Dockerfile" "$T/module/welcome.py" "$T/radius/share_link.py" "$T/module/template.txt" | sha256sum)
    grep -Fxq "IMAGE_TAG='${hash:0:12}'" "$dir/.env"
    grep -Fq "welcome-mail:${hash:0:12}" "$T/log"
    [ ! -e "$(cat "$T/config")" ]
    printf '%s\n' "$output" > "$T/output"
    ! grep -E 'QueryPass|AppPass|AdminPass|SharePass|sender@example' "$T/log" "$T/output" "$dir/.env" "$conf" || false
    ! grep -E 'manager77|ADMIN_USER|MAIL_SENDER' "$dir/.env" "$dir/compose.yaml" || false
    files=("$T/vault/query" "$vault/mail-app-pw" "$vault/mail-sender" "$T/vault/bot" "$dir/state/notified.json" "$conf")
    for file in "${files[@]:0:4}"; do [ "$(stat -c %a "$file")" = 600 ]; done
    echo '{}' > "$dir/state/notified.json"
    cp "$dir/.env" "$T/first-env"
    before=$(stat -c '%i %y' "${files[@]}")
    run setsid --wait bash "$script" install --config "$conf" --admin-password-file "$T/password"
    [ "$status" -eq 0 ]
    [ "$(stat -c '%i %y' "${files[@]}")" = "$before" ]
    cmp "$T/first-env" "$dir/.env"
    [ "$(cat "$T/builds")" = build ]
    [ "$(cat "$T/accounts")" = created ]
    [ "$(grep -c '^1 load$' "$T/log")" = 1 ]
    [ "$(wc -l < "$T/recreates")" -eq 1 ]
    rm "$vault/mail-app-pw"
    run timeout 15 script -qec "bash '$script' install --admin-password-file '$T/password'" -E never /dev/null <<< 'AppPass new'
    [ "$status" -eq 0 ]
    [ "$(cat "$vault/mail-app-pw")" = 'AppPass new' ]
    [ "$(wc -l < "$T/recreates")" -eq 2 ]
    touch "$T/legacy" "$dir/"{welcome.py,template.txt,share_link.py,Dockerfile}
    run bash "$script" remove --nas ops@nas
    [ "$status" -eq 0 ]
    [ "$(ls -A "$dir")" = state ]
    [ "$(cat "$dir/state/notified.json")" = '{}' ]
    [ ! -e "$T/id" ]
    [ ! -e "$T/legacy" ]
    [ ! -e "$T/unexpected" ]
}

@test "參數覆蓋設定，保留原檔，重複的 DENY_SHARE 可用" {
    prepare
    chmod 440 "$T/vault/query"
    printf 'SYSLOG_HOST=old\nDENY_SHARE=Home\nDENY_SHARE=Other\n' > "$conf"
    cp "$conf" "$T/original"
    install_cli --deny-share New
    [ "$status" -eq 0 ]
    cmp "$conf" "$T/original"
    grep -Fxq "SYSLOG_HOST='log'" "$dir/.env"
    grep -Fxq New "$T/log"
    ! grep -Fxq Other "$T/log" || false
}

@test "拒絕未知或重複欄位，不執行設定" {
    for input in 'UNKNOWN=x' $'NAS=a\nNAS=b' "BAD=\$(touch $T/bad)"; do
        echo "$input" > "$conf"
        install_cli
        [ "$status" -ne 0 ]
    done
    [ ! -e "$T/log" ]
    [ ! -e "$T/bad" ]
}

@test "缺 CA、無終端機或機密權限不符時停在事前檢查" {
    rm "$T/vault/ca"
    install_cli
    [ "$status" -ne 0 ]
    [[ "$output" == *CA* ]]
    [ "$(grep -c '^ops@nas$' "$T/log")" -eq 1 ]
    touch "$T/vault/ca"
    install_cli
    [ "$status" -ne 0 ]
    [ ! -e "$T/vault/query" ]
    for file in "$vault/mail-app-pw" "$vault/mail-sender"; do
        prepare
        chmod 644 "$file"
        install_cli
        [ "$status" -ne 0 ]
    done
    [ ! -e "$T/accounts" ]
    [ ! -e "$conf" ]
}

@test "帳號檢查失敗不建置也不啟動" {
    prepare
    touch "$T/fail"
    install_cli
    [ "$status" -ne 0 ]
    [[ "$output" == *帳號* ]]
    [ ! -e "$T/builds" ]
    [ ! -e "$T/up" ]
}

@test "Image ID 不符不啟動" {
    prepare
    export ID=2
    install_cli
    [ "$status" -ne 0 ]
    [[ "$output" == *"Image ID"* ]]
    [ ! -e "$T/up" ]
    [ ! -e "$T/id" ]
    install_cli
    [ "$status" -ne 0 ]
    [ ! -e "$T/up" ]
}

@test "check 每兩秒重試，逾時提示查閱紀錄" {
    prepare
    touch "$T/timeout"
    install_cli
    [ "$status" -ne 0 ]
    [[ "$output" == *"docker logs welcome-mail"* ]]
    [ "$(wc -l < "$T/sleeps")" -eq 60 ]
    ! grep -vx 2 "$T/sleeps" || false
    [ ! -e "$conf" ]
}

@test "設定不足且沒有終端機列出所有缺項，不連 NAS" {
    run setsid --wait bash "$script" install --config "$conf"
    [ "$status" -eq 2 ]
    for ((i=0; i<${#args[@]}; i+=2)); do
        [[ $output == *"${args[i]}"* ]]
    done
    [ ! -e "$T/log" ]
    [ ! -e "$conf" ]
}

@test "補設定保留既有內容，讀取時不展開指令" {
    prepare
    printf 'SYSLOG_HOST=$(touch %s/bad)\nDENY_SHARE=Home\nDENY_SHARE=Other' "$T" > "$conf"
    cp "$conf" "$T/expected"
    printf '\nADMIN_USER=manager77\n' >> "$T/expected"
    printf -v command '%q ' bash "$script" install --config "$conf" --admin-password-file "$T/password" --nas ops@nas "${args[@]:4:16}"
    run timeout 10 script -qec "$command" -E never /dev/null <<< manager77
    [ "$status" -eq 0 ]
    cmp "$conf" "$T/expected"
    [ "$(stat -c %a "$conf")" = 600 ]
    grep -Fxq Home "$T/log"
    grep -Fxq Other "$T/log"
    [ ! -e "$T/bad" ]
}

@test "保留的舊狀態在這次啟動後沒有更新時，不算安裝成功" {
    prepare
    touch "$T/stale"
    mkdir -p "$dir/state"
    echo '{}' > "$dir/state/notified.json"
    touch -d '1 hour ago' "$dir/state/notified.json"
    install_cli
    [ "$status" -ne 0 ]
    [[ "$output" == *"docker logs welcome-mail"* ]]
    [ "$(cat "$dir/state/notified.json")" = '{}' ]
}

@test "等待檢查時 SSH 仍可讀取終端機" {
    grep -Fq 'timeout --foreground 120' "$script"
}

@test "設定檔的 SUBJECT_PREFIX 寫進 .env，沒設定就不寫" {
    prepare
    : > "$conf"
    install_cli
    [ "$status" -eq 0 ]
    ! grep -q SUBJECT_PREFIX "$dir/.env" || false
    echo 'SUBJECT_PREFIX=[Example Lab]' > "$conf"
    install_cli
    [ "$status" -eq 0 ]
    grep -Fxq "SUBJECT_PREFIX='[Example Lab]'" "$dir/.env"
}

@test "SUBJECT_PREFIX 含單引號或反斜線時拒絕安裝" {
    prepare
    for bad in "a'b" 'a\b'; do
        printf 'SUBJECT_PREFIX=%s\n' "$bad" > "$conf"
        install_cli
        [ "$status" -eq 1 ]
        [ ! -e "$dir/.env" ]
    done
}
