#!/usr/bin/env bats

load helper

B="dc=example,dc=com"
SID="S-1-5-21-1-2-3"

setup() {
    common_setup
    export FAKE_LDAP="$T/ldap.json" FAKE_LDAP_LOG="$T/log/ldap" FAKE_ADMIN_PW="admin-pw"
    for c in search add modify delete passwd; do
        case "$c" in search) n=ldapsearch ;; add) n=ldapadd ;; modify) n=ldapmodify ;; delete) n=ldapdelete ;; passwd) n=ldappasswd ;; esac
        printf '#!/bin/bash\nexec python3 /repo/ldap/test/fake-ldap.py %s "$@"\n' "$c" > "$T/bin/$n"
        chmod +x "$T/bin/$n"
    done
    python3 - "$FAKE_LDAP" <<EOF
import json, sys
B = "$B"
db = {
  B: {"objectClass": ["domain"]},
  "ou=people," + B: {"objectClass": ["organizationalUnit"]},
  "ou=group," + B: {"objectClass": ["organizationalUnit"]},
  "cn=curid,ou=idpoolconf," + B: {"objectClass": ["organizationalRole", "sambaUnixIdPool"], "uidNumber": ["1000005"], "gidNumber": ["1000003"]},
  "sambaDomainName=EX," + B: {"objectClass": ["sambaDomain"], "sambaSID": ["$SID"], "sambaNextUserRid": ["1010"]},
  "cn=Domain Users,ou=group," + B: {"objectClass": ["posixGroup"], "cn": ["Domain Users"], "gidNumber": ["1000000"], "memberUid": ["alice"]},
  "cn=lab-gpu,ou=group," + B: {"objectClass": ["posixGroup"], "cn": ["lab-gpu"], "gidNumber": ["1000001"], "memberUid": ["alice"]},
  "cn=lab-users,ou=group," + B: {"objectClass": ["posixGroup"], "cn": ["lab-users"], "gidNumber": ["1000002"], "memberUid": ["alice"]},
  "uid=alice,ou=people," + B: {"objectClass": ["posixAccount", "sambaSamAccount"], "uid": ["alice"], "uidNumber": ["1000004"], "gidNumber": ["1000000"], "sambaSID": ["$SID-1009"]},
}
json.dump(db, open(sys.argv[1], "w"))
EOF
    printf 'admin-pw' > "$T/apw"; chmod 600 "$T/apw"
    printf 'password' > "$T/upw"; chmod 600 "$T/upw"
}
teardown() { common_teardown; }

lu() { bash /repo/ldap/ldap-user.sh --nas 192.0.2.10 --domain example.com --admin-pw-file "$T/apw" --no-home "$@"; }
attr() { python3 -c "import json,sys; e=json.load(open('$FAKE_LDAP')).get(sys.argv[1],{}); print('\n'.join(e.get(sys.argv[2],[])))" "$1" "$2"; }
not() { ! "$@"; }
member() { attr "$1" memberUid | grep -qx "$2"; }
has_dn() { python3 -c "import json,sys; sys.exit(0 if sys.argv[1] in json.load(open('$FAKE_LDAP')) else 1)" "$1"; }

@test "ldap-user:--help 顯示中文說明與所有子命令" {
    run bash /repo/ldap/ldap-user.sh --help
    [ "$status" -eq 0 ]
    for w in add del restore --backup passwd group-add group-del list 群組 密碼; do [[ "$output" == *"$w"* ]]; done
    [[ "$output" == *"批次處理"* ]]
    [[ "$output" == *"sss_cache -E"* ]]
}

@test "ldap-user:add 建立和 QTS 一樣屬性的帳號" {
    run lu add --user bob --password-file "$T/upw" --yes
    echo "$output"
    [ "$status" -eq 0 ]
    D="uid=bob,ou=people,$B"
    for oc in top posixAccount shadowAccount person organizationalPerson inetOrgPerson sambaSamAccount sambaIdmapEntry apple-user; do
        attr "$D" objectClass | grep -qx "$oc"
    done
    [ "$(attr "$D" uidNumber)" = 1000005 ]
    [ "$(attr "$D" gidNumber)" = 1000000 ]
    [ "$(attr "$D" homeDirectory)" = /home/bob ]
    [ "$(attr "$D" cn)" = bob ]
    [ "$(attr "$D" sn)" = bob ]
    [ "$(attr "$D" displayName)" = bob ]
    [ "$(attr "$D" sambaSID)" = "$SID-1010" ]
    [ "$(attr "$D" sambaNTPassword)" = 8846F7EAEE8FB117AD06BDD830B7586C ]
    [ "$(attr "$D" sambaLMPassword)" = E52CAC67419A9A224A3B108F3FA6CB6D ]
    [ "$(attr "$D" sambaAcctFlags)" = "[U          ]" ]
    [ "$(attr "$D" shadowMax)" = 99999 ]
    [ "$(attr "$D" shadowExpire)" = -1 ]
    [ "$(attr "$D" shadowLastChange)" -gt 20000 ]
    [ "$(attr "$D" sambaPwdLastSet)" -gt 1700000000 ]
    [ "$(attr "$D" userPassword)" = "{CRYPT}fake:password" ]
    [ "$(attr "cn=curid,ou=idpoolconf,$B" uidNumber)" = 1000006 ]
    [ "$(attr "sambaDomainName=EX,$B" sambaNextUserRid)" = 1011 ]
    attr "cn=Domain Users,ou=group,$B" memberUid | grep -qx bob
}

