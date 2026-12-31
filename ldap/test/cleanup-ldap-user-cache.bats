#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"; mkdir "$T/bin"; export PATH="$T/bin:$PATH"
    cat > "$T/bin/systemctl" <<'EOF'
#!/bin/sh
case "$*" in
    "is-active --quiet sssd"|"stop user@1000005.service") exit 0 ;;
    "show -p ActiveState --value user@1000005.service") echo inactive ;;
    *) exit 1 ;;
esac
EOF
    chmod +x "$T/bin/systemctl"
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

@test "清除時一起刪掉這個使用者的公鑰登入時間" {
    mkdir -p -m 700 /var/lib/ldap-offline-key
    echo 1 > /var/lib/ldap-offline-key/alice; echo 1 > /var/lib/ldap-offline-key/bob
    run clean
    rc=$status; a=0; b=0
    [ -e /var/lib/ldap-offline-key/alice ] && a=1
    [ -e /var/lib/ldap-offline-key/bob ] && b=1
    rm -rf /var/lib/ldap-offline-key
    [ "$rc" -eq 0 ]
    [ "$a" -eq 0 ]
    [ "$b" -eq 1 ]
}
