#!/usr/bin/env bats

load helper

S=/repo/ldap/nas-user-restrict.sh
PW='Adm1n-s3cret'
FIELDS="AFP FTP SAMBA WEBDAV Qsync MUSIC_STATION MULTIMEDIA_STATION PHOTO_STATION DOWNLOAD_STATION VIDEO_STATION WFM"

no() { if "$@"; then return 1; fi; }
enc() { printf '%s' "$1" | base64 -w0 | sed 's/+/%2B/g; s#/#%2F#g; s/=/%3D/g'; }

setup() {
    common_setup
    N="$T/nas"; export N
    mkdir -p "$N"
    rm -rf /share; mkdir -p /share/homes
    printf 'ycpss91255\n' > "$N/whoami"
    printf '%s\n' "$PW" > "$N/pw"
    for f in $FIELDS; do echo "$f=1"; done > "$N/priv"
    echo kv > "$N/kfmt"
    cat > "$T/bin/ssh" <<'STUB'
#!/bin/bash
echo "ssh $*" >> "$T/log/calls"
while [ $# -gt 0 ]; do
    case "$1" in
        -o|-p|-l|-F) shift 2 ;;
        -*) shift ;;
        *) break ;;
    esac
done
echo "$1" > "$N/host"; shift
exec sh -c "$*"
STUB
    cat > "$T/bin/curl" <<'STUB'
#!/bin/bash
echo "curl $*" >> "$T/log/calls"
url="${*: -1}"; body=""
for a in "$@"; do [ "$a" != "@-" ] || body="$(cat)"; done
case "$url" in
    *authLogout.cgi*) echo "$body" >> "$N/logout-cgi"; echo '<QDocRoot/>' ;;
    *authLogin.cgi*)
        echo "$body" >> "$N/logins"
        [[ "$url" == https://127.0.0.1* ]] || { echo '<html><title>302 Found</title></html>'; exit 0; }
        [ ! -e "$N/html" ] || { echo '<html>oops</html>'; exit 0; }
        if [ -e "$N/need2sv" ] && [[ "$body" != *"security_code=$(cat "$N/need2sv")"* ]]; then
            echo '<QDocRoot><authPassed><![CDATA[0]]></authPassed><need_2sv><![CDATA[1]]></need_2sv></QDocRoot>'; exit 0
        fi
        if [[ "$body" != *"pwd=$(printf '%s' "$(cat "$N/pw")" | base64 -w0 | sed 's/+/%2B/g; s#/#%2F#g; s/=/%3D/g')"* ]] || [ -e "$N/badlogin" ]; then
            echo '<QDocRoot><authPassed><![CDATA[0]]></authPassed></QDocRoot>'; exit 0
        fi
        echo '<QDocRoot><authPassed><![CDATA[1]]></authPassed><authSid><![CDATA[sid123]]></authSid><isAdmin><![CDATA[1]]></isAdmin></QDocRoot>' ;;
    *) echo "unexpected url $url" >&2; exit 7 ;;
esac
STUB
    cat > "$T/bin/qcli_users" <<'STUB'
#!/bin/bash
echo "qcli_users $*" >> "$T/log/calls"
case "$1" in
    -K)
        [ ! -e "$N/failK" ] || { echo "Failed to set privilege"; exit 1; }
        shift
        for a in "$@"; do
            case "$a" in username=*|sid=*) ;; *=*) [ "$a" = "$(cat "$N/keep" 2>/dev/null)=0" ] || sed -i "s/^${a%%=*}=.*/$a/" "$N/priv" ;; esac
        done
        echo "Edit user application privilege success." ;;
    -k)
        case "$(cat "$N/kfmt")" in
            empty) ;;
            table)
                cut -d= -f1 "$N/priv" | tr '\n' ' '; echo
                cut -d= -f2 "$N/priv" | tr '\n' ' '; echo ;;
            utable)
                printf 'Username '; cut -d= -f1 "$N/priv" | tr '\n' ' '; echo
                printf 'wifi-only '; cut -d= -f2 "$N/priv" | tr '\n' ' '; echo ;;
            *) sed 's/=/: /' "$N/priv" ;;
        esac ;;
esac
STUB
    stub qcli_admin
    stub getcfg 'echo 8080'
    stub id 'cat "$N/whoami"'
    cat > "$T/bin/sudo" <<'STUB'
#!/bin/bash
echo "sudo $*" >> "$T/log/calls"
IFS= read -r p || true
echo "$p" >> "$N/sudo-pw"
[ "$p" = "$(cat "$N/pw")" ] || { echo "sudo: wrong password" >&2; exit 1; }
while [ $# -gt 0 ]; do
    case "$1" in
        -S) shift ;;
        -p) shift 2 ;;
        *) break ;;
    esac
done
exec "$@"
STUB
    chmod +x "$T/bin/ssh" "$T/bin/curl" "$T/bin/qcli_users" "$T/bin/sudo"
}
teardown() { rm -rf /share; common_teardown; }

run_s() {
    local input="$1"; shift
    run script -qec "bash $S $(printf '%q ' "$@")" /dev/null <<< "$input"
    echo "$output"
}
priv_of() { grep "^$1=" "$N/priv" | cut -d= -f2; }