@test "ldap-user:密碼不出現在任何命令列" {
    run lu add --user bob --password-file "$T/upw" --yes
    [ "$status" -eq 0 ]
    not grep -q PASSWORD-ON-CMDLINE "$T/log/ldap"
    not grep -q -e 'password' -e 'admin-pw' "$T/log/ldap"
}

@test "ldap-user:add 時 curid 指到已用的 uid 就往後找" {
    python3 -c "import json; d=json.load(open('$FAKE_LDAP')); d['cn=curid,ou=idpoolconf,$B']['uidNumber']=['1000004']; json.dump(d,open('$FAKE_LDAP','w'))"
    run lu add --user bob --password-file "$T/upw" --yes
    [ "$status" -eq 0 ]
    [ "$(attr "uid=bob,ou=people,$B" uidNumber)" = 1000005 ]
    [ "$(attr "cn=curid,ou=idpoolconf,$B" uidNumber)" = 1000006 ]
}

@test "ldap-user:add 時 NextUserRid 已被用就往後找" {
    python3 -c "import json; d=json.load(open('$FAKE_LDAP')); d['sambaDomainName=EX,$B']['sambaNextUserRid']=['1009']; json.dump(d,open('$FAKE_LDAP','w'))"
    run lu add --user bob --password-file "$T/upw" --yes
    [ "$status" -eq 0 ]
    [ "$(attr "uid=bob,ou=people,$B" sambaSID)" = "$SID-1010" ]
}

@test "ldap-user:add --group 同時加入群組" {
    run lu add --user bob --password-file "$T/upw" --group lab-gpu,lab-users --yes
    [ "$status" -eq 0 ]
    attr "cn=lab-gpu,ou=group,$B" memberUid | grep -qx bob
    attr "cn=lab-users,ou=group,$B" memberUid | grep -qx bob
}

@test "ldap-user:add 不存在的群組時停止，不建立帳號" {
    run lu add --user bob --password-file "$T/upw" --group nope --yes
    [ "$status" -ne 0 ]
    not has_dn "uid=bob,ou=people,$B"
}

@test "ldap-user:add 已經存在的帳號不重建，只補群組" {
    run lu add --user alice --password-file "$T/upw" --group lab-gpu,lab-users --yes
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"已經存在"* ]]
    [ "$(attr "uid=alice,ou=people,$B" uidNumber)" = 1000004 ]
    not grep -q '^ldapadd' "$T/log/ldap"
    not grep -q '^ldappasswd' "$T/log/ldap"
}

@test "ldap-user:add 沒給密碼檔時輸入兩次，不一致就停止" {
    run bash -c "printf 'admin-pw\nabc12345\nxyz12345\n' | bash /repo/ldap/ldap-user.sh --nas 192.0.2.10 --domain example.com --no-home add --user bob --yes"
    echo "$output"
    [ "$status" -ne 0 ]
    not has_dn "uid=bob,ou=people,$B"
}

@test "ldap-user:add 沒給密碼檔時輸入兩次一致就建立" {
    run bash -c "printf 'admin-pw\npassword\npassword\n' | bash /repo/ldap/ldap-user.sh --nas 192.0.2.10 --domain example.com --no-home add --user bob --yes"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(attr "uid=bob,ou=people,$B" sambaNTPassword)" = 8846F7EAEE8FB117AD06BDD830B7586C ]
}

@test "ldap-user:add 後呼叫 NAS 家目錄建立步驟" {
    mkdir -p "$T/repo"; cp -r /repo/ldap "$T/repo/"
    printf '#!/bin/bash\n[ "$1" = --help ] && { echo "--bind-user NAME --bind-pw-file FILE"; exit 0; }\necho "init-nas-home $*" >> %s/log/home\n' "$T" > "$T/repo/ldap/init-nas-home.sh"
    run bash "$T/repo/ldap/ldap-user.sh" --nas 192.0.2.10 --domain example.com --admin-pw-file "$T/apw" --home-ssh nas-ssh --bind-user reader add --user bob --password-file "$T/upw" --yes
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q -- '--nas nas-ssh' "$T/log/home"
    grep -q -- '--user bob' "$T/log/home"
    grep -q -- '--bind-user reader' "$T/log/home"
}

