#!/usr/bin/env bats

load helper

setup() {
    common_setup
    dropin=/etc/systemd/system/auditd.service.d/nas-killmode.conf
    filter=/etc/rsyslog.d/40-nas-audit-filter.conf
    nas=/etc/rsyslog.d/90-nas-syslog.conf
    mkdir -p /etc/rsyslog.d
    printf '%s\n' '    action(type="omfwd" target="127.0.0.1" port="16514" protocol="tcp"' '           queue.type="LinkedList" queue.filename="nas_fwd")' > "$nas"
    real_rsyslogd=""
    if command -v rsyslogd >/dev/null; then cp "$(command -v rsyslogd)" "$T/rsyslogd-test"; real_rsyslogd="$T/rsyslogd-test"; fi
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
    if [ -n "${syslog_pid:-}" ]; then
        kill "$syslog_pid" 2>/dev/null || true
        wait "$syslog_pid" || true
    fi
    if [ -f "$T/passwd" ]; then restore "$T/passwd" /etc/passwd; fi
    if [ -f "$T/root-ssh-created" ]; then rmdir /root/.ssh; fi
    if [ -f "$T/cron-dirs" ]; then
        while read -r dir; do rmdir "$dir"; done < "$T/cron-dirs"
    fi
    rm -f "$nas"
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

@test "hostaudit:重要路徑各有獨立 key,排在一般規則之前,一般規則只監看存在的路徑" {
    s here
    [ "$(head -n 2 "$rules")" = $'-b 8192\n-a always,exclude -F msgtype=BPF' ]
    [ "$(sed -n '3p' "$rules")" = -i ]
    for path in /etc/{sudoers,passwd,shadow,group,gshadow,ssh/sshd_config,nsswitch.conf,nftables.conf}; do
        path="$(readlink -f "$path")"
        [ "$(grep -Fxc -- "-w $path -p wa -k crit-$path" "$rules")" -eq 1 ]
    done
    for path in /etc/{sudoers.d,ssh/sshd_config.d,pam.d,sssd,nftables.d,audit}; do
        if [ -d "$path" ]; then
            path="$(readlink -f "$path")"
            [ "$(grep -Fxc -- "-w $path -p wa -k crit-$path" "$rules")" -eq 1 ]
        else
            ! grep -Fq -- "-w $path " "$rules" || false
        fi
    done
    ! grep -Eq -- '-k (sudoers|sshd|account)-change' "$rules" || false
    awk '$1=="-w" {if ($NF !~ /^crit-/) ordinary=1; else if (ordinary) exit 1}' "$rules"
    sed '/-k etc-change/,$d' "$rules" | grep -q -- '-k systemd-change$'
    grep -qx -- '-w /etc -p wa -k etc-change' "$rules"
    while read -r flag path _ _ _ key; do
        [ "$flag" != -w ] || [[ "$key" == crit-* ]] || [ -e "$path" ]
    done < "$rules"
    for path in /etc/systemd /lib/systemd/system /etc/crontab /etc/cron.{d,daily,hourly,weekly,monthly} /var/spool/cron; do
        [ -e "$path" ] || continue
        key=cron-change
        if [[ "$path" == */systemd* ]]; then key=systemd-change; fi
        grep -Fxq -- "-w $(readlink -f "$path") -p wa -k $key" "$rules"
    done
    ! grep -Eq -- 'execve|-e 2' "$rules" || false
}

@test "hostaudit:重要規則末尾監看 root 和可登入本機帳號的 authorized_keys,只需父目錄存在" {
    cp /etc/passwd "$T/passwd"
    if [ ! -d /root/.ssh ]; then
        mkdir /root/.ssh
        touch "$T/root-ssh-created"
    fi
    mkdir -p "$T"/{real,existing,system,blocked,disabled}/.ssh "$T/missing"
    ln -s "$T/real" "$T/home"
    touch "$T/existing/.ssh/authorized_keys"
    cat >> /etc/passwd <<EOF
boundary:x:1000:1000::$T/home:/bin/bash
existing:x:5003:5003::$T/existing:/bin/sh
system:x:999:999::$T/system:/bin/bash
blocked:x:5004:5004::$T/blocked:/usr/sbin/nologin
disabled:x:5005:5005::$T/disabled:/bin/false
missing:x:5006:5006::$T/missing:/bin/bash
EOF
    s here
    for path in /root "$T/real" "$T/existing"; do
        path="$path/.ssh/authorized_keys"
        grep -Fxq -- "-w $path -p wa -k crit-$path" "$rules"
    done
    for path in system blocked disabled missing; do
        ! grep -Fq "$T/$path/" "$rules" || false
    done
    awk '/authorized_keys$/ {keys=1} keys && /-k crit-/ && !/authorized_keys$/ {exit 1}' "$rules"
    sed '/-k etc-change/,$d' "$rules" | grep -Fq "crit-$T/real/.ssh/authorized_keys"
}

@test "hostaudit:刪除帳號與家目錄後 check 提示重跑,here 移除舊規則並重新載入" {
    cp /etc/passwd "$T/passwd"
    mkdir -p "$T/home/.ssh"
    echo "former:x:5003:5003::$T/home:/bin/bash" >> /etc/passwd
    s here
    path="$T/home/.ssh/authorized_keys"
    grep -Fq -- "-w $path " "$rules"
    cp "$rules" "$T/kernel"
    stub auditctl 'case "$1" in -s) echo "enabled 1";; -v) echo "auditctl version 4.1.2";; -l) cat "$T/kernel";; esac'
    stub augenrules 'cp /etc/audit/rules.d/50-nas-audit.rules "$T/kernel"'
    restore "$T/passwd" /etc/passwd
    rmdir "$T/home/.ssh" "$T/home"
    run s check
    [ "$status" -eq 1 ]
    [[ "$output" == *"$rules 和目前應有的內容不同，請重跑 host-audit.sh here"* ]]
    : > "$T/log/calls"
    s here
    ! grep -Fq "$path" "$rules" || false
    calls | grep -Fxq 'augenrules --load'
    cmp "$rules" "$T/kernel"
    s check
}

@test "hostaudit:refresh 只更新過期的規則,不重啟服務也不動轉送設定" {
    cp /etc/passwd "$T/passwd"
    mkdir -p "$T/home/.ssh"
    printf 'auditgone:x:2345:2345::%s:/bin/bash\n' "$T/home" >> /etc/passwd
    s here --no-forward
    before="$(cat "$plugin" "$filter" 2>/dev/null || true)"
    grep -Fq "$T/home/.ssh/authorized_keys" "$rules"
    restore "$T/passwd" /etc/passwd; cp /etc/passwd "$T/passwd"
    : > "$T/log/calls"
    run s refresh
    echo "$output"
    [ "$status" -eq 0 ]
    ! grep -Fq "$T/home/.ssh/authorized_keys" "$rules" || false
    [ "$(calls | grep -c '^augenrules --load$')" -eq 1 ]
    [ "$(calls | grep -Ec '^(systemctl|service|apt-get)')" -eq 0 ]
    [ "$(cat "$plugin" "$filter" 2>/dev/null || true)" = "$before" ]
    run s refresh
    [ "$status" -eq 0 ]
    [ "$(calls | grep -c '^augenrules --load$')" -eq 1 ]
}

@test "hostaudit:沒有規則檔時 refresh 不做事" {
    run s refresh
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$rules" ]
    [ -z "$(calls | grep '^augenrules' || true)" ]
}

@test "hostaudit:規則檔不存在也提示重跑" {
    s here
    mv "$rules" "$T/kernel"
    stub auditctl 'cat "$T/kernel"'
    run s check
    [ "$status" -eq 1 ]
    [[ "$output" == *"$rules 和目前應有的內容不同，請重跑 host-audit.sh here"* ]]
}

@test "hostaudit:核心仍有 cron-change 但少一條路徑時 check 和 here 都失敗" {
    for dir in /etc/cron.d /etc/cron.daily; do
        if [ ! -d "$dir" ]; then
            mkdir "$dir"
            echo "$dir" >> "$T/cron-dirs"
        fi
    done
    s here
    stub auditctl 'case "$1" in -s) echo "enabled 1";; -v) echo "auditctl version 4.1.2";; -l) grep -Fv -- "-w /etc/cron.d " /etc/audit/rules.d/50-nas-audit.rules;; esac'
    for cmd in check here; do
        run s "$cmd"
        [ "$status" -eq 1 ]
        [[ "$output" == *"核心稽核規則缺少 cron-change"*"/etc/cron.d"* ]]
    done
}

@test "hostaudit:核心以 path 和 dir 顯示監看路徑且目錄有尾斜線時 check 通過" {
    s here
    sed -E 's|^-w /etc -p wa -k |-a always,exit -F dir=/etc/ -F perm=wa -F key=|; s|^-w ([^ ]+) -p wa -k |-a always,exit -F path=\1 -F perm=wa -F key=|' "$rules" > "$T/kernel"
    stub auditctl 'cat "$T/kernel"'
    s check
}

@test "hostaudit:兩個帳號共用家目錄時規則檔的監看路徑不重複" {
    cp /etc/passwd "$T/passwd"
    mkdir -p "$T/shared/.ssh"
    printf '%s:x:%s:5003::%s:/bin/bash\n' first 5003 "$T/shared" second 5004 "$T/shared" >> /etc/passwd
    s here
    path="$T/shared/.ssh/authorized_keys"
    grep -Fxq -- "-w $path -p wa -k crit-$path" "$rules"
    awk '$1=="-w" && seen[$2]++ {exit 1}' "$rules"
}

@test "hostaudit:authorized_keys 連到不存在的目錄時 here 仍成功且不產生空路徑" {
    cp /etc/passwd "$T/passwd"
    mkdir -p "$T/home/.ssh"
    ln -s "$T/missing/authorized_keys" "$T/home/.ssh/authorized_keys"
    echo "broken:x:5003:5003::$T/home:/bin/bash" >> /etc/passwd
    s here
    awk '$1=="-w" && $2 !~ /^\// {exit 1}' "$rules"
}

@test "hostaudit:轉送前驗證並載入稽核過濾設定,缺檔時檢查失敗" {
    s here
    grep -Fxq 'if ($programname == "audispd" or $programname == "audisp-syslog") and not (re_match($msg, "type=(SYSCALL|PATH|CWD|PROCTITLE|CONFIG_CHANGE|DAEMON_[A-Z_]+) ") and not re_match($msg, "^ ?type=SYSCALL .* key=\"?[(]null[)]\"? ?\$")) then stop' "$filter"
    if [ -n "$real_rsyslogd" ]; then
        printf 'global(workDirectory="%s")\ninclude(file="%s")\n*.* %s/messages\n' "$T" "$filter" "$T" > "$T/rsyslog.conf"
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
    [[ "$(calls)" != *"augenrules --load"* ]]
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
        history -s nas-history-marker || exit 1
        count=0
        history() { if [[ $1 == -a ]]; then ((++count)); fi; builtin history "$@"; }
        eval "$PROMPT_COMMAND" &&
        [[ $seen == yes && $count == 1 ]] &&
        grep -Fxq nas-history-marker "$HISTFILE"'
}

@test "hostaudit:PROMPT_COMMAND 陣列保留原有順序且只追加一次" {
    (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1) )) || skip "需要 Bash 5.1 以上"
    s here
    HISTFILE="$T/history" bash --norc -ic '
        PROMPT_COMMAND=("first=yes" "second=yes")
        . /etc/profile.d/nas-history.sh
        . /etc/profile.d/nas-history.sh
        [[ ${#PROMPT_COMMAND[@]} == 3 && ${PROMPT_COMMAND[0]} == first=yes &&
           ${PROMPT_COMMAND[1]} == second=yes && ${PROMPT_COMMAND[2]} == *"history -a"* ]] || exit 1
        PROMPT_COMMAND=("first=yes" "history -a; second=yes" "third=yes")
        . /etc/profile.d/nas-history.sh
        [[ ${#PROMPT_COMMAND[@]} == 3 && ${PROMPT_COMMAND[0]} == first=yes &&
           ${PROMPT_COMMAND[1]} == "history -a; second=yes" && ${PROMPT_COMMAND[2]} == third=yes ]]'
}

@test "hostaudit:追加歷史紀錄後仍可取得前一個指令的結束碼" {
    s here
    HISTFILE="$T/history" bash --norc -ic '
        unset PROMPT_COMMAND
        . /etc/profile.d/nas-history.sh
        PROMPT_COMMAND+="; seen=\$?"
        (exit 3)
        eval "$PROMPT_COMMAND"
        [[ $seen == 3 ]]'
}

@test "hostaudit:互動 shell 開啟 set -e 時,追加歷史紀錄不會結束 shell" {
    s here
    run env HISTFILE="$T/history" bash --norc -ic '
        unset PROMPT_COMMAND
        . /etc/profile.d/nas-history.sh
        set -e
        false && :
        eval "$PROMPT_COMMAND"
        echo alive'
    [ "$status" -eq 0 ]
    [[ "$output" == *alive* ]]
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
    [[ "$(calls)" != *"augenrules --load"* ]]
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
    stub auditctl 'case "$1" in -s) echo "enabled 1";; -v) echo "auditctl version 4.1.2";; -l) grep -Fv "crit-/etc/shadow" /etc/audit/rules.d/50-nas-audit.rules;; esac'
    for cmd in check here; do
        run s "$cmd"
        [ "$status" -eq 1 ]
        [[ "$output" == *crit-/etc/shadow* ]]
    done
}

@test "hostaudit:核心未支援時停止" {
    stub auditctl 'echo "enabled 0"'
    run s here
    [ "$status" -ne 0 ]
    [[ "$output" == *核心不支援稽核或尚未啟用* ]]
    [[ "$(calls)" == *"auditctl -s"*"systemctl enable --now auditd"*"auditctl -s"* ]]
    ! test -e "$rules" || false
    ! test -e "$filter" || false
    cmp "$plugin" "$T/original"
    stub auditctl 'exit 1'
    run s here
    [ "$status" -ne 0 ]
    [[ "$output" == *不支援* ]]
    for param in audit=0 audit=off; do
        : > "$T/log/calls"
        stub cat 'if [ "$1" = /proc/cmdline ]; then echo "quiet '"$param"' splash"; else exec /bin/cat "$@"; fi'
        run s here
        [ "$status" -ne 0 ]
        [[ "$output" == *"$param"* ]]
        ! calls | grep -E 'auditctl -s|systemctl enable --now auditd' || false
    done
}

@test "hostaudit:稽核狀態從 enabled 0 在啟動 auditd 後變成 1 時完成設定" {
    stub auditctl 'case "$1" in
        -s) if grep -Fxq "systemctl enable --now auditd" "$T/log/calls"; then echo "enabled 1"; else echo "enabled 0"; fi;;
        -v) echo "auditctl version 4.1.2";;
        -l) cat /etc/audit/rules.d/50-nas-audit.rules;;
    esac'
    s here
    [[ "$(calls)" == *"auditctl -s"*"systemctl enable --now auditd"*"auditctl -s"* ]]
    [ -s "$rules" ]
    [ -s "$filter" ]
    grep -qx 'active = yes' "$plugin"
    [ -s "$history_file" ]
}

