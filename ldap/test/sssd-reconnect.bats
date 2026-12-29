#!/usr/bin/env bats

load helper

PW='s3cret pw!'

setup() {
    common_setup
    S="$T/state"; mkdir -p "$S"
    export S
    mkstub ssh <<'EOF'
opts=()
while [ $# -gt 0 ]; do
    case "$1" in
        -o|-i|-l|-p) opts+=("$1" "$2"); shift 2 ;;
        --) shift; break ;;
        -*) opts+=("$1"); shift ;;
        *) break ;;
    esac
done
target="$1"; shift
printf 'ssh %s\n' "$target $*" >> "$T/log/argv"
export HOST="${target#*@}"
[ -e "$S/$HOST.down" ] && { echo "ssh: connect to host $HOST: No route to host" >&2; exit 255; }
exec bash -c "$*"
EOF
    mkstub sudo <<'EOF'
echo "$HOST sudo" >> "$T/log/calls"
printf 'sudo %s\n' "$*" >> "$T/log/argv"
while [ $# -gt 0 ]; do
    case "$1" in
        -p|-u) shift 2 ;;
        -*) shift ;;
        *) break ;;
    esac
done
if [ ! -e "$S/$HOST.nopasswd" ]; then
    IFS= read -r got || got=""
    [ "$got" = "$(cat "$T/pw")" ] || { echo "sudo: 1 incorrect password attempt" >&2; exit 1; }
fi
exec "$@"
EOF
    mkstub sssctl <<'EOF'
echo "$HOST sssctl $*" >> "$T/log/calls"
case "$1" in
    domain-list)
        if [ -e "$S/$HOST.domains" ]; then cat "$S/$HOST.domains"; else echo example.test; fi ;;
    domain-status)
        d="${*: -1}"
        f="$S/$HOST.$d"; [ -e "$f" ] || f="$S/$HOST"
        echo "Online status: $(cat "$f")" ;;
esac
EOF
    mkstub systemctl <<'EOF'
echo "$HOST systemctl $*" >> "$T/log/calls"
case "$1" in
    is-active) if [ -e "$S/$HOST.inactive" ]; then echo inactive; exit 3; else echo active; fi ;;
    restart)
        if [ -e "$S/$HOST.fixable" ]; then
            echo Online > "$S/$HOST"
            for f in "$S/$HOST".*.dom; do [ -e "$f" ] && echo Online > "${f%.dom}"; done
        fi
        exit 0 ;;
esac
EOF
    mkstub sss_cache <<'EOF'
echo "$HOST sss_cache $*" >> "$T/log/calls"
exit "$(cat "$S/$HOST.sss_cache_rc" 2>/dev/null || echo 0)"
EOF
    mkstub getent <<'EOF'
echo "$HOST getent $*" >> "$T/log/calls"
[ -e "$S/$HOST.nouser" ] && exit 2
[ "$(cat "$S/$HOST")" = Online ] || [ -e "$S/$HOST.cached" ] || exit 2
echo "alice:*:2001:2001::/home/alice:/bin/bash"
EOF
    mkstub sleep <<'EOF'
exit 0
EOF
    printf '%s' "$PW" > "$T/pw"
}
teardown() { common_teardown; }

mkstub() { { echo '#!/bin/bash'; cat; } > "$T/bin/$1"; chmod +x "$T/bin/$1"; }
host() { echo "$2" > "$S/$1"; }
reconnect() { printf '%s\n' "$PW" | bash /repo/ldap/sssd-reconnect.sh --password-stdin --user alice --wait 3 "$@"; }
row() { grep -E "^\| $1 \|" <<< "$output"; }
nocall() { if grep -qF -- "$1" "$T/log/calls" 2>/dev/null; then echo "不該呼叫:$1"; return 1; fi; }
hcalls() { grep -E "^$1 " "$T/log/calls" 2>/dev/null || true; }

@test "sssd-reconnect:--help 是中文說明" {
    run bash /repo/ldap/sssd-reconnect.sh --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"用法"* ]]
    [[ "$output" == *"--dry-run"* ]]
    [[ "$output" == *"--inventory"* ]]
}

@test "sssd-reconnect:沒給主機或 --user 就停止" {
    run bash -c "printf 'x\n' | bash /repo/ldap/sssd-reconnect.sh --password-stdin --user alice"
    [ "$status" -eq 1 ]
    [[ "$output" == *"主機"* ]]
    run bash -c "printf 'x\n' | bash /repo/ldap/sssd-reconnect.sh --password-stdin h1"
    [ "$status" -eq 1 ]
    [[ "$output" == *"--user"* ]]
}

@test "sssd-reconnect:不合規則的主機名稱就停止" {
    run reconnect 'bad;host'
    [ "$status" -eq 1 ]
    [ ! -e "$T/log/argv" ]
}

@test "sssd-reconnect:沒有終端機也沒有 --password-stdin 就停止,不連線" {
    run bash -c "bash /repo/ldap/sssd-reconnect.sh --user alice h1 </dev/null"
    [ "$status" -eq 1 ]
    [[ "$output" == *"--password-stdin"* ]]
    [ ! -e "$T/log/argv" ]
}

