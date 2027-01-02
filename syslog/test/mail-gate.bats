#!/usr/bin/env bats

PORT=10514

setup() {
    S="$(mktemp -d)"; export S
    cp /usr/sbin/rsyslogd "$S/rsyslogd"
    export PATH="$S:$PATH"
    mkdir -p /run/systemd/system
    cat > "$S/systemctl" <<'F'
#!/bin/bash
echo "$*" >> "$S/calls"
case "$1" in restart|stop|start) ;; *) exit 0 ;; esac
stop_rsyslog() {
    local p; p="$(cat /run/rsyslogd.pid 2>/dev/null)" || return 0
    [ -n "$p" ] || return 0
    kill "$p" 2>/dev/null
    for _ in $(seq 100); do
        [ -d "/proc/$p" ] || return 0
        grep -q '^State:[[:space:]]*Z' "/proc/$p/status" 2>/dev/null && return 0
        sleep 0.1
    done
    return 1
}
[ "$1" = start ] || stop_rsyslog || exit 1
[ "$1" != stop ] || exit 0
rm -f /dev/log /run/rsyslogd.pid
rsyslogd >/dev/null 2>&1 3>&-
for _ in $(seq 50); do [ -S /dev/log ] && break; sleep 0.1; done
F
    chmod +x "$S/systemctl"
    : > "$S/received"
}

teardown() {
    receiver_stop
    systemctl stop rsyslog || true
    rm -f /etc/rsyslog.d/90-nas-syslog.conf /etc/systemd/system/rsyslog.service.d/10-nas-network-online.conf /var/spool/rsyslog/nas_fwd*
    rm -rf "$S"
}

receiver_start() {
    local host="${1:-127.0.0.1}" port="${2:-$PORT}"
    python3 - "$host" "$port" "$S/received" >/dev/null 2>&1 3>&- <<'PY' &
import socket, sys, threading
def receive(c):
    with c, c.makefile("rb") as lines:
        for line in lines:
            out.write(line)
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind((sys.argv[1], int(sys.argv[2])))
s.listen(5)
out = open(sys.argv[3], "ab", 0)
while True:
    c, _ = s.accept()
    threading.Thread(target=receive, args=(c,), daemon=True).start()
PY
    echo $! > "$S/receiver.pid"
    for _ in $(seq 50); do (exec 3<>/dev/tcp/$host/$port) 2>/dev/null && return 0; sleep 0.1; done
    return 1
}

receiver_stop() {
    [ -f "$S/receiver.pid" ] || return 0
    kill "$(cat "$S/receiver.pid")" 2>/dev/null || true
    rm -f "$S/receiver.pid"
}

install_syslog() {
    run bash /repo/syslog/install-syslog.sh here --nas 127.0.0.1 --port "$PORT" --timezone none
    echo "$output"
    [ "$status" -eq 0 ]
}

wait_mark() {
    for _ in $(seq 100); do
        grep -aq -- "$1" "$S/received" && return 0
        sleep 0.1
    done
    cat "$S/received"
    return 1
}

pri_of() { grep -a -- "$1" "$S/received" | head -n1 | sed -n 's/^<\([0-9]*\)>.*/\1/p'; }

@test "白名單 tag 的 Err 保留原等級，其他 Err 以上降成 warning" {
    receiver_start
    install_syslog
    logger -t lab-uplink -p user.err "MARK-WL-ERR"
    logger -t lab-uplink -p daemon.crit "MARK-WL-CRIT"
    logger -t some-noise -p user.err "MARK-NOISE-ERR"
    logger -t some-noise -p daemon.crit "MARK-NOISE-CRIT"
    logger -t some-noise -p local0.emerg "MARK-NOISE-EMERG"
    logger -t sudo -p auth.err "MARK-AUTH-ERR"
    logger -t sudo -p auth.info "MARK-AUTH-INFO"
    logger -t some-noise -p user.warning "MARK-NOISE-WARN"
    wait_mark MARK-NOISE-WARN
    wait_mark MARK-AUTH-INFO
    [ "$(pri_of MARK-WL-ERR)" = 11 ]
    [ "$(pri_of MARK-WL-CRIT)" = 26 ]
    [ "$(pri_of MARK-NOISE-ERR)" = 12 ]
    [ "$(pri_of MARK-NOISE-CRIT)" = 28 ]
    [ "$(pri_of MARK-NOISE-EMERG)" = 132 ]
    [ "$(pri_of MARK-AUTH-ERR)" = 36 ]
    [ "$(pri_of MARK-AUTH-INFO)" = 38 ]
    [ "$(pri_of MARK-NOISE-WARN)" = 12 ]
}

