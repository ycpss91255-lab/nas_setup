#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"; mkdir "$T/bin"; export T
    export PATH="$T/bin:$PATH" READER_GID=1000000 MEMBERS="" FAIL_AFTER=99 GROUP_CN="lab-admins"
    cat > "$T/bin/ldapsearch" <<'PY'
#!/usr/bin/env python3
import os, re, sys
T = os.environ["T"]
n = int(open(T + "/n").read()) + 1 if os.path.exists(T + "/n") else 1
open(T + "/n", "w").write(str(n))
if n > int(os.environ["FAIL_AFTER"]):
    sys.exit(255)
a = sys.argv[1:]
with open(T + "/bind", "a") as log:
    print(a[a.index("-D") + 1], file=log)
if "(uid=ghost)" in a:
    sys.exit(0)
base = a[a.index("-b") + 1]
one = "-s" in a and a[a.index("-s") + 1] == "base"
i = next(k for k, v in enumerate(a) if v.startswith("("))
flt, attrs = a[i], a[i + 1:]
B = "dc=example,dc=com"
members = [m for m in os.environ["MEMBERS"].split(",") if m]
entries = [
    ("ou=group," + B, {}),
    ("uid=reader,ou=people," + B, {"uid": ["reader"], "gidNumber": [os.environ["READER_GID"]]}),
    ("cn=Domain Users,ou=group," + B, {"cn": ["Domain Users"], "gidNumber": ["1000000"], "memberUid": ["reader"]}),
    ("cn=g,ou=group," + B, {"cn": [os.environ["GROUP_CN"]], "gidNumber": ["1000001"], "memberUid": members}),
]
if os.getenv("OMIT") == "groups" and "posixGroup" in flt:
    sys.exit(0)
entries[1][1].pop(os.getenv("OMIT"), None)
m = re.search(r"memberUid=([^)]*)", flt)
for dn, e in entries:
    if (dn.lower() != base.lower()) if one else not dn.lower().endswith(base.lower()):
        continue
    if "posixGroup" in flt and "cn" not in e:
        continue
    if m and m.group(1) not in e.get("memberUid", []):
        continue
    print("dn: " + dn)
    for k in attrs:
        for v in e.get(k, []):
            print(k + ": " + v)
    print()
PY
    chmod +x "$T/bin/ldapsearch"
}
teardown() { rm -rf "$T"; }

login() {
    mkdir -p "$T/secrets"; echo pw > "$T/secrets/bind"
    INSTALL_ALL_SECRETS="$T/secrets" bash -c 'source /repo/ldap/install-sssd-ldap.sh
        LDAP_HOST=192.0.2.10; set_domain example.com; NAS_USER="$1"; nas_login; echo PASSED' _ "$1" </dev/null
}

@test "只在 Domain Users 的查詢帳號可以用" {
    run login reader
    [ "$status" -eq 0 ]
    [[ "$output" == *PASSED* ]]
}

@test "查詢帳號在其他群組就拒絕" {
    MEMBERS=reader run login reader
    [ "$status" -ne 0 ]
    [[ "$output" == *"屬於群組:lab-admins"* ]]
}

@test "群組查詢失敗就停止,不能當成沒有群組" {
    MEMBERS=reader FAIL_AFTER=1 run login reader
    [ "$status" -ne 0 ]
    [[ "$output" != *PASSED* ]]
}

@test "第二次查詢失敗也停止" {
    MEMBERS=reader FAIL_AFTER=2 run login reader
    [ "$status" -ne 0 ]
    [[ "$output" != *PASSED* ]]
}

@test "帳號大小寫和目錄不同時一樣查得到群組" {
    MEMBERS=reader run login Reader
    [ "$status" -ne 0 ]
    [[ "$output" == *"屬於群組:lab-admins"* ]]
}

@test "主要群組不是 Domain Users 就拒絕" {
    READER_GID=1000001 run login reader
    [ "$status" -ne 0 ]
    [[ "$output" == *"屬於群組:lab-admins"* ]]
}

@test "名稱有空白的群組也要拒絕" {
    MEMBERS=reader GROUP_CN="lab admins" run login reader
    [ "$status" -ne 0 ]
    [[ "$output" == *"屬於群組:lab admins"* ]]
}

@test "admin 不分大小寫都拒絕" {
    run login Admin
    [[ "$output" != *PASSED* ]]
    [[ "$output" == *"不能用 admin"* ]]
}

unconfirmed_reader() {
    OMIT="$1" run login reader
    [ "$status" -ne 0 ]
    [[ "$output" == *無法確認* ]]
    [[ "$output" != *PASSED* ]]
}

@test "查詢帳號自己的資料缺 gidNumber 時停止" {
    unconfirmed_reader gidNumber
}

@test "查詢帳號自己的資料缺 uid 時停止" {
    unconfirmed_reader uid
}

@test "群組查詢成功但沒有回傳任何群組時停止" {
    unconfirmed_reader groups
}

tty_login() {
    export TOOL="$1" ADDRESS="$2" SHELL=/bin/bash
    timeout 10 script -qec '
        source "/repo/ldap/$TOOL.sh"
        ssh_resolve() { :; }
        nas_reachable() { :; }
        flush_stdin() { :; }
        if [ "$TOOL" = cleanup-ldap-user ]; then
            remote_main() { confirm_deleted_on_nas; }
            main --user ghost --nas "$ADDRESS" --domain example.com
        else
            parse_opts --nas "$ADDRESS" --domain example.com
            ask_nas
            nas_login
        fi
    ' /dev/null
}

@test "安裝和清理:--nas 只有位址時詢問查詢帳號，使用輸入的名稱登入" {
    for tool in install-sssd-ldap cleanup-ldap-user; do
        run tty_login "$tool" 192.0.2.10 <<< $'reader\npw'
        echo "$tool $output"
        [ "$status" -eq 0 ]
        [[ "$output" == *查詢帳號* ]]
        [ "$(head -n1 "$T/bind")" = "uid=reader,ou=people,dc=example,dc=com" ]
        rm "$T/bind"
    done
}

@test "安裝和清理:連按三次 Enter 就停止，不以預設帳號查詢 LDAP" {
    for tool in install-sssd-ldap cleanup-ldap-user; do
        run tty_login "$tool" 192.0.2.10 <<< $'\n\n\nreader\npw'
        echo "$tool $output"
        [ "$status" -ne 0 ]
        [[ "$output" == *"已試 3 次"* ]]
        [ "$(grep -o '帳號名稱不正確' <<< "$output" | wc -l)" -eq 3 ]
        [ ! -e "$T/n" ]
    done
}

@test "安裝和清理:--nas reader@位址只需輸入密碼" {
    for tool in install-sssd-ldap cleanup-ldap-user; do
        run tty_login "$tool" reader@192.0.2.10 <<< pw
        echo "$tool $output"
        [ "$status" -eq 0 ]
        [ "$(head -n1 "$T/bind")" = "uid=reader,ou=people,dc=example,dc=com" ]
        rm "$T/bind"
    done
}

@test "ldap 目錄下的 shell 腳本沒有寫死舊查詢帳號" {
    run grep -nF 'ldap-reader' /repo/ldap/*.sh
    echo "$output"
    [ "$status" -eq 1 ]
}
