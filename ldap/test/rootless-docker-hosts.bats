#!/usr/bin/env bats
load ../../multi-host/test/helper

setup() {
    [ -f /.dockerenv ] && [ "$EUID" = 0 ] || skip "只在測試容器以 root 執行"
    T="$(mktemp -d)"
    chmod 711 "$T"
    export T XDG_STATE_HOME="$T/state"
    mkdir -p "$T/tmp" "$T/repo/ldap"
    ln -s /repo/multi-host "$T/repo/multi-host"
    S="$T/repo/ldap/install-rootless-docker.sh"
    awk -v t="$T" '/^here_main\(\) \{/ { print; print "    bash " t "/here.sh \"$STAGE\"; }"; print "old_here_main() {"; next } { print }' \
        /repo/ldap/install-rootless-docker.sh > "$S"
    mkdir -m 1777 "$T/marks"
    cat > "$T/here.sh" <<SH
h="\$SUDO_USER"
echo "工作 \$h \$(id -un)" | tee -a "$T/events"
echo "警告:提醒 \$h" >&2
[ -z "\$1" ] || cat "\$1"/*.deb >> "$T/events"
pwd >> "$T/dirs"
touch "$T/marks/\$h"
if [ -e "$T/barrier" ]; then
    for n in {1..100}; do [ "\$(ls "$T/marks" | wc -l)" -lt "\$(cat "$T/barrier")" ] || break; sleep .1; done
    [ "\$n" -lt 100 ] || exit 1
fi
[ ! -e "$T/hold" ] || sleep 30
echo "結束 \$h" >> "$T/events"
[ "\$h" != "\$(cat "$T/fail" 2>/dev/null)" ]
SH
    touch "$T/events"
    start_hosts
    export TMPDIR="$T/tmp"
    cat > "$T/drive.py" <<'PY'
import os, pty, signal, sys
pid, fd = pty.fork()
if pid == 0:
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    with open(os.environ["T"] + "/pid", "w") as stream:
        stream.write(str(os.getpid()))
    os.execvp("bash", ["bash", *sys.argv[2:]])
data = b""
sent = confirmed = 0
while True:
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    data += chunk
    if data.count("密碼：".encode()) > sent:
        sent += 1
        os.write(fd, open(sys.argv[1], "rb").read().strip() + b"\n")
    if data.count("[y/N]".encode()) > confirmed:
        confirmed += 1
        os.write(fd, b"y\n")
print(data.decode(errors="replace").replace("\r", ""))
print("詢問", sent, "確認", confirmed)
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
PY
}

teardown() {
    [ -n "${T:-}" ] || return 0
    stop_hosts
    rm -rf "$T"
}

remote() {
    run timeout 100 python3 "$T/drive.py" "${PASSWORD:-$LAB/password}" "$S" remote "$@"
    echo "$output"
    cat "$T/events"
}

@test "rootless 多台:密碼與確認各問一次，所有主機同時做，附上 deb 且不留暫存" {
    echo 3 > "$T/barrier"
    mkdir "$T/stage"
    echo 套件內容 > "$T/stage/docker-ce-rootless-extras_1_amd64.deb"
    remote --host node1,node2 --host node3 --stage "$T/stage"
    [ "$status" -eq 0 ]
    [[ $output == *'詢問 1 確認 1'* && $output == *'成功 3 台，失敗 0 台，未執行 0 台'* ]]
    [[ $output == *'node1'*'警告:提醒 mht1'* && $output == *'警告:提醒 mht3'* ]]
    [ "$(grep -c '套件內容' "$T/events")" = 3 ]
    grep -qx '工作 mht2 root' "$T/events"
    while read -r dir; do [ ! -e "$dir" ]; done < "$T/dirs"
    [ -z "$(ls -A "$T/tmp")" ]
}

@test "rootless 多台:一台失敗其他照做，重跑指令只列失敗的" {
    echo mht1 > "$T/fail"
    remote --host node1,node2 --jobs 2
    [ "$status" -eq 1 ]
    [ "$(grep -c '^工作' "$T/events")" = 2 ]
    [[ $output == *'成功 1 台，失敗 1 台，未執行 0 台'* ]]
    retry="$(grep -A1 '^只重跑這些主機$' <<< "$output" | tail -1)"
    [ "$retry" = "bash $S remote --jobs 2 --host node1" ]
}

@test "rootless 多台:密碼錯誤只試一台，不執行" {
    echo wrong-word > "$T/wrong"
    PASSWORD="$T/wrong" remote --host node1,node2
    [ "$status" -eq 1 ]
    [[ $output == *密碼錯誤* && $output == *'未執行 1 台'* && $output != *wrong-word* ]]
    [ ! -s "$T/events" ]
    [ "$(wc -l < "$LAB/auth")" -eq 1 ]
}

@test "rootless 多台:連不上的略過，其他照做" {
    printf 'node1\noffline\nalias2 node2\n' > "$T/hosts"
    remote --hosts-file "$T/hosts"
    [ "$status" -eq 1 ]
    [ "$(grep -c '^結束' "$T/events")" = 2 ]
    [[ $output == *'offline'*連不上* ]]
    [[ "$(grep -A1 '^只重跑這些主機$' <<< "$output" | tail -1)" == *' --host offline' ]]
}

@test "rootless 多台:中斷時停下遠端工作並清掉暫存" {
    echo 2 > "$T/barrier"
    touch "$T/hold"
    timeout 100 python3 "$T/drive.py" "$LAB/password" "$S" remote --host node1,node2 > "$T/out" 2>&1 3>&- &
    job=$!
    for _ in {1..300}; do
        [ -e "$T/marks/mht1" ] && [ -e "$T/marks/mht2" ] && break
        sleep .05
    done
    kill -TERM "$(cat "$T/pid")"
    rc=0
    wait "$job" || rc=$?
    cat "$T/out"
    [ "$rc" -eq 143 ]
    ! grep -q '^結束' "$T/events" || false
    [ "$(grep -c '^工作' "$T/events")" = 2 ]
    while read -r dir; do [ ! -e "$dir" ]; done < "$T/dirs"
    [ -z "$(ls -A "$T/tmp")" ]
}

@test "rootless 單台:照舊用終端機，由 sudo 自己問，不載入多台模組" {
    mkdir "$T/bin"
    printf '#!/bin/bash\necho "ssh $*" >> "%s/calls"\ncase "$*" in *mktemp*) echo /tmp/rootless-docker.Abc123 ;; esac\n' "$T" > "$T/bin/ssh"
    printf '#!/bin/bash\necho "scp $*" >> "%s/calls"\n' "$T" > "$T/bin/scp"
    chmod +x "$T/bin/"*
    PATH="$T/bin:$PATH" run bash "$S" remote --host u@node1
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qxF 'ssh -t -- u@node1 sudo bash /tmp/rootless-docker.Abc123/install-rootless-docker.sh here' "$T/calls"
    [ ! -e "$T/state" ]
}

@test "rootless 多台:同時數量不合規則就停" {
    for j in 0 51 x; do
        run bash "$S" remote --host node1,node2 --jobs "$j"
        [ "$status" -ne 0 ]
        [[ $output == *--jobs* ]]
    done
}

@test "rootless 多台:不同登入帳號指向同一台時在連線前停下" {
    remote --host node1,a@node2,b@node2
    [ "$status" -ne 0 ]
    [[ $output == *'目標機器重複:b@node2'* && $output == *'詢問 0 確認 0'* ]]
    [ ! -s "$T/events" ]
}
