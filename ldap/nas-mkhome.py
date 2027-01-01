import os
import re
import struct
import sys

USAGE = """用法:python3 nas-mkhome.py [--remove] --homes DIR --entry NAME:UID:GID [--entry ...]

在 DIR 底下建立 NAME 的家目錄:擁有者 UID、群組 GID、權限 770,
ACL 與 default ACL 都是 user::rwx user:UID:rwx group::--- group:0:rwx mask::rwx other::---。
DIR/NAME 已經存在(包含符號連結、檔案)就不動。任何一個參數不正確就整批不做,結束碼 2。
建立途中失敗會刪掉這次建的空目錄,結束碼 1。
--remove 只刪除仍符合上述設定的空家目錄。已有資料請用 NAS 網頁刪除，誤刪請用 NAS 快照還原。
"""

NAME = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9._-]*$")
ID = re.compile(r"^(0|[1-9][0-9]{0,9})$")
NOID = 0xFFFFFFFF


def die(msg):
    sys.stderr.write("nas-mkhome: %s\n" % msg)
    sys.exit(2)


def parse_id(s, allow_zero):
    if not ID.match(s):
        return None
    n = int(s)
    if n >= NOID or (n == 0 and not allow_zero):
        return None
    return n


def parse(argv):
    homes, entries = None, {}
    action = make
    i = 0
    while i < len(argv):
        a = argv[i]
        if a in ("-h", "--help"):
            sys.stdout.write(USAGE)
            sys.exit(0)
        if a == "--remove":
            action = remove
            i += 1
            continue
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
        uid, gid = parse_id(parts[1], False), parse_id(parts[2], True)
        if uid is None or gid is None:
            die("uid/gid 不正確:%s" % v)
        if entries.get(parts[0], (uid, gid)) != (uid, gid):
            die("同一個帳號給了不同的 uid/gid:%s" % parts[0])
        entries[parts[0]] = (uid, gid)
    if not homes or not os.path.isdir(homes):
        die("找不到家目錄資料夾:%s" % homes)
    if not entries:
        die("沒有帳號")
    return action, homes, [(n, u, g) for n, (u, g) in entries.items()]


def acl(uid):
    items = [(0x01, 7, NOID), (0x02, 7, uid), (0x04, 0, NOID),
             (0x08, 7, 0), (0x10, 7, NOID), (0x20, 0, NOID)]
    return struct.pack("<I", 2) + b"".join(struct.pack("<HHI", *e) for e in items)


def make(hfd, name, uid, gid):
    try:
        st = os.lstat(name, dir_fd=hfd)
        print("exists %s" % name)
        if st.st_uid != uid:
            print("警告:%s 的擁有者是 %d,不是 %d" % (name, st.st_uid, uid))
        return True
    except FileNotFoundError:
        pass
    blob = acl(uid)
    try:
        os.mkdir(name, 0o700, dir_fd=hfd)
    except FileExistsError:
        print("exists %s" % name)
        return True
    except OSError as e:
        sys.stderr.write("nas-mkhome: %s 建立失敗:%s\n" % (name, e))
        return False
    fd = None
    try:
        fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=hfd)
        os.fchown(fd, uid, gid)
        os.fchmod(fd, 0o770)
        os.setxattr(fd, "system.posix_acl_default", blob)
        os.setxattr(fd, "system.posix_acl_access", blob)
        st = os.fstat(fd)
        ok = (st.st_uid, st.st_gid, st.st_mode & 0o7777) == (uid, gid, 0o770)
        ok = ok and os.getxattr(fd, "system.posix_acl_access") == blob
        ok = ok and os.getxattr(fd, "system.posix_acl_default") == blob
        if not ok:
            raise OSError("建立後檢查不符")
    except OSError as e:
        sys.stderr.write("nas-mkhome: %s 建立失敗:%s\n" % (name, e))
        if fd is not None:
            os.close(fd)
            fd = None
        try:
            os.rmdir(name, dir_fd=hfd)
        except OSError as e2:
            sys.stderr.write("nas-mkhome: %s 清不掉,請手動刪除:%s\n" % (name, e2))
        return False
    finally:
        if fd is not None:
            os.close(fd)
    print("created %s" % name)
    return True


def remove(hfd, name, uid, gid):
    fd = None
    try:
        try:
            fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=hfd)
        except FileNotFoundError:
            print("absent %s" % name)
            return True
        except NotADirectoryError:
            raise OSError("不是目錄或是符號連結")
        st = os.fstat(fd)
        if st.st_uid != uid or st.st_gid != gid:
            raise OSError("擁有者或群組不符")
        if st.st_mode & 0o7777 != 0o770:
            raise OSError("權限不是 0770")
        with os.scandir(fd) as items:
            if next(items, None) is not None:
                raise OSError("目錄非空")
        blob = acl(uid)
        if os.getxattr(fd, "system.posix_acl_access") != blob:
            raise OSError("ACL 不符")
        if os.getxattr(fd, "system.posix_acl_default") != blob:
            raise OSError("default ACL 不符")
        if not os.path.samestat(st, os.lstat(name, dir_fd=hfd)):
            raise OSError("目錄已被替換")
        os.rmdir(name, dir_fd=hfd)
    except OSError as e:
        print("kept %s:%s" % (name, e))
        return False
    finally:
        if fd is not None:
            os.close(fd)
    print("removed %s" % name)
    return True


def main():
    action, homes, entries = parse(sys.argv[1:])
    hfd = os.open(homes, os.O_RDONLY | os.O_DIRECTORY)
    try:
        results = [action(hfd, *e) for e in entries]
    finally:
        os.close(hfd)
    sys.exit(0 if all(results) else 1)


if __name__ == "__main__":
    main()