@test "hostaudit:dry-run 在 syslog 之後執行,verify 可單獨跳過" {
    run bash /repo/onboard/onboard.sh here --config /repo/onboard/onboard.conf.example --class cluster --name node-01 --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *syslog/install-syslog.sh*onboard/host-audit.sh* ]]
    skip_list=hostname,admin,tailscale,timesync,apthold,language,ldap,folders,docker,rootless,syslog,monitor,audit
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

@test "hostaudit:auditd 3.x 外掛也啟用 interpret,讓帳號與時間可讀且最多兩個參數" {
    stub auditctl 'case "$1" in -s) echo "enabled 1";; -v) echo "auditctl version 3.1.2";; -l) cat /etc/audit/rules.d/50-nas-audit.rules;; esac'
    run s here
    [ "$status" -eq 0 ]
    grep -qx 'args = LOG_AUTHPRIV interpret' "$plugin"
}

@test "hostaudit:auditd 2.x 的外掛只給兩個參數" {
    stub auditctl 'case "$1" in -s) echo "enabled 1";; -v) echo "auditctl version 2.8.5";; -l) cat /etc/audit/rules.d/50-nas-audit.rules;; esac'
    run s here
    [ "$status" -eq 0 ]
    grep -qx 'args = LOG_INFO LOG_AUTHPRIV' "$plugin"
}