@test "白名單檔裡每個 tag 的 Err 都保留" {
    receiver_start
    install_syslog
    mapfile -t tags < <(grep -v '^[[:space:]]*$' /repo/syslog/alert-tags.conf)
    [ "${#tags[@]}" -gt 0 ]
    for t in "${tags[@]}"; do logger -t "$t" -p user.err "MARK-TAG-$t"; done
    for t in "${tags[@]}"; do
        wait_mark "MARK-TAG-$t"
        [ "$(pri_of "MARK-TAG-$t")" = 11 ]
    done
}

@test "白名單包含已知的告警來源" {
    for t in lab-uplink zabbix-alert wifi-radius nas-crit-change welcome-mail corp-routes lab-split sim-watchdog login-watch syslog-watch expiry-reminder etcd-backup; do
        grep -qx -- "$t" /repo/syslog/alert-tags.conf
    done
}

@test "轉送格式和原本一樣，只有 PRI 不同" {
    receiver_start
    install_syslog
    logger -t some-noise -p user.err "MARK-FORMAT"
    wait_mark MARK-FORMAT
    grep -aE '^<12>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+[+-][0-9:]+ [^ ]+ some-noise(\[[0-9]+\])?: MARK-FORMAT$' "$S/received"
}

@test "斷線暫存到磁碟、rsyslog 重啟後補送，等級仍正確" {
    install_syslog
    logger -t lab-uplink -p user.err "MARK-Q-WL"
    logger -t some-noise -p user.err "MARK-Q-NOISE"
    logger -t sudo -p auth.info "MARK-Q-INFO"
    sleep 1
    systemctl stop rsyslog
    ls -la /var/spool/rsyslog
    ls /var/spool/rsyslog/nas_fwd* >/dev/null
    receiver_start
    exec 4<>"/dev/tcp/127.0.0.1/$PORT"
    systemctl start rsyslog
    wait_mark MARK-Q-WL
    wait_mark MARK-Q-NOISE
    wait_mark MARK-Q-INFO
    [ "$(pri_of MARK-Q-WL)" = 11 ]
    [ "$(pri_of MARK-Q-NOISE)" = 12 ]
    [ "$(pri_of MARK-Q-INFO)" = 38 ]
    ! grep -aq '^<>' "$S/received" || false
}

@test "斷線時停止 rsyslog，重新啟動後一筆都不漏" {
    install_syslog
    systemctl stop rsyslog
    rm -f /var/spool/rsyslog/nas_fwd*
    systemctl start rsyslog
    for i in $(seq -w 20); do logger -t lab-uplink -p user.err "MARK-ALL-$i"; done
    sleep 1
    systemctl restart rsyslog
    sleep 1
    systemctl stop rsyslog
    receiver_start
    systemctl start rsyslog
    for i in $(seq -w 20); do wait_mark "MARK-ALL-$i"; done
    sleep 1
    [ "$(grep -ac MARK-ALL- "$S/received")" = 20 ]
    [ "$(pri_of MARK-ALL-01)" = 11 ]
}

@test "執行中才斷線後停止 rsyslog，重新啟動後每次最多漏一筆" {
    local round got
    install_syslog
    for round in $(seq 6); do
        systemctl stop rsyslog
        rm -f /var/spool/rsyslog/nas_fwd*
        receiver_stop
        receiver_start
        systemctl start rsyslog
        logger -t lab-uplink -p user.err "MARK-READY-$round"
        wait_mark "MARK-READY-$round"
        receiver_stop
        sleep 0.3
        seq -f "MARK-DROP-$round-%03g" 300 > "$S/drop"
        logger -t lab-uplink -p user.err -f "$S/drop"
        sleep 2
        systemctl stop rsyslog
        receiver_start
        systemctl start rsyslog
        logger -t lab-uplink -p user.err "MARK-END-$round"
        wait_mark "MARK-END-$round"
        sleep 2
        got="$(grep -ao "MARK-DROP-$round-[0-9]*" "$S/received" | sort -u | wc -l)"
        echo "第 $round 輪收到 $got 筆"
        [ "$got" -ge 299 ] || bad=1
        [ "$(grep -ac "MARK-DROP-$round-" "$S/received")" = "$got" ]
    done
    [ -z "${bad:-}" ]
}