@test "nas-user-restrict:--help 顯示中文說明" {
    run bash "$S" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"用法"* ]]
    [[ "$output" == *"--remove-home"* ]]
}

@test "nas-user-restrict:沒給 --nas 時停止並說明,不連線" {
    run_s $'\n'"$PW"$'\n\n' wifi-only
    [ "$status" -ne 0 ]
    [[ "$output" == *"--nas"* ]]
    no grep -q '^ssh' "$T/log/calls"
}

@test "nas-user-restrict:不合法的帳號名稱停止,不連線" {
    for u in .. . -x 'a/b' "'a'" ''; do
        run_s $'\n'"$PW"$'\n\n' --nas admin.nas.example -- "$u"
        [ "$status" -ne 0 ]
    done
    no grep -q '^ssh' "$T/log/calls"
}

@test "nas-user-restrict:預設帳號登入一次,所有應用程式權限設 0,讀回確認並登出" {
    run_s $'\n'"$PW"$'\n\n' --nas admin.nas.example wifi-only
    [ "$status" -eq 0 ]
    [ "$(cat "$N/host")" = admin.nas.example ]
    [ "$(wc -l < "$N/logins")" -eq 1 ]
    grep -q '^user=ycpss91255&' "$N/logins"
    grep -qF "pwd=$(enc "$PW")" "$N/logins"
    grep -q '^qcli_users -K username=wifi-only .*sid=sid123' "$T/log/calls"
    for f in $FIELDS; do
        grep -q "^qcli_users -K .* $f=0" "$T/log/calls"
        [ "$(priv_of "$f")" = 0 ]
    done
    grep -q '^qcli_users -k username=wifi-only .*sid=sid123' "$T/log/calls"
    grep -q '^qcli_admin -o logoutsid=sid123' "$T/log/calls"
    [[ "$output" == *"WFM"* ]]
}

@test "nas-user-restrict:密碼與編碼後的密碼不出現在任何命令列" {
    run_s $'\n'"$PW"$'\n\n' --nas admin.nas.example wifi-only
    [ "$status" -eq 0 ]
    no grep -qF "$PW" "$T/log/calls"
    no grep -qF "$(enc "$PW")" "$T/log/calls"
    no grep -qF "$(printf '%s' "$PW" | base64 -w0)" "$T/log/calls"
}

@test "nas-user-restrict:可以輸入別的 NAS 帳號" {
    run_s $'admin2\n'"$PW"$'\n\n' --nas admin.nas.example wifi-only
    [ "$status" -eq 0 ]
    grep -q '^user=admin2&' "$N/logins"
}

@test "nas-user-restrict:兩步驟驗證碼和密碼一起送,只登入一次,驗證碼不在命令列" {
    printf '246810' > "$N/need2sv"
    run_s $'\n'"$PW"$'\n246810\n' --nas admin.nas.example wifi-only
    [ "$status" -eq 0 ]
    [[ "$output" == *"兩步驟驗證碼"* ]]
    [[ "$output" == *"246810"* ]]
    [ "$(wc -l < "$N/logins")" -eq 1 ]
    grep -q 'security_code=246810' "$N/logins"
    no grep -q 246810 "$T/log/calls"
}

@test "nas-user-restrict:需要兩步驟驗證但沒輸入時停止,不改權限" {
    printf '246810' > "$N/need2sv"
    run_s $'\n'"$PW"$'\n\n' --nas admin.nas.example wifi-only
    [ "$status" -ne 0 ]
    [[ "$output" == *"兩步驟驗證"* ]]
    [ "$(wc -l < "$N/logins")" -eq 1 ]
    no grep -q '^qcli_users -K' "$T/log/calls"
}

@test "nas-user-restrict:驗證碼格式不對時停止,不連線" {
    run_s $'\n'"$PW"$'\n12;3\n' --nas admin.nas.example wifi-only
    [ "$status" -ne 0 ]
    no grep -q '^ssh' "$T/log/calls"
}

@test "nas-user-restrict:登入失敗時停止,不改權限" {
    run_s $'\nwrong\n\n' --nas admin.nas.example wifi-only
    [ "$status" -ne 0 ]
    [[ "$output" == *"登入"* ]]
    no grep -q '^qcli_users' "$T/log/calls"
}

@test "nas-user-restrict:讀回仍有權限是 1 時回傳失敗,仍然登出" {
    echo WFM > "$N/keep"
    run_s $'\n'"$PW"$'\n\n' --nas admin.nas.example wifi-only
    [ "$status" -ne 0 ]
    [[ "$output" == *"WFM"* ]]
    grep -q '^qcli_admin -o logoutsid=sid123' "$T/log/calls"
}

@test "nas-user-restrict:讀回是空的時回傳失敗,仍然登出" {
    echo empty > "$N/kfmt"
    run_s $'\n'"$PW"$'\n\n' --nas admin.nas.example wifi-only
    [ "$status" -ne 0 ]
    grep -q '^qcli_admin -o logoutsid=sid123' "$T/log/calls"
}

