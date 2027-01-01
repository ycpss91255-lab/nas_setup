#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    unset LC_ALL LC_MESSAGES LANGUAGE; export LANG=zh_TW.UTF-8
    T="$(mktemp -d)"; export HOME="$T/home"; mkdir -p "$HOME" "$T/bin"
    export PATH="$T/bin:$PATH"
    openssl req -x509 -newkey rsa:2048 -nodes -keyout "$T/ca.key" -out "$T/ca.pem" -days 30 -subj "/O=Example/CN=Example Lab CA" 2>/dev/null
    chmod 755 "$T"; chmod 644 "$T/ca.key"
    CHROME="$HOME/.pki/nssdb"
    FF="$HOME/.mozilla/firefox/abc.default"
    FFSNAP="$HOME/snap/firefox/common/.mozilla/firefox/xyz.default"
}
teardown() { [ -f /.dockerenv ] || return 0; rm -rf "$T"; }

browsers() {
    printf '#!/bin/sh\n' > "$T/bin/google-chrome"; chmod +x "$T/bin/google-chrome"
    mkdir -p "$FF" "$FFSNAP" "$HOME/snap/chromium/current"
    certutil -d "sql:$FF" -N --empty-password
    certutil -d "sql:$FFSNAP" -N --empty-password
}
s() { chown -R nobody "$HOME"; setpriv --reuid nobody --clear-groups bash /repo/ldap/trust-lab-ca-browser.sh "$@" < /dev/null; }
flags() { certutil -d "sql:$1" -L -n "lab CA" >/dev/null && certutil -d "sql:$1" -L | grep '^lab CA ' | awk '{print $NF}'; }
count() { certutil -d "sql:$1" -L | grep -c '[CTcPpu],\|,,' || true; }

@test "trust-ca:Chrome、snap Chromium、Firefox 與 snap Firefox 都匯入並信任" {
    browsers
    run s --ca "$T/ca.pem" --yes
    echo "$output"
    [ "$status" -eq 0 ]
    for db in "$CHROME" "$HOME/snap/chromium/current/.pki/nssdb" "$FF" "$FFSNAP"; do
        [ "$(flags "$db")" = "C,," ]
    done
    run s --check
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$CHROME")" = 700 ]
}

@test "trust-ca:瀏覽器已用 ~/.local/share/pki 的憑證庫時匯入到那裡，不另建 ~/.pki" {
    browsers
    openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -out "$T/other.pem" -days 30 -subj "/CN=Other" 2>/dev/null
    for base in "$HOME" "$HOME/snap/chromium/current"; do
        mkdir -p "$base/.local/share/pki/nssdb"
        certutil -d "sql:$base/.local/share/pki/nssdb" -N --empty-password
        certutil -d "sql:$base/.local/share/pki/nssdb" -A -t "C,," -n "other CA" -i "$T/other.pem"
    done
    run s --ca "$T/ca.pem" --yes
    echo "$output"
    [ "$status" -eq 0 ]
    for base in "$HOME" "$HOME/snap/chromium/current"; do
        [ ! -e "$base/.pki" ]
        [ "$(flags "$base/.local/share/pki/nssdb")" = "C,," ]
    done
    s --check
    s --remove
    for base in "$HOME" "$HOME/snap/chromium/current"; do
        [ ! -e "$base/.pki" ]
        run flags "$base/.local/share/pki/nssdb"
        [ "$status" -ne 0 ]
        certutil -d "sql:$base/.local/share/pki/nssdb" -L -n "other CA" >/dev/null
    done
}

@test "trust-ca:~/.pki 與 ~/.local/share/pki 都有時用 ~/.pki，和瀏覽器一致" {
    browsers
    mkdir -p "$CHROME" "$HOME/.local/share/pki/nssdb"
    certutil -d "sql:$CHROME" -N --empty-password
    certutil -d "sql:$HOME/.local/share/pki/nssdb" -N --empty-password
    s --ca "$T/ca.pem" --yes
    [ "$(flags "$CHROME")" = "C,," ]
    [ "$(count "$HOME/.local/share/pki/nssdb")" -eq 0 ]
}

@test "trust-ca:終端機的 XDG_DATA_HOME 和瀏覽器不同時，仍用瀏覽器已有的憑證庫" {
    browsers
    mkdir -p "$HOME/.local/share/pki/nssdb"
    certutil -d "sql:$HOME/.local/share/pki/nssdb" -N --empty-password
    export XDG_DATA_HOME="$HOME/snap/code/1/.local/share"
    run s --ca "$T/ca.pem" --yes
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$HOME/.pki" ]
    [ "$(flags "$HOME/.local/share/pki/nssdb")" = "C,," ]
}