@test "hostaudit:從 NAS 設定讀取目的地,使用獨立持久佇列與五分鐘限流" {
    sed -i 's/127.0.0.1/192.0.2.77/;s/16514/2514/' "$nas"
    s here
    before_stop="$(sed '/then stop/,$d' "$filter")"
    for field in 'type="omfwd"' 'target="192.0.2.77"' 'port="2514"' 'protocol="tcp"' \
        'action.execOnlyOnceEveryInterval="300"' 'queue.type="LinkedList"' \
        'queue.saveOnShutdown="on"' 'action.resumeRetryCount="-1"' 'nas-crit-change' '%HOSTNAME%'; do
        grep -Fiq "$field" <<< "$before_stop"
    done
    grep -Eq 'queue.filename="[^"]+"' <<< "$before_stop"
    [[ "$before_stop" != *'queue.filename="nas_fwd"'* ]]
    grep -Eq 'set[[:space:]]+\$![^ ]+[[:space:]]*=[[:space:]]*re_extract\(' <<< "$before_stop"
}

@test "hostaudit:缺 NAS 設定時仍可使用 --no-forward" {
    rm "$nas"
    s here --no-forward
}

@test "hostaudit:未安裝 rsyslogd 時仍依 NAS 目的地寫入過濾設定並提示重跑" {
    s here
    mv "$filter" "$T/full"
    tail -n 1 "$T/full" > "$T/stop"
    : > "$T/log/calls"
    rm "$T/bin/rsyslogd"
    PATH="$T/bin:/usr/bin:/bin"
    ! command -v rsyslogd || false
    command_not_found_handle() { echo "$*" >> "$T/log/calls"; return 127; }
    export -f command_not_found_handle
    for expected in full stop; do
        if [ "$expected" = stop ]; then rm "$nas" "$filter"; fi
        run s here
        [ "$status" -eq 0 ]
        [[ "$output" == *rsyslog*重*here* ]]
        cmp "$T/$expected" "$filter"
        ! calls | grep -E '^rsyslogd( |$)|systemctl restart rsyslog|service rsyslog restart' || false
    done
}

