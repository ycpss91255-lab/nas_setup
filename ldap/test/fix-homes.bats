#!/usr/bin/env bats

load helper

setup() {
    common_setup
    H="$T/homes"
    mkdir -p "$H"
    stub logger
}
teardown() {
    [ -n "${LPID:-}" ] && kill "$LPID" 2>/dev/null
    common_teardown
}

mkhome() {
    local name="$1" g="${2:----}" dg="${3:----}" gid="${4:-1234}"
    mkdir -p "$H/$name"
    chown 2001:"$gid" "$H/$name"
    setfacl -m "u::rwx,u:2001:rwx,g::$g,g:0:rwx,m::rwx,o::---" "$H/$name"
    setfacl -d -m "u::rwx,u:2001:rwx,g::$dg,g:0:rwx,m::rwx,o::---" "$H/$name"
}
acl() { getfacl -cpn "$H/$1" | grep -E "^$2:" ; }
fix() { bash /repo/ldap/fix-homes.sh --homes "$H" --gid 1234 "$@"; }

@test "fix-homes:group:: 是 rwx 的家目錄改成 ---" {
    mkhome alice rwx ---
    run fix
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(acl alice group:)" = "group::---" ]
    [ "$(acl alice default:group:)" = "default:group::---" ]
    [[ "$output" == *"fixed alice"* ]]
    [[ "$output" == *"1 changed"* ]]
}

@test "fix-homes:只有 default:group:: 不是 --- 也會修" {
    mkhome bob --- r-x
    run fix
    [ "$status" -eq 0 ]
    [ "$(acl bob default:group:)" = "default:group::---" ]
    [[ "$output" == *"fixed bob"* ]]
}

@test "fix-homes:沒有 default ACL 的家目錄補上 default:group::---" {
    mkdir "$H/carol"; chown 2001:1234 "$H/carol"; chmod 770 "$H/carol"
    run fix
    [ "$status" -eq 0 ]
    [ "$(acl carol group:)" = "group::---" ]
    [ "$(acl carol default:group:)" = "default:group::---" ]
}

@test "fix-homes:其他 ACL 項目不變" {
    mkhome alice rwx rwx
    run fix
    [ "$status" -eq 0 ]
    [ "$(acl alice user)" = "$(printf 'user::rwx\nuser:2001:rwx')" ]
    [ "$(acl alice 'group:0')" = "group:0:rwx" ]
    [ "$(acl alice mask)" = "mask::rwx" ]
    [ "$(acl alice other)" = "other::---" ]
    [ "$(acl alice default:user)" = "$(printf 'default:user::rwx\ndefault:user:2001:rwx')" ]
    [ "$(acl alice 'default:group:0')" = "default:group:0:rwx" ]
    [ "$(stat -c '%u:%g' "$H/alice")" = "2001:1234" ]
}

@test "fix-homes:已經是 --- 的不動,回報 0 changed,不寫 syslog" {
    mkhome alice
    before="$(getfacl -cpn "$H/alice")"
    run fix
    [ "$status" -eq 0 ]
    [ "$(getfacl -cpn "$H/alice")" = "$before" ]
    [[ "$output" == *"0 changed"* ]]
    [ "$(calls)" = "" ]
}

@test "fix-homes:重跑第二次是 0 changed" {
    mkhome alice rwx rwx
    mkhome bob r-x ---
    run fix
    [[ "$output" == *"2 changed"* ]]
    run fix
    [ "$status" -eq 0 ]
    [[ "$output" == *"0 changed"* ]]
}

@test "fix-homes:不遞迴,子目錄不動" {
    mkhome alice rwx ---
    mkdir "$H/alice/sub"; setfacl -m g::rwx "$H/alice/sub"
    run fix
    [ "$status" -eq 0 ]
    [ "$(acl alice/sub group:)" = "group::rwx" ]
}

@test "fix-homes:admin 一律跳過" {
    mkhome admin rwx rwx
    run fix
    [ "$status" -eq 0 ]
    [ "$(acl admin group:)" = "group::rwx" ]
    [[ "$output" == *"0 changed"* ]]
}