@test "ldap-user:--no-home 不呼叫家目錄步驟" {
    mkdir -p "$T/repo"; cp -r /repo/ldap "$T/repo/"
    printf '#!/bin/bash\necho "init-nas-home $*" >> %s/log/home\n' "$T" > "$T/repo/ldap/init-nas-home.sh"
    run bash "$T/repo/ldap/ldap-user.sh" --nas 192.0.2.10 --domain example.com --admin-pw-file "$T/apw" --no-home add --user bob --password-file "$T/upw" --yes
    [ "$status" -eq 0 ]
    [ ! -e "$T/log/home" ]
}

@test "ldap-user:del 先備份 ldif,移出所有群組再刪除" {
    run lu del --user alice --backup-dir "$T/bak" --yes
    echo "$output"
    [ "$status" -eq 0 ]
    not has_dn "uid=alice,ou=people,$B"
    not member "cn=lab-gpu,ou=group,$B" alice
    not member "cn=Domain Users,ou=group,$B" alice
    f="$(ls "$T/bak"/alice-*.ldif)"
    grep -q "^dn: uid=alice,ou=people,$B" "$f"
    grep -q "^uidNumber: 1000004" "$f"
    grep -q "^dn: cn=lab-gpu,ou=group,$B" "$f"
    [ "$(stat -c %a "$f")" = 600 ]
}

@test "ldap-user:del 不存在的帳號跳過" {
    run lu del --user ghost --backup-dir "$T/bak" --yes
    [ "$status" -eq 0 ]
    not grep -q '^ldapdelete' "$T/log/ldap"
}

@test "ldap-user:del 備份失敗時不刪除" {
    : > "$T/notdir"
    run lu del --user alice --backup-dir "$T/notdir/x" --yes
    [ "$status" -ne 0 ]
    has_dn "uid=alice,ou=people,$B"
}

@test "ldap-user:passwd 更新登入、SMB 密碼與修改時間" {
    run lu passwd --user alice --password-file "$T/upw" --yes
    echo "$output"
    [ "$status" -eq 0 ]
    D="uid=alice,ou=people,$B"
    [ "$(attr "$D" userPassword)" = "{CRYPT}fake:password" ]
    [ "$(attr "$D" sambaNTPassword)" = 8846F7EAEE8FB117AD06BDD830B7586C ]
    [ "$(attr "$D" sambaLMPassword)" = E52CAC67419A9A224A3B108F3FA6CB6D ]
    [ "$(attr "$D" sambaPwdLastSet)" -gt 1700000000 ]
    [ "$(attr "$D" shadowLastChange)" -gt 20000 ]
}

@test "ldap-user:passwd 超過 14 字的密碼不留 LM" {
    python3 -c "import json; d=json.load(open('$FAKE_LDAP')); d['uid=alice,ou=people,$B']['sambaLMPassword']=['OLD']; json.dump(d,open('$FAKE_LDAP','w'))"
    printf '1234567890123456' > "$T/upw"
    run lu passwd --user alice --password-file "$T/upw" --yes
    [ "$status" -eq 0 ]
    [ -z "$(attr "uid=alice,ou=people,$B" sambaLMPassword)" ]
    [ "$(attr "uid=alice,ou=people,$B" sambaNTPassword)" = B44771D404EF1083661A6A86C0084D45 ]
}

@test "ldap-user:passwd 不存在的帳號停止" {
    run lu passwd --user ghost --password-file "$T/upw" --yes
    [ "$status" -ne 0 ]
}

@test "ldap-user:group-add 已在群組的人跳過，其他人加入" {
    run lu add --user bob --password-file "$T/upw" --yes
    run lu group-add --group lab-gpu --user alice,bob --yes
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(attr "cn=lab-gpu,ou=group,$B" memberUid | grep -cx alice)" = 1 ]
    attr "cn=lab-gpu,ou=group,$B" memberUid | grep -qx bob
}

@test "ldap-user:group-add 帳號不存在時停止" {
    run lu group-add --group lab-gpu --user ghost --yes
    [ "$status" -ne 0 ]
}

@test "ldap-user:group-del 移出群組，不在群組的人跳過" {
    run lu group-del --group lab-gpu --user alice,ghost --yes
    echo "$output"
    [ "$status" -eq 0 ]
    not member "cn=lab-gpu,ou=group,$B" alice
}

