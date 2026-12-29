#!/usr/bin/env bats

load helper

setup() {
    common_setup
    printf '#!/bin/sh\necho "${DOCKER_HOST:-unset} ${DOCKER_CONTEXT:-} $*" >> %s/log/dh\ncase "$1" in info) exit 0 ;; inspect) exit 1 ;; esac\nexit 0\n' "$T" > "$T/bin/docker"
    chmod 755 "$T/bin/docker"
}
teardown() { common_teardown; }

only_rootful() {
    [ -s "$T/log/dh" ]
    ! grep -v '^unix:///var/run/docker.sock  ' "$T/log/dh" || false
}

@test "系統工具:node-exporter check 一律用 rootful socket,不經 rootless 的 docker 指令(#242 B-H4)" {
    DOCKER_HOST=unix:///run/user/1000005/docker.sock DOCKER_CONTEXT=x run bash /repo/monitor/client/install-node-exporter.sh check
    echo "$output"
    [ "$status" -eq 0 ]
    only_rootful
}

@test "系統工具:remove-node-exporter 一律用 rootful socket(#242 B-H4)" {
    run env -u DOCKER_HOST bash /repo/monitor/client/remove-node-exporter.sh here
    echo "$output"
    [ "$status" -eq 0 ]
    only_rootful
}

@test "系統工具:node-exporter 遠端檢查的 docker 指令都指定 rootful socket 或用 sudo(#242 B-H4)" {
    run grep -nE "r_ssh(_in)? \"\\\$i\" .*docker info" /repo/monitor/client/install-node-exporter.sh
    [ "$status" -eq 0 ]
    ! printf '%s\n' "$output" | grep -v 'DOCKER_HOST=unix:///var/run/docker.sock' | grep -v 'sudo' || false
}

@test "ldap:shellcheck 沒有警告(#242 B-L4)" {
    LC_ALL=C.UTF-8 run shellcheck -S warning -e SC2064 -x /repo/ldap/*.sh /repo/ldap/test/helper.bash /repo/monitor/client/*.sh
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "ldap:ldap/test/run.sh 用有 python3 的 test 映像檔(#242 C-A6)" {
    ! grep -q 'onboard/test' /repo/ldap/test/run.sh || false
    grep -q 'test/run.sh' /repo/ldap/test/run.sh
}
