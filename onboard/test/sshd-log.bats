#!/usr/bin/env bats

load helper

setup() {
    mkdir -p /run/sshd
    common_setup
    main=/etc/ssh/sshd_config
    drop=/etc/ssh/sshd_config.d/10-sshd-log.conf
    early=/etc/ssh/sshd_config.d/05-sshd-log-test.conf
    filter=/etc/rsyslog.d/10-sshd-log.conf
    for file in "$drop" "$early" "$filter"; do
        [ ! -e "$file" ] && [ ! -L "$file" ] || return 1
    done
    cp "$main" "$T/main"
    stub systemctl '
        case "$1" in
            is-active) [[ " $* " == *" ${ACTIVE:-ssh} " ]] ;;
            reload) [ "$2" = "${ACTIVE:-ssh}" ] ;;
        esac'
    stub sshd '
        if [ "$1" = -t ] && [ "${BAD_SSH:-}" = yes ] && grep -qs VERBOSE /etc/ssh/sshd_config.d/10-sshd-log.conf; then exit 1; fi
        exec /usr/sbin/sshd "$@"'
    stub rsyslogd 'exec /usr/sbin/rsyslogd "$@"'
    stub mv 'exec /bin/mv "$@"'
    setup_done
}

teardown() {
    setup_ok || return 0
    if [ -n "${daemon:-}" ]; then kill "$daemon" || true; wait "$daemon" || true; fi
    restore "$T/main" "$main"
    rm -f "$drop" "$early" "$filter"
    common_teardown
}

s() { bash /repo/onboard/sshd-log.sh "$@"; }

@test "sshdlog:說明與 root 權限" {
    run s --help
    [ "$status" -eq 0 ]
    [[ "$output" == *here*check*remove* ]]
    for action in here remove; do
        run runuser -u nobody -- bash /repo/onboard/sshd-log.sh "$action"
        [ "$status" -ne 0 ]
        [[ "$output" == *root* ]]
    done
}

@test "sshdlog:沒有 Include 或原設定無效時不改任何檔案" {
    echo '# Include /etc/ssh/sshd_config.d/*.conf' > "$main"
    run s here
    [ "$status" -ne 0 ]
    [[ "$output" == *Include* ]]
    cat "$T/main" > "$main"
    echo BrokenOption >> "$main"
    run s here
    [ "$status" -ne 0 ]
    [ ! -e "$filter" ]
    [ ! -e "$drop" ]
    [[ "$(calls)" != *systemctl* ]]
}

@test "sshdlog:先套用過濾再原子替換，重跑與檢查不重寫也不重載" {
    echo '  iNcLuDe   /etc/ssh/sshd_config.d/*.conf' > "$main"
    s here
    printf 'LogLevel VERBOSE\n' | cmp - "$drop"
    [ "$(stat -c %a "$drop")" = 644 ]
    [[ "$(calls)" == *"sshd -t"*"rsyslogd -N1"*"systemctl restart rsyslog"*" $drop"*"sshd -t"*"systemctl reload ssh"*"sshd -T"* ]]
    awk -v dest="$drop" '$1=="mv" && $NF==dest && $(NF-1) ~ /^\/etc\/ssh\/sshd_config.d\/[^/]+$/ && $(NF-1) !~ /\.conf$/ {ok=1} END {exit !ok}' "$T/log/calls"
    [[ "$(calls)" != *"restart ssh"* ]]
    before="$(stat -c '%i %y %z' "$drop" "$filter")"
    : > "$T/log/calls"
    s here
    s check
    [ "$(stat -c '%i %y %z' "$drop" "$filter")" = "$before" ]
    [[ "$(calls)" != *systemctl* ]]
    chmod 600 "$drop"
    s here
    [ "$(stat -c %a "$drop")" = 644 ]
    [[ "$(calls)" != *systemctl* ]]
    run runuser -u nobody -- bash /repo/onboard/sshd-log.sh check
    [ "$status" -ne 0 ]
    [[ "$output" == *"sshd -T"*root* ]]
}

@test "sshdlog:check 唯讀且逐一檢查兩個檔案和實際等級" {
    s here
    : > "$T/log/calls"
    echo 'LogLevel INFO' > "$early"
    run s check
    [ "$status" -ne 0 ]
    rm "$early"
    echo >> "$drop"
    run s check
    [ "$status" -ne 0 ]
    [ "$(wc -l < "$drop")" -eq 2 ]
    sed -i '2d' "$drop"
    rm "$filter"
    run s check
    [ "$status" -ne 0 ]
    [ ! -e "$filter" ]
    echo stop > "$filter"
    run s check
    [ "$status" -ne 0 ]
    [ "$(cat "$filter")" = stop ]
    [[ "$(calls)" != *systemctl* ]]
    s here
    [[ "$(calls)" == *"restart rsyslog"* ]]
    [[ "$(calls)" != *reload* ]]
}

@test "sshdlog:實際等級不分大小寫，只有 sshd 內容變更時不重啟 rsyslog" {
    s here
    echo 'LogLevel INFO' > "$drop"
    : > "$T/log/calls"
    stub sshd '
        if [ "$1" = -T ]; then echo "loglevel VeRbOsE"; exit 0; fi
        exec /usr/sbin/sshd "$@"'
    s here
    s check
    [[ "$(calls)" == *"reload ssh"* && "$(calls)" != *"restart rsyslog"* ]]
}

