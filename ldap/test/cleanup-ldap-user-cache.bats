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

final_cache_error() {
    export T FAILURE="$1"
    cat > "$T/bin/sss_cache" <<'SH'
#!/bin/sh
if [ -f "$T/first" ]; then
    touch "$T/final"
    [ "$FAILURE" != sss_cache ] || exit 1
else
    touch "$T/first"
fi
SH
    cat > "$T/bin/getent" <<'SH'
#!/bin/sh
if [ "$FAILURE" = getent ] && [ -f "$T/final" ] && [ "$2" = alice ]; then
    touch "$T/query-error"
    exit 1
fi
exit 2
SH
    chmod +x "$T/bin/getent"
    sed -i '2i [ "$FAILURE" != sssd ] || [ ! -f "$T/final" ] || [ "$*" != "is-active --quiet sssd" ] || exit 3' "$T/bin/systemctl"
    run clean
    [ -f "$T/final" ]
    [ "$status" -ne 0 ]
    [[ "$output" != *清除完成* ]]
}

@test "clean 最後查詢帳號時 getent 出錯不能算清除完成" {
    final_cache_error getent
    [ -f "$T/query-error" ]
}

@test "clean 最後一次 sss_cache 失敗不能算清除完成" {
    final_cache_error sss_cache
}

@test "clean 最後確認快取時 sssd 已停止不能算清除完成" {
    final_cache_error sssd
}

@test "clean 最後快取裡已經沒有這個帳號(sss_cache 結束碼 2)算清除完成" {
    export T
    printf '#!/bin/sh\nexit 2\n' > "$T/bin/sss_cache"
    run clean
    [ "$status" -eq 0 ]
    [[ "$output" == *清除完成* ]]
}

@test "clean 最後查到的是同 uid 的別人時不算快取殘留" {
    export T
    printf '#!/bin/sh\n[ "$2" = alice ] || exit 2\necho "bob:x:1000009:1::/home/bob:/bin/sh"\n' > "$T/bin/getent"; chmod +x "$T/bin/getent"
    run clean
    [ "$status" -eq 0 ]
    [[ "$output" == *清除完成* ]]
}
