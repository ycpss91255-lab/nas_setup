#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"; mkdir "$T/bin"; export PATH="$T/bin:$PATH"
    printf '#!/bin/sh\n' > "$T/bin/sss_cache"; chmod +x "$T/bin/sss_cache"
    mkdir -p /home/alice; chown 1000005 /home/alice
}
teardown() { [ -f /.dockerenv ] || return 0; rm -rf "$T" /home/alice; }

clean() { bash /repo/ldap/cleanup-ldap-user.sh clean alice 1000005; }

@test "節點查不到這個使用者了,才算清除完成" {
    run clean
    [ "$status" -eq 0 ]
    [[ "$output" == *"清除完成"* ]]
}

@test "節點離線、快取裡還有這個使用者時要回報失敗" {
    printf '#!/bin/sh\necho "alice:*:1000005:1000005::/home/alice:/bin/bash"\n' > "$T/bin/getent"; chmod +x "$T/bin/getent"
    run clean
    [ "$status" -ne 0 ]
    [[ "$output" == *"快取"* ]]
    [[ "$output" != *"清除完成"* ]]
}