@test "trust-ca:自訂 XDG_DATA_HOME 底下已有憑證庫時匯入到那裡" {
    browsers
    export XDG_DATA_HOME="$HOME/data"
    mkdir -p "$XDG_DATA_HOME/pki/nssdb"
    certutil -d "sql:$XDG_DATA_HOME/pki/nssdb" -N --empty-password
    s --ca "$T/ca.pem" --yes
    [ ! -e "$HOME/.pki" ]
    [ "$(flags "$XDG_DATA_HOME/pki/nssdb")" = "C,," ]
}

@test "trust-ca:重跑不重複匯入" {
    browsers
    s --ca "$T/ca.pem" --yes
    run s --ca "$T/ca.pem" --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *已經有* ]]
    [[ "$output" != *已匯入* ]]
    [ "$(count "$CHROME")" -eq 1 ]
}

@test "trust-ca:手動用別的名稱匯入過但沒信任，只補信任" {
    browsers
    certutil -d "sql:$FF" -A -t ",," -n "My CA - Example" -i "$T/ca.pem"
    run s --ca "$T/ca.pem" --yes
    [ "$status" -eq 0 ]
    certutil -d "sql:$FF" -L | grep -qE '^My CA - Example +C,,'
    [ "$(count "$FF")" -eq 1 ]
}

@test "trust-ca:--remove 只移除 lab CA，別的憑證留著" {
    browsers
    openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -out "$T/other.pem" -days 30 -subj "/CN=Other" 2>/dev/null
    certutil -d "sql:$FF" -A -t "C,," -n "other CA" -i "$T/other.pem"
    s --ca "$T/ca.pem" --yes
    run s --remove
    [ "$status" -eq 0 ]
    run s --check
    [ "$status" -ne 0 ]
    certutil -d "sql:$FF" -L -n "other CA" >/dev/null
    run s --remove
    [ "$status" -eq 0 ]
}

@test "trust-ca:已有同名的另一張憑證時不覆蓋，結束碼不是 0" {
    browsers
    openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -out "$T/other.pem" -days 30 -subj "/CN=Other" 2>/dev/null
    certutil -d "sql:$FF" -A -t "C,," -n "lab CA" -i "$T/other.pem"
    run s --ca "$T/ca.pem" --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *--remove* ]]
    [ "$(count "$FF")" -eq 1 ]
}

@test "trust-ca:含私鑰、不是 CA、兩張憑證、過期都拒絕，什麼都不改" {
    browsers
    cat "$T/ca.pem" "$T/ca.key" > "$T/withkey.pem"
    cat "$T/ca.pem" "$T/ca.pem" > "$T/two.pem"
    openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -out "$T/leaf.pem" -days 30 -subj "/CN=leaf" -addext basicConstraints=critical,CA:FALSE 2>/dev/null
    openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -out "$T/old.pem" -days -1 -subj "/CN=old" 2>/dev/null || cp "$T/leaf.pem" "$T/old.pem"
    for f in withkey two leaf old; do
        run s --ca "$T/$f.pem" --yes
        [ "$status" -ne 0 ]
    done
    run s --ca "$T/withkey.pem" --yes
    [[ "$output" == *私鑰* ]]
    [ ! -e "$CHROME" ]
}

@test "trust-ca:沒有終端機又沒加 --yes 時不匯入" {
    browsers
    run s --ca "$T/ca.pem"
    [ "$status" -ne 0 ]
    [ ! -e "$CHROME" ]
}

@test "trust-ca:沒有 certutil 時先問才安裝，沒同意不執行 sudo" {
    browsers
    mkdir "$T/sys"; for c in bash openssl id mktemp rm grep cut sed readlink cat apt-get chmod touch; do ln -s "$(command -v $c)" "$T/sys/$c"; done
    printf '#!/bin/sh\ntouch %s/sudo-called\n' "$HOME" > "$T/sys/sudo"; chmod +x "$T/sys/sudo"
    chown -R nobody "$HOME"
    run setpriv --reuid nobody --clear-groups env PATH="$T/bin:$T/sys" bash /repo/ldap/trust-lab-ca-browser.sh --remove < /dev/null
    [ "$status" -ne 0 ]
    [ ! -e "$HOME/sudo-called" ]
    run setpriv --reuid nobody --clear-groups env PATH="$T/bin:$T/sys" bash /repo/ldap/trust-lab-ca-browser.sh --remove --yes < /dev/null
    [ -e "$HOME/sudo-called" ]
}