@test "ldap-user:不能把人移出所有帳號都在的主要群組" {
    run lu group-del --group "Domain Users" --user alice --yes
    [ "$status" -ne 0 ]
    attr "cn=Domain Users,ou=group,$B" memberUid | grep -qx alice
}

@test "ldap-user:list 列出帳號與群組" {
    run lu list
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"alice"*"lab-gpu"* ]]
}

@test "ldap-user:list --group 列出成員" {
    run lu list --group lab-gpu
    [ "$status" -eq 0 ]
    [[ "$output" == *"alice"* ]]
}

@test "ldap-user:確認時回答 n 就不修改" {
    run bash -c "echo n | bash /repo/ldap/ldap-user.sh --nas 192.0.2.10 --domain example.com --admin-pw-file '$T/apw' --no-home del --user alice --backup-dir '$T/bak'"
    [ "$status" -ne 0 ]
    has_dn "uid=alice,ou=people,$B"
}

@test "ldap-user:--dry-run 只顯示不修改" {
    run lu --dry-run add --user bob --password-file "$T/upw" --group lab-gpu
    echo "$output"
    [ "$status" -eq 0 ]
    not has_dn "uid=bob,ou=people,$B"
    not grep -q -E '^(ldapadd|ldapmodify|ldappasswd|ldapdelete)' "$T/log/ldap"
}

@test "ldap-user:管理員密碼錯誤時停止" {
    printf 'wrong' > "$T/apw"
    run lu add --user bob --password-file "$T/upw" --yes
    [ "$status" -ne 0 ]
    not has_dn "uid=bob,ou=people,$B"
}

@test "ldap-user:密碼檔權限不是 600 時停止" {
    chmod 644 "$T/apw"
    run lu list
    [ "$status" -ne 0 ]
}

@test "ldap-user:不合法的名稱停止" {
    run lu add --user 'a*' --password-file "$T/upw" --yes
    [ "$status" -ne 0 ]
    run lu group-add --group 'x)(y' --user alice --yes
    [ "$status" -ne 0 ]
    run lu group-add --group 'lab-gpu ' --user alice --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *"群組名稱不合法"* ]]
}

@test "ldap-user:新增帳號時 curid 被別人改過就停止" {
    cat > "$T/bin/ldapmodify" <<'EOF'
#!/bin/bash
in="$(cat)"
if grep -q 'cn=curid' <<< "$in"; then
    python3 -c "import json,os; p=os.environ['FAKE_LDAP']; d=json.load(open(p)); d['cn=curid,ou=idpoolconf,dc=example,dc=com']['uidNumber']=['1000050']; json.dump(d,open(p,'w'))"
fi
printf '%s\n' "$in" | python3 /repo/ldap/test/fake-ldap.py modify "$@"
EOF
    chmod +x "$T/bin/ldapmodify"
    run lu add --user bob --password-file "$T/upw" --yes
    echo "$output"
    [ "$status" -ne 0 ]
    not has_dn "uid=bob,ou=people,$B"
}

@test "ldap-hash:NT 與 LM 和已知值相同" {
    [ "$(printf 'password' | python3 -I /repo/ldap/ldap-hash.py | paste -sd' ')" = "8846F7EAEE8FB117AD06BDD830B7586C E52CAC67419A9A224A3B108F3FA6CB6D" ]
    [ "$(printf '' | python3 -I /repo/ldap/ldap-hash.py | paste -sd' ')" = "31D6CFE0D16AE931B73C59D7E0C089C0 AAD3B435B51404EEAAD3B435B51404EE" ]
    [ "$(printf '中文密碼' | python3 -I /repo/ldap/ldap-hash.py | paste -sd' ')" = "00E4F2166F5846F3970F64E2D22CD4EA -" ]
}

@test "ldap-user:del 提醒節點上 rootless docker 的殘留要另外清" {
    run lu del --user alice --backup-dir "$T/bak" --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"cleanup-ldap-user.sh"* ]]
    [[ "$output" == *"/etc/subuid"* ]]
    [[ "$output" == *"/var/lib/rootless-docker/1000004"* ]]
}

@test "ldap-user:舊版家目錄腳本不支援 --bind-user 時只帶 --nas、--user" {
    mkdir -p "$T/repo"; cp -r /repo/ldap "$T/repo/"
    printf '#!/bin/bash\n[ "$1" = --help ] && { echo "--nas IP --user NAME"; exit 0; }\necho "init-nas-home $*" >> %s/log/home\n' "$T" > "$T/repo/ldap/init-nas-home.sh"
    run bash "$T/repo/ldap/ldap-user.sh" --nas 192.0.2.10 --domain example.com --admin-pw-file "$T/apw" --home-ssh nas-ssh --bind-user reader add --user bob --password-file "$T/upw" --yes
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat "$T/log/home")" = "init-nas-home --nas nas-ssh --user bob" ]
}

