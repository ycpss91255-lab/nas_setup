#!/usr/bin/env bats

load helper

S=/repo/onboard/system-clean.sh
CONF=/etc/systemd/journald.conf.d/90-lab-limit.conf
SERVICE=/etc/systemd/system/lab-apt-clean.service
TIMER=/etc/systemd/system/lab-apt-clean.timer

setup() {
    common_setup
    clean
    stub systemctl
    setup_done
}
clean() { rm -f "$CONF" "$SERVICE" "$TIMER"; }
teardown() { setup_ok || return 0; clean; common_teardown; }
service_cmd() { sed -n "s/^ExecStart=\/bin\/sh -c '\(.*\)'\$/\1/p" "$SERVICE"; }

@test "system-clean:here 設 journald 上限、裝每週的 apt 快取清理" {
    run bash "$S" here
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'SystemMaxUse=500M' "$CONF"
    [ "$(stat -c %a "$CONF")" = 644 ]
    grep -qx 'OnCalendar=weekly' "$TIMER"
    grep -qx 'Persistent=true' "$TIMER"
    [ "$(service_cmd | grep -c '/usr/bin/apt-get clean')" -eq 1 ]
    calls | grep -qx 'systemctl restart systemd-journald.service'
    calls | grep -qx 'systemctl enable --now lab-apt-clean.timer'
}

@test "system-clean:重跑 here 不重啟 journald" {
    bash "$S" here
    : > "$T/log/calls"
    run bash "$S" here
    [ "$status" -eq 0 ]
    ! calls | grep -q 'restart' || false
}

@test "system-clean:journald 重啟失敗時 here 失敗，重跑會再重啟" {
    stub systemctl '[ "$1" != restart ]'
    run bash "$S" here
    [ "$status" -ne 0 ]
    stub systemctl
    : > "$T/log/calls"
    run bash "$S" here
    [ "$status" -eq 0 ]
    calls | grep -qx 'systemctl restart systemd-journald.service'
}

@test "system-clean:服務清掉 apt 下載的套件檔" {
    bash "$S" here
    touch /var/cache/apt/archives/lab-test_1_all.deb
    run sh -c "$(service_cmd)"
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e /var/cache/apt/archives/lab-test_1_all.deb ]
}

@test "system-clean:apt 鎖被占用時服務不失敗，記一行警告" {
    bash "$S" here
    python3 -c 'import fcntl,os,sys,time
f=os.open("/var/cache/apt/archives/lock", os.O_RDWR|os.O_CREAT, 0o640)
fcntl.lockf(f, fcntl.LOCK_EX)
open(sys.argv[1],"w").close()
time.sleep(30)' "$T/locked" 3>&- &
    holder=$!
    for _ in $(seq 100); do [ -e "$T/locked" ] && break; sleep .1; done
    run sh -c "$(service_cmd)"
    kill "$holder"
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^<4>' <<< "$output"
}

@test "system-clean:check 通過與失敗" {
    run bash "$S" check
    [ "$status" -ne 0 ]
    bash "$S" here
    run bash "$S" check
    echo "$output"
    [ "$status" -eq 0 ]
    echo 'SystemMaxUse=4G' >> "$CONF"
    run bash "$S" check
    [ "$status" -ne 0 ]
}

@test "system-clean:check 在計時器沒啟用時失敗" {
    bash "$S" here
    stub systemctl '[ "$1" != is-enabled ]'
    run bash "$S" check
    [ "$status" -ne 0 ]
}

@test "system-clean:remove 移除設定並重啟 journald" {
    bash "$S" here
    : > "$T/log/calls"
    run bash "$S" remove
    [ "$status" -eq 0 ]
    [ ! -e "$CONF" ] && [ ! -e "$SERVICE" ] && [ ! -e "$TIMER" ]
    calls | grep -qx 'systemctl disable --now lab-apt-clean.timer'
    calls | grep -qx 'systemctl restart systemd-journald.service'
}

@test "system-clean:不碰 Docker、家目錄與使用者資料" {
    [ -f "$S" ]
    ! grep -Eq 'docker|/home|rootless-docker' <(sed -n '/^usage/,/^}/!p' "$S") || false
}