write_legacy_conf() {
    cat > /etc/rsyslog.d/90-nas-syslog.conf <<'EOF'
if ($syslogfacility-text == "auth" or $syslogfacility-text == "authpriv" or $syslogseverity <= 4) then {
    action(type="omfwd" target="127.0.0.1" port="10514" protocol="tcp"
           template="RSYSLOG_ForwardFormat"
           queue.type="LinkedList" queue.filename="nas_fwd"
           queue.spoolDirectory="/var/spool/rsyslog" queue.maxDiskSpace="200m"
           queue.saveOnShutdown="on"
           action.resumeRetryCount="-1" action.resumeInterval="60")
}
EOF
}

@test "舊版設定還有未送出的暫存時，升級成功，補送的等級照白名單" {
    write_legacy_conf
    systemctl restart rsyslog
    logger -t lab-split -p user.err "MARK-OLD-WL"
    logger -t some-noise -p user.err "MARK-OLD-NOISE"
    logger -t some-noise -p user.warning "MARK-OLD-WARN"
    logger -t sudo -p auth.info "MARK-OLD-INFO"
    sleep 1
    install_syslog
    grep -q nas_pri /etc/rsyslog.d/90-nas-syslog.conf
    receiver_start
    systemctl restart rsyslog
    wait_mark MARK-OLD-WL
    wait_mark MARK-OLD-NOISE
    wait_mark MARK-OLD-WARN
    wait_mark MARK-OLD-INFO
    [ "$(pri_of MARK-OLD-WL)" = 11 ]
    [ "$(pri_of MARK-OLD-NOISE)" = 12 ]
    [ "$(pri_of MARK-OLD-WARN)" = 12 ]
    [ "$(pri_of MARK-OLD-INFO)" = 38 ]
    ! grep -aq '^<>' "$S/received" || false
}

@test "還有未送出的暫存時改指向新的 NAS IP,設定照改，暫存送到新 IP" {
    install_syslog
    logger -t lab-uplink -p user.err "MARK-MV-WL"
    logger -t some-noise -p user.err "MARK-MV-NOISE"
    sleep 1
    receiver_start 127.0.0.2
    run bash /repo/syslog/install-syslog.sh here --nas 127.0.0.2 --port "$PORT" --timezone none
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q 'target="127.0.0.2"' /etc/rsyslog.d/90-nas-syslog.conf
    wait_mark MARK-MV-WL
    wait_mark MARK-MV-NOISE
    [ "$(pri_of MARK-MV-WL)" = 11 ]
    [ "$(pri_of MARK-MV-NOISE)" = 12 ]
    ! grep -aq '^<>' "$S/received" || false
}

@test "舊版升級與改目的地時都不停 rsyslog 或 syslog.socket,只 restart rsyslog" {
    receiver_start
    write_legacy_conf
    systemctl restart rsyslog
    : > "$S/calls"
    install_syslog
    run bash /repo/syslog/install-syslog.sh here --nas 127.0.0.2 --port "$PORT" --timezone none
    echo "$output"
    [ "$status" -eq 0 ]
    cat "$S/calls"
    ! grep -qE '^stop( |$)' "$S/calls" || false
    [ "$(grep -cE '^restart rsyslog$' "$S/calls")" -eq 2 ]
    grep -q 'target="127.0.0.2"' /etc/rsyslog.d/90-nas-syslog.conf
}

