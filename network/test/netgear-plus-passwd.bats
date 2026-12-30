#!/usr/bin/env bats

SCRIPT="$BATS_TEST_DIRNAME/../netgear-plus-passwd.sh"
OLD='password'
NEW='Dummy9Pass'

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"
    mkdir -p "$T/bin" "$T/sw"
    cp "$BATS_TEST_DIRNAME/fake-curl.py" "$T/bin/curl"
    chmod +x "$T/bin/curl"
    export PATH="$T/bin:$PATH" FAKE_SW="$T/sw" FAKE_FIX="$BATS_TEST_DIRNAME/fixtures"
    printf '%s' "$OLD" > "$T/sw/pw"
    pwfile old "$OLD"
    pwfile new "$NEW"
}

teardown() { rm -rf "$T"; }

pwfile() { printf '%s' "$2" > "$T/$1"; chmod 600 "$T/$1"; }
sw() { cat "$T/sw/$1" 2>/dev/null || true; }
count() { sw "$1" | grep -c . || true; }
change() { bash "$SCRIPT" change --host switch --old-pw-file "$T/old" --new-pw-file "$T/new" "$@"; }

@test "--help 用中文說明用法與密碼規則" {
    run bash "$SCRIPT" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"用法"* ]]
    [[ "$output" == *"8"*"20"* ]]
    [[ "$output" == *"RESET"* ]]
}

@test "沒給子指令時結束碼 2" {
    run bash "$SCRIPT"
    [ "$status" -eq 2 ]
}

@test "沒給 --host 時結束碼 2" {
    run bash "$SCRIPT" change --old-pw-file "$T/old" --new-pw-file "$T/new"
    [ "$status" -eq 2 ]
    [ "$(count argv)" -eq 0 ]
}

@test "--host 以 - 開頭或含奇怪字元時結束碼 2" {
    run bash "$SCRIPT" change --host -x --old-pw-file "$T/old" --new-pw-file "$T/new"
    [ "$status" -eq 2 ]
    run bash "$SCRIPT" change --host 'a/b' --old-pw-file "$T/old" --new-pw-file "$T/new"
    [ "$status" -eq 2 ]
    [ "$(count argv)" -eq 0 ]
}

@test "不認得的參數時結束碼 2" {
    run change --bogus
    [ "$status" -eq 2 ]
}

@test "新密碼不合交換器規則時結束碼 2,且完全不連線" {
    for bad in 'short1A' 'alllower123' 'ALLUPPER123' 'NoDigitsHere' 'Has-Dash123' 'Has Space1A' 'TooLong1234567890abcd'; do
        pwfile new "$bad"
        run change
        [ "$status" -eq 2 ]
        [[ "$output" == *"規則"* ]]
    done
    [ "$(count argv)" -eq 0 ]
}

@test "密碼檔權限不是 600 或 400 時結束碼 2" {
    chmod 644 "$T/new"
    run change
    [ "$status" -eq 2 ]
    [[ "$output" == *"600"* ]]
    [ "$(count argv)" -eq 0 ]
}

@test "讀不到密碼檔時結束碼 2" {
    run bash "$SCRIPT" change --host switch --old-pw-file "$T/nope" --new-pw-file "$T/new"
    [ "$status" -eq 2 ]
}

@test "新舊密碼一樣時結束碼 2" {
    pwfile old "$NEW"
    run change
    [ "$status" -eq 2 ]
    [ "$(count argv)" -eq 0 ]
}

@test "改密碼成功：交換器存的是新密碼，用新密碼驗證後登出" {
    run change
    [ "$status" -eq 0 ]
    [ "$(sw pw)" = "$NEW" ]
    [ "$(count logins)" -eq 2 ]
    [ -z "$(sw sid)" ]
    [ "$(sw requests | tail -n1)" = "POST /logout.cgi" ]
    [[ "$output" == *"新密碼登入成功"* ]]
}

@test "實機登入成功回的是轉到 index.cgi 的頁面:先讀 index.cgi 再讀 dashboard" {
    run bash "$SCRIPT" check --host switch --pw-file "$T/old"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(count logins)" -eq 1 ]
    sw requests | grep -A1 -x 'POST /login.cgi' | tail -n1 | grep -qx 'GET /index.cgi'
    [[ "$output" == *"埠 2"* ]]
    [ "$(sw requests | tail -n1)" = "POST /logout.cgi" ]
}