@test "hostaudit:缺 NAS 目的地或埠即失敗,不可沿用過濾設定自身的 omfwd" {
    s here
    cp "$nas" "$T/nas"
    for field in port target; do
        sed -E "s/$field=\"[^\"]*\"//" "$T/nas" > "$nas"
        run s here
        [ "$status" -ne 0 ]
    done
    rm "$nas"
    run s here
    [ "$status" -ne 0 ]
}

@test "hostaudit:check 拒絕缺少重要通知、omfwd 或五分鐘限流的設定" {
    s here
    s check
    cp "$filter" "$T/filter"
    for change in 's/nas-crit-change/unrelated/g' 's/omfwd/omfile/g' 's/execOnlyOnceEveryInterval="300"/execOnlyOnceEveryInterval="30"/g'; do
        sed "$change" "$T/filter" > "$filter"
        run s check
        [ "$status" -eq 1 ]
    done
}

@test "hostaudit:check 拒絕與目前版本不同的告警文字" {
    s here
    s check
    sed -i 's/critical file changed/old text/' "$filter"
    run s check
    [ "$status" -eq 1 ]
    sed -i 's/old text/critical file changed/' "$filter"
    s check
    sed -i 's/16514/26514/' "$nas"
    run s check
    [ "$status" -eq 1 ]
}

@test "hostaudit:規則已載入時重跑不寫入五個設定檔也不重啟服務" {
    s here
    touch -t 200101010000 "$rules" "$plugin" "$filter" "$dropin" "$history_file"
    before="$(stat -c '%n %i %y %z' "$rules" "$plugin" "$filter" "$dropin" "$history_file")"
    : > "$T/log/calls"
    s here
    [ "$(stat -c '%n %i %y %z' "$rules" "$plugin" "$filter" "$dropin" "$history_file")" = "$before" ]
    ! calls | grep -E 'systemctl restart (auditd|rsyslog)|service auditd restart|auditctl --signal reload|augenrules --load' || false
}

@test "hostaudit:只改 NAS 目的埠只重啟 rsyslog,只改外掛只重啟 auditd" {
    s here
    : > "$T/log/calls"
    sed -i 's/16514/26514/' "$nas"
    s here
    grep -Fq 'port="26514"' "$filter"
    calls | grep -Fxq 'systemctl restart rsyslog'
    [[ "$(calls)" != *'restart auditd'* && "$(calls)" != *'service auditd restart'* ]]
    : > "$T/log/calls"
    sed -i 's/^active = yes/active = no/' "$plugin"
    s here
    calls | grep -Fxq 'service auditd restart'
    [[ "$(calls)" != *'restart rsyslog'* ]]
}

@test "hostaudit:移除時核心只剩 crit 規則也要重新載入" {
    s here
    stub auditctl 'if [ "$1" = -l ]; then echo "-w /etc/group -p wa -k crit-/etc/group"; fi'
    : > "$T/log/calls"
    s remove
    calls | grep -Fxq 'augenrules --load'
}

exercise_filter() {
    local tag="$1" first="$2" second="$3" invalid
    [ -n "$real_rsyslogd" ] || skip "容器未安裝 rsyslogd"
    s here
    invalid="${first/sudoers.d/group}"
    cat > "$T/input" <<EOF
${invalid/success=yes/success=no}
${invalid/type=SYSCALL/type=CONFIG_CHANGE}
${invalid/type=SYSCALL/type=PROCTITLE}
type=PROCTITLE msg=audit(1.000:1): proctitle="echo type=SYSCALL success=yes comm=forged exe=/usr/bin/forged key=crit-/etc/sudoers.d"
${first/crit-\/etc\/sudoers.d/etc-change}
$first
$second
EOF
    cat > "$T/rsyslog.conf" <<EOF
global(workDirectory="$T")
module(load="imtcp")
template(name="wire" type="string" string="%rawmsg%\\n")
template(name="original" type="string" string="%msg%\\n")
ruleset(name="nas") {
    action(type="omfile" file="$T/alerts" template="wire")
}
input(type="imtcp" address="127.0.0.1" port="16514" ruleset="nas")
include(file="$filter")
input(type="imfile" File="$T/input" Tag="$tag:" Facility="authpriv" Severity="info")
if (\$programname == "$tag" and \$syslogseverity == 6) then {
    action(type="omfile" file="$T/info" template="original")
}
EOF
    "$real_rsyslogd" -N1 -f "$T/rsyslog.conf"
    "$real_rsyslogd" -n -i "$T/rsyslog.pid" -f "$T/rsyslog.conf" 3>&- &
    syslog_pid=$!
    for _ in {1..100}; do
        kill -0 "$syslog_pid"
        if [ -f "$T/info" ] && [ "$(wc -l < "$T/info")" -ge 7 ]; then
            if [ "$tag" = unrelated ] || [ -s "$T/alerts" ]; then break; fi
        fi
        sleep 0.05
    done
    sleep 0.5
    kill "$syslog_pid"
    wait "$syslog_pid"
    unset syslog_pid
    cmp "$T/input" "$T/info"
    if [ "$tag" = unrelated ]; then
        [ ! -s "$T/alerts" ]
        return
    fi
    [ "$(wc -l < "$T/alerts")" -eq 1 ]
    grep -Eq '^<83>[A-Z][a-z]{2} [ 0-9][0-9] [0-9]{2}:[0-9]{2}:[0-9]{2} [^ ]+ nas-crit-change:' "$T/alerts"
    ! grep -Fq "forged" "$T/alerts" || false
    local host prefix='^<83>[A-Z][a-z]{2} [ 0-9][0-9] [0-9:]{8} ([^ ]+) nas-crit-change: '
    host="$(sed -En "s/${prefix}.*/\\1/p" "$T/alerts")"
    sed -E "s/${prefix}//" "$T/alerts" | grep -Fxq -- "${host}: ${expected}"
    ! LC_ALL=C grep -q '[^ -~]' "$T/alerts" || false
    ! grep -Eq '(path|auid|exe|comm|audit)=' "$T/alerts" || false
}