@test "換設定途中失敗，還原舊設定並重新啟動 rsyslog" {
    install_syslog
    sed -i 's/<%\$\.nas_pri%>/<%PRI%>/' /etc/rsyslog.d/90-nas-syslog.conf
    cp -a /etc/rsyslog.d/90-nas-syslog.conf "$S/old.conf"
    receiver_start
    systemctl restart rsyslog
    cat > "$S/install" <<'F'
#!/bin/bash
for a in "$@"; do :; done
[ "$a" != /etc/rsyslog.d/90-nas-syslog.conf ] || { : > "$a"; exit 1; }
exec /usr/bin/install "$@"
F
    chmod +x "$S/install"
    run bash /repo/syslog/install-syslog.sh here --nas 127.0.0.1 --port "$PORT" --timezone none
    echo "$output"
    [ "$status" -ne 0 ]
    rm -f "$S/install"
    cmp /etc/rsyslog.d/90-nas-syslog.conf "$S/old.conf"
    p="$(cat /run/rsyslogd.pid)"
    [ -d "/proc/$p" ]
    ! grep -q '^State:[[:space:]]*Z' "/proc/$p/status" || false
}

wrap_first_service_op() {
    mv "$S/systemctl" "$S/systemctl.real"
    cat > "$S/systemctl" <<F
#!/bin/bash
case "\$1" in ${2:-stop|restart}) ;; *) exec "$S/systemctl.real" "\$@" ;; esac
[ ! -e "$S/first-op" ] || exec "$S/systemctl.real" "\$@"
echo "\$*" > "$S/first-op"
$1
F
    chmod +x "$S/systemctl"
}

rsyslog_running() {
    local p
    p="$(cat /run/rsyslogd.pid)"
    [ -d "/proc/$p" ]
    ! grep -q '^State:[[:space:]]*Z' "/proc/$p/status" || false
}

socket_not_left_stopped() {
    awk '$1 == "stop" && /syslog\.socket/ {s = 1} ($1 == "start" || $1 == "restart") && /syslog\.socket/ {s = 0} END {exit s}' "$S/calls"
}

prepare_upgrade() {
    receiver_start
    write_legacy_conf
    cp -a /etc/rsyslog.d/90-nas-syslog.conf "$S/old.conf"
    systemctl restart rsyslog
    : > "$S/calls"
}

@test "升級時第一個服務操作失敗就中止，還原舊設定、rsyslog 照常執行" {
    prepare_upgrade
    wrap_first_service_op 'case "$*" in *syslog.socket*) ;; *) kill "$(cat /run/rsyslogd.pid)"; sleep 1 ;; esac; exit 1'
    run bash /repo/syslog/install-syslog.sh here --nas 127.0.0.1 --port "$PORT" --timezone none
    echo "$output"; cat "$S/first-op" "$S/calls"
    [ "$status" -ne 0 ]
    cmp /etc/rsyslog.d/90-nas-syslog.conf "$S/old.conf"
    rsyslog_running
    socket_not_left_stopped
}

@test "升級途中被 SIGTERM 中斷，還原舊設定、rsyslog 和 syslog.socket 都恢復" {
    prepare_upgrade
    wrap_first_service_op '"$S/systemctl.real" "$@"; kill -TERM "$PPID"; exit 0'
    run bash /repo/syslog/install-syslog.sh here --nas 127.0.0.2 --port "$PORT" --timezone none
    echo "$output"; cat "$S/first-op" "$S/calls"
    [ "$status" -ne 0 ]
    cmp /etc/rsyslog.d/90-nas-syslog.conf "$S/old.conf"
    rsyslog_running
    socket_not_left_stopped
    [ "$(grep -cE '^restart rsyslog$' "$S/calls")" -eq 2 ]
    logger -t some-noise -p user.err "MARK-ROLLBACK-OLD-DEST"
    wait_mark MARK-ROLLBACK-OLD-DEST
}