@test "trust-ca:沒有瀏覽器、用 root 執行、--help" {
    run s --ca "$T/ca.pem" --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *找不到* ]]
    run bash /repo/ldap/trust-lab-ca-browser.sh --ca "$T/ca.pem" --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *root* ]]
    run s --help
    [ "$status" -eq 0 ]
    [[ "$output" == *用法* ]]
}

same_subject() { openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -out "$T/old.pem" -days 30 -subj "/O=Example/CN=Example Lab CA" 2>/dev/null; }

@test "trust-ca:瀏覽器裡有同主體的舊 CA 時停下，不改任何信任" {
    browsers; same_subject
    for name in "old CA" "lab CA"; do
        certutil -d "sql:$FF" -A -t ",," -n "$name" -i "$T/old.pem"
        for i in 1 2; do
            run s --ca "$T/ca.pem" --yes
            echo "$output"
            [ "$status" -ne 0 ]
            [[ "$output" == *"$name"* ]]
            [ "$(count "$FF")" -eq 1 ]
            certutil -d "sql:$FF" -L | grep -qE "^$name +,,"
        done
        certutil -d "sql:$FF" -D -n "$name"
    done
}

@test "trust-ca:名稱只有部分相同的憑證不當成 lab CA" {
    browsers
    openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -out "$T/other.pem" -days 30 -subj "/CN=Other" 2>/dev/null
    certutil -d "sql:$FF" -A -t "C,," -n "old lab CA" -i "$T/other.pem"
    certutil -d "sql:$FF" -A -t ",," -n "lab CA" -i "$T/ca.pem"
    s --ca "$T/ca.pem" --yes
    certutil -d "sql:$FF" -M -t ",," -n "lab CA"
    run s --check
    [ "$status" -ne 0 ]
    [[ "$output" == *"沒有"*"Firefox(abc"* ]]
    run s --ca "$T/ca.pem" --yes
    [ "$status" -eq 0 ]
    [ "$(flags "$FF")" = "C,," ]
}

@test "trust-ca:補信任時保留原本的電子郵件信任" {
    browsers
    certutil -d "sql:$FF" -A -t ",C," -n "My CA" -i "$T/ca.pem"
    run s --ca "$T/ca.pem" --yes
    [ "$status" -eq 0 ]
    certutil -d "sql:$FF" -L | grep -qE '^My CA +C,C,'
}

