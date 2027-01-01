#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"; export S
    export PATH="$S:$PATH"
    printf '#!/bin/bash\nexit 0\n' | tee "$S/rsyslogd" "$S/logger" > "$S/systemctl"
    cat > "$S/timedatectl" <<'F'
#!/bin/bash
echo "$*" >> "$S/calls"
case "$*" in
    *Timezone*) echo Asia/Taipei ;;
    *NTPSynchronized*) [ "$SYNC" = none ] && exit 1; echo "$SYNC" ;;
esac
F
    chmod +x "$S"/*
    mkdir -p /etc/rsyslog.d
}

teardown() { rm -rf "$S"; rm -f /etc/rsyslog.d/90-nas-syslog.conf /etc/systemd/system/rsyslog.service.d/10-nas-network-online.conf /var/spool/rsyslog/nas_fwd.qi; }

install_with() { export SYNC="$1"; run bash /repo/syslog/install-syslog.sh here --nas 192.0.2.10 --timezone none; echo "$output"; }

@test "時間沒有同步時警告,但照常裝完、不改校時設定" {
    install_with no
    [ "$status" -eq 0 ]
    [[ "$output" == *警告*時間*同步* ]]
    [ -f /etc/rsyslog.d/90-nas-syslog.conf ]
    if grep -q set- "$S/calls"; then false; fi
}

@test "時間已同步或查不到時不警告" {
    install_with yes
    [ "$status" -eq 0 ]
    [[ "$output" != *同步* ]]
    install_with none
    [ "$status" -eq 0 ]
    [[ "$output" != *同步* ]]
}

@test "check 會列出時間有沒有同步" {
    export SYNC=no
    run bash /repo/syslog/install-syslog.sh check
    echo "$output"
    [[ "$output" == *"時間同步"*$'\n'"no"* ]]
}

change_timezone_only() {
    mkdir -p /run/systemd/system
    install_with yes
    [ "$status" -eq 0 ]
    export FAIL_AT="$1"
    cat > "$S/rsyslogd" <<'F'
#!/bin/bash
echo "rsyslogd $*" >> "$S/steps"
if [ "$FAIL_AT" = check ]; then echo "設定檔語法錯誤" >&2; exit 1; fi
F
    cat > "$S/systemctl" <<'F'
#!/bin/bash
[ "$1" = restart ] || exit 0
echo "$*" >> "$S/steps"
[ "$FAIL_AT" != restart ]
F
    run bash /repo/syslog/install-syslog.sh here --nas 192.0.2.10 --timezone UTC
    echo "$output"
    grep -qx 'set-timezone UTC' "$S/calls"
}

@test "只改時區時，設定檢查失敗會顯示檢查輸出且不重新啟動" {
    change_timezone_only check
    [ "$status" -ne 0 ]
    [ "$(cat "$S/steps")" = 'rsyslogd -N1' ]
    [[ "$output" == *"設定檔語法錯誤"*"時區已經改好，修正設定後要自己執行 sudo systemctl restart rsyslog"* ]]
}

@test "只改時區時，重新啟動失敗會報錯並提示手動指令" {
    change_timezone_only restart
    [ "$status" -ne 0 ]
    [[ "$output" == *"重新啟動 rsyslog 失敗。時區已經改好，修正設定後要自己執行 sudo systemctl restart rsyslog"* ]]
}

@test "只改時區時，設定只檢查一次，通過後才重新啟動" {
    change_timezone_only none
    [ "$status" -eq 0 ]
    [ "$(cat "$S/steps")" = $'rsyslogd -N1\nrestart rsyslog' ]
}

@test "網路就緒設定只在寫入與移除時重新載入" {
    local file=/etc/systemd/system/rsyslog.service.d/10-nas-network-online.conf
    rm -f "$file"
    mkdir -p /run/systemd/system
    printf 'echo "$*" >> "$S/units"\n' >> "$S/systemctl"
    sed -i '/exit 0/d' "$S/systemctl"
    install_with yes
    [ "$status" -eq 0 ]
    diff - "$file" <<'UNIT'
[Unit]
Wants=network-online.target
After=network-online.target
UNIT
    install_with yes
    [ "$status" -eq 0 ]
    [ "$(grep -cx daemon-reload "$S/units")" = 1 ]
    bash /repo/syslog/remove-syslog.sh here
    [ ! -e "$file" ]
    [ "$(grep -cx daemon-reload "$S/units")" = 2 ]
}

@test "只剩網路就緒設定時仍能檢查及移除" {
    local file=/etc/systemd/system/rsyslog.service.d/10-nas-network-online.conf
    install_with yes
    [ "$status" = 0 ]
    rm /etc/rsyslog.d/90-nas-syslog.conf
    run bash /repo/syslog/install-syslog.sh check
    [ "$status" = 0 ]
    [[ "$output" == *"$file"*After=network-online.target* ]]
    bash /repo/syslog/remove-syslog.sh here
    [ ! -e "$file" ]
}

@test "移除說明列出網路就緒設定" {
    run bash /repo/syslog/remove-syslog.sh --help
    [ "$status" = 0 ]
    [[ "$output" == *"/etc/systemd/system/rsyslog.service.d/10-nas-network-online.conf"* ]]
}

@test "只移除 drop-in 也清理佇列和空目錄並顯示完成" {
    local dir=/etc/systemd/system/rsyslog.service.d
    mkdir -p "$dir" /var/spool/rsyslog
    touch "$dir/10-nas-network-online.conf" /var/spool/rsyslog/nas_fwd.qi
    run bash /repo/syslog/remove-syslog.sh here
    [ "$status" = 0 ]
    [ ! -e /var/spool/rsyslog/nas_fwd.qi ]
    [ ! -d "$dir" ]
    [[ "$output" == *移除完成* ]]
}