@test "sshdlog:沒有 rsyslogd 仍可套用與檢查，支援 sshd 服務名稱" {
    rm "$T/bin/rsyslogd"
    export PATH="$T/bin:/usr/bin:/bin" ACTIVE=sshd
    run s here
    [ "$status" -eq 0 ]
    [[ "$output" == *rsyslogd* ]]
    s check
    [ ! -e "$filter" ]
    [[ "$(calls)" == *"reload sshd"* ]]
}

@test "sshdlog:只有 socket 在執行時略過 reload" {
    export ACTIVE=ssh.socket
    s here
    s remove
    [[ "$(calls)" != *reload* && "$(calls)" != *"restart ssh"* ]]
}

@test "sshdlog:rsyslog 驗證失敗還原，不動 sshd" {
    stub rsyslogd 'exit 1'
    run s here
    [ "$status" -ne 0 ]
    [ ! -e "$filter" ]
    echo stop > "$filter"
    run s here
    [ "$status" -ne 0 ]
    [ "$(cat "$filter")" = stop ]
    [ ! -e "$drop" ]
    [[ "$(calls)" != *systemctl* ]]
}

@test "sshdlog:rsyslog 重啟失敗時還原設定並再啟動一次" {
    stub systemctl '[ "$1 $2" != "restart rsyslog" ] || [ "$(grep -c "restart rsyslog" "$T/log/calls")" -gt 1 ]'
    run s here
    [ "$status" -ne 0 ]
    [ ! -e "$filter" ]
    [ ! -e "$drop" ]
    [ "$(calls | grep -c "restart rsyslog")" -eq 2 ]
}

@test "sshdlog:寫入後 sshd -t 失敗還原且不 reload" {
    export BAD_SSH=yes
    run s here
    [ "$status" -ne 0 ]
    [ ! -e "$drop" ]
    echo 'LogLevel INFO' > "$drop"
    chmod 600 "$drop"
    run s here
    [ "$status" -ne 0 ]
    [ "$(cat "$drop")" = 'LogLevel INFO' ]
    [ "$(stat -c %a "$drop")" = 600 ]
    [[ "$(calls)" != *reload* ]]
}

@test "sshdlog:先設定的檔案優先，指出來源並還原重載" {
    echo 'LogLevel INFO' > "$early"
    run s here
    [ "$status" -ne 0 ]
    [[ "$output" == *"$early"* ]]
    [ ! -e "$drop" ]
    [ "$(calls | grep -cx 'systemctl reload ssh')" -eq 2 ]
    echo 'LogLevel DEBUG' > "$drop"
    sed -i '1i LogLevel ERROR' "$main"
    run s here
    [ "$status" -ne 0 ]
    [[ "$output" == *"$main:"* ]]
    [ "$(cat "$drop")" = 'LogLevel DEBUG' ]
}

@test "sshdlog:移除前後驗證，重複移除不載入" {
    s here
    : > "$T/log/calls"
    s remove
    [ ! -e "$drop" ]
    [ ! -e "$filter" ]
    [[ "$(calls)" == *"sshd -t"*"reload ssh"* ]]
    [[ "$(calls)" == *"rsyslogd -N1"*"restart rsyslog"* ]]
    : > "$T/log/calls"
    s remove
    [[ "$(calls)" != *systemctl* ]]
}

@test "sshdlog:移除後驗證失敗不載入該服務" {
    s here
    : > "$T/log/calls"
    echo BrokenOption >> "$main"
    run s remove
    [ "$status" -ne 0 ]
    [[ "$(calls)" != *reload* ]]
    restore "$T/main" "$main"
    s here
    : > "$T/log/calls"
    stub rsyslogd 'exit 1'
    run s remove
    [ "$status" -ne 0 ]
    [[ "$(calls)" != *"restart rsyslog"* ]]
}

@test "sshdlog:真實 rsyslog 只擋指定程式、開頭和等級" {
    s here
    cat > "$T/rsyslog.conf" <<CONF
global(workDirectory="$T")
module(load="imfile")
include(file="$filter")
template(name="line" type="string" string="%msg%\\n")
*.* action(type="omfile" file="$T/messages" template="line")
CONF
    for app in sshd sshd-session other; do
        for level in info debug notice; do
            input="$T/$app-$level"
            echo "input(type=\"imfile\" File=\"$input\" Tag=\"$app:\" Severity=\"$level\")" >> "$T/rsyslog.conf"
            if [ "$app" = other ] || [ "$level" = notice ]; then
                echo 'Connection from KEEP'
            else
                for prefix in 'Connection from ' 'Accepted key ' 'Postponed publickey' 'User child is on pid ' \
                    'Starting session: ' 'Close session: ' 'Transferred: ' 'srclimit_penalise: '; do
                    printf '%sDROP\n %sDROP\n' "$prefix" "$prefix"
                done
                for prefix in 'Failed publickey for' 'Accepted publickey for' 'Accepted password for' \
                    'Connection closed' 'Invalid user' 'Disconnected' 'other Connection from'; do
                    echo "$prefix KEEP"
                done
            fi > "$input"
            echo END-OF-INPUT >> "$input"
        done
    done
    cp /usr/sbin/rsyslogd "$T/rsyslogd"
    "$T/rsyslogd" -N1 -f "$T/rsyslog.conf"
    "$T/rsyslogd" -n -i "$T/pid" -f "$T/rsyslog.conf" 3>&- &
    daemon=$!
    for i in {1..100}; do
        if [ -f "$T/messages" ] && [ "$(grep -c END-OF-INPUT "$T/messages")" -eq 9 ]; then break; fi
        sleep .05
    done
    [ "$(grep -c END-OF-INPUT "$T/messages")" -eq 9 ]
    [ "$(grep -c KEEP "$T/messages")" -eq 33 ]
    ! grep DROP "$T/messages" || false
}