@test "還是原廠密碼時(強制改密碼狀態)用 changeDefPwdCk.cgi 的 hash 改密碼" {
    touch "$T/sw/default_pw"
    run change
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(sw pw)" = "$NEW" ]
    sw changes | grep -q '^hash=fedcba9876543210&'
    [ "$(count logins)" -eq 2 ]
}

@test "改密碼送出的是 base64 再 URL 編碼的新舊密碼與頁面的 hash" {
    printf '%s' '~~~???x' > "$T/sw/pw"
    pwfile old '~~~???x'
    run change
    [ "$status" -eq 0 ]
    [ "$(sw pw)" = "$NEW" ]
    n="$(printf '%s' "$NEW" | base64 -w0 | sed 's/+/%2B/g; s#/#%2F#g; s/=/%3D/g')"
    [ "$(sw changes)" = "hash=0123abcd4567ef89&oldPasswd=fn5%2BPz8%2FeA%3D%3D&newPasswd=$n" ]
}

@test "每次登入都重新拿 rand" {
    run change
    [ "$status" -eq 0 ]
    [ "$(sw requests | grep -c '^GET /login.cgi$')" -eq 2 ]
}

@test "密碼、雜湊、base64 都不出現在 curl 的參數裡" {
    OLD='Factory7x'
    printf '%s' "$OLD" > "$T/sw/pw"
    pwfile old "$OLD"
    run change
    [ "$status" -eq 0 ]
    a="$(sw argv)"
    [[ "$a" != *"$OLD"* ]]
    [[ "$a" != *"$NEW"* ]]
    [[ "$a" != *"$(printf '%s' "$NEW" | base64 -w0)"* ]]
    [[ "$a" != *"password="* ]]
    [[ "$a" != *"Passwd="* ]]
}

@test "舊密碼錯誤時結束碼 3,不送改密碼" {
    printf '%s' 'Other1pw' > "$T/sw/pw"
    run change
    [ "$status" -eq 3 ]
    [[ "$output" == *"Invalid Password"* ]]
    [ "$(count changes)" -eq 0 ]
    [ "$(count logins)" -eq 1 ]
}

@test "交換器暫時鎖住登入時結束碼 4 並顯示交換器的訊息，不重試" {
    touch "$T/sw/locked"
    run change
    [ "$status" -eq 4 ]
    [[ "$output" == *"temporarily locked"* ]]
    [ "$(count logins)" -eq 1 ]
}

@test "舊密碼被交換器判定不對(INCORRECT)時結束碼 1,沒改，有登出" {
    echo INCORRECT > "$T/sw/change_resp"
    run change
    [ "$status" -eq 1 ]
    [ "$(sw pw)" = "$OLD" ]
    [ "$(count logins)" -eq 1 ]
    [ "$(sw requests | tail -n1)" = "POST /logout.cgi" ]
}

@test "改密碼回應不是 SUCCESS 時結束碼 1,說明狀態不明，不重試、不再登入" {
    printf 'Error' > "$T/sw/change_resp"
    run change
    [ "$status" -eq 1 ]
    [[ "$output" == *"不明"* ]]
    [ "$(count changes)" -eq 1 ]
    [ "$(count logins)" -eq 1 ]
}

@test "改密碼頁沒有 hash 時改用 dashboard 的 hash" {
    touch "$T/sw/cp_nohash"
    run change
    [ "$status" -eq 0 ]
    [ "$(sw pw)" = "$NEW" ]
    [[ "$(sw changes)" == "hash=0123abcd4567ef89&"* ]]
}

@test "回報 SUCCESS 但新密碼登不進去時結束碼 1,提醒密碼應已改、不要重跑" {
    touch "$T/sw/keep_old"
    run change
    [ "$status" -eq 1 ]
    [[ "$output" == *"不要用舊密碼重跑 change"* ]]
    [ "$(count logins)" -eq 2 ]
}

@test "改完列出各埠連線速度" {
    printf '1 No Speed\n2 1000M full\n8 100M half\n' > "$T/sw/ports"
    run change
    [ "$status" -eq 0 ]
    [[ "$output" == *"埠 1:No Speed"* ]]
    [[ "$output" == *"埠 2:1000M full"* ]]
    [[ "$output" == *"埠 8:100M half"* ]]
}