audit_events() {
    interpreted='type=SYSCALL msg=audit(12/30/26 12:41:26) : arch=x86_64 syscall=openat success=yes exit=3 auid=lab-admin uid=root comm=touch exe=/usr/bin/touch subj=unconfined key=crit-/etc/sudoers.d'
    raw='type=SYSCALL msg=audit(1798605686.366:2514): arch=c000003e syscall=257 success=yes exit=3 auid=5003 uid=0 comm="touch" exe="/usr/bin/touch" subj=unconfined key="crit-/etc/sudoers.d"'
}

@test "hostaudit:真實 rsyslogd 只轉送第一筆成功的 auditd 4 重要通知,保留全部 info" {
    audit_events
    expected='critical file changed: /etc/sudoers.d by lab-admin (touch); further changes on this host within 5 min are logged only'
    exercise_filter audisp-syslog "$interpreted" "${raw/sudoers.d/shadow}"
}

@test "hostaudit:真實 rsyslogd 只轉送第一筆成功的 auditd 3 重要通知,保留全部 info" {
    audit_events
    expected='critical file changed: /etc/sudoers.d by uid 5003 (touch); further changes on this host within 5 min are logged only'
    exercise_filter audispd " $raw" "${interpreted/sudoers.d/passwd}"
}

@test "hostaudit:真實 rsyslogd 在 auid 為 unset 時改用 uid 帳號名稱" {
    audit_events
    expected='critical file changed: /etc/sudoers.d by root (touch); further changes on this host within 5 min are logged only'
    exercise_filter audisp-syslog "${interpreted/auid=lab-admin/auid=unset}" "${raw/sudoers.d/shadow}"
}

@test "hostaudit:真實 rsyslogd 在 auid 為 4294967295 時改用數字 uid" {
    audit_events
    expected='critical file changed: /etc/sudoers.d by uid 0 (touch); further changes on this host within 5 min are logged only'
    exercise_filter audispd " ${raw/auid=5003/auid=4294967295}" "${interpreted/sudoers.d/passwd}"
}

@test "hostaudit:真實 rsyslogd 在 auid 為 unknown(1234) 時顯示數字 uid" {
    audit_events
    expected='critical file changed: /etc/sudoers.d by uid 1234 (touch); further changes on this host within 5 min are logged only'
    exercise_filter audisp-syslog "${interpreted/auid=lab-admin/auid=unknown(1234)}" "${raw/sudoers.d/shadow}"
}

@test "hostaudit:真實 rsyslogd 在 auid 為 unset 且 uid 為 unknown(1234) 時顯示數字 uid" {
    audit_events
    expected='critical file changed: /etc/sudoers.d by uid 1234 (touch); further changes on this host within 5 min are logged only'
    exercise_filter audisp-syslog "${interpreted/auid=lab-admin uid=root/auid=unset uid=unknown(1234)}" "${raw/sudoers.d/shadow}"
}

@test "hostaudit:真實 rsyslogd 在 SYSCALL 缺少 auid 和 uid 時顯示未知使用者" {
    audit_events
    expected='critical file changed: /etc/sudoers.d by unknown user (touch); further changes on this host within 5 min are logged only'
    exercise_filter audisp-syslog "${interpreted/auid=lab-admin uid=root /}" "${raw/sudoers.d/shadow}"
}

@test "hostaudit:真實 rsyslogd 在 SYSCALL 只缺 auid 時改用 uid 帳號名稱" {
    audit_events
    expected='critical file changed: /etc/sudoers.d by root (touch); further changes on this host within 5 min are logged only'
    exercise_filter audisp-syslog "${interpreted/auid=lab-admin /}" "${raw/sudoers.d/shadow}"
}

@test "hostaudit:真實 rsyslogd 在 auid 為 -1 時改用 uid 帳號名稱" {
    audit_events
    expected='critical file changed: /etc/sudoers.d by root (touch); further changes on this host within 5 min are logged only'
    exercise_filter audisp-syslog "${interpreted/auid=lab-admin/auid=-1}" "${raw/sudoers.d/shadow}"
}

@test "hostaudit:真實 rsyslogd 在 auid 為 unset 時只讀取 uid，忽略 euid、suid 和 fsuid" {
    audit_events
    expected='critical file changed: /etc/sudoers.d by root (touch); further changes on this host within 5 min are logged only'
    exercise_filter audisp-syslog "${interpreted/auid=lab-admin uid=root/auid=unset euid=daemon suid=bin uid=root fsuid=sys}" "${raw/sudoers.d/shadow}"
}