@test "斷線時升級被中斷而還原，提醒重跑，重跑後送出中斷前的暫存" {
    write_legacy_conf
    systemctl restart rsyslog
    for i in $(seq -w 5); do logger -t some-noise -p user.err "MARK-RB-$i"; done
    sleep 1
    wrap_first_service_op '"$S/systemctl.real" "$@"; sleep 1; kill -TERM "$PPID"; exit 0' restart
    run bash /repo/syslog/install-syslog.sh here --nas 127.0.0.1 --port "$PORT" --timezone none
    echo "$output"
    [ "$status" -ne 0 ]
    ls /var/spool/rsyslog/nas_fwd.out.*
    [[ $output == *"重跑"*"補送"* ]]
    receiver_start
    install_syslog
    [[ $output != *"重跑"* ]]
    for i in $(seq 5); do wait_mark "MARK-RB-$i"; done
    sleep 1
    [ "$(grep -ac MARK-RB- "$S/received")" = 5 ]
    [ "$(pri_of MARK-RB-5)" = 12 ]
}

@test "在 enable rsyslog 時被 SIGTERM 中斷，還原舊設定、不重啟原本的 rsyslog" {
    prepare_upgrade
    p="$(cat /run/rsyslogd.pid)"
    wrap_first_service_op 'kill -TERM "$PPID"; exit 0' enable
    run bash /repo/syslog/install-syslog.sh here --nas 127.0.0.1 --port "$PORT" --timezone none
    echo "$output"; cat "$S/first-op" "$S/calls"
    [ "$status" -ne 0 ]
    [ "$(cat "$S/first-op")" = "enable rsyslog" ]
    cmp /etc/rsyslog.d/90-nas-syslog.conf "$S/old.conf"
    ! grep -qE '^restart( |$)' "$S/calls" || false
    [ "$(cat /run/rsyslogd.pid)" = "$p" ]
    rsyslog_running
}

wrap_rsyslogd() {
    mv "$S/rsyslogd" "$S/rsyslogd.real"
    cat > "$S/rsyslogd" <<F
#!/bin/bash
echo "rsyslogd \$*" >> "$S/calls"
$1
exec "$S/rsyslogd.real" "\$@"
F
    chmod +x "$S/rsyslogd"
}

@test "換設定時先用 rsyslogd -N1 檢查，通過才 restart rsyslog" {
    prepare_upgrade
    wrap_rsyslogd ''
    install_syslog
    cat "$S/calls"
    n="$(grep -nE '^rsyslogd .*-N1' "$S/calls" | head -n1 | cut -d: -f1)"
    r="$(grep -nE '^restart rsyslog$' "$S/calls" | head -n1 | cut -d: -f1)"
    [ -n "$n" ] && [ -n "$r" ] && [ "$n" -lt "$r" ]
}

@test "rsyslogd -N1 檢查失敗時中止，還原舊設定、rsyslog 照常執行" {
    prepare_upgrade
    wrap_rsyslogd 'case "$*" in *-N1*) ! grep -q nas_pri /etc/rsyslog.d/90-nas-syslog.conf || exit 1 ;; esac'
    run bash /repo/syslog/install-syslog.sh here --nas 127.0.0.1 --port "$PORT" --timezone none
    echo "$output"; cat "$S/calls"
    [ "$status" -ne 0 ]
    cmp /etc/rsyslog.d/90-nas-syslog.conf "$S/old.conf"
    rsyslog_running
    ! grep -qE '^restart( |$)' "$S/calls" || false
}

@test "還原舊設定失敗時保留備份並報錯，不重新啟動 rsyslog" {
    prepare_upgrade
    cat > "$S/cp" <<'F'
#!/bin/bash
for a in "$@"; do :; done
[ "$a" != /etc/rsyslog.d/90-nas-syslog.conf ] || exit 1
exec /bin/cp "$@"
F
    chmod +x "$S/cp"
    wrap_first_service_op 'exit 1'
    run bash /repo/syslog/install-syslog.sh here --nas 127.0.0.1 --port "$PORT" --timezone none
    echo "$output"; cat "$S/first-op" "$S/calls"
    [ "$status" -ne 0 ]
    ! grep -qE '^restart( |$)' "$S/calls" || false
    rsyslog_running
    kept=0
    for f in $(printf '%s\n' "$output" | grep -oE '/[A-Za-z0-9._/-]+'); do
        if [ -f "$f" ] && cmp -s "$f" "$S/old.conf"; then kept=1; rm -f "$f"; fi
    done
    [ "$kept" -eq 1 ]
}