@test "連不到交換器時結束碼 1" {
    touch "$T/sw/down"
    run change
    [ "$status" -eq 1 ]
    [[ "$output" == *"連不到"* ]]
}

@test "登入頁沒有 rand 時結束碼 1,不送密碼" {
    printf '#!/bin/bash\necho "$*" >> "%s/sw/argv"\ncat > /dev/null\nprintf "<html>hello</html>"\n' "$T" > "$T/bin/curl"
    run change
    [ "$status" -eq 1 ]
    [[ "$output" == *"rand"* ]]
    [ "$(count argv)" -eq 1 ]
}

@test "沒給密碼檔時從終端機讀，新密碼要輸入兩次" {
    printf '%s\n%s\n%s\n' "$OLD" "$NEW" "$NEW" > "$T/tty"
    NETGEAR_TTY="$T/tty" run bash "$SCRIPT" change --host switch
    [ "$status" -eq 0 ]
    [ "$(sw pw)" = "$NEW" ]
}

@test "終端機輸入兩次新密碼不同時結束碼 2,不連線" {
    printf '%s\n%s\n%s\n' "$OLD" "$NEW" "Other9Pass" > "$T/tty"
    NETGEAR_TTY="$T/tty" run bash "$SCRIPT" change --host switch
    [ "$status" -eq 2 ]
    [ "$(count argv)" -eq 0 ]
}

@test "密碼檔結尾的換行不算密碼" {
    printf '%s\n' "$NEW" > "$T/new"
    run change
    [ "$status" -eq 0 ]
    [ "$(sw pw)" = "$NEW" ]
}

@test "check:用密碼登入、列出各埠、登出" {
    run bash "$SCRIPT" check --host switch --pw-file "$T/old"
    [ "$status" -eq 0 ]
    [[ "$output" == *"埠 2:1000M full"* ]]
    [ "$(count changes)" -eq 0 ]
    [ -z "$(sw sid)" ]
    [ "$(sw requests | tail -n1)" = "POST /logout.cgi" ]
}

@test "check:密碼錯誤時結束碼 3,只試一次" {
    run bash "$SCRIPT" check --host switch --pw-file "$T/new"
    [ "$status" -eq 3 ]
    [ "$(count logins)" -eq 1 ]
}

@test "curl 第一個參數是 -q(不讀 .curlrc),而且不走 proxy" {
    run change
    [ "$status" -eq 0 ]
    while IFS= read -r line; do
        [[ "$line" == "-q "* ]]
        [[ "$line" == *"--noproxy *"* ]]
    done < "$T/sw/argv"
}

@test "md5sum 失敗時不送登入" {
    printf '#!/bin/bash\nexit 1\n' > "$T/bin/md5sum"; chmod +x "$T/bin/md5sum"
    run change
    [ "$status" -ne 0 ]
    [ "$(count logins)" -eq 0 ]
}

@test "base64 失敗時不送改密碼" {
    printf '#!/bin/bash\nexit 1\n' > "$T/bin/base64"; chmod +x "$T/bin/base64"
    run change
    [ "$status" -ne 0 ]
    [ "$(count changes)" -eq 0 ]
}

@test "回報 SUCCESS 但沒套用、舊 session 還有效時，不能誤報成功" {
    touch "$T/sw/keep_old" "$T/sw/sticky_sid"
    run change
    [ "$status" -eq 1 ]
    [[ "$output" != *"新密碼登入成功"* ]]
}

@test "改密碼送出後回應中斷時結束碼 1,狀態不明，不重送、不再登入" {
    touch "$T/sw/lost_change"
    run change
    [ "$status" -eq 1 ]
    [[ "$output" == *"不明"* ]]
    [ "$(count changes)" -eq 1 ]
    [ "$(count logins)" -eq 1 ]
}

@test "交換器回應反射送出的資料時，輸出不含密碼或 base64" {
    touch "$T/sw/reflect"
    run change
    [ "$status" -eq 1 ]
    [[ "$output" != *"$(printf '%s' "$NEW" | base64 -w0)"* ]]
    [[ "$output" != *"$(printf '%s' "$OLD" | base64 -w0)"* ]]
    [[ "$output" != *"$NEW"* ]]
}