sssd_start_event() {
    audit_events
    sssd_start='type=SYSCALL msg=audit(01/01/27 14:13:24) : arch=x86_64 syscall=fchownat success=yes exit=0 a0=0x3 items=1 ppid=1 pid=42644 auid=unset uid=root gid=root tty=(none) ses=unset comm=chown exe=/usr/lib/cargo/bin/coreutils/chown subj=unconfined key=crit-/etc/sssd'
    sssd_start_raw='type=SYSCALL msg=audit(1798783404.476:2514): arch=c000003e syscall=90 success=yes exit=0 a0=3 items=1 ppid=1 pid=42646 auid=4294967295 uid=0 gid=0 tty=(none) ses=4294967295 comm="chmod" exe="/usr/bin/chmod" subj=unconfined key="crit-/etc/sssd"'
}

@test "hostaudit:真實 rsyslogd 不為 sssd 服務啟動時的 chown 寄信,也不佔用限流" {
    sssd_start_event
    expected='critical file changed: /etc/sudoers.d by lab-admin (touch); further changes on this host within 5 min are logged only'
    exercise_filter audisp-syslog "$sssd_start" "$interpreted"
}

@test "hostaudit:真實 rsyslogd 不為 sssd 服務啟動時的 chmod 寄信,也不佔用限流" {
    sssd_start_event
    expected='critical file changed: /etc/sudoers.d by uid 5003 (touch); further changes on this host within 5 min are logged only'
    exercise_filter audispd " $sssd_start_raw" " $raw"
}

@test "hostaudit:真實 rsyslogd 在 sssd 啟動事件沒有 subj 欄位時也不寄信" {
    sssd_start_event
    expected='critical file changed: /etc/sudoers.d by lab-admin (touch); further changes on this host within 5 min are logged only'
    exercise_filter audisp-syslog "${sssd_start/subj=unconfined /}" "$interpreted"
}

@test "hostaudit:真實 rsyslogd 對 /etc/sssd 的其他異動仍寄信" {
    local event who what path count=0
    while IFS='|' read -r -u 4 event path who what; do
        sssd_start_event
        expected="critical file changed: $path by $who ($what); further changes on this host within 5 min are logged only"
        case "$event" in
            auid) sssd_start="${sssd_start/auid=unset/auid=lab-admin}" ;;
            ppid) sssd_start="${sssd_start/ppid=1 /ppid=12 }" ;;
            exe) sssd_start="${sssd_start/comm=chown exe=*chown /comm=chown exe=/usr/bin/bash }" ;;
            local) sssd_start="${sssd_start/lib\/cargo\/bin\/coreutils/local/bin}" ;;
            path) sssd_start="${sssd_start/%sssd/pam.d}" ;;
            subpath) sssd_start="${sssd_start}-other" ;;
        esac
        rm -f "$T/alerts" "$T/info" "$T"/imfile-state*
        exercise_filter audisp-syslog "$sssd_start" "${interpreted/sudoers.d/shadow}"
        count=$((count + 1))
    done 4<<'EOF'
auid|/etc/sssd|lab-admin|chown
ppid|/etc/sssd|root|chown
exe|/etc/sssd|root|chown
local|/etc/sssd|root|chown
path|/etc/pam.d|root|chown
subpath|/etc/sssd-other|root|chown
EOF
    [ "$count" -eq 6 ]
}

@test "hostaudit:真實 rsyslogd 不為其他程式的相同訊息寄信" {
    audit_events
    exercise_filter unrelated "$raw" "$interpreted"
}

replay_filter() {
    [ -n "$real_rsyslogd" ] || skip "容器未安裝 rsyslogd"
    s here
    mkdir -p "$T/log/apt"
    sed -E "s#/var/log/(dpkg.log|apt/history.log)#$T/log/\\1#" "$filter" > "$T/filter.conf"
    echo '2026-01-01 10:00:00 install old:amd64 <none> 1' > "$T/log/dpkg.log"
    echo 'Commandline: old' > "$T/log/apt/history.log"
    cat > "$T/rsyslog.conf" <<EOF
global(workDirectory="$T")
module(load="imtcp")
template(name="wire" type="string" string="%rawmsg%\\n")
template(name="original" type="string" string="%msg%\\n")
ruleset(name="nas") { action(type="omfile" file="$T/remote" template="wire") }
input(type="imtcp" address="127.0.0.1" port="16514" ruleset="nas")
module(load="imuxsock" SysSock.Use="off")
input(type="imuxsock" Socket="$T/log.sock" CreatePath="on")
include(file="$T/filter.conf")
action(type="omfile" file="$T/kept" template="original")
EOF
    "$real_rsyslogd" -N1 -f "$T/rsyslog.conf"
    "$real_rsyslogd" -n -i "$T/rsyslog.pid" -f "$T/rsyslog.conf" 3>&- &
    syslog_pid=$!
    for _ in {1..100}; do [ -S "$T/log.sock" ] && break; sleep 0.05; done
    sleep 0.5
}

feed() {
    local line
    while IFS= read -r line; do
        case "$line" in
            user:*) logger -u "$T/log.sock" -p user.info -t audispd -- "${line#user:}" ;;
            *) logger -u "$T/log.sock" -p authpriv.info -t "${1:-audispd}" -- "$line" ;;
        esac
    done
    logger -u "$T/log.sock" -p authpriv.info -t done -- "FEED-END"
    for _ in {1..100}; do grep -q FEED-END "$T/kept" 2>/dev/null && break; sleep 0.05; done
    sed -i '/FEED-END/d;s/^ //' "$T/kept"
}

