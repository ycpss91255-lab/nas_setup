#!/usr/bin/env bats

load helper

setup() {
    common_setup
    H="$T/homes"
    mkdir -p "$H"
}
teardown() { common_teardown; }

mk() { python3 /repo/ldap/nas-mkhome.py --homes "$H" "$@"; }
acl() { getfacl -cpn "$H/$1" | grep -E "^$2:"; }

@test "nas-mkhome:建立家目錄，擁有者、權限、ACL 和 QNAP 的一樣,group 是 ---" {
    run mk --entry alice:2001:1234
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"created alice"* ]]
    [ "$(stat -c '%u %g %a' "$H/alice")" = "2001 1234 770" ]
    [ "$(acl alice user)" = "$(printf 'user::rwx\nuser:2001:rwx')" ]
    [ "$(acl alice group)" = "$(printf 'group::---\ngroup:0:rwx')" ]
    [ "$(acl alice mask)" = "mask::rwx" ]
    [ "$(acl alice other)" = "other::---" ]
    [ "$(acl alice default:user)" = "$(printf 'default:user::rwx\ndefault:user:2001:rwx')" ]
    [ "$(acl alice default:group)" = "$(printf 'default:group::---\ndefault:group:0:rwx')" ]
    [ "$(acl alice default:mask)" = "default:mask::rwx" ]
    [ "$(acl alice default:other)" = "default:other::---" ]
}

@test "nas-mkhome:已經存在就不動" {
    mkdir "$H/bob"; chown 3000:3000 "$H/bob"; chmod 755 "$H/bob"; touch "$H/bob/keep"
    run mk --entry bob:2002:1234
    [ "$status" -eq 0 ]
    [[ "$output" == *"exists bob"* ]]
    [ "$(stat -c '%u %g %a' "$H/bob")" = "3000 3000 755" ]
    [ -e "$H/bob/keep" ]
    if getfacl -cpn "$H/bob" | grep -q '^user:2002'; then false; fi
}

@test "nas-mkhome:同名的符號連結或檔案也算存在，不跟過去" {
    mkdir "$T/elsewhere"; ln -s "$T/elsewhere" "$H/carol"; touch "$H/dave"
    run mk --entry carol:2003:1234 --entry dave:2004:1234
    [ "$status" -eq 0 ]
    [[ "$output" == *"exists carol"* ]]
    [[ "$output" == *"exists dave"* ]]
    [ "$(stat -c '%u' "$T/elsewhere")" = "0" ]
}

@test "nas-mkhome:可以一次建多個，重跑結果一樣" {
    run mk --entry a1:2011:1234 --entry a2:2012:1234
    [ "$status" -eq 0 ]
    run mk --entry a1:2011:1234 --entry a2:2012:1234
    [ "$status" -eq 0 ]
    [[ "$output" == *"exists a1"* ]]
    [[ "$output" == *"exists a2"* ]]
    [ "$(stat -c '%u' "$H/a2")" = "2012" ]
}

@test "nas-mkhome:名稱或編號不正確就整批不做" {
    for e in ../x:2001:1234 .x:2001:1234 @x:2001:1234 'a b:2001:1234' x:abc:1234 x:2001: x:0:1234 x; do
        run mk --entry good:2001:1234 --entry "$e"
        [ "$status" -eq 2 ]
        [ ! -e "$H/good" ]
    done
}

@test "nas-mkhome:沒有 homes 資料夾或沒給帳號就結束碼 2" {
    run python3 /repo/ldap/nas-mkhome.py --homes "$T/nope" --entry x:2001:1234
    [ "$status" -eq 2 ]
    run mk
    [ "$status" -eq 2 ]
}

@test "nas-mkhome:uid/gid 超出範圍或有前導 0 就整批不做" {
    for e in x:00:1234 x:01:1234 x:4294967295:1234 x:4294967296:1234 x:2001:4294967295 x:99999999999999999999:1; do
        run mk --entry good:2001:1234 --entry "$e"
        [ "$status" -eq 2 ]
        [ ! -e "$H/good" ]
    done
}

@test "nas-mkhome:同名但 uid/gid 不同就整批不做，相同的重複可以" {
    run mk --entry alice:2001:1234 --entry alice:2002:1234
    [ "$status" -eq 2 ]
    [ ! -e "$H/alice" ]
    run mk --entry alice:2001:1234 --entry alice:2001:1234
    [ "$status" -eq 0 ]
    [ "$(stat -c %u "$H/alice")" = "2001" ]
}

@test "nas-mkhome:設定 ACL 失敗時不留下目錄" {
    cat > "$T/fail.py" <<'P'
import os, runpy, sys
real = os.setxattr
def boom(*a, **k):
    raise OSError(95, "not supported")
os.setxattr = boom
sys.argv = ["nas-mkhome.py"] + sys.argv[1:]
runpy.run_path("/repo/ldap/nas-mkhome.py", run_name="__main__")
P
    run python3 "$T/fail.py" --homes "$H" --entry alice:2001:1234
    echo "$output"
    [ "$status" -eq 1 ]
    [ ! -e "$H/alice" ]
}

