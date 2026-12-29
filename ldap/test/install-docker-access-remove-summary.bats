#!/usr/bin/env bats

setup() {
    unset T
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"; mkdir "$T/bin"; export T PATH="$T/bin:$PATH"
    SOCK="$T/docker.sock"
    python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$SOCK"
    getent group docker >/dev/null || groupadd docker
    chown root:docker "$SOCK"; chmod 660 "$SOCK"
    printf '#!/bin/sh\ncase "$1" in show) echo "%s (Stream)" ;; esac\n' "$SOCK" > "$T/bin/systemctl"
    printf '#!/bin/sh\ncase "$2" in g1) echo "g1:*:1000001:" ;; *) exit 2 ;; esac\n' > "$T/bin/getent"
    chmod +x "$T/bin/"*
}
teardown() { [ -f /.dockerenv ] && [ -n "${T:-}" ] || return 0; rm -rf "$T" /etc/systemd/system/docker.socket.d; }
s() { bash /repo/ldap/install-docker-access.sh "$@"; }

@test "remove 子命令確認前顯示移除的摘要" {
    s install --yes --group g1
    run s remove --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"移除 LDAP 帳號的 docker 權限"* ]]
    [[ "$output" != *"會安裝"* ]]
}

@test "remove 子命令顯示移除摘要且取消後保留設定檔" {
    s install --yes --group g1
    run bash -c 'bash /repo/ldap/install-docker-access.sh remove <<< n'
    [ "$status" -ne 0 ]
    [[ "$output" == *"移除 LDAP 帳號的 docker 權限"* ]]
    [ -f /etc/systemd/system/docker.socket.d/ldap-docker-access.conf ]
}