@test "nas-user-restrict:qcli_users -K 失敗時回傳失敗,仍然登出" {
    : > "$N/failK"
    run_s $'\n'"$PW"$'\n\n' --nas admin.nas.example wifi-only
    [ "$status" -ne 0 ]
    grep -q '^qcli_admin -o logoutsid=sid123' "$T/log/calls"
}

@test "nas-user-restrict:讀回是表格格式也能判斷" {
    echo table > "$N/kfmt"
    run_s $'\n'"$PW"$'\n\n' --nas admin.nas.example wifi-only
    [ "$status" -eq 0 ]
}

@test "nas-user-restrict:讀回表格有使用者欄位也能判斷,仍要求 11 項都讀到" {
    echo utable > "$N/kfmt"
    run_s $'\n'"$PW"$'\n\n' --nas admin.nas.example wifi-only
    [ "$status" -eq 0 ]
    echo WFM > "$N/keep"; sed -i 's/^WFM=.*/WFM=1/' "$N/priv"
    run_s $'\n'"$PW"$'\n\n' --nas admin.nas.example wifi-only
    [ "$status" -ne 0 ]
    [[ "$output" == *"WFM=1"* ]]
}

@test "nas-user-restrict:登入服務回應不是預期格式時說明,不說成密碼錯誤" {
    : > "$N/html"
    run_s $'\n'"$PW"$'\n\n' --nas admin.nas.example wifi-only
    [ "$status" -ne 0 ]
    [[ "$output" == *"不是預期"* ]]
    [[ "$output" != *"密碼錯誤"* ]]
    no grep -q '^qcli_users' "$T/log/calls"
}

@test "nas-user-restrict:可以重複執行" {
    run_s $'\n'"$PW"$'\n\n' --nas admin.nas.example wifi-only
    [ "$status" -eq 0 ]
    run_s $'\n'"$PW"$'\n\n' --nas admin.nas.example wifi-only
    [ "$status" -eq 0 ]
}

@test "nas-user-restrict:--remove-home 列出內容,回答 y 才用同一組密碼 sudo -S 刪除" {
    mkdir -p /share/homes/wifi-only/.Qsync; echo x > /share/homes/wifi-only/note.txt
    run_s $'\n'"$PW"$'\n\ny\n' --nas admin.nas.example --remove-home wifi-only
    [ "$status" -eq 0 ]
    [[ "$output" == *"note.txt"* ]]
    [[ "$output" == *"確定刪除? [y/N]"* ]]
    [ ! -e /share/homes/wifi-only ]
    [ -d /share/homes ]
    [ "$(sort -u "$N/sudo-pw")" = "$PW" ]
    grep -q '^sudo -S' "$T/log/calls"
    no grep -q '^sudo .*-n' "$T/log/calls"
    no grep -qF "$PW" "$T/log/calls"
    grep -q '^qcli_admin -o logoutsid=sid123' "$T/log/calls"
}

@test "nas-user-restrict:--remove-home 回答 N 時不刪除" {
    mkdir -p /share/homes/wifi-only; echo x > /share/homes/wifi-only/note.txt
    run_s $'\n'"$PW"$'\n\nn\n' --nas admin.nas.example --remove-home wifi-only
    [ "$status" -eq 0 ]
    [ -f /share/homes/wifi-only/note.txt ]
    no grep -q '^sudo .*rm' "$T/log/calls"
}

@test "nas-user-restrict:--remove-home 沒有家目錄時說明並成功" {
    run_s $'\n'"$PW"$'\n\n' --nas admin.nas.example --remove-home wifi-only
    [ "$status" -eq 0 ]
    [[ "$output" == *"沒有家目錄"* ]]
    no grep -q '^sudo .*rm' "$T/log/calls"
}

@test "nas-user-restrict:--remove-home 時 ssh 帳號和輸入的帳號不同就在登入前停止" {
    mkdir -p /share/homes/wifi-only
    printf 'other\n' > "$N/whoami"
    run_s $'\n'"$PW"$'\n\ny\n' --nas admin.nas.example --remove-home wifi-only
    [ "$status" -ne 0 ]
    [ -d /share/homes/wifi-only ]
    [ ! -e "$N/logins" ]
    no grep -q '^sudo' "$T/log/calls"
}

@test "nas-user-restrict:--remove-home 家目錄是連結時停止,不刪連結指向的地方" {
    mkdir -p /share/elsewhere; echo x > /share/elsewhere/keep
    ln -s /share/elsewhere /share/homes/wifi-only
    run_s $'\n'"$PW"$'\n\ny\n' --nas admin.nas.example --remove-home wifi-only
    [ "$status" -ne 0 ]
    [ -f /share/elsewhere/keep ]
    [ -L /share/homes/wifi-only ]
}

@test "nas-user-restrict:沒用 --remove-home 時不碰家目錄" {
    mkdir -p /share/homes/wifi-only
    run_s $'\n'"$PW"$'\n\ny\n' --nas admin.nas.example wifi-only
    [ "$status" -eq 0 ]
    [ -d /share/homes/wifi-only ]
    no grep -q '^sudo' "$T/log/calls"
}