@test "dashboard 回 HTTP 錯誤時結束碼 1,不是密碼錯誤" {
    touch "$T/sw/fail_dashboard.cgi"
    run change
    [ "$status" -eq 1 ]
}

@test "SUCCESS 中間夾換行不算成功" {
    printf 'SUC\nCESS' > "$T/sw/success_text"
    run change
    [ "$status" -eq 1 ]
    [ "$(count logins)" -eq 1 ]
}

@test "改密碼頁的 hash 和 dashboard 不同時用改密碼頁的" {
    printf feedbeef0000 > "$T/sw/cp_hash"
    run change
    [ "$status" -eq 0 ]
    [[ "$(sw changes)" == "hash=feedbeef0000&"* ]]
}

@test "改密碼頁不是改密碼表單時(例如回到登入頁)不送改密碼" {
    touch "$T/sw/cp_login"
    run change
    [ "$status" -eq 1 ]
    [ "$(count changes)" -eq 0 ]
}

@test "CHECK HASH FAILED 時結束碼 1,不重試、不再登入" {
    echo 'CHECK HASH FAILED' > "$T/sw/change_resp"
    run change
    [ "$status" -eq 1 ]
    [ "$(count changes)" -eq 1 ]
    [ "$(count logins)" -eq 1 ]
}

@test "密碼檔含 NUL 或控制字元時結束碼 2,不連線" {
    printf 'Dummy9\0Pass' > "$T/new"
    run change
    [ "$status" -eq 2 ]
    printf 'Dummy9\tPass' > "$T/new"
    run change
    [ "$status" -eq 2 ]
    printf 'Dummy9Pass\nxx' > "$T/new"
    run change
    [ "$status" -eq 2 ]
    [ "$(count argv)" -eq 0 ]
}

@test "新密碼 8 與 20 字元、所有允許的符號都可以" {
    pwfile new 'Abcdef1!'
    run change
    [ "$status" -eq 0 ]
    printf '%s' 'Abcdef1!' > "$T/sw/pw"; pwfile old 'Abcdef1!'
    pwfile new 'Aa1!@#$%^&*()bcdefgh'
    run change
    [ "$status" -eq 0 ]
    [ "$(sw pw)" = 'Aa1!@#$%^&*()bcdefgh' ]
}

@test "權限 400 與 CRLF 結尾的密碼檔可以用" {
    printf '%s\r\n' "$NEW" > "$T/new"; chmod 400 "$T/new"
    run change
    [ "$status" -eq 0 ]
    [ "$(sw pw)" = "$NEW" ]
}

@test "change 給 --pw-file、check 給 --old-pw-file 時結束碼 2" {
    run bash "$SCRIPT" change --host switch --pw-file "$T/old"
    [ "$status" -eq 2 ]
    run bash "$SCRIPT" check --host switch --old-pw-file "$T/old"
    [ "$status" -eq 2 ]
    [ "$(count argv)" -eq 0 ]
}

@test "用 bash -x 執行也不會印出密碼" {
    run bash -x "$SCRIPT" change --host switch --old-pw-file "$T/old" --new-pw-file "$T/new"
    [ "$status" -eq 0 ]
    [[ "$output" != *"$NEW"* ]]
}

@test "登入人數已滿時結束碼 4" {
    echo "The maximum number of sessions has been reached. Wait a few minutes and then try again." > "$T/sw/login_err"
    run change
    [ "$status" -eq 4 ]
    [ "$(count logins)" -eq 1 ]
}

@test "登入後讀 dashboard 失敗時也會登出" {
    touch "$T/sw/fail_dashboard.cgi"
    run change
    [ "$status" -eq 1 ]
    [ "$(sw requests | tail -n1)" = "POST /logout.cgi" ]
    [ -z "$(sw sid)" ]
}

@test "SUCCESS 之後連不到交換器時，提醒密碼應已改、不要重跑" {
    touch "$T/sw/down_after_change"
    run change
    [ "$status" -eq 1 ]
    [[ "$output" == *"不要用舊密碼重跑 change"* ]]
    [ "$(sw pw)" = "$NEW" ]
}

@test "改密碼回應是登入頁時說明沒有改" {
    printf '<html><body>login</body></html>' > "$T/sw/change_resp"
    run change
    [ "$status" -eq 1 ]
    [[ "$output" == *"沒有改"* ]]
}
