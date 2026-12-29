import os
import re
import struct
import sys

USAGE = """用法:python3 nas-mkhome.py --homes DIR --entry NAME:UID:GID [--entry ...]

在 DIR 底下建立 NAME 的家目錄:擁有者 UID、群組 GID、權限 770,
ACL 與 default ACL 都是 user::rwx user:UID:rwx group::--- group:0:rwx mask::rwx other::---。
DIR/NAME 已經存在(包含符號連結、檔案)就不動。任何一個參數不正確就整批不做,結束碼 2。
"""

NAME = re.compile(r"^[A-Za-z0-9_-][A-Za-z0-9._-]*$")
NOID = 0xFFFFFFFF


def die(msg):
    sys.stderr.write("nas-mkhome: %s\n" % msg)
    sys.exit(2)


def parse(argv):
    homes, entries = None, []
    i = 0
    while i < len(argv):
        a = argv[i]
        if a in ("-h", "--help"):
            sys.stdout.write(USAGE)
            sys.exit(0)
        if a not in ("--homes", "--entry") or i + 1 >= len(argv):
            die("不認得的參數或缺值:%s" % a)
        v = argv[i + 1]
        i += 2
        if a == "--homes":
            homes = v
            continue
        parts = v.split(":")
        if len(parts) != 3 or not NAME.match(parts[0]):
            die("帳號格式不正確:%s" % v)
        if not (parts[1].isdigit() and parts[2].isdigit()) or int(parts[1]) == 0:
            die("uid/gid 不正確:%s" % v)
        entries.append((parts[0], int(parts[1]), int(parts[2])))
    if not homes or not os.path.isdir(homes):
        die("找不到家目錄資料夾:%s" % homes)
    if not entries:
        die("沒有帳號")
    return homes, entries


def acl(uid):
    items = [(0x01, 7, NOID), (0x02, 7, uid), (0x04, 0, NOID),
             (0x08, 7, 0), (0x10, 7, NOID), (0x20, 0, NOID)]
    return struct.pack("<I", 2) + b"".join(struct.pack("<HHI", *e) for e in items)


def make(homes, name, uid, gid):
    p = os.path.join(homes, name)
    if os.path.lexists(p):
        print("exists %s" % name)
        return True
    blob = acl(uid)
    try:
        os.mkdir(p, 0o700)
        os.chown(p, uid, gid)
        os.chmod(p, 0o770)
        os.setxattr(p, "system.posix_acl_access", blob)
        os.setxattr(p, "system.posix_acl_default", blob)
        st = os.lstat(p)
        ok = (st.st_uid, st.st_gid, st.st_mode & 0o7777) == (uid, gid, 0o770)
        ok = ok and os.getxattr(p, "system.posix_acl_access") == blob
        ok = ok and os.getxattr(p, "system.posix_acl_default") == blob
    except OSError as e:
        sys.stderr.write("nas-mkhome: %s 建立失敗:%s\n" % (name, e))
        return False
    if not ok:
        sys.stderr.write("nas-mkhome: %s 建立後檢查不符\n" % name)
        return False
    print("created %s" % name)
    return True


def main():
    homes, entries = parse(sys.argv[1:])
    results = [make(homes, *e) for e in entries]
    sys.exit(0 if all(results) else 1)


if __name__ == "__main__":
    main()