@test "ldap-user:add 查詢已用 uid 失敗時停止，不動計數也不建立" {
    export FAKE_FAIL_FILTER="(objectClass=posixAccount)"
    run lu add --user bob --password-file "$T/upw" --yes
    echo "$output"
    [ "$status" -ne 0 ]
    not has_dn "uid=bob,ou=people,$B"
    [ "$(attr "cn=curid,ou=idpoolconf,$B" uidNumber)" = 1000005 ]
}

@test "ldap-user:add 查詢已用 RID 失敗時停止" {
    export FAKE_FAIL_FILTER="(sambaSID="
    run lu add --user bob --password-file "$T/upw" --yes
    [ "$status" -ne 0 ]
    not has_dn "uid=bob,ou=people,$B"
    [ "$(attr "sambaDomainName=EX,$B" sambaNextUserRid)" = 1010 ]
}

@test "ldap-user:del 查詢群組失敗時停止，不刪除" {
    export FAKE_FAIL_FILTER="(memberUid=alice)"
    run lu del --user alice --backup-dir "$T/bak" --yes
    echo "$output"
    [ "$status" -ne 0 ]
    has_dn "uid=alice,ou=people,$B"
}

@test "ldap-user:group-del 查詢群組失敗時停止，不當成不在群組" {
    export FAKE_FAIL_FILTER="(cn=lab-gpu)"
    run lu group-del --group lab-gpu --user alice --yes
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" != *"跳過"* ]]
}