ev() {
    local id="$1" key="$2" exe="$3" subj="${4:-unconfined}" user="${5:-root}" at="10:00:${1//[!0-9]/}"
    echo "type=SYSCALL msg=audit(01/01/27 $at) : arch=x86_64 syscall=openat success=yes exit=3 items=1 ppid=10 pid=$id auid=alice uid=$user gid=Domain Users euid=$user suid=$user fsuid=$user egid=root tty=(none) ses=2 comm=tool exe=$exe subj=$subj key=$key "
    echo "type=CWD msg=audit(01/01/27 $at) : cwd=/$id "
    echo "type=PATH msg=audit(01/01/27 $at) : item=0 name=/etc/$id nametype=NORMAL "
    echo "type=PROCTITLE msg=audit(01/01/27 $at) : proctitle=tool $id "
}

@test "hostaudit:dpkg 逐檔異動與附屬紀錄不送,前後夾雜的其他異動整組照送" {
    replay_filter
    {
        ev k1 etc-change /usr/bin/vim
        ev d11 etc-change /usr/bin/dpkg
        ev k2 systemd-change /usr/bin/vim
        ev d12 etc-change /usr/bin/dpkg
        ev d13 etc-change /usr/bin/dpkg
        ev d14 etc-change /usr/bin/dpkg | sed 's/success=yes exit=3/success=no exit=ENOENT(No such file or directory)/'
        ev k3 etc-change /usr/bin/perl
    } > "$T/in"
    feed < "$T/in"
    { ev k1 etc-change /usr/bin/vim; ev k2 systemd-change /usr/bin/vim; ev k3 etc-change /usr/bin/perl; } > "$T/want"
    diff "$T/want" "$T/kept"
}

@test "hostaudit:dpkg 改重要路徑、systemd、cron 或 sshd 照送" {
    replay_filter
    { ev c1 crit-/etc/passwd /usr/bin/dpkg; ev c2 cron-change /usr/bin/dpkg; ev c3 sshd-change /usr/bin/dpkg; ev c4 systemd-change /usr/bin/dpkg; } > "$T/want"
    feed < "$T/want"
    diff "$T/want" "$T/kept"
}

@test "hostaudit:假冒 dpkg 的程式名稱、路徑或標記都照送" {
    replay_filter
    {
        ev f1 etc-change /usr/local/bin/dpkg
        ev f2 etc-change /usr/bin/dpkg-evil
        ev f3 etc-change '/tmp/a exe=/usr/bin/dpkg'
        ev f4 etc-change '/tmp/a exe=/usr/bin/dpkg subj=unconfined key=etc-change'
        ev f5 etc-change '/tmp/a subj=rootlesskit key=etc-change exe=/usr/bin/dpkg'
        ev f6 etc-change /tmp/evil | sed 's/comm=tool/comm=dpkg/'
        ev f7 etc-change /usr/bin/dpkg | sed 's/comm=tool/comm=a exe=b/'
        ev f8 etc-change-x /usr/bin/dpkg
        ev f9 etc-change /usr/bin/dpkg docker-default
        ev f12 etc-change /usr/bin/dpkg | sed 's/success=yes exit=3/success=no exit=EACCES(Permission denied)/'
        ev f10 etc-change /usr/bin/dpkg runc
        ev f11 etc-change /usr/bin/dpkg | sed 's/subj=unconfined //'
    } > "$T/want"
    feed < "$T/want"
    diff "$T/want" "$T/kept"
}

@test "hostaudit:rootless Docker 改自己的網路規則不送,root 或一般程式改防火牆照送" {
    replay_filter
    {
        ev r11 '(null)' /usr/sbin/xtables-nft-multi rootlesskit alice
        ev r12 '(null)' /usr/sbin/nft runc alice
        ev r13 '(null)' /usr/bin/dockerd rootlesskit alice
        ev r14 '(null)' /usr/lib/openssh/sshd-session
        ev k1 '(null)' /usr/sbin/nft
        ev k2 '(null)' /usr/sbin/xtables-nft-multi rootlesskit root
        ev k3 '(null)' /usr/sbin/xtables-nft-multi runc root
        ev k4 '(null)' /usr/sbin/nft unconfined alice
        ev k5 '(null)' /usr/bin/other rootlesskit alice
        ev k6 '(null)' '/tmp/a exe=/usr/sbin/nft subj=rootlesskit' unconfined alice
        ev k7 '(null)' /usr/sbin/nft rootlesskit alice | sed 's/euid=alice/euid=root/'
        ev k8 etc-change /usr/sbin/nft rootlesskit alice
    } > "$T/in"
    feed < "$T/in"
    grep -vE 'key=\(null\)|(/|tool )r[0-9]' "$T/in" > "$T/want"
    diff "$T/want" "$T/kept"
}

@test "hostaudit:漏掉 SYSCALL 或 PROCTITLE 時附屬紀錄照送" {
    replay_filter
    {
        ev d11 etc-change /usr/bin/dpkg
        ev k1 etc-change /usr/bin/vim | sed 1d
        ev d12 etc-change /usr/bin/dpkg | sed '$d'
        ev k2 etc-change /usr/bin/vim
        ev d13 etc-change /usr/bin/dpkg
        ev k3 etc-change /usr/bin/vim
    } > "$T/in"
    feed < "$T/in"
    { ev k1 etc-change /usr/bin/vim | sed 1d; ev k2 etc-change /usr/bin/vim; ev k3 etc-change /usr/bin/vim; } > "$T/want"
    diff "$T/want" "$T/kept"
}

@test "hostaudit:連續漏行時不同時間的附屬紀錄照送" {
    replay_filter
    {
        ev d11 etc-change /usr/bin/dpkg | sed '$d'
        ev k1 etc-change /usr/bin/vim | sed 1d
    } > "$T/in"
    feed < "$T/in"
    grep k1 "$T/in" > "$T/want"
    diff "$T/want" "$T/kept"
}

