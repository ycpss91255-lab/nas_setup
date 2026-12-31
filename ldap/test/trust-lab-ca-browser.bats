#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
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