@test "ldap-user:del 會處理名稱是 base64 輸出的群組" {
    python3 -c "import json; d=json.load(open('$FAKE_LDAP')); d['cn=實驗組,ou=group,$B']={'objectClass':['posixGroup'],'cn':['實驗組'],'gidNumber':['1000009'],'memberUid':['alice']}; json.dump(d,open('$FAKE_LDAP','w'))"
    run lu del --user alice --backup-dir "$T/bak" --yes
    echo "$output"
    [ "$status" -eq 0 ]
    not member "cn=實驗組,ou=group,$B" alice
    not has_dn "uid=alice,ou=people,$B"
    run lu restore --backup "$T"/bak/*.ldif --yes
    [ "$status" -eq 0 ]
    member "cn=實驗組,ou=group,$B" alice
}

@test "ldap-user:del 的備份包含完整群組資料" {
    run lu del --user alice --backup-dir "$T/bak" --yes
    [ "$status" -eq 0 ]
    f="$(ls "$T/bak"/alice-*.ldif)"
    grep -q '^gidNumber: 1000001' "$f"
    grep -q '^objectClass: posixGroup' "$f"
}

@test "ldap-user:帳號大小寫不同時，用 LDAP 裡的名稱處理群組" {
    run lu del --user Alice --backup-dir "$T/bak" --yes
    echo "$output"
    [ "$status" -eq 0 ]
    not member "cn=lab-gpu,ou=group,$B" alice
    not has_dn "uid=alice,ou=people,$B"
}

@test "ldap-user:group-add 大小寫不同時寫入 LDAP 裡的名稱" {
    run lu group-add --group lab-users --user ALICE --yes
    [ "$status" -eq 0 ]
    not member "cn=lab-users,ou=group,$B" ALICE
}

@test "ldap-user:已存在的帳號缺主要群組時也要確認" {
    python3 -c "import json; d=json.load(open('$FAKE_LDAP')); d['cn=Domain Users,ou=group,$B']['memberUid']=[]; json.dump(d,open('$FAKE_LDAP','w'))"
    run bash -c "echo n | bash /repo/ldap/ldap-user.sh --nas 192.0.2.10 --domain example.com --admin-pw-file '$T/apw' --no-home add --user alice"
    echo "$output"
    [ "$status" -ne 0 ]
    not member "cn=Domain Users,ou=group,$B" alice
}

@test "ldap-user:--everyone-group 不合法時停止" {
    run lu --everyone-group '*' list
    [ "$status" -ne 0 ]
}

@test "ldap-user:不能新增或刪除保留名稱與查詢帳號" {
    run lu add --user root --password-file "$T/upw" --yes
    [ "$status" -ne 0 ]
    run lu add --user admin --password-file "$T/upw" --yes
    [ "$status" -ne 0 ]
    run lu --bind-user alice del --user alice --backup-dir "$T/bak" --yes
    [ "$status" -ne 0 ]
    has_dn "uid=alice,ou=people,$B"
}

@test "ldap-user:輸入的密碼保留前後空白" {
    run bash -c "printf 'admin-pw\n  password  \n  password  \n' | bash /repo/ldap/ldap-user.sh --nas 192.0.2.10 --domain example.com --no-home add --user bob --yes"
    [ "$status" -eq 0 ]
    [ "$(attr "uid=bob,ou=people,$B" userPassword)" = "{CRYPT}fake:  password  " ]
}

@test "ldap-user:passwd 的 SMB 雜湊寫入失敗時說明登入密碼已改" {
    cat > "$T/bin/ldapmodify" <<'EOF2'
#!/bin/bash
exit 50
EOF2
    chmod +x "$T/bin/ldapmodify"
    run lu passwd --user alice --password-file "$T/upw" --yes
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"登入密碼已更新"* ]]
}

@test "ldap-hash:轉大寫後才變成 ASCII 的密碼不留 LM" {
    [ "$(printf 'ß' | python3 -I /repo/ldap/ldap-hash.py | sed -n 2p)" = "-" ]
}

@test "ldap-hash:不受 locale 影響" {
    [ "$(printf '中文密碼' | LC_ALL=C PYTHONIOENCODING= python3 -I /repo/ldap/ldap-hash.py | sed -n 1p)" = 00E4F2166F5846F3970F64E2D22CD4EA ]
}

@test "ldap-user:家目錄腳本支援 --entry 時直接給 uid/gid,不用查詢帳號密碼" {
    mkdir -p "$T/repo"; cp -r /repo/ldap "$T/repo/"
    printf '#!/bin/bash\n[ "$1" = --help ] && { echo "--entry NAME:UID:GID --bind-user NAME"; exit 0; }\necho "init-nas-home $*" >> %s/log/home\n' "$T" > "$T/repo/ldap/init-nas-home.sh"
    run bash "$T/repo/ldap/ldap-user.sh" --nas 192.0.2.10 --domain example.com --admin-pw-file "$T/apw" --home-ssh nas-ssh add --user bob --password-file "$T/upw" --yes
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat "$T/log/home")" = "init-nas-home --nas nas-ssh --entry bob:1000005:1000000" ]
}

@test "ldap-user:第一次設定可以用 add 建查詢帳號，只在主要群組、不建家目錄" {
    mkdir -p "$T/repo/ldap"; cp /repo/ldap/ldap-user.sh /repo/ldap/ldap-hash.py "$T/repo/ldap/"
    printf '#!/bin/bash\n[ "$1" = --help ] && { echo "--entry NAME:UID:GID"; exit 0; }\necho "init-nas-home $*" >> %s/log/home\n' "$T" > "$T/repo/ldap/init-nas-home.sh"
    run bash "$T/repo/ldap/ldap-user.sh" --nas 192.0.2.10 --domain example.com --admin-pw-file "$T/apw" add --user ldap-reader --password-file "$T/upw" --yes
    echo "$output"
    [ "$status" -eq 0 ]
    has_dn "uid=ldap-reader,ou=people,$B"
    member "cn=Domain Users,ou=group,$B" ldap-reader
    not member "cn=lab-users,ou=group,$B" ldap-reader
    [ ! -e "$T/log/home" ]
}

@test "ldap-user:查詢帳號不能加群組，已經存在也不動" {
    run lu add --user ldap-reader --group lab-users --password-file "$T/upw" --yes
    [ "$status" -ne 0 ]
    not has_dn "uid=ldap-reader,ou=people,$B"
    run lu --bind-user alice add --user alice --password-file "$T/upw" --yes
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"已經存在"* ]]
    [ "$(attr "uid=alice,ou=people,$B" uidNumber)" = "1000004" ]
    run lu del --user ldap-reader --backup-dir "$T/bak" --yes
    [ "$status" -ne 0 ]
}

restore_backup() {
    lu del --user alice --backup-dir "$T/bak" --yes
    local files=("$T"/bak/*.ldif)
    F="${files[0]}"
    : > "$FAKE_LDAP_LOG"
    : > "$FAKE_LDAP_LOG.ldif"
}

restore_rejected() {
    run lu restore --backup "$F" --yes "$@"
    [ "$status" -ne 0 ]
    ! grep -q '^ldap' "$FAKE_LDAP_LOG" || false
}

@test "ldap-user:restore 原樣加回帳號與密碼，保留備份，不建家目錄" {
    lu passwd --user alice --password-file "$T/upw" --yes
    restore_backup
    cp "$F" "$T/original"
    chmod 400 "$F"
    mkdir "$T/repo"; cp -r /repo/ldap "$T/repo/"
    printf 'touch "$T/home"\n' > "$T/repo/ldap/init-nas-home.sh"
    run bash "$T/repo/ldap/ldap-user.sh" --nas 192.0.2.10 --domain example.com --admin-pw-file "$T/apw" restore --backup "$F" --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *備份檔仍在*"$F"*含密碼雜湊* ]]
    [[ "$output" != *fake:password* ]]
    cmp "$T/original" "$F"
    [ ! -e "$T/home" ]
    D="uid=alice,ou=people,$B"
    [ "$(attr "$D" userPassword)" = "{CRYPT}fake:password" ]
    [ "$(attr "$D" sambaNTPassword)" = 8846F7EAEE8FB117AD06BDD830B7586C ]
    [ "$(attr "$D" sambaSID)" = "$SID-1009" ]
    [ "$(attr "$D" uidNumber)" = 1000004 ]
    for g in "Domain Users" lab-gpu lab-users; do member "cn=$g,ou=group,$B" alice; done
    [ "$(grep -c '^ldapadd ' "$FAKE_LDAP_LOG")" -eq 1 ]
    ! grep -q '^ldappasswd' "$FAKE_LDAP_LOG" || false
}

@test "ldap-user:restore 只補缺少的成員，跳過已刪群組與已有成員" {
    restore_backup
    python3 - "$FAKE_LDAP" <<EOF
import json, sys
d = json.load(open(sys.argv[1]))
del d["cn=lab-users,ou=group,$B"]
d["cn=Domain Users,ou=group,$B"]["memberUid"] = ["alice"]
d["cn=lab-gpu,ou=group,$B"].update(memberUid=["bob"], description=["keep"])
json.dump(d, open(sys.argv[1], "w"))
EOF
    run lu restore --backup "$F" --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *警告*lab-users*跳過* ]]
    ! has_dn "cn=lab-users,ou=group,$B" || false
    [ "$(grep -c '^ldapmodify ' "$FAKE_LDAP_LOG")" -eq 1 ]
    grep -qx 'add: memberUid' "$FAKE_LDAP_LOG.ldif"
    [ "$(attr "cn=lab-gpu,ou=group,$B" description)" = keep ]
    member "cn=lab-gpu,ou=group,$B" bob
    member "cn=lab-gpu,ou=group,$B" alice
}

@test "ldap-user:restore 預覽列出帳號、uid 與群組，取消不修改" {
    restore_backup
    run lu restore --backup "$F" --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *alice*1000004*"Domain Users"*lab-gpu*lab-users*--dry-run* ]]
    run lu restore --backup "$F" <<< n
    [ "$status" -ne 0 ]
    [[ "$output" == *已取消* ]]
    ! grep -q '^ldap' "$FAKE_LDAP_LOG" || false
}

@test "ldap-user:restore 要有可讀的備份檔，拒絕其他權限與指定帳號" {
    restore_backup
    run lu restore --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *--backup* ]]
    restore_rejected --user bob
    chmod 640 "$F"
    restore_rejected
    [[ "$output" == *備份檔權限* ]]
    rm "$F"
    restore_rejected
    [[ "$output" == *讀不到備份檔* ]]
}

@test "ldap-user:restore 拒絕錯誤網域、格式、重複帳號、保留名稱與查詢帳號" {
    restore_backup
    restore_rejected --domain other.com
    restore_rejected --bind-user ALICE
    [[ "$output" == *查詢帳號* ]]
    cp "$F" "$T/original"
    for edit in '/^uid:/d' '/^uidNumber:/d' 's/ou=group/ou=other/' 's/ou=people/ou=group/' 's/^uid: alice/uid: bob/' 's/^cn: lab-users/cn: other/' '2i changetype: delete'; do
        sed "$edit" "$T/original" > "$F"
        restore_rejected
        [[ "$output" == *備份檔格式* ]]
    done
    cp "$T/original" "$F"
    printf '\n' >> "$F"
    cat "$T/original" >> "$F"
    restore_rejected
    [[ "$output" == *備份檔格式* ]]
    sed 's/alice/Admin/g' "$T/original" > "$F"
    restore_rejected
    [[ "$output" == *保留名稱* ]]
}

@test "ldap-user:restore 分別檢查同名、uidNumber 與 sambaSID" {
    F="$T/b.ldif"
    touch "$F"; chmod 600 "$F"
    for conflict in Alice 1000004 "$SID-1009"; do
        name=bob; num=123; sid="$SID-123"
        case "$conflict" in
            Alice) name=Alice; label=帳號 ;;
            1000004) num=1000004; label=uidNumber ;;
            *) sid="$conflict"; label=sambaSID ;;
        esac
        printf 'dn: uid=%s,ou=people,%s\nobjectClass: posixAccount\nuid: %s\nuidNumber: %s\nsambaSID: %s\n' "$name" "$B" "$name" "$num" "$sid" > "$F"
        restore_rejected
        [[ "$output" == *"$label $conflict 已經存在"* ]]
    done
}

@test "ldap-user:restore 沒有群組與 sambaSID 的帳號" {
    restore_backup
    sed -i '/^$/,$d; /^sambaSID:/d' "$F"
    run lu restore --backup "$F" --yes
    [ "$status" -eq 0 ]
    has_dn "uid=alice,ou=people,$B"
    ! grep -q '^ldapmodify ' "$FAKE_LDAP_LOG" || false
}

@test "ldap-user:restore 群組查詢失敗或帳號新增失敗時不加群組，保留備份可重跑" {
    restore_backup
    export FAKE_FAIL_FILTER="(gidNumber=1000002)"
    restore_rejected
    unset FAKE_FAIL_FILTER
    export FAKE_MODIFY_RC=50
    run lu restore --backup "$F" --yes
    [ "$status" -ne 0 ]
    grep -q '^ldapadd ' "$FAKE_LDAP_LOG"
    ! grep -q '^ldapmodify ' "$FAKE_LDAP_LOG" || false
    unset FAKE_MODIFY_RC
    lu restore --backup "$F" --yes
}

@test "ldap-user:restore 加群組失敗指出帳號已還原與補加方式" {
    restore_backup
    want=("Domain Users" lab-gpu lab-users)
    stub ldapmodify 'cat >/dev/null; exit 50'
    run lu restore --backup "$F" --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *alice*已還原* ]]
    for g in "${want[@]}"; do [[ "$output" == *"group-add --group \"$g\" --user alice"* ]] || { echo "少列 $g"; return 1; }; done
    has_dn "uid=alice,ou=people,$B"
    [ -s "$F" ]
}

@test "ldap-user:restore 只有一個群組加入失敗時，其餘照常加入，只列出失敗的" {
    restore_backup
    cp "$T/bin/ldapmodify" "$T/modify"
    stub ldapmodify "f=\$(mktemp); cat > \"\$f\"; if grep -q 'cn=Domain Users' \"\$f\"; then exit 50; fi; \"$T/modify\" \"\$@\" < \"\$f\""
    run lu restore --backup "$F" --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *'group-add --group "Domain Users"'* ]]
    [[ "$output" != *'group-add --group "lab-users"'* ]] || return 1
    run lu list --group lab-users
    [[ "$output" == *alice* ]]
}

@test "ldap-user:restore 群組名稱含括號等字元也能還原" {
    sed -i 's/lab-users/a(b) R\&D+x/g' "$FAKE_LDAP"
    restore_backup
    run lu restore --backup "$F" --yes
    [ "$status" -eq 0 ]
    member "cn=a(b) R&D+x,ou=group,$B" alice
}

@test "ldap-user:restore 備份的群組 dn 有跳脫字元時能解析" {
    restore_backup
    sed -i 's/^dn: cn=lab-users,/dn: cn=a\\2Cb,/; s/^cn: lab-users/cn: a,b/' "$F"
    run lu restore --backup "$F" --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"群組 a,b(gid 1000002)"*跳過* ]]
    [[ "$output" == *"群組:Domain Users、lab-gpu" || "$output" == *"群組:Domain Users、lab-gpu"$'\n'* ]]
}

@test "ldap-user:restore 同名群組的 gid 不同或 gid 給了別的群組時不加入" {
    restore_backup
    python3 - "$FAKE_LDAP" <<EOF
import json, sys
d = json.load(open(sys.argv[1]))
d["cn=lab-gpu,ou=group,$B"]["gidNumber"] = ["123"]
g = d.pop("cn=lab-users,ou=group,$B")
g["cn"] = ["newteam"]
d["cn=newteam,ou=group,$B"] = g
json.dump(d, open(sys.argv[1], "w"))
EOF
    run lu restore --backup "$F" --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *警告*lab-gpu*別的群組* ]]
    [[ "$output" == *警告*lab-users*別的群組* ]]
    ! member "cn=lab-gpu,ou=group,$B" alice || false
    ! member "cn=newteam,ou=group,$B" alice || false
    member "cn=Domain Users,ou=group,$B" alice
}

@test "ldap-user:restore 寫入後重新確認帳號與群組" {
    restore_backup
    cp "$T/bin/ldapadd" "$T/add"
    stub ldapadd 'cat >/dev/null'
    run lu restore --backup "$F" --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *無法確認帳號*alice* ]]
    ! grep -q '^ldapmodify ' "$FAKE_LDAP_LOG" || false
    cp "$T/add" "$T/bin/ldapadd"
    stub ldapmodify 'cat >/dev/null'
    sed -i 's/alice/bob/g' "$F"
    run lu restore --backup "$F" --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *'group-add --group "Domain Users" --user bob'* ]]
}