@test "sssd-reconnect:Online 的主機不清快取、不重啟" {
    host h1 Online
    run reconnect h1
    echo "$output"
    [ "$status" -eq 0 ]
    nocall 'h1 sss_cache'
    nocall 'h1 systemctl restart'
    [[ "$(row h1)" == *"Online"*"不用"*"OK"* ]]
}

@test "sssd-reconnect:Offline 的主機清快取、重啟後變 Online" {
    host h1 Offline; touch "$S/h1.fixable"
    run reconnect h1
    echo "$output"
    [ "$status" -eq 0 ]
    hcalls h1 | grep -qx 'h1 sss_cache -E'
    hcalls h1 | grep -qx 'h1 systemctl restart sssd'
    [ "$(hcalls h1 | grep -n sss_cache | cut -d: -f1)" -lt "$(hcalls h1 | grep -n 'systemctl restart' | cut -d: -f1)" ]
    [[ "$(row h1)" == *"Offline"*"已重連"*"Online"*"OK"* ]]
}

@test "sssd-reconnect:重啟後還是 Offline 算失敗" {
    host h1 Offline
    run reconnect h1
    echo "$output"
    [ "$status" -eq 2 ]
    hcalls h1 | grep -q 'systemctl restart sssd'
    [[ "$(row h1)" == *"失敗"* ]]
}

@test "sssd-reconnect:sss_cache 失敗也會重啟 sssd" {
    host h1 Offline; touch "$S/h1.fixable"; echo 1 > "$S/h1.sss_cache_rc"
    run reconnect h1
    echo "$output"
    hcalls h1 | grep -q 'systemctl restart sssd'
    [ "$status" -eq 0 ]
}

@test "sssd-reconnect:--dry-run 只檢查,不清快取、不重啟" {
    host h1 Offline; touch "$S/h1.fixable" "$S/h1.cached"
    host h2 Online
    run reconnect --dry-run h1 h2
    echo "$output"
    [ "$status" -eq 2 ]
    nocall 'sss_cache'
    nocall 'systemctl restart'
    hcalls h1 | grep -q 'sssctl domain-status'
    [[ "$(row h1)" == *"Offline"*"會重連"* ]]
    [[ "$(row h2)" == *"Online"*"OK"* ]]
}

@test "sssd-reconnect:驗證用 getent -s sss 查指定帳號" {
    host h1 Online
    run reconnect h1
    hcalls h1 | grep -qx 'h1 getent -s sss passwd alice'
}

@test "sssd-reconnect:Online 但查不到帳號算失敗" {
    host h1 Online; touch "$S/h1.nouser"
    run reconnect h1
    echo "$output"
    [ "$status" -eq 2 ]
    [[ "$(row h1)" == *"查不到"*"失敗"* ]]
}

@test "sssd-reconnect:一台連不上,其他台照跑,每台一列" {
    host h1 Online; touch "$S/h1.down"
    host h2 Offline; touch "$S/h2.fixable"
    run reconnect h1 h2
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$(row h1)" == *"連不上"* ]]
    [[ "$(row h2)" == *"已重連"*"OK"* ]]
}

@test "sssd-reconnect:sudo 密碼錯誤算 sudo 失敗,不動作" {
    host h1 Offline; touch "$S/h1.fixable"
    printf '%s' 'other' > "$T/pw"
    run reconnect h1
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$(row h1)" == *"sudo 失敗"* ]]
    nocall 'sss_cache'
}

@test "sssd-reconnect:sudo 密碼只走標準輸入,不出現在參數與輸出" {
    host h1 Offline; touch "$S/h1.fixable"
    host h2 Online; touch "$S/h2.nopasswd"
    run reconnect h1 h2
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(grep -cF -- "$PW" "$T/log/argv")" -eq 0 ]
    [[ "$output" != *"$PW"* ]]
    grep -q 'sudo -S' "$T/log/argv"
}

@test "sssd-reconnect:sssd 沒在執行不動作,另外列出" {
    host h1 Offline; touch "$S/h1.inactive"
    run reconnect h1
    echo "$output"
    [ "$status" -eq 2 ]
    nocall 'h1 sssctl'
    nocall 'h1 systemctl restart'
    [[ "$(row h1)" == *"sssd 沒在執行"* ]]
}

@test "sssd-reconnect:多個網域有一個 Offline 就重連,implicit_files 不算" {
    printf '%s\n' implicit_files a.test b.test > "$S/h1.domains"
    host h1 Offline
    echo Online > "$S/h1.a.test"
    echo Offline > "$S/h1.b.test"; touch "$S/h1.b.test.dom" "$S/h1.fixable"
    run reconnect h1
    echo "$output"
    [ "$status" -eq 0 ]
    nocall 'h1 sssctl domain-status -o implicit_files'
    hcalls h1 | grep -q 'systemctl restart sssd'
}

@test "sssd-reconnect:--inventory 讀清單,跳過註解與空行,和參數合併" {
    host h1 Online; host h2 Online; host h3 Online
    printf '# 註解\nh1\n\n  h2  \n' > "$T/inv"
    run reconnect --inventory "$T/inv" h3
    echo "$output"
    [ "$status" -eq 0 ]
    row h1; row h2; row h3
    [ "$(grep -c '^| h' <<< "$output")" -eq 3 ]
}

@test "sssd-reconnect:主機重複就停止" {
    run reconnect --hosts h1,h2 h1
    [ "$status" -eq 1 ]
    [[ "$output" == *"重複"* ]]
}