@test "白名單檔不存在時中止，不寫設定" {
    mkdir "$S/repo"
    cp /repo/syslog/install-syslog.sh "$S/repo/"
    run bash "$S/repo/install-syslog.sh" here --nas 127.0.0.1 --port "$PORT" --timezone none
    echo "$output"
    [ "$status" -ne 0 ]
    [ ! -e /etc/rsyslog.d/90-nas-syslog.conf ]
}

@test "白名單檔是空的或有不合法的 tag 時中止，不寫設定" {
    mkdir "$S/repo"
    cp /repo/syslog/install-syslog.sh "$S/repo/"
    printf '\n' > "$S/repo/alert-tags.conf"
    run bash "$S/repo/install-syslog.sh" here --nas 127.0.0.1 --port "$PORT" --timezone none
    echo "$output"
    [ "$status" -ne 0 ]
    [ ! -e /etc/rsyslog.d/90-nas-syslog.conf ]
    printf 'lab-uplink\nbad" or 1\n' > "$S/repo/alert-tags.conf"
    run bash "$S/repo/install-syslog.sh" here --nas 127.0.0.1 --port "$PORT" --timezone none
    echo "$output"
    [ "$status" -ne 0 ]
    [ ! -e /etc/rsyslog.d/90-nas-syslog.conf ]
}

@test "遠端安裝時白名單檔和腳本一起複製" {
    cat > "$S/run" <<'R'
source /repo/syslog/install-syslog.sh
r_ssh() { case "$*" in *mktemp*) echo /tmp/rd ;; esac; }
r_ssh_in() { :; }
r_scp() { shift 2; printf '%s\n' "$@" > "$S/scp-args"; }
T_HOST=(a); T_USER=(""); T_SHOW=(u@a); T_ROOT=(1)
NAS_HOST=127.0.0.1; PORT=514; TZONE=none
run_on 0
R
    run bash "$S/run"
    echo "$output"
    cat "$S/scp-args"
    grep -qx /repo/syslog/install-syslog.sh "$S/scp-args"
    grep -qx /repo/syslog/alert-tags.conf "$S/scp-args"
}

send_line() { logger -t "$1" -p "$2" -- "$3"; }

@test "同一次 SSH 登入只送 Accepted 與 session closed" {
    receiver_start
    install_syslog
    local tag
    for tag in sshd sshd-session; do
        send_line $tag auth.info "Accepted publickey for alice from 192.0.2.9 port 50000 ssh2: ED25519 SHA256:KEEP-$tag"
        send_line $tag authpriv.info "pam_unix(sshd:session): session opened for user alice(uid=5001) by alice(uid=0)"
        send_line $tag auth.info "Received disconnect from 192.0.2.9 port 50000:11: disconnected by user"
        send_line $tag auth.info "Disconnected from user alice 192.0.2.9 port 50000"
        send_line $tag authpriv.info "pam_unix(sshd:session): session closed for user alice"
    done
    send_line systemd-logind auth.info "New session '42' of user 'alice' with class 'user' and type 'tty'."
    send_line systemd-logind auth.info "New session 42 of user alice."
    send_line systemd-logind auth.info "Session 42 logged out. Waiting for processes to exit."
    send_line systemd-logind auth.info "Removed session 42."
    send_line systemd-logind auth.info "The system will reboot now!"
    wait_mark "The system will reboot now!"
    [ "$(grep -ac 'Accepted publickey' "$S/received")" -eq 2 ]
    [ "$(grep -ac 'session closed for user alice' "$S/received")" -eq 2 ]
    ! grep -aE 'session opened|disconnected by user|Disconnected from user|New session|logged out|Removed session' "$S/received" || false
}

