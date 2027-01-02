#!/usr/bin/env bats

load helper

P=/repo/ldap/lab-journal.py
S=/repo/ldap/lab-journal.sh
BIN=/usr/local/bin/lab-journal
SOCKET=/etc/systemd/system/lab-journal.socket
SERVICE=/etc/systemd/system/lab-journal.service

setup() {
    common_setup
    unset LC_ALL LC_MESSAGES LANGUAGE
    export LANG=zh_TW.UTF-8
    chmod 755 "$T"
    for u in lj1:4101 lj2:4102; do useradd -M -u "${u#*:}" -s /bin/bash "${u%:*}"; done
    [ ! -e /usr/bin/journalctl ] || mv /usr/bin/journalctl "$T/journalctl.real"
    : > "$T/calls"; chmod 666 "$T/calls"
    printf '#!/bin/sh\necho call >> %s/calls\nprintf "ARG %%s\\n" "$@"\n' "$T" > /usr/bin/journalctl
    chmod 755 /usr/bin/journalctl
    install -m755 "$P" "$T/lab-journal"
    stub systemctl
    setup_done
}
teardown() {
    setup_ok || return 0
    [ -z "${SRV:-}" ] || kill "$SRV" 2>/dev/null || true
    rm -f /usr/bin/journalctl "$BIN" "$SOCKET" "$SERVICE"
    [ ! -e "$T/journalctl.real" ] || mv "$T/journalctl.real" /usr/bin/journalctl
    userdel lj1; userdel lj2
    common_teardown
}

serve() {
    SOCK="$T/sock"
    LAB_JOURNAL_UID_MIN="${1-4101}" python3 -c '
import os, socket, sys
s = socket.socket(socket.AF_UNIX)
s.bind(sys.argv[1]); os.chmod(sys.argv[1], 0o666); s.listen(64)
os.dup2(s.fileno(), 0)
os.execv(sys.argv[2], [sys.argv[2], "serve"])
' "$SOCK" "$T/lab-journal" 3>&- &
    SRV=$!
    for _ in $(seq 50); do [ -S "$SOCK" ] && break; sleep 0.1; done
}
as() { local who="$1"; shift; run runuser -u "$who" -- env LAB_JOURNAL_SOCKET="$SOCK" LANG="$LANG" "$T/lab-journal" "$@"; echo "$output"; }
raw() {
    run runuser -u lj1 -- python3 -c '
import socket, sys
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1])
try:
    s.sendall(sys.argv[2].encode() + b"\n")
except OSError:
    pass
out = b""
try:
    while chunk := s.recv(4096):
        out += chunk
except OSError:
    pass
sys.stdout.write(out.decode())
' "$SOCK" "$1"
    echo "$output"
}

@test "lab-journal:每個帳號只用自己的 uid 查，uid 由核心提供" {
    serve
    as lj1
    [ "$status" -eq 0 ]
    [[ "$output" == *"ARG _UID=4101"* ]]; [[ "$output" != *4102* ]]
    as lj2
    [[ "$output" == *"ARG _UID=4102"* ]]; [[ "$output" != *4101* ]]
    [[ "$output" == *"ARG --no-pager"* ]]
}

@test "lab-journal:指定服務時，OR 兩邊都限定自己的 uid" {
    serve
    as lj1 -u web -n 5 --since "1 hour ago"
    [ "$status" -eq 0 ]
    [[ "$output" == *$'ARG _UID=4101\nARG _SYSTEMD_USER_UNIT=web.service\nARG +\nARG _UID=4101\nARG USER_UNIT=web.service'* ]]
    [[ "$output" == *$'ARG -n\nARG 5'* ]]
    [[ "$output" == *"ARG --since=1 hour ago"* ]]
}

@test "lab-journal:直接送偽造的請求，一律拒絕且不執行 journalctl" {
    serve
    local r
    for r in '{"uid":4102}' '{"unit":"+"}' '{"unit":"_UID=4102"}' '{"unit":"web + _UID=4102"}' '{"unit":"--file=x"}' \
             '{"unit":["a"]}' '{"lines":-1}' '{"lines":"5"}' '{"lines":999999999}' '{"since":"a\nb"}' '{"file":"/x"}' '[1]' 'junk' \
             "{\"since\":\"$(head -c 9000 /dev/zero | tr '\0' a)\"}"; do
        raw "$r"
        [[ "$output" != *"ARG "* ]] || false
        [[ "$output" == "err "* || -z "$output" ]]
    done
    [ ! -s "$T/calls" ]
}

@test "lab-journal:用戶端不接受其他選項" {
    serve
    local o
    for o in --file=/x -D --user _UID=4102 + -f; do
        as lj1 "$o"
        [ "$status" -eq 2 ]
    done
    [ ! -s "$T/calls" ]
}

@test "lab-journal:同一帳號最多占 4 個連線，其他帳號照常使用" {
    serve
    runuser -u lj1 -- python3 -c '
import socket, sys, time
held = []
for i in range(40):
    s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); held.append(s)
