#!/usr/bin/env bats

load helper

setup() {
    common_setup
    printf 'Secret-pw1\n' > "$T/pw"; chmod 600 "$T/pw"
    cat > "$T/bin/ssh" <<'S'
#!/bin/bash
args="$*"
printf '%s\n' "$args" >> "$T/log/ssh-args"
printf '%s %s\n' "$1" "$2" >> "$T/log/ssh-first"
case "$args" in
    -G*) echo "hostname 10.0.0.9"; exit 0 ;;
esac
cat > "$T/log/stdin"
if [[ "$args" == *ldapsearch* ]]; then
    cp "$T/log/stdin" "$T/log/lookup-stdin"
    [ -n "${LOOKUP_RC:-}" ] && exit "$LOOKUP_RC"
    for u in alice bob ghost; do
        [[ "$args" == *" $u"* ]] || continue
        case "$u" in
            alice) echo "alice 2001 1234" ;;
            bob)   echo "bob 2002 1234" ;;
            ghost) echo "ghost - -" ;;
        esac
    done
    exit 0
fi
if [[ "$args" == *docker* ]]; then
    cp "$T/log/stdin" "$T/log/create-stdin"
    if [[ "$args" == *" --remove "* ]]; then
        echo "removed alice"
        if [[ "$args" == *"--entry bob:"* ]]; then
            echo "absent bob"
            echo "kept carol:目錄非空"
            exit 1
        fi
        exit 0
    fi
    for e in $(grep -o -- '--entry [^ ]*' <<<"$args" | cut -d' ' -f2); do
        echo "created ${e%%:*}"
    done
    exit 0
fi
exit 9
S
    chmod +x "$T/bin/ssh"
}
teardown() { common_teardown; }
nogrep() { if grep -q "$@"; then return 1; fi; }

run_init() { bash /repo/ldap/init-nas-home.sh --nas nas1 --bind-user reader --bind-pw-file "$T/pw" "$@"; }

@test "init-nas-home:查到 uid 就在 NAS 用一次性容器建家目錄" {
    run run_init --user alice,bob
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q -- '--entry alice:2001:1234' "$T/log/ssh-args"
    grep -q -- '--entry bob:2002:1234' "$T/log/ssh-args"
    grep -q -- '--network none' "$T/log/ssh-args"
    grep -q -- '--rm' "$T/log/ssh-args"
    cmp -s "$T/log/create-stdin" /repo/ldap/nas-mkhome.py
    [[ "$output" == *"created alice"* ]]
    [[ "$output" == *"created bob"* ]]
}

@test "init-nas-home:不需要使用者密碼，查詢帳號密碼只走 stdin" {
    run run_init --user alice
    [ "$status" -eq 0 ]
    nogrep 'Secret-pw1' "$T/log/ssh-args"
    [ "$(cat "$T/log/lookup-stdin")" = "Secret-pw1" ]
    nogrep 'authLogin' "$T/log/ssh-args"
}

@test "init-nas-home:--user 缺查詢帳號時提示兩種指定方式且不連 NAS" {
    : > "$T/site.conf"
    run bash /repo/ldap/init-nas-home.sh --nas nas1 --bind-pw-file "$T/pw" --config "$T/site.conf" --user alice
    [ "$status" -ne 0 ]
    [[ "$output" == *--bind-user* && "$output" == *SCAN_USER* ]]
    [ ! -s "$T/log/ssh-args" ]
}

@test "init-nas-home:LDAP 找不到的帳號列為失敗，其他照做" {
    run run_init --user alice,ghost
    echo "$output"
    [ "$status" -eq 1 ]
    grep -q -- '--entry alice:2001:1234' "$T/log/ssh-args"
    nogrep -- '--entry ghost' "$T/log/ssh-args"
    [[ "$output" == *ghost* ]]
}

@test "init-nas-home:查詢失敗就不建" {
    LOOKUP_RC=3 run run_init --user alice
    [ "$status" -ne 0 ]
    nogrep docker "$T/log/ssh-args"
}

@test "init-nas-home:帳號名稱不正確就不連 NAS" {
    run run_init --user 'a;b'
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/ssh-args" ] || ! grep -q ldapsearch "$T/log/ssh-args"
}