@test "fix-homes:--skip 指定的帳號跳過,可重複" {
    mkhome alice rwx rwx
    mkhome bob rwx rwx
    mkhome carol rwx rwx
    run fix --skip alice --skip bob
    [ "$status" -eq 0 ]
    [ "$(acl alice group:)" = "group::rwx" ]
    [ "$(acl bob group:)" = "group::rwx" ]
    [ "$(acl carol group:)" = "group::---" ]
}

@test "fix-homes:群組不是 --gid 的跳過" {
    mkhome local rwx rwx 100
    run fix
    [ "$status" -eq 0 ]
    [ "$(acl local group:)" = "group::rwx" ]
    [[ "$output" == *"0 changed"* ]]
}

@test "fix-homes:跳過 @ 和 . 開頭、一般檔案、符號連結" {
    mkhome @Recycle rwx rwx
    mkhome .hidden rwx rwx
    mkhome target rwx rwx 99
    ln -s "$H/target" "$H/link"
    chown -h 2001:1234 "$H/link"
    : > "$H/file"; chown 2001:1234 "$H/file"; setfacl -m g::rwx "$H/file"
    run fix
    [ "$status" -eq 0 ]
    [ "$(acl @Recycle group:)" = "group::rwx" ]
    [ "$(acl .hidden group:)" = "group::rwx" ]
    [ "$(acl target group:)" = "group::rwx" ]
    [ "$(getfacl -cpn "$H/file" | grep '^group::')" = "group::rwx" ]
    [[ "$output" == *"0 changed"* ]]
}

@test "fix-homes:有修改時用 logger -t fix-homes 記錄" {
    mkhome alice rwx ---
    run fix
    [ "$status" -eq 0 ]
    calls | grep -q '^logger .*-t fix-homes.*alice'
}

@test "fix-homes:--syslog-host 用 TCP 送到 syslog 伺服器" {
    mkhome alice rwx ---
    python3 -c '
import socket,sys
s=socket.socket(); s.bind(("127.0.0.1",0)); s.listen(5)
open(sys.argv[1],"w").write(str(s.getsockname()[1]))
out=open(sys.argv[2],"ab",buffering=0)
while True:
    c,_=s.accept()
    while True:
        d=c.recv(4096)
        if not d: break
        out.write(d)
    c.close()
' "$T/port" "$T/recv" &
    LPID=$!
    for _ in $(seq 50); do [ -s "$T/port" ] && break; sleep 0.1; done
    run fix --syslog-host 127.0.0.1 --syslog-port "$(cat "$T/port")"
    echo "$output"
    [ "$status" -eq 0 ]
    for _ in $(seq 30); do grep -q alice "$T/recv" 2>/dev/null && break; sleep 0.1; done
    grep -Eq '^<[0-9]+>[A-Z][a-z]{2} [ 0-9][0-9] [0-9:]{8} [^ ]+ fix-homes: fixed alice' "$T/recv"
    [ "$(calls)" = "" ]
}

@test "fix-homes:syslog 伺服器連不上時照樣修,stderr 有警告" {
    mkhome alice rwx ---
    run fix --syslog-host 127.0.0.1 --syslog-port 1
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(acl alice group:)" = "group::---" ]
    [[ "$output" == *"syslog"* ]]
}

@test "fix-homes:setfacl 失敗時結束碼 1,記 error" {
    mkhome alice rwx ---
    stub setfacl 'exit 1'
    run fix
    echo "$output"
    [ "$status" -eq 1 ]
    calls | grep -q '^logger .*-p user.err.*alice'
}

@test "fix-homes:沒給 --gid 就失敗" {
    run bash /repo/ldap/fix-homes.sh --homes "$H"
    [ "$status" -ne 0 ]
}

@test "fix-homes:家目錄資料夾不存在就失敗" {
    run bash /repo/ldap/fix-homes.sh --homes "$T/nope" --gid 1234
    [ "$status" -ne 0 ]
}

@test "fix-homes:--help 印出用法" {
    run bash /repo/ldap/fix-homes.sh --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"--gid"* ]]
}

@test "fix-homes:家目錄資料夾本身的 group:GID 不是 --x 時改回 --x,記 notice" {
    setfacl -m g:1234:r-x "$H"
    run fix
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(getfacl -cpn "$H" | grep '^group:1234:')" = "group:1234:--x" ]
    [[ "$output" == *"fixed root"* ]]
    [[ "$output" == *"1 changed"* ]]
    calls | grep -q '^logger .*-p user.notice.*root'
}