@test "hostaudit:假冒的 dpkg 紀錄藏不掉同一秒的真實異動" {
    replay_filter
    {
        ev k5 crit-/etc/passwd /usr/bin/vim | sed -n 1p
        ev d5 etc-change /usr/bin/dpkg | sed -n 1p
        ev k5 crit-/etc/passwd /usr/bin/vim | sed 1d
    } > "$T/in"
    feed < "$T/in"
    ev k5 crit-/etc/passwd /usr/bin/vim > "$T/want"
    diff "$T/want" "$T/kept"
}

@test "hostaudit:先用不會送出的假紀錄蓋掉保留狀態,仍藏不掉真實異動" {
    replay_filter
    {
        ev k5 crit-/etc/passwd /usr/bin/vim | sed -n 1p
        ev x9 '(null)' /usr/bin/vim | sed -n 1p
        ev d5 etc-change /usr/bin/dpkg | sed -n 1p
        ev k5 crit-/etc/passwd /usr/bin/vim | sed 1d
        ev k6 crit-/etc/passwd /usr/bin/vim | sed -n 1p
        ev x9 etc-change /usr/bin/vim | sed -n '1s/^/user:/p'
        ev d6 etc-change /usr/bin/dpkg | sed -n 1p
        ev k6 crit-/etc/passwd /usr/bin/vim | sed 1d
    } > "$T/in"
    feed < "$T/in"
    { ev k5 crit-/etc/passwd /usr/bin/vim; ev k6 crit-/etc/passwd /usr/bin/vim; } > "$T/want"
    grep -v ' pid=x9 ' "$T/kept" | diff "$T/want" -
}

@test "hostaudit:假冒的 dpkg 紀錄藏不掉同一秒 root 改防火牆的指令" {
    replay_filter
    {
        ev k5 '(null)' /usr/sbin/nft | sed -n 1p
        ev d5 etc-change /usr/bin/dpkg | sed -n 1p
        ev k5 '(null)' /usr/sbin/nft | sed 1d
    } > "$T/in"
    feed < "$T/in"
    ev k5 '(null)' /usr/sbin/nft | sed 1d > "$T/want"
    diff "$T/want" "$T/kept"
}

@test "hostaudit:指令參數或目錄名稱夾帶 key=(null) 時照送" {
    replay_filter
    ev k5 crit-/etc/passwd /usr/bin/vim | sed -E '/CWD|PROCTITLE/s/$/type=SYSCALL x key=(null)/' > "$T/want"
    feed < "$T/want"
    diff "$T/want" "$T/kept"
}

@test "hostaudit:缺少 uid 欄位時不當成一般使用者" {
    replay_filter
    ev r1 '(null)' /usr/sbin/nft rootlesskit alice | sed 's/ uid=alice//' > "$T/in"
    feed < "$T/in"
    grep -vF 'key=(null)' "$T/in" > "$T/want"
    diff "$T/want" "$T/kept"
}

@test "hostaudit:路徑夾帶 key=(null) 的紀錄照送" {
    replay_filter
    ev n1 crit-/etc/passwd '/tmp/a key=(null) b' > "$T/want"
    feed < "$T/want"
    diff "$T/want" "$T/kept"
}

@test "hostaudit:--no-forward 不送套件摘要" {
    s here
    grep -q 'dpkg.log' "$filter"
    run s here --no-forward
    [ "$status" -eq 0 ]
    ! grep -q 'dpkg.log' "$filter" || false
}

@test "hostaudit:其他程式的同樣文字不會被略過" {
    replay_filter
    ev x1 etc-change /usr/bin/dpkg > "$T/want"
    feed other < "$T/want"
    diff "$T/want" "$T/kept"
}

@test "hostaudit:套件摘要只送新的動作、指令與執行者,等級不觸發寄信" {
    replay_filter
    sleep 1
    cat >> "$T/log/dpkg.log" <<'EOF'
2027-01-01 10:00:00 startup archives unpack
2027-01-01 10:00:01 install foo:amd64 <none> 1.0
2027-01-01 10:00:01 status half-installed foo:amd64 1.0
2027-01-01 10:00:02 upgrade bar:amd64 1.0 1.1
2027-01-01 10:00:03 remove baz:amd64 1.0 <none>
2027-01-01 10:00:04 purge baz:amd64 1.0 <none>
EOF
    cat >> "$T/log/apt/history.log" <<'EOF'

Start-Date: 2027-01-01  10:00:00
Commandline: apt-get install foo
Requested-By: alice (5001)
Install: foo:amd64 (1.0)
End-Date: 2027-01-01  10:00:05
EOF
    for _ in {1..100}; do [ "$(cat "$T/remote" 2>/dev/null | wc -l)" -ge 6 ] && break; sleep 0.1; done
    sleep 0.5
    cat "$T/remote"
    [ "$(wc -l < "$T/remote")" -eq 6 ]
    ! grep -q old "$T/remote" || false
    ! grep -v '^<86>' "$T/remote" || false
    grep -Eq ' dpkg: 2027-01-01 10:00:01 install foo:amd64 <none> 1.0$' "$T/remote"
    grep -Eq ' apt: Commandline: apt-get install foo$' "$T/remote"
    grep -Eq ' apt: Requested-By: alice \(5001\)$' "$T/remote"
    [ ! -s "$T/kept" ]
}

@test "hostaudit:套件紀錄輪替後仍繼續送" {
    replay_filter
    sleep 1
    mv "$T/log/dpkg.log" "$T/log/dpkg.log.1"
    : > "$T/log/dpkg.log"
    sleep 1
    echo '2027-02-01 10:00:01 install after:amd64 <none> 1.0' >> "$T/log/dpkg.log"
    for _ in {1..100}; do grep -q after "$T/remote" 2>/dev/null && break; sleep 0.1; done
    grep -q 'install after:amd64' "$T/remote"
}