@test "SSH 失敗、preauth、sudo 與其他登入紀錄一行都不少" {
    receiver_start
    install_syslog
    local lines=(
        "sshd-session|auth.info|Failed password for alice from 192.0.2.9 port 50001 ssh2"
        "sshd-session|auth.info|Failed password for invalid user Disconnected from user x from 192.0.2.9 port 50002 ssh2"
        "sshd-session|auth.info|Invalid user Disconnected from user bob 192.0.2.9 port 50003 from 192.0.2.9 port 50003"
        "sshd-session|auth.info|Failed password for invalid user connect_to unknown host from 192.0.2.9 port 50014 ssh2"
        "sshd-session|auth.info|Invalid user connect_to unknown host from 192.0.2.9 port 50015"
        "sshd-session|auth.info|Failed publickey for alice from 192.0.2.9 port 50004 ssh2: ED25519 SHA256:x"
        "sshd-session|auth.info|Disconnected from authenticating user alice 192.0.2.9 port 50005 [preauth]"
        "sshd-session|auth.info|Disconnected from invalid user bob 192.0.2.9 port 50006 [preauth]"
        "sshd-session|auth.info|Disconnected from user alice 192.0.2.9 port 50007 [preauth]"
        "sshd-session|auth.info|Received disconnect from 192.0.2.9 port 50008:11: disconnected by user [preauth]"
        "sshd-session|auth.info|Received disconnect from 192.0.2.9 port 50009:11: Bye Bye"
        "sshd-session|auth.info|Connection closed by authenticating user alice 192.0.2.9 port 50010 [preauth]"
        "sshd-session|auth.info|Connection closed by 192.0.2.9 port 50011"
        "sshd-session|authpriv.notice|pam_unix(sshd:auth): authentication failure; logname= uid=0 euid=0 tty=ssh ruser= rhost=192.0.2.9 user=alice"
        "sshd-session|auth.warning|Disconnected from user alice 192.0.2.9 port 50012"
        "sudo|authpriv.notice|alice : TTY=pts/0 ; PWD=/ ; USER=root ; COMMAND=/usr/bin/id"
        "sudo|authpriv.info|pam_unix(sudo:session): session opened for user root(uid=0) by alice(uid=5001)"
        "login|authpriv.info|pam_unix(login:session): session opened for user alice(uid=5001) by alice(uid=0)"
        "other|auth.info|Disconnected from user alice 192.0.2.9 port 50013"
        "other|auth.info|Removed session 43."
        "systemd-logind|auth.warning|Removed session 44."
        "systemd-logind|auth.info|Failed to start session: New session 45 of user alice."
        "CRON|authpriv.info|pam_unix(cron:session): session opened for user root(uid=0) by root(uid=0)"
    )
    local l tag pri msg
    for l in "${lines[@]}"; do
        IFS='|' read -r tag pri msg <<< "$l"
        send_line "$tag" "$pri" "$msg"
    done
    for l in "${lines[@]}"; do
        msg="${l#*|*|}"
        for _ in $(seq 50); do grep -aFq -- "${l%%|*}: $msg" "$S/received" && break; sleep 0.1; done
        grep -aFq -- "${l%%|*}: $msg" "$S/received" || { echo "遺失:$l"; false; }
    done
}

@test "sshd 轉接時解析不到名稱的錯誤只留本機" {
    receiver_start
    install_syslog
    send_line sshd auth.err "error: connect_to : unknown host (No address associated with hostname)"
    send_line sshd-session auth.err "error: connect_to nohost: unknown host (Name or service not known)"
    send_line sshd auth.err "error: connect_to 192.0.2.1 port 22: failed."
    wait_mark "connect_to 192.0.2.1"
    ! grep -a 'unknown host' "$S/received" || false
}

@test "overlayfs 的 xino 例行警告只留本機，其他 kernel 警告照送" {
    receiver_start
    install_syslog
    send_line kernel user.warning "overlayfs: fs on '/var/lib/x/7763/fs' does not support file handles, falling back to xino=off."
    send_line kernel user.warning "message repeated 3 times: [ overlayfs: fs on '/var/lib/x/7763/fs' does not support file handles, falling back to xino=off.]"
    send_line kernel user.warning "overlayfs: upper fs does not support tmpfile. KEEP-1"
    send_line kernel user.err "overlayfs: fs on '/KEEP-2' does not support file handles, falling back to xino=off."
    send_line other user.warning "overlayfs: fs on '/KEEP-3' does not support file handles, falling back to xino=off."
    send_line kernel user.warning "KEEP-4 overlayfs: fs on '/x' does not support file handles, falling back to xino=off."
    for m in 1 2 3 4; do wait_mark "KEEP-$m"; done
    ! grep -aF '/var/lib/x/' "$S/received" || false
}
