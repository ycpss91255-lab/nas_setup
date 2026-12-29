#!/usr/bin/env bats

load helper

setup() {
    common_setup
    mkdir -p "$T/g" "$T/u"
    printf 'secret-pw' > "$T/pw"; chmod 600 "$T/pw"
    cat > "$T/bin/ldapsearch" <<EOF
#!/bin/bash
echo "ldapsearch \$*" >> "$T/log/calls"
for a; do case "\$a" in -w) echo "PASSWORD ON CMDLINE" >> "$T/log/calls" ;; esac; done
f=""; for a; do case "\$a" in '('*) f="\$a" ;; esac; done
if [[ "\$f" =~ cn=([^\)]+)\) ]] && [[ "\$f" == *posixGroup* ]]; then
    g="\${BASH_REMATCH[1]}"
    [ -f "$T/g/\$g" ] || exit 0
    echo "dn: cn=\$g,ou=group,dc=example,dc=com"
    while read -r m; do [ -n "\$m" ] && echo "memberUid: \$m"; done < "$T/g/\$g"
    echo
elif [[ "\$f" =~ uid=([^\)]+)\) ]]; then
    u="\${BASH_REMATCH[1]}"
    [ -f "$T/u/\$u" ] && { echo "dn: uid=\$u,ou=people,dc=example,dc=com"; echo; }
fi
exit 0
EOF
    cat > "$T/bin/ldapmodify" <<EOF
#!/bin/bash
echo "ldapmodify \$*" >> "$T/log/calls"
pf=""; prev=""; for a; do [ "\$prev" = -y ] && pf="\$a"; [ "\$a" = -w ] && echo "PASSWORD ON CMDLINE" >> "$T/log/calls"; prev="\$a"; done
[ -n "\$pf" ] && cat "\$pf" > "$T/log/pw"
cat > "$T/log/ldif"
rc="\${LDAPMODIFY_RC:-0}"; [ "\$rc" -eq 0 ] || exit "\$rc"
g="\$(sed -n 's/^dn: cn=\([^,]*\),.*/\1/p' "$T/log/ldif")"
op="\$(sed -n 's/^\(add\|delete\): memberUid\$/\1/p' "$T/log/ldif")"
for m in \$(sed -n 's/^memberUid: //p' "$T/log/ldif"); do
    if [ "\$op" = add ]; then echo "\$m" >> "$T/g/\$g"; else sed -i "/^\$m\\\$/d" "$T/g/\$g"; fi
done
exit 0
EOF
    chmod +x "$T/bin/ldapsearch" "$T/bin/ldapmodify"
    : > "$T/g/lab-gpu"
    touch "$T/u/alice" "$T/u/bob"
}
teardown() { common_teardown; }

gm() { bash /repo/ldap/ldap-group-member.sh --nas 192.0.2.10 --domain example.com --admin-pw-file "$T/pw" "$@"; }

@test "ldap-group-member:--help 顯示中文說明" {
    run bash /repo/ldap/ldap-group-member.sh --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"群組"* ]]
    [[ "$output" == *"add"* ]]
    [[ "$output" == *"remove"* ]]
}

@test "ldap-group-member:add 把使用者加進群組,密碼用檔案給 ldapmodify" {
    run gm add --group lab-gpu --user alice --yes
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^dn: cn=lab-gpu,ou=group,dc=example,dc=com$' "$T/log/ldif"
    grep -q '^add: memberUid$' "$T/log/ldif"
    grep -q '^memberUid: alice$' "$T/log/ldif"
    grep -q -- '-D cn=admin,dc=example,dc=com' "$T/log/calls"
    grep -q -- '-H ldaps://192.0.2.10:636' "$T/log/calls"
    [ "$(cat "$T/log/pw")" = "secret-pw" ]
    ! grep -q 'PASSWORD ON CMDLINE' "$T/log/calls"
    ! grep -q 'secret-pw' "$T/log/calls"
}

@test "ldap-group-member:add 一次加多人,已在群組的人跳過" {
    echo alice > "$T/g/lab-gpu"
    run gm add --group lab-gpu --user alice,bob --yes
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^memberUid: bob$' "$T/log/ldif"
    ! grep -q '^memberUid: alice$' "$T/log/ldif"
    [[ "$output" == *"alice"*"已經在"* ]]
}

@test "ldap-group-member:add 全部都已在群組時不呼叫 ldapmodify" {
    echo alice > "$T/g/lab-gpu"
    run gm add --group lab-gpu --user alice --yes
    [ "$status" -eq 0 ]
    ! grep -q '^ldapmodify' "$T/log/calls"
}

@test "ldap-group-member:remove 把使用者移出群組" {
    printf 'alice\nbob\n' > "$T/g/lab-gpu"
    run gm remove --group lab-gpu --user bob --yes
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^delete: memberUid$' "$T/log/ldif"
    grep -q '^memberUid: bob$' "$T/log/ldif"
    ! grep -q '^memberUid: alice$' "$T/log/ldif"
}

@test "ldap-group-member:remove 不在群組的人跳過，不呼叫 ldapmodify" {
    run gm remove --group lab-gpu --user bob --yes
    [ "$status" -eq 0 ]
    ! grep -q '^ldapmodify' "$T/log/calls"
}

@test "ldap-group-member:群組不存在時停止，不修改" {
    run gm add --group nope --user alice --yes
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"nope"* ]]
    ! grep -q '^ldapmodify' "$T/log/calls"
}

@test "ldap-group-member:add 的使用者不存在時停止，不修改" {
    run gm add --group lab-gpu --user alice,ghost --yes
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"ghost"* ]]
    ! grep -q '^ldapmodify' "$T/log/calls"
}

@test "ldap-group-member:確認時回答 n 就不修改" {
    run bash -c "echo n | bash /repo/ldap/ldap-group-member.sh --nas 192.0.2.10 --domain example.com --admin-pw-file '$T/pw' add --group lab-gpu --user alice"
    echo "$output"
    [ "$status" -ne 0 ]
    ! grep -q '^ldapmodify' "$T/log/calls"
}

@test "ldap-group-member:沒給密碼檔時從輸入讀管理員密碼" {
    run bash -c "printf 'typed-pw\ny\n' | bash /repo/ldap/ldap-group-member.sh --nas 192.0.2.10 --domain example.com add --group lab-gpu --user alice"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat "$T/log/pw")" = "typed-pw" ]
    ! grep -q 'typed-pw' "$T/log/calls"
}

@test "ldap-group-member:list 列出群組成員，不修改" {
    printf 'alice\nbob\n' > "$T/g/lab-gpu"
    run gm list --group lab-gpu </dev/null
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"alice"* ]]
    [[ "$output" == *"bob"* ]]
    ! grep -q '^ldapmodify' "$T/log/calls"
}

@test "ldap-group-member:ldapmodify 失敗時回傳錯誤" {
    export LDAPMODIFY_RC=49
    run gm add --group lab-gpu --user alice --yes
    [ "$status" -ne 0 ]
}

@test "ldap-group-member:密碼檔權限不是 600 時停止" {
    chmod 644 "$T/pw"
    run gm add --group lab-gpu --user alice --yes
    [ "$status" -ne 0 ]
    ! grep -q '^ldapmodify' "$T/log/calls"
}

@test "ldap-group-member:不合法的名稱停止" {
    run gm add --group 'lab-gpu)(x' --user alice --yes
    [ "$status" -ne 0 ]
    run gm add --group lab-gpu --user 'a*' --yes
    [ "$status" -ne 0 ]
    ! grep -q '^ldapmodify' "$T/log/calls"
}
