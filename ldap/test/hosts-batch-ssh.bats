#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] && [ "$EUID" = 0 ] || skip "只在測試容器以 root 執行"
    T="$(mktemp -d)"
    export T XDG_STATE_HOME="$T/state"
    chmod 711 "$T"
    mkdir -p "$T/ldap" /run/sshd /root/.ssh
    ln -s /repo/multi-host "$T/multi-host"
    ln -s /repo/ldap/batch.sh "$T/ldap/"
    mkdir -m 1777 "$T/marks"
    cat > "$T/ldap/remove-nas-folders.sh" <<SH
echo "==> 帳號 \$(id -un) 第 \$SUDO_USER"
touch "$T/marks/start.\$SUDO_USER"
for _ in {1..100}; do
    [ "\$(ls "$T/marks" | grep -c '^start')" -lt "\$(cat "$T/need")" ] || break
    sleep .1
done
[ "\$(ls "$T/marks" | grep -c '^start')" -ge "\$(cat "$T/need")" ] || exit 9
touch "$T/marks/end.\$SUDO_USER"
SH
    openssl rand -hex 12 > "$T/password"
    ssh-keygen -q -t ed25519 -N '' -f "$T/server"
    : > /root/.ssh/config
    for n in 1 2 3; do
        useradd -m -s /bin/bash "hbt$n"
        printf 'hbt%s:%s\n' "$n" "$(cat "$T/password")" | chpasswd
        echo "hbt$n ALL=(ALL) ALL" >> /etc/sudoers.d/hosts-batch-test
        printf 'Host node%s\n HostName 127.0.0.1\n Port 2320%s\n User hbt%s\n UserKnownHostsFile %s/known\n' "$n" "$n" "$n" "$T" >> /root/.ssh/config
        printf 'ListenAddress 127.0.0.1\nPort 2320%s\nHostKey %s/server\nPidFile %s/sshd.%s\nPasswordAuthentication yes\nSubsystem sftp internal-sftp\n' "$n" "$T" "$T" "$n" > "$T/sshd.conf.$n"
        /usr/sbin/sshd -f "$T/sshd.conf.$n" -E "$T/sshd.log.$n" 3>&-
    done
    chmod 440 /etc/sudoers.d/hosts-batch-test
    : > /etc/nas-folders.conf
    cat > "$T/run.sh" <<'R'
echo "$$" > "$T/pid"
source /repo/ldap/remove-nas-folders.sh
SELF="$T/ldap/remove-nas-folders.sh"
main --yes --hosts-file "$T/hosts"
R
    cat > "$T/drive.py" <<'PY'
import os, pty, signal, sys
pid, fd = pty.fork()
if pid == 0:
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    os.execvp("bash", ["bash", os.environ["T"] + "/run.sh"])
data = b""
sent = 0
while True:
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    data += chunk
    if data.count("的密碼:".encode()) > sent:
        sent += 1
        os.write(fd, open(sys.argv[1], "rb").read().strip() + b"\n")
print(data.decode(errors="replace").replace("\r", ""))
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
PY
}

teardown() {
    [ -n "${T:-}" ] || return 0
    for f in "$T"/sshd.[123]; do [ ! -f "$f" ] || kill "$(cat "$f")" || true; done
    for n in 1 2 3; do userdel -rf "hbt$n" 2>/dev/null || true; done
    rm -rf "$T" /root/.ssh/config /etc/sudoers.d/hosts-batch-test /etc/nas-folders.conf
}

no_leftover() {
    sleep .5
    [ -z "$(find /tmp -maxdepth 1 -name 'nas-folders-*')" ]
    ! pgrep -f 'cm-[0-9]' || false
}

@test "真的 ssh 與 sudo：密碼只問一次，多台同時執行，結束後沒有連線與暫存" {
    printf 'node1\nnode2\nnode3\n' > "$T/hosts"
    echo 1 > "$T/need"
    run timeout 90 python3 "$T/drive.py" "$T/password"
    echo "$output"; cat "$T"/state/nas_setup/*/*.log
    [ "$status" -eq 0 ]
    [ "$(ls "$T/marks" | grep -c '^end')" = 3 ]
    [[ $output == *'總共 3 台,完成或不用處理 3 台,例外 0 台'* ]]
    grep -q '帳號 root 第 hbt2' "$T"/state/nas_setup/*/node2.log
    ! grep -rqFf "$T/password" "$T/state" || false
    no_leftover
}

@test "真的 ssh：密碼錯誤只登入一台一次" {
    printf 'node1\nnode2\nnode3\n' > "$T/hosts"
    echo wrong-word > "$T/wrong"
    for n in 1 2 3; do
        printf 'UsePAM yes\nKbdInteractiveAuthentication yes\n' >> "$T/sshd.conf.$n"
        kill -HUP "$(cat "$T/sshd.$n")"
    done
    sleep 1
    run ssh -o PreferredAuthentications=none -o StrictHostKeyChecking=accept-new node1
    echo "$output"
    [[ $output == *password,keyboard-interactive* ]]
    printf '#!/bin/sh\ncat "%s/wrong"\n' "$T" > "$T/always"
    chmod 700 "$T/always"
    SSH_ASKPASS="$T/always" SSH_ASKPASS_REQUIRE=force run ssh -o PreferredAuthentications=password,keyboard-interactive -o NumberOfPasswordPrompts=1 node1
    cat "$T/sshd.log.1"
    [ "$(grep -cE 'Failed password|PAM: Authentication failure' "$T/sshd.log.1")" = 2 ]
    : > "$T/sshd.log.1"
    run timeout 90 python3 "$T/drive.py" "$T/wrong"
    echo "$output"
    [ "$status" -ne 0 ]
    cat "$T"/sshd.log.*
    grep -q 'Failed password' "$T/sshd.log.1"
    [ "$(cat "$T"/sshd.log.* | grep -cE 'Failed password|PAM: Authentication failure')" = 1 ]
    [[ $output == *這台沒有試* ]]
    no_leftover
}

@test "真的 ssh：中斷後關閉連線並刪除遠端暫存" {
    printf 'node1\nnode2\n' > "$T/hosts"
    echo 9 > "$T/need"
    timeout 90 python3 "$T/drive.py" "$T/password" > "$T/out" 2>&1 3>&- &
    job=$!
    for _ in {1..200}; do [ ! -e "$T/marks/start.hbt1" ] || break; sleep .1; done
    kill -INT "$(cat "$T/pid")"
    rc=0
    wait "$job" || rc=$?
    cat "$T/out"
    echo "結束碼 $rc"
    [ "$rc" -eq 130 ]
    [ ! -e "$T/marks/start.hbt2" ]
    no_leftover
}

@test "真的 ssh：設定成不顯示錯誤訊息時，密碼錯誤仍只登入一台" {
    printf 'node1\nnode2\nnode3\n' > "$T/hosts"
    echo wrong-word > "$T/wrong"
    printf 'Host *\n LogLevel QUIET\n' >> /root/.ssh/config
    run timeout 90 python3 "$T/drive.py" "$T/wrong"
    echo "$output"
    [ "$status" -ne 0 ]
    cat "$T"/sshd.log.*
    [ "$(cat "$T"/sshd.log.* | grep -c 'Failed password')" = 1 ]
    [[ $output == *這台沒有試* ]]
    no_leftover
}