@test "fix-homes:家目錄資料夾是符號連結時改它指向的資料夾" {
    setfacl -m g:1234:rwx "$H"
    ln -s "$H" "$T/homes-link"
    run bash /repo/ldap/fix-homes.sh --homes "$T/homes-link" --gid 1234
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(getfacl -cpn "$H" | grep '^group:1234:')" = "group:1234:--x" ]
}

@test "fix-homes:家目錄資料夾已經是 --x、或沒有 group:GID 時不動" {
    run fix
    [ "$status" -eq 0 ]
    no_entry="$(getfacl -cpn "$H")"
    [[ "$no_entry" != *"group:1234:"* ]]
    setfacl -m g:1234:--x "$H"
    run fix
    [ "$status" -eq 0 ]
    [[ "$output" == *"0 changed"* ]]
    [ "$(calls)" = "" ]
}

acl249() {
    cat > "$T/bin/$1" <<W
#!/bin/bash
echo "$1 \$*" >> "$T/log/calls"
last="\${!#}"
targets=("\$last")
if [ -L "\$last" ] || [ "${2:-}" = always ]; then
    for c in "\$last"/*; do [ -e "\$c" ] && targets+=("\$c"); done
fi
rc=0
for t in "\${targets[@]}"; do /usr/bin/$1 "\${@:1:\$#-1}" "\$t" || rc=\$?; done
exit \$rc
W
    chmod +x "$T/bin/$1"
}

@test "fix-homes:--homes 是符號連結、setfacl/getfacl 會走進第一層時,家目錄不會被加上 group:GID" {
    setfacl -m g:1234:r-x "$H"
    mkhome alice rwx ---
    mkhome bob
    ln -s "$H" "$T/homes-link"
    acl249 setfacl
    acl249 getfacl
    run bash /repo/ldap/fix-homes.sh --homes "$T/homes-link" --gid 1234
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(getfacl -cpn "$H" | grep '^group:1234:')" = "group:1234:--x" ]
    [ -z "$(getfacl -cpn "$H/alice" | grep '^group:1234:')" ]
    [ -z "$(getfacl -cpn "$H/bob" | grep '^group:1234:')" ]
    [ -z "$(getfacl -cpn "$H/bob" | grep '^default:group:1234:')" ]
}

@test "fix-homes:根目錄步驟不改第一層項目的 ACL" {
    setfacl -m g:1234:r-x "$H"
    mkhome alice
    mkdir "$H/@Recycle"; setfacl -m g:0:rwx "$H/@Recycle"
    a="$(getfacl -cpn "$H/alice")"
    r="$(getfacl -cpn "$H/@Recycle")"
    acl249 setfacl
    acl249 getfacl
    ln -s "$H" "$T/homes-link"
    run bash /repo/ldap/fix-homes.sh --homes "$T/homes-link" --gid 1234
    [ "$status" -eq 0 ]
    [ "$(getfacl -cpn "$H/alice")" = "$a" ]
    [ "$(getfacl -cpn "$H/@Recycle")" = "$r" ]
}

@test "fix-homes:getfacl 回多個物件時只看根目錄本身,已經是 --x 就不再修" {
    setfacl -m g:1234:--x "$H"
    mkhome alice
    setfacl -m g:1234:r-x "$H/alice"
    acl249 getfacl always
    run fix
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" != *"fixed root"* ]]
    [[ "$output" == *"0 changed"* ]]
    [ "$(getfacl -cpn "$H/alice" | grep '^group:1234:')" = "group:1234:r-x" ]
    [ -z "$(calls | grep '^setfacl .*-m g:1234:')" ]
}

@test "fix-homes:getfacl 回多個物件、根目錄不是 --x 時只修根目錄" {
    setfacl -m g:1234:r-x "$H"
    mkhome alice
    acl249 getfacl always
    run fix
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(getfacl -cpn "$H" | grep '^group:1234:')" = "group:1234:--x" ]
    [ -z "$(getfacl -cpn "$H/alice" | grep '^group:1234:')" ]
    [[ "$output" == *"1 changed"* ]]
}
