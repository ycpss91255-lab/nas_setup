#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"; export S
    cp /usr/sbin/rsyslogd "$S/rsyslogd"
    export PATH="$S:$PATH"
    mkdir -p /run/systemd/system
    cat > "$S/systemctl" <<'F'
#!/bin/bash
case "$1" in restart|stop) ;; *) exit 0 ;; esac
stop_rsyslog() {
    local p; p="$(cat /run/rsyslogd.pid 2>/dev/null)" || return 0
    [ -n "$p" ] || return 0
    kill "$p" 2>/dev/null
    for _ in $(seq 100); do
        [ -d "/proc/$p" ] || return 0
        grep -q '^State:[[:space:]]*Z' "/proc/$p/status" 2>/dev/null && return 0
        sleep 0.1
    done
    echo "rsyslogd($p)停不掉" >&2
    return 1
}
stop_rsyslog || exit 1
[ "$1" = restart ] || exit 0
rm -f /dev/log /run/rsyslogd.pid
rsyslogd >/dev/null 2>&1 3>&-
for _ in $(seq 50); do [ -S /dev/log ] && break; sleep 0.1; done
F
    chmod +x "$S/systemctl"
}

teardown() {
    local rc=0
    systemctl stop rsyslog || rc=$?
    rm -f /etc/rsyslog.d/90-nas-syslog.conf /etc/systemd/system/rsyslog.service.d/10-nas-network-online.conf /var/spool/rsyslog/nas_fwd*
    if [ -d "$S/spool-orig" ]; then rm -rf /var/spool/rsyslog; mv "$S/spool-orig" /var/spool/rsyslog; fi
    chown syslog:adm /var/spool/rsyslog
    rm -rf "$S"
    return "$rc"
}

install_syslog() {
    run bash /repo/syslog/install-syslog.sh here --nas 192.0.2.10 --timezone none
    echo "$output"
    [ "$status" -eq 0 ]
    for i in 1 2 3; do logger -p auth.err "message $i"; done
    sleep 1
}

queue_files() { ls /var/spool/rsyslog/nas_fwd* 2>/dev/null; }

@test "暫存目錄由腳本建立時,NAS 斷線的紀錄要能落盤" {
    mv /var/spool/rsyslog "$S/spool-orig"
    install_syslog
    systemctl restart rsyslog
    ls -la /var/spool/rsyslog
    [ -n "$(queue_files)" ]
}

@test "暫存目錄原本是 root 的也要能落盤" {
    chown root:root /var/spool/rsyslog
    install_syslog
    systemctl restart rsyslog
    ls -la /var/spool/rsyslog
    [ -n "$(queue_files)" ]
}

@test "移除時還沒送出的紀錄不會被 rsyslog 寫回來" {
    install_syslog
    run bash /repo/syslog/remove-syslog.sh here
    echo "$output"; ls -la /var/spool/rsyslog
    [ "$status" -eq 0 ]
    [ ! -e /etc/rsyslog.d/90-nas-syslog.conf ]
    [ -z "$(queue_files)" ]
}

@test "測試用的 systemctl 停得掉 rsyslogd(rootless docker 下主機 AppArmor 不擋)" {
    install_syslog
    p="$(cat /run/rsyslogd.pid)"
    run systemctl stop rsyslog
    [ "$status" -eq 0 ]
    [ ! -d "/proc/$p" ] || grep -q '^State:[[:space:]]*Z' "/proc/$p/status" 2>/dev/null || [ ! -d "/proc/$p" ]
}
