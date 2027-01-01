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
    cp /etc/passwd "$T/passwd"
    mkdir -p /home/a.b; chown 1000005 /home/a.b
}
teardown() { [ -f /.dockerenv ] || return 0; cp "$T/passwd" /etc/passwd; rm -rf "$T" /home/a.b; }

survey() { bash /repo/ldap/cleanup-ldap-user.sh survey a.b; }
clean()  { bash /repo/ldap/cleanup-ldap-user.sh clean a.b 1000005; }

@test "名稱含點時,別的本機帳號不能被當成同名" {
    echo 'axb:x:5001:5001::/home/axb:/bin/bash' >> /etc/passwd
    run survey
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"uid=1000005"* ]]
    run clean
    [ "$status" -eq 0 ]
    [ ! -e /home/a.b ]
}

@test "真的有同名本機帳號時拒絕" {
    echo 'a.b:x:5001:5001::/home/a.b:/bin/bash' >> /etc/passwd
    run survey
    [ "$status" -ne 0 ]
    run clean
    [ "$status" -ne 0 ]
    [ -d /home/a.b ]
}

@test "uid 已經屬於名稱相近的別人時拒絕" {
    printf '#!/bin/sh\n[ "$2" != 1000005 ] || echo "axb:x:1000005:1000005::/home/axb:/bin/bash"\n' > "$T/bin/getent"
    chmod +x "$T/bin/getent"
    run survey
    [ "$status" -ne 0 ]
    [[ "$output" == *"目前屬於其他使用者 axb"* ]]
}

@test "survey 數字名稱沒有家目錄時不採用 getent 查到的其他帳號 uid" {
    [ ! -e /home/1000005 ]
    export T
    cat > "$T/bin/getent" <<'SH'
#!/bin/sh
[ "$*" = "passwd 1000005" ] || exit 2
echo "$*" >> "$T/lookups"
echo "bob:x:1000005:1000005::/home/bob:/bin/bash"
SH
    chmod +x "$T/bin/getent"
    run bash /repo/ldap/cleanup-ldap-user.sh survey 1000005
    [ "$status" -ne 0 ]
    [ "$(cat "$T/lookups")" = "passwd 1000005" ]
    [[ "$output" != *"uid=1000005"* ]]
}
