#!/usr/bin/env bats

load helper

S=/repo/ldap/install-rootless-docker.sh
WRAP=/usr/local/bin/docker

setup() {
    common_setup
    unset LC_ALL LC_MESSAGES LANGUAGE LANG
    id dwl1 >/dev/null 2>&1 || useradd -M -u 4201 -s /bin/bash dwl1
    install -m755 "$S" "$WRAP"
    printf '#!/bin/sh\necho "real-docker $*"\n' > /usr/bin/docker; chmod 755 /usr/bin/docker
    install -d -m700 -o dwl1 /run/user/4201
    chmod 755 "$T" "$T/bin"
    setup_done
}
teardown() {
    setup_ok || return 0
    rm -rf /run/user/4201
    rm -f "$WRAP" /usr/bin/docker
    common_teardown
}
first_use() {
    run runuser -u dwl1 -- env PATH="$T/bin:/usr/local/bin:/usr/bin:/bin" DOCKER_HOST=unix:///run/user/4201/docker.sock "$@" docker ps
    echo "$output"
    [ "$status" -eq 0 ]
    [ "${lines[-1]}" = 'real-docker ps' ]
    run runuser -u dwl1 -- env PATH="$T/bin:/usr/local/bin:/usr/bin:/bin" DOCKER_HOST=unix:///run/user/4201/docker.sock "$@" sh -c 'docker ps 2>/dev/null'
    [ "$output" = 'real-docker ps' ]
    run runuser -u dwl1 -- env PATH="$T/bin:/usr/local/bin:/usr/bin:/bin" DOCKER_HOST=unix:///run/user/4201/docker.sock "$@" docker ps
}

@test "docker 包裝指令:第一次啟動與啟動失敗的提示依系統語言顯示" {
    stub systemctl 'exit 1'; chmod 755 "$T/bin/systemctl"
    first_use LANG=zh_TW.UTF-8
    [[ "$output" == *第一次使用*警告* ]]
    first_use LANG=en_US.UTF-8 LANGUAGE=zh_TW:en
    [[ "$output" == *第一次使用*警告* ]]
    for e in LANG=en_US.UTF-8 LANG=C LANG= LANG=ja_JP.UTF-8 "LANG=zh_TW.UTF-8 LC_MESSAGES=C"; do
        first_use $e
        [[ "$output" == *"First use"*Warning* ]]
        [[ "$output" != *使用* ]]; [[ "$output" != *警告* ]]
    done
}
