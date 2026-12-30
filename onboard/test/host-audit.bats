#!/usr/bin/env bats

load helper

setup() {
    common_setup
    dropin=/etc/systemd/system/auditd.service.d/nas-killmode.conf
    filter=/etc/rsyslog.d/40-nas-audit-filter.conf
    real_rsyslogd="$(command -v rsyslogd || true)"
    stub rsyslogd
    rules=/etc/audit/rules.d/50-nas-audit.rules
    plugin=/etc/audit/plugins.d/syslog.conf
    history_file=/etc/profile.d/nas-history.sh
    cp /etc/bash.bashrc "$T/bashrc"
    mkdir -p /etc/audit/{plugins.d,rules.d}
    printf 'active = no\npath = /sbin/audisp-syslog\nargs = LOG_INFO\n' > "$plugin"
    cp "$plugin" "$T/original"
    stub apt-get
    stub systemctl '[ "$*" != "restart auditd" ]'
    stub service
    stub augenrules
    stub auditctl 'case "$1" in -s) echo "enabled 1";; -v) echo "auditctl version 4.1.2";; -l) cat /etc/audit/rules.d/50-nas-audit.rules;; esac'
    stub pgrep
    stub cat 'if [ "$1" = /proc/cmdline ]; then echo "audit=1"; else exec /bin/cat "$@"; fi'
    setup_done
}

teardown() {
    setup_ok || return 0
    restore "$T/bashrc" /etc/bash.bashrc
    rm -f "$dropin" "$filter" "$rules" "$plugin" /etc/audit/syslog.conf.bak-nas "$history_file"
    common_teardown
}

s() { bash /repo/onboard/host-audit.sh "$@"; }

@test "hostaudit:啟動 auditd 前載入 KillMode=mixed,缺檔時檢查失敗" {
    s here
    [ "$(cat "$dropin")" = $'[Service]\nKillMode=mixed' ]
    [[ "$(calls)" == *"systemctl daemon-reload"*"systemctl enable --now auditd"*"systemctl restart auditd"* ]]
    rm "$dropin"
    run s check
    [ "$status" -eq 1 ]
    [[ "$output" == *"$dropin"* ]]
}

@test "hostaudit:移除時先在 KillMode=mixed 下重啟 auditd,再刪除設定" {
    s here
    : > "$T/log/calls"
    s remove
    [ ! -e "$dropin" ]
    [[ "$(calls)" == *"systemctl restart auditd"*"systemctl daemon-reload"* ]]
    [[ "$(calls)" != *"systemctl daemon-reload"*"systemctl restart auditd"* ]]
}

@test "hostaudit:只監看存在的路徑,特定規則排在 /etc 前面" {
    s here
    [ "$(head -n 2 "$rules")" = $'-b 8192\n-a always,exclude -F msgtype=BPF' ]
    for key in sudoers sshd account systemd; do
        sed '/-k etc-change/,$d' "$rules" | grep -q -- "-k $key-change$"
    done
    grep -qx -- '-w /etc -p wa -k etc-change' "$rules"
    while read -r flag path rest; do
        [ "$flag" != -w ] || [ -e "$path" ]
    done < "$rules"
    if [ -d /lib/systemd/system ]; then
        grep -Fxq -- "-w $(readlink -f /lib/systemd/system) -p wa -k systemd-change" "$rules"
    fi
    ! grep -Eq -- 'execve|-e 2' "$rules" || false
}

@test "hostaudit:轉送前驗證並載入稽核過濾設定,缺檔時檢查失敗" {
    s here
    grep -Fxq 'if ($programname == "audispd" or $programname == "audisp-syslog") and not (re_match($msg, "type=(SYSCALL|PATH|CWD|PROCTITLE|CONFIG_CHANGE|DAEMON_[A-Z_]+) ") and not re_match($msg, "type=SYSCALL .*key=\"?\\(null\\)")) then stop' "$filter"
    if [ -n "$real_rsyslogd" ]; then
        printf 'include(file="%s")\n*.* %s/messages\n' "$filter" "$T" > "$T/rsyslog.conf"
        "$real_rsyslogd" -N1 -f "$T/rsyslog.conf"
    fi
    [[ "$(calls)" == *"rsyslogd -N1"*"systemctl restart rsyslog"*"systemctl enable --now auditd"* ]]
    rm "$filter"
    run s check
    [ "$status" -eq 1 ]
    [[ "$output" == *"$filter"* ]]
}

@test "hostaudit:過濾設定驗證失敗時還原且不啟用轉送" {
    stub rsyslogd 'exit 1'
    run s here
    [ "$status" -ne 0 ]
    [ ! -e "$filter" ]
    echo 'stop' > "$filter"
    run s here
    [ "$status" -ne 0 ]
    [ "$(cat "$filter")" = stop ]
    cmp "$plugin" "$T/original"
    [[ "$(calls)" != *"systemctl restart rsyslog"* ]]
}

