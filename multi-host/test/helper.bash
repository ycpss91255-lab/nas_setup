setup() {
    [ -f /.dockerenv ] && [ "$EUID" = 0 ] || skip "只在測試容器以 root 執行"
    T="$(mktemp -d)"
    export T MH=/repo/multi-host/multi-host.sh
    export MH_LOG_DIR="$T/log" XDG_RUNTIME_DIR="$T" XDG_STATE_HOME="$T/state"
    cd "$T"
}

teardown() {
    [ -n "${T:-}" ] || return 0
    cd /
    rm -rf "$T"
}

library() {
    {
        printf '%s\n' "${1-set -euo pipefail}"
        if [[ ${2:-} != manual ]]; then echo 'source "$MH"'; fi
        cat
    } > case.sh
    run timeout -k 3 20 env -i PATH="$PATH" HOME="$HOME" T="$T" MH="$MH" MH_LOG_DIR="$MH_LOG_DIR" XDG_RUNTIME_DIR="$T" XDG_STATE_HOME="$XDG_STATE_HOME" bash case.sh
    printf '%s\n' "$output"
    [ "$status" = 0 ]
}

cli() {
    run timeout -k 4 50 setsid --wait bash "$MH" "$@"
    printf '%s\n' "$output"
}

await_file() {
    local i
    for ((i=0; i<300; i++)); do
        [ -s "$1" ] && return
        sleep .05
    done
    echo "等不到 $1" >&2
    return 1
}

pty_case() {
    cat > case.sh
    run timeout -k 2 12 python3 - "${1:-input}" <<'PY'
import os, pty, signal, sys, termios
pid, fd = pty.fork()
if not pid:
    os.execlp("bash", "bash", "case.sh")
data = b""
sent = False
while True:
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    data += chunk
    if b"PASSWORD" in data and not sent:
        import time
        for _ in range(100):
            if not termios.tcgetattr(fd)[3] & termios.ECHO:
                break
            time.sleep(.01)
        assert not termios.tcgetattr(fd)[3] & termios.ECHO
        if sys.argv[1] == "read":
            os.write(fd, b"\n")
        else:
            os.kill(pid, signal.SIGINT)
        sent = True
    if sent and data.count(b"PASSWORD") == 2 and sys.argv[1] == "read":
        os.write(fd, b"abc def\n")
        break
if sys.argv[1] != "input":
    assert sent
print(data.decode(errors="replace"))
assert os.waitpid(pid, 0)[1] == 0
assert termios.tcgetattr(fd)[3] & termios.ECHO
PY
    printf '%s\n' "$output"
    [ "$status" = 0 ]
}

retry_command() {
    [[ $output == *只重跑這些主機* ]]
    retry=$(printf '%s\n' "${output##*只重跑這些主機}" | grep -F -- '--hosts' | tail -1)
    retry=${retry#：}
    retry=${retry#: }
    [ -n "$retry" ]
}

start_hosts() {
    local n user port tag
    export LAB
    LAB=$(mktemp -d)
    chmod 711 "$LAB"
    mkdir -p /run/sshd /root/.ssh
    if [ -e /root/.ssh/config ]; then cp -p /root/.ssh/config "$LAB/original"; fi
    cp -p /etc/pam.d/sudo "$LAB/pam"
    printf '%s\n' '#!/bin/sh' 'cat > /dev/null' 'echo "$PAM_USER" >> '"$LAB/auth" > "$LAB/count"
    chmod 755 "$LAB/count"
    { echo "auth optional pam_exec.so expose_authtok seteuid quiet $LAB/count"; cat "$LAB/pam"; } > /etc/pam.d/sudo
    printf 'Defaults use_pty\n' > /etc/sudoers.d/multi-host-test
    openssl rand -hex 20 > "$LAB/password"
    chmod 600 "$LAB/password"
    ssh-keygen -q -t ed25519 -N '' -f "$LAB/key"
    ssh-keygen -q -t ed25519 -N '' -f "$LAB/server"
    echo "Include $LAB/client-*" > /root/.ssh/config
    for n in 1 2 3; do
        user=mht$n
        port=$((23100+n))
        useradd -m -s /bin/dash "$user"
        echo "$user" >> "$LAB/users"
        install -d -m 700 -o "$user" "/home/$user/.ssh"
        install -m 600 -o "$user" "$LAB/key.pub" "/home/$user/.ssh/authorized_keys"
        printf '%s:%s\n' "$user" "$(<"$LAB/password")" | chpasswd
        if [ "$n" = 3 ]; then tag=NOPASSWD; else tag=PASSWD; fi
        echo "$user ALL=(ALL) $tag: ALL" >> /etc/sudoers.d/multi-host-test
        cat > "$LAB/client-$n" <<CFG
Host node$n
    HostName 127.0.0.1
    Port $port
    User $user
    IdentityFile $LAB/key
    IdentitiesOnly yes
    StrictHostKeyChecking yes
    UserKnownHostsFile $LAB/known
CFG
        printf '[127.0.0.1]:%d %s\n' "$port" "$(cat "$LAB/server.pub")" >> "$LAB/known"
        cat > "$LAB/server-$n" <<CFG
ListenAddress 127.0.0.1
Port $port
HostKey $LAB/server
PidFile $LAB/pid-$n
PasswordAuthentication no
KbdInteractiveAuthentication no
AllowUsers $user
CFG
        /usr/sbin/sshd -D -e -f "$LAB/server-$n" 3>&- </dev/null >"$LAB/log-$n" 2>&1 &
        echo "$!" >> "$LAB/servers"
        await_file "$LAB/pid-$n" || { cat "$LAB/log-$n"; return 1; }
    done
    chmod 440 /etc/sudoers.d/multi-host-test
    printf 'Host offline\n    HostName 127.0.0.1\n    Port 23100\n' > "$LAB/client-offline"
}

stop_hosts() {
    [[ -n ${LAB:-} && -f $LAB/pam ]] || return 0
    local pid user
    if [ -f "$LAB/servers" ]; then
        while read -r pid; do kill "$pid" || :; done < "$LAB/servers"
    fi
    cp -p "$LAB/pam" /etc/pam.d/sudo
    rm -f /etc/sudoers.d/multi-host-test /root/.ssh/config
    if [ -f "$LAB/original" ]; then cp -p "$LAB/original" /root/.ssh/config; fi
    if [ -f "$LAB/users" ]; then
        while read -r user; do userdel -r "$user" 2>/dev/null; done < "$LAB/users"
    fi
    rm -rf "$LAB"
}
