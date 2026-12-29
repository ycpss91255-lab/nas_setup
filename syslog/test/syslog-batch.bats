#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"; export S
    export PATH="$S:$PATH"
    printf '#!/bin/sh\nexit 0\n' > "$S/ssh"; cp "$S/ssh" "$S/scp"; chmod +x "$S/ssh" "$S/scp"
}
teardown() { rm -rf "$S"; }

batch() {
    cat > "$S/run" <<'R'
source "$1"
check_ssh_version() { :; }; ask_settings() { :; }; ask_nas() { :; }; confirm() { :; }
ask_hosts() { T_HOST=(a b); T_USER=("" ""); T_SHOW=(u@a u@b); T_ROOT=(1 1); }
r_open() { [ "$PRE" != ssh ] || [ "$1" != 1 ]; }
r_ssh_in() { :; }
r_ssh() {
    case "$*" in
        *"id -u"*) echo 0 ;;
        *"[ -f "*) [ "$PRE" != absent ] || [ "$1" != 1 ] || return 1
                   [ "$PRE" != lost ] || [ "$1" != 1 ] || return 255
                   [ "$PRE" != err ] || [ "$1" != 1 ] || return 2 ;;
        *"/etc/passwd"*) ;;
    esac
}
run_on() { [ "$RUN" != fail ] || [ "$1" != 1 ]; }
main --yes
R
    PRE="$2" RUN="$3" run script -qec "bash $S/run /repo/$1" /dev/null
    echo "$output"
}

@test "syslog/install-syslog.sh:全部完成時結束碼 0" {
    batch syslog/install-syslog.sh ok ok
    [ "$status" -eq 0 ]
}

@test "syslog/install-syslog.sh:有一台失敗就回傳非零" {
    batch syslog/install-syslog.sh ok fail
    [ "$status" -ne 0 ]
    [[ "$output" == *失敗*u@b* ]]
}

@test "syslog/install-syslog.sh:有一台檢查沒過被跳過就回傳非零" {
    batch syslog/install-syslog.sh ssh ok
    [ "$status" -ne 0 ]
    [[ "$output" == *完成*u@a* ]]
}

@test "syslog/remove-syslog.sh:全部完成時結束碼 0" {
    batch syslog/remove-syslog.sh ok ok
    [ "$status" -eq 0 ]
}

@test "syslog/remove-syslog.sh:有一台失敗就回傳非零" {
    batch syslog/remove-syslog.sh ok fail
    [ "$status" -ne 0 ]
    [[ "$output" == *失敗*u@b* ]]
}

@test "syslog/remove-syslog.sh:有一台檢查沒過被跳過就回傳非零" {
    batch syslog/remove-syslog.sh ssh ok
    [ "$status" -ne 0 ]
    [[ "$output" == *完成*u@a* ]]
}

@test "syslog/remove-syslog.sh:沒裝過的機器不用移除,不算失敗" {
    batch syslog/remove-syslog.sh absent ok
    [ "$status" -eq 0 ]
    [[ "$output" == *不用移除*u@b* ]]
}

@test "syslog/remove-syslog.sh:檢查途中斷線不能當成沒裝過" {
    batch syslog/remove-syslog.sh lost ok
    [ "$status" -ne 0 ]
}

@test "syslog/remove-syslog.sh:檢查指令出錯不能當成沒裝過" {
    batch syslog/remove-syslog.sh err ok
    [ "$status" -ne 0 ]
    [[ "$output" != *不用移除*u@b* ]]
}