time.sleep(1)
closed = 0
for s in held:
    s.setblocking(False)
    try:
        closed += s.recv(1) == b""
    except BlockingIOError:
        pass
    except ConnectionResetError:
        closed += 1
print("closed", closed, flush=True)
time.sleep(5)
' "$SOCK" > "$T/closed" 3>&- &
    local holder=$!
    for _ in $(seq 50); do [ -s "$T/closed" ] && break; sleep 0.1; done
    as lj2
    [ "$status" -eq 0 ]
    [[ "$output" == *"ARG _UID=4102"* ]]
    cat "$T/closed"
    [ "$(cat "$T/closed")" = "closed 36" ]
    kill "$holder" 2>/dev/null || true
}

@test "lab-journal:subuid 範圍(2000000000 起)的連線拒絕" {
    useradd -M -u 2000000001 -s /bin/bash ljsub 2>/dev/null || skip "這個容器對應不到大 uid"
    serve
    as ljsub
    userdel ljsub
    [ "$status" -eq 2 ]
    [ ! -s "$T/calls" ]
}

@test "lab-journal:服務自己的身分落在帳號範圍(撞到同名帳號)時拒絕啟動" {
    run runuser -u lj1 -- env LAB_JOURNAL_UID_MIN=4101 timeout 5 "$T/lab-journal" serve
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"refusing to serve"* ]]
}

@test "lab-journal:預設只服務 uid 1000000 以上的帳號" {
    serve ""
    as lj1
    [ "$status" -eq 2 ]
    [[ "$output" == *"journalctl --user"* ]]
    [ ! -s "$T/calls" ]
}

@test "lab-journal:這台沒有開放時說明原因，訊息跟系統語言" {
    SOCK="$T/none"
    as lj1
    [ "$status" -eq 1 ]
    [[ "$output" == *"這台沒有開放"* ]]
    LANG=C.UTF-8 as lj1
    [[ "$output" == *"not enabled on this host"* ]]
}

@test "lab-journal.sh:here 安裝 socket 服務，不用 root 身分執行，check 通過，remove 清乾淨" {
    stub systemctl 'echo "$*" >> '"$T"'/systemctl'
    run bash "$S" here; echo "$output"
    [ "$status" -eq 0 ]
    [ "$(stat -c '%u %a' "$BIN")" = "0 755" ]
    grep -qx 'ListenStream=/run/lab-journal.sock' "$SOCKET"
    grep -qx 'SocketMode=0666' "$SOCKET"
    grep -qx 'Accept=no' "$SOCKET"
    grep -qx 'RemoveOnStop=yes' "$SOCKET"
    grep -qx 'DynamicUser=yes' "$SERVICE"
    grep -qx 'SupplementaryGroups=systemd-journal' "$SERVICE"
    ! grep -q '^User=' "$SERVICE" || false
    grep -qx 'enable lab-journal.socket' "$T/systemctl"
    grep -qx 'start lab-journal.socket' "$T/systemctl"
    run bash "$S" check; echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" != *"  NG   "* ]]
    run bash "$S" remove; echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$BIN" ]; [ ! -e "$SOCKET" ]; [ ! -e "$SERVICE" ]
    grep -qx 'stop lab-journal.service' "$T/systemctl"
    run bash "$S" check
    [ "$status" -ne 0 ]
}

@test "lab-journal.sh:不是自己裝的同名檔案不覆蓋也不刪" {
    printf 'mine\n' > "$BIN"
    run bash "$S" here; echo "$output"
    [ "$status" -ne 0 ]
    [ "$(cat "$BIN")" = mine ]; [ ! -e "$SOCKET" ]
    run bash "$S" remove; echo "$output"
    [ "$(cat "$BIN")" = mine ]
}

@test "lab-journal.sh:remote 多台同時做，一台失敗不影響其他台" {
    stub ssh 'for a in "$@"; do case "$a" in h[0-9]) h="$a" ;; esac; done
case "$*" in
    *mktemp*) echo /tmp/lab-journal.abc123 ;;
    *" here"*) read -r pw; echo "$h $pw" >> '"$T"'/ran; touch "'"$T"'/started-$h"
        for _ in $(seq 50); do [ -e "'"$T"'/started-h1" ] && [ -e "'"$T"'/started-h2" ] && break; sleep 0.1; done
        [ -e "'"$T"'/started-h1" ] && [ -e "'"$T"'/started-h2" ] || exit 9
        [ "$h" != h1 ] || exit 1 ;;
esac'
    stub scp
    run bash -c "echo secretpw | bash $S remote --host h1,h2"; echo "$output"
    [ "$status" -eq 1 ]
    [ "$(sort "$T/ran")" = $'h1 secretpw\nh2 secretpw' ]
    [[ "$output" == *"失敗"*h1* ]]
    [[ "$output" == *"完成"*h2* ]]
    [[ "$output" != *unbound* ]]
}