@test "init-nas-home:查詢帳號與 NAS 可以從站點設定檔(--config)讀" {
    printf 'NAS=192.0.2.10\nNAS_SSH=nas-from-conf\nSCAN_USER=cfg-reader\nLDAP_DOMAIN=example.org\n' > "$T/site.conf"
    run bash /repo/ldap/init-nas-home.sh --config "$T/site.conf" --bind-pw-file "$T/pw" --user alice
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q 'cfg-reader' "$T/log/ssh-args"
    grep -q '^-T nas-from-conf$' "$T/log/ssh-first"
}

@test "init-nas-home:設定檔的值頭尾有空白時照去掉空白後讀" {
    printf 'NAS_SSH= nas-from-conf \nSCAN_USER= cfg-reader \r\n' > "$T/site.conf"
    run bash /repo/ldap/init-nas-home.sh --config "$T/site.conf" --bind-pw-file "$T/pw" --user alice
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q 'cfg-reader' "$T/log/ssh-args"
    grep -q '^-T nas-from-conf$' "$T/log/ssh-first"
}

@test "init-nas-home:命令列參數優先於設定檔" {
    printf 'NAS_SSH=nas-from-conf\nSCAN_USER=cfg-reader\n' > "$T/site.conf"
    run bash /repo/ldap/init-nas-home.sh --nas nas1 --bind-pw-file "$T/pw" --config "$T/site.conf" --bind-user cli-reader --user alice
    [ "$status" -eq 0 ]
    grep -q 'cli-reader' "$T/log/ssh-args"
    nogrep 'cfg-reader' "$T/log/ssh-args"
    grep -q '^-T nas1$' "$T/log/ssh-first"
}

@test "init-nas-home:設定檔不會被當成腳本執行" {
    printf 'SCAN_USER=$(touch %s/pwned)\nNAS=x;touch %s/pwned2\n' "$T" "$T" > "$T/site.conf"
    run bash /repo/ldap/init-nas-home.sh --config "$T/site.conf" --nas nas1 --bind-pw-file "$T/pw" --user alice
    [ "$status" -ne 0 ]
    [ ! -e "$T/pwned" ]
    [ ! -e "$T/pwned2" ]
}

@test "init-nas-home:--entry 直接給 uid/gid 時不查 LDAP、不要密碼(給 ldap-user.sh 用)" {
    : > "$T/site.conf"
    run bash /repo/ldap/init-nas-home.sh --config "$T/site.conf" --nas nas1 --entry alice:2001:1234 </dev/null
    echo "$output"
    [ "$status" -eq 0 ]
    nogrep ldapsearch "$T/log/ssh-args"
    grep -q -- '--entry alice:2001:1234' "$T/log/ssh-args"
    [[ "$output" == *"created alice"* ]]
}

@test "init-nas-home:--entry 格式不正確就不連 NAS" {
    run bash /repo/ldap/init-nas-home.sh --nas nas1 --entry 'alice:x:1234' </dev/null
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/ssh-args" ]
}

@test "init-nas-home:帳號比對用完整字串，不會把 1 對到 01" {
    cat > "$T/bin/ssh" <<'S'
#!/bin/bash
args="$*"
printf '%s\n' "$args" >> "$T/log/ssh-args"
cat > /dev/null
if [[ "$args" == *ldapsearch* ]]; then echo "01 777 8"; echo "1 888 8"; exit 0; fi
for e in $(grep -o -- '--entry [^ ]*' <<<"$args" | cut -d' ' -f2); do echo "created ${e%%:*}"; done
S
    chmod +x "$T/bin/ssh"
    run run_init --user 1
    [ "$status" -eq 0 ]
    grep -q -- '--entry 1:888:8' "$T/log/ssh-args"
    nogrep -- '--entry 1:777' "$T/log/ssh-args"
}

@test "init-nas-home:容器沒回報某個帳號就算失敗" {
    cat > "$T/bin/ssh" <<'S'
#!/bin/bash
cat > /dev/null
printf '%s\n' "$*" >> "$T/log/ssh-args"
exit 0
S
    chmod +x "$T/bin/ssh"
    run bash /repo/ldap/init-nas-home.sh --nas nas1 --entry alice:2001:1234 </dev/null
    echo "$output"
    [ "$status" -ne 0 ]
}