@test "trust-ca:Firefox 有主密碼又沒有終端機時回報失敗，不留下沒信任的憑證" {
    browsers
    rm -f "$FF"/*; echo secret-123 > "$T/pw"
    certutil -d "sql:$FF" -N -f "$T/pw"
    run s --ca "$T/ca.pem" --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *主密碼* ]]
    [ "$(count "$FF")" -eq 0 ]
    [ "$(flags "$CHROME")" = "C,," ]
}

@test "trust-ca:沒有東西可移除時不說重新開啟瀏覽器" {
    browsers
    run s --remove
    [ "$status" -eq 0 ]
    [[ "$output" != *重新開啟* ]]
}

@test "trust-ca:憑證資料庫讀不到時回報失敗，不當成沒有" {
    browsers
    echo broken > "$FF/cert9.db"
    for a in "--remove" "--ca $T/ca.pem --yes"; do
        run s $a
        echo "$output"
        [ "$status" -ne 0 ]
        [[ "$output" == *失敗*"Firefox(abc"*讀不到* ]]
    done
}

@test "trust-ca:名稱含 | 的憑證只補那一張的信任" {
    browsers
    openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -out "$T/other.pem" -days 30 -subj "/CN=Other" 2>/dev/null
    certutil -d "sql:$FF" -A -t ",," -n "Team" -i "$T/other.pem"
    certutil -d "sql:$FF" -A -t ",," -n "Team|Root" -i "$T/ca.pem"
    run s --ca "$T/ca.pem" --yes
    [ "$status" -eq 0 ]
    certutil -d "sql:$FF" -L | grep -qE '^Team +,,'
    certutil -d "sql:$FF" -L | grep -qE '^Team\|Root +C,,'
}

@test "trust-ca:資料庫裡有沒名稱的憑證時照樣匯入" {
    browsers
    openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -out "$T/other.pem" -days 30 -subj "/CN=Other" 2>/dev/null
    certutil -d "sql:$FF" -A -t ",," -n "" -i "$T/other.pem"
    certutil -d "sql:$FF" -L | grep -q '^(NULL)'
    run s --ca "$T/ca.pem" --yes
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(flags "$FF")" = "C,," ]
}

@test "trust-ca:--check 遇到讀不到的憑證資料庫要說讀不到" {
    browsers
    echo broken > "$FF/cert9.db"
    run s --check
    [ "$status" -ne 0 ]
    [[ "$output" == *"Firefox(abc"*讀不到* ]]
}

no_zh() { local rc=0; LC_ALL=C.UTF-8 grep -P '[\x{3000}-\x{9fff}\x{ff00}-\x{ffef}]' <<< "$1" || rc=$?; [ "$rc" -eq 1 ]; }

@test "trust-ca:系統語言是 zh 開頭用中文，其他用英文，--lang 優先" {
    for l in zh_TW.UTF-8 zh_CN.UTF-8 zh_HK; do LANG=$l run s --help; [[ "$output" == *用法* ]]; done
    for l in en_US.UTF-8 C POSIX '' ja_JP.UTF-8; do LANG=$l run s --help; [ "$status" -eq 0 ]; [[ "$output" == *Usage* ]]; no_zh "$output"; done
    LANG=en_US.UTF-8 LANGUAGE=zh_TW:en run s --help; [[ "$output" == *用法* ]]
    LC_MESSAGES=C run s --help; [[ "$output" == *Usage* ]]
    run s --lang en --help; [[ "$output" == *Usage* ]]
    LANG=C run s --help --lang zh; [[ "$output" == *用法* ]]
    for a in '' fr; do run s --check --lang $a; [ "$status" -eq 2 ]; [[ "$output" == *--lang* ]]; done
}

@test "trust-ca:英文畫面沒有中文，匯入與移除的結果和中文相同" {
    export LANG=en_US.UTF-8
    run s --check; [ "$status" -ne 0 ]; no_zh "$output"
    browsers
    for a in "--ca $T/ca.pem" "--ca $T/none.pem --yes" "--check --remove" "--bad" "--ca"; do
        run s $a; [ "$status" -ne 0 ]; no_zh "$output"
    done
    for f in key two leaf; do
        case $f in key) cat "$T/ca.pem" "$T/ca.key" ;; two) cat "$T/ca.pem" "$T/ca.pem" ;; leaf) openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -days 30 -subj "/CN=leaf" -addext basicConstraints=critical,CA:FALSE 2>/dev/null ;; esac > "$T/$f.pem"
        run s --ca "$T/$f.pem" --yes; [ "$status" -ne 0 ]; no_zh "$output"
    done
    certutil -d "sql:$FF" -A -t ",," -n "My CA" -i "$T/ca.pem"
    run s --ca "$T/ca.pem" --yes
    [ "$status" -eq 0 ]; no_zh "$output"
    [[ "$output" == *Imported*"Restart the browser"* ]]
    for db in "$CHROME" "$FFSNAP"; do [ "$(flags "$db")" = "C,," ]; done
    run s --ca "$T/ca.pem" --yes; [ "$status" -eq 0 ]; no_zh "$output"; [[ "$output" == *Already* ]]
    run s --check; no_zh "$output"; [[ "$output" == *Trusted* ]]
    run s --remove; [ "$status" -eq 0 ]; no_zh "$output"; [[ "$output" == *Removed* ]]
    same_subject
    certutil -d "sql:$FFSNAP" -A -t ",," -n "old CA" -i "$T/old.pem"
    run s --ca "$T/ca.pem" --yes; [ "$status" -ne 0 ]; no_zh "$output"; [[ "$output" == *Failed*"old CA"* ]]
    echo broken > "$FF/cert9.db"
    for a in --check --remove; do run s $a; [ "$status" -ne 0 ]; no_zh "$output"; done
    run bash /repo/ldap/trust-lab-ca-browser.sh --check; [ "$status" -ne 0 ]; no_zh "$output"
}

@test "trust-ca:--ca 後面的值不當成 --lang" {
    browsers
    LANG=C run s --ca --lang --yes
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Cannot read --lang"* ]]
}