@test "nas-mkhome:已存在但擁有者不是該 uid 時警告" {
    mkdir "$H/erin"; chown 3000:1234 "$H/erin"
    run mk --entry erin:2005:1234
    [ "$status" -eq 0 ]
    [[ "$output" == *"exists erin"* ]]
    [[ "$output" == *"擁有者"* ]]
}

@test "nas-mkhome:NAS 的 chmod 會改 group:: 項目時也建得出 group 是 --- 的家目錄，且 ACL 設好才交出擁有權" {
    run python3 /repo/ldap/test/qnap-chmod.py /repo/ldap/nas-mkhome.py --homes "$H" --entry erin:2021:1234
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"created erin"* ]]
    [ "$(stat -c '%u %g %a' "$H/erin")" = "2021 1234 770" ]
    [ "$(acl erin group)" = "$(printf 'group::---\ngroup:0:rwx')" ]
    [ "$(acl erin default:group)" = "$(printf 'default:group::---\ndefault:group:0:rwx')" ]
}

@test "nas-mkhome:刪除原樣的空家目錄，重跑也成功" {
    mk --entry alice:2001:1234
    run mk --remove --entry alice:2001:1234
    [ "$status" -eq 0 ]
    [ "$output" = "removed alice" ]
    [ ! -e "$H/alice" ]
    run mk --remove --entry alice:2001:1234
    [ "$status" -eq 0 ]
    [ "$output" = "absent alice" ]
}

@test "nas-mkhome:有檔案或隱藏檔就保留，其他帳號照刪" {
    entries=(--entry alice:2001:1234 --entry bob:2002:1234 --entry carol:2003:1234)
    mk "${entries[@]}"
    touch "$H/alice/file" "$H/bob/.hidden"
    run mk --remove "${entries[@]}"
    [ "$status" -eq 1 ]
    [[ "$output" == *"kept alice:"* ]]
    [[ "$output" == *"kept bob:"* ]]
    [[ "$output" == *"removed carol"* ]]
    [ -f "$H/alice/file" ]
    [ -f "$H/bob/.hidden" ]
    [ ! -e "$H/carol" ]
}

@test "nas-mkhome:保留符號連結和一般檔案" {
    mk --entry target:2001:1234
    ln -s "$H/target" "$H/alice"
    touch "$H/bob"
    run mk --remove --entry alice:2001:1234 --entry bob:2002:1234
    [ "$status" -eq 1 ]
    [[ "$output" == *"kept alice:"* ]]
    [[ "$output" == *"kept bob:"* ]]
    [ -L "$H/alice" ]
    [ -d "$H/target" ]
    [ -f "$H/bob" ]
}

@test "nas-mkhome:擁有者、群組、權限、ACL 或 default ACL 改過就保留" {
    entries=()
    for n in owner group mode access default; do
        entries+=(--entry "$n:2001:1234")
    done
    mk "${entries[@]}"
    chown 2002 "$H/owner"
    chgrp 1235 "$H/group"
    chmod 2770 "$H/mode"
    setfacl -m u:2001:r-x "$H/access"
    setfacl -m d:u:2001:r-x "$H/default"
    run mk --remove "${entries[@]}"
    [ "$status" -eq 1 ]
    for n in owner group mode access default; do
        [[ "$output" == *"kept $n:"* ]]
        [ -d "$H/$n" ]
    done
}

@test "nas-mkhome:檢查後目錄被換掉或多了檔案就保留" {
    entries=(--entry alice:2001:1234 --entry bob:2002:1234)
    mk "${entries[@]}"
    cat > "$T/race.py" <<'P'
import os, runpy, sys
getxattr, rmdir = os.getxattr, os.rmdir
homes = sys.argv[2]
def swap(*args, **kwargs):
    value = getxattr(*args, **kwargs)
    if not os.path.exists(homes + "/saved"):
        os.rename(homes + "/alice", homes + "/saved")
        os.mkdir(homes + "/alice")
    return value
def fill(name, **kwargs):
    if name == "bob":
        open(homes + "/bob/file", "w").close()
    rmdir(name, **kwargs)
os.getxattr, os.rmdir = swap, fill
runpy.run_path("/repo/ldap/nas-mkhome.py", run_name="__main__")
P
    run python3 "$T/race.py" --homes "$H" --remove "${entries[@]}"
    [ "$status" -eq 1 ]
    [[ "$output" == *"kept alice:"* ]]
    [[ "$output" == *"kept bob:"* ]]
    [ -d "$H/saved" ]
    [ -d "$H/alice" ]
    [ -f "$H/bob/file" ]
}
