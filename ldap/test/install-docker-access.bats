#!/usr/bin/env bats

load helper

DROPIN=/etc/systemd/system/docker.socket.d/ldap-docker-access.conf
S=/repo/ldap/install-docker-access.sh

setup() {
    common_setup
    getent group docker >/dev/null || groupadd docker
    getent group labusers >/dev/null || groupadd -g 1000000 labusers
    getent group labother >/dev/null || groupadd -g 1000001 labother
    rm -rf /etc/systemd/system/docker.socket.d
    make_socket /run/docker.sock
    socket_systemctl
    setup_done
}
teardown() {
    setup_ok || return 0
    unset FAKE_NO_LISTEN FAKE_DROPIN_PATHS FAKE_RELOAD_RC
    rm -rf /etc/systemd/system/docker.socket.d /run/docker.sock
    common_teardown
}
acl_has() { getfacl -cpn /run/docker.sock 2>/dev/null | grep -q "^group:$1:"; }

@test "docker-access:remove 子命令的摘要是移除(#200)" {
    bash "$S" install --group labusers --yes
    run bash "$S" remove <<< n
    [ "$status" -ne 0 ]
    [[ "$output" == *"動作     :移除"* ]]
    [[ "$output" != *"會安裝"* ]]
    [ -f "$DROPIN" ]
}

@test "docker-access:install 不接受 --remove(#202)" {
    run bash "$S" install --remove --group labusers --yes
    [ "$status" -ne 0 ]
    [ ! -f "$DROPIN" ]
    ! acl_has 1000000 || false
}

@test "docker-access:remove 刪掉 drop-in 和 ACL" {
    bash "$S" install --group labusers --yes
    acl_has 1000000
    run bash "$S" remove --yes
    [ "$status" -eq 0 ]
    [ ! -f "$DROPIN" ]
    ! acl_has 1000000 || false
}

@test "docker-access:ACL 拿不掉時 remove 失敗並保留 drop-in(#127)" {
    bash "$S" install --group labusers --yes
    stub setfacl 'exit 1'
    run bash "$S" remove --yes
    [ "$status" -ne 0 ]
    [ -f "$DROPIN" ]
    acl_has 1000000
    [[ "$output" != *"已移除"* ]]
}

@test "docker-access:沒有 drop-in 但 socket 還有 ACL 時 remove 也拿掉(#127)" {
    setfacl -m g:1000000:rw /run/docker.sock
    run bash "$S" remove --yes
    [ "$status" -eq 0 ]
    ! acl_has 1000000 || false
    [ "$(getfacl -cpn /run/docker.sock | grep -c '^\(user\|group\):[^:]')" -eq 0 ]
}

@test "docker-access:remove 拿掉 socket 上所有額外的使用者、群組 ACL" {
    bash "$S" install --group labusers --yes
    setfacl -m g:1000001:rw,u:65534:rw /run/docker.sock
    run bash "$S" remove --yes
    [ "$status" -eq 0 ]
    [ "$(getfacl -cpn /run/docker.sock | grep -c '^\(user\|group\):[^:]')" -eq 0 ]
    [ "$(stat -c %G /run/docker.sock)" = docker ]
}

@test "docker-access:換群組時舊群組的 ACL 拿不掉就失敗(#127)" {
    bash "$S" install --group labusers --yes
    stub setfacl '[ "$1" = -x ] && exit 1; exec /usr/bin/setfacl "$@"'
    run bash "$S" install --group labother --yes
    [ "$status" -ne 0 ]
    acl_has 1000000
    grep -q 'g:1000000:rw' "$DROPIN"
}


@test "docker-access:systemctl 讀不到 socket 路徑時用 /run/docker.sock,ACL 一樣拿掉" {
    bash "$S" install --group labusers --yes
    export FAKE_NO_LISTEN=1
    run bash "$S" remove --yes
    echo "$output"
    [ "$status" -eq 0 ]
    ! acl_has 1000000 || false
    [ ! -f "$DROPIN" ]
}

@test "docker-access:getfacl 失敗時 remove 失敗並保留 drop-in" {
    bash "$S" install --group labusers --yes
    stub getfacl 'exit 1'
    run bash "$S" remove --yes
    [ "$status" -ne 0 ]
    [ -f "$DROPIN" ]
}

@test "docker-access:drop-in 已刪但 systemd 還載入著時 remove 重新 daemon-reload" {
    export FAKE_DROPIN_PATHS="$DROPIN"
    run bash "$S" remove --yes
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep -q 'systemctl daemon-reload'
}

@test "docker-access:daemon-reload 失敗時 remove 失敗" {
    bash "$S" install --group labusers --yes
    export FAKE_RELOAD_RC=1
    run bash "$S" remove --yes
    [ "$status" -ne 0 ]
    [[ "$output" != *"已移除"* ]]
}

@test "docker-access:remove 不接受 --group(#242 B-M7)" {
    bash "$S" install --group labusers --yes
    run bash "$S" remove --group labusers --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *"--group"* ]]
    acl_has 1000000
    run bash "$S" --remove --group labusers --host 192.0.2.21 --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *"--group"* ]]
}