@test "hostaudit:啟用轉送,保留原始設定,重新啟動被拒時用 service" {
    s here
    s here
    cmp /etc/audit/syslog.conf.bak-nas "$T/original"
    [ ! -e "$plugin.bak-nas" ]
    grep -qx 'active = yes' "$plugin"
    grep -Fxq 'path = /sbin/audisp-syslog' "$plugin"
    grep -qx 'args = LOG_INFO LOG_AUTHPRIV interpret' "$plugin"
    calls | grep -q 'systemctl enable --now auditd'
    calls | grep -q 'service auditd restart'
    ! calls | grep -q 'augenrules --load' || false
    calls | grep -q 'apt-get .*install audispd-plugins'
}

@test "hostaudit:--no-forward 關閉轉送,檢查不通過" {
    s here
    s here --no-forward
    grep -qx 'active = no' "$plugin"
    run s check
    [ "$status" -eq 1 ]
}

@test "hostaudit:sh 安全,互動 bash 保留原有指令且只追加一次" {
    s here
    run sh -c '. /etc/profile.d/nas-history.sh'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    HISTFILE="$T/history" bash --norc -ic '
        PROMPT_COMMAND="seen=yes;"
        . /etc/profile.d/nas-history.sh
        . /etc/profile.d/nas-history.sh
        [[ $HISTTIMEFORMAT == "%F %T " ]] &&
        shopt -q histappend &&
        [[ $PROMPT_COMMAND == "$(printf "seen=yes;\nhistory -a")" ]] &&
        eval "$PROMPT_COMMAND" && [[ $seen == yes ]]'
}

@test "hostaudit:重跑不重複加入 bashrc,移除時清理規則與轉送" {
    s here
    s here
    [ "$(grep -Fc "$history_file" /etc/bash.bashrc)" -eq 1 ]
    : > "$T/log/calls"
    s remove
    [ ! -e "$filter" ]
    calls | grep -qx "systemctl restart rsyslog"
    [ ! -e "$history_file" ]
    [ ! -e "$rules" ]
    cmp "$T/bashrc" /etc/bash.bashrc
    grep -qx 'active = no' "$plugin"
    ! calls | grep -q 'augenrules --load'
}

@test "hostaudit:檢查程序與核心規則,漏掉 key 時安裝也失敗" {
    s here
    run s check
    [ "$status" -eq 0 ]
    [ "${#lines[@]}" -eq 1 ]
    stub pgrep 'exit 1'
    run s check
    [ "$status" -eq 1 ]
    stub pgrep
    stub auditctl 'if [ "$1" = -s ]; then echo "enabled 1"; else sed /account-change/d /etc/audit/rules.d/50-nas-audit.rules; fi'
    for cmd in check here; do
        run s "$cmd"
        [ "$status" -eq 1 ]
        [[ "$output" == *account-change* ]]
    done
}

@test "hostaudit:核心未支援時停止" {
    stub auditctl 'echo "enabled 0"'
    run s here
    [ "$status" -ne 0 ]
    [[ "$output" == *不支援* ]]
    stub auditctl 'exit 1'
    run s here
    [ "$status" -ne 0 ]
    [[ "$output" == *不支援* ]]
    stub cat 'if [ "$1" = /proc/cmdline ]; then echo "quiet audit=0 splash"; else exec /bin/cat "$@"; fi'
    run s here
    [ "$status" -ne 0 ]
    [[ "$output" == *audit=0* ]]
}

@test "hostaudit:dry-run 在 syslog 之後執行,verify 可單獨跳過" {
    run bash /repo/onboard/onboard.sh here --config /repo/onboard/onboard.conf.example --class cluster --name node-01 --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *syslog/install-syslog.sh*onboard/host-audit.sh* ]]
    skip_list=hostname,admin,tailscale,timesync,ldap,folders,docker,rootless,syslog,monitor,audit
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --skip "$skip_list"
    [ "$status" -ne 0 ]
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --skip "$skip_list,hostaudit"
    [ "$status" -eq 0 ]
}

@test "hostaudit:重新啟動後規則沒載入時才自己載入,並檢查 BPF 排除規則" {
    stub augenrules ": > '$T/loaded'"
    stub auditctl "case \"\$1\" in -s) echo 'enabled 1';; -l) [ ! -e '$T/loaded' ] || cat $rules;; esac"
    run s here
    [ "$status" -eq 0 ]
    [ "$(calls | grep -c 'augenrules --load')" -eq 1 ]
    stub auditctl "case \"\$1\" in -s) echo 'enabled 1';; -l) grep -v msgtype=BPF $rules;; esac"
    run s check
    [ "$status" -eq 1 ]
}

@test "hostaudit:auditd 3.x 的外掛只給兩個參數" {
    stub auditctl 'case "$1" in -s) echo "enabled 1";; -v) echo "auditctl version 3.1.2";; -l) cat /etc/audit/rules.d/50-nas-audit.rules;; esac'
    run s here
    [ "$status" -eq 0 ]
    grep -qx 'args = LOG_INFO LOG_AUTHPRIV' "$plugin"
}