@test "init-nas-home:帳號名稱裡的點不會當成萬用字元" {
    cat > "$T/bin/ssh" <<'S'
#!/bin/bash
cat > /dev/null
echo "created axb"
S
    chmod +x "$T/bin/ssh"
    run bash /repo/ldap/init-nas-home.sh --nas nas1 --entry a.b:2001:1234 </dev/null
    [ "$status" -ne 0 ]
}

@test "init-nas-home:NAS 或映像以 - 開頭就拒絕" {
    run bash /repo/ldap/init-nas-home.sh --nas -V --entry alice:2001:1234 </dev/null
    [ "$status" -ne 0 ]
    run bash /repo/ldap/init-nas-home.sh --nas nas1 --image --help --entry alice:2001:1234 </dev/null
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/ssh-args" ]
}

@test "init-nas-home:ssh 一律加 -T" {
    run run_init --user alice
    [ "$status" -eq 0 ]
    [ -s "$T/log/ssh-first" ]
    nogrep -v -- '^-T ' "$T/log/ssh-first"
}

@test "init-nas-home:密碼檔其他人可讀就拒絕" {
    chmod 644 "$T/pw"
    run run_init --user alice
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/ssh-args" ]
}

@test "init-nas-home:帳號名稱不經 xargs 改寫" {
    run run_init --user 'a\b'
    [ "$status" -ne 0 ]
    run run_init --user ' alice '
    [ "$status" -eq 0 ]
}

@test "init-nas-home:同名不同 uid 的 --entry 拒絕" {
    run bash /repo/ldap/init-nas-home.sh --nas nas1 --entry alice:2001:1 --entry alice:2002:1 </dev/null
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/ssh-args" ]
}

@test "init-nas-home:設定檔的 NAS(服務位址)不拿來 ssh,沒有 NAS_SSH 也沒給 --nas 就停" {
    printf 'NAS=192.0.2.10\nSCAN_USER=cfg-reader\n' > "$T/site.conf"
    run bash /repo/ldap/init-nas-home.sh --config "$T/site.conf" --bind-pw-file "$T/pw" --user alice
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/ssh-args" ]
}

@test "init-nas-home:容器加 --pull=never,不會自動下載映像" {
    run run_init --user alice
    [ "$status" -eq 0 ]
    grep -q -- '--pull=never' "$T/log/ssh-args"
}

@test "init-nas-home:選項缺值時結束碼 2 並給中文訊息" {
    for o in --nas --user --entry --config --bind-user --bind-pw-file --image; do
        run bash /repo/ldap/init-nas-home.sh "$o"
        [ "$status" -eq 2 ]
        [[ "$output" == *"要給值"* ]]
    done
}

@test "init-nas-home:遠端查詢在中斷時也會刪密碼暫存檔" {
    run run_init --user alice
    grep -q 'trap .* INT TERM HUP' "$T/log/ssh-args"
}

@test "init-nas-home:remove 用 --entry 不查 LDAP" {
    run bash /repo/ldap/init-nas-home.sh remove --nas nas1 --entry alice:2001:1234 </dev/null
    [ "$status" -eq 0 ]
    nogrep ldapsearch "$T/log/ssh-args"
    grep -q -- '--entry alice:2001:1234' "$T/log/ssh-args"
    [[ "$output" == *"刪除    alice"* ]]
}

@test "init-nas-home:remove 查詢帳號並列出刪除、不存在和保留原因" {
    run bash /repo/ldap/init-nas-home.sh remove --nas nas1 --bind-user reader --bind-pw-file "$T/pw" --user alice,bob --entry carol:2003:1234
    [ "$status" -eq 1 ]
    grep -q -- '--entry bob:2002:1234' "$T/log/ssh-args"
    [[ "$output" == *"刪除    alice"* ]]
    [[ "$output" == *"不存在  bob"* ]]
    [[ "$output" == *"保留    carol:目錄非空"* ]]
    [[ "$output" != *"容器結束碼"* ]]
    [[ "$output" != *"NAS 沒有回報結果"* ]]
}
