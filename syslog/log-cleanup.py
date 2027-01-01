import argparse
import fcntl
import ipaddress
import json
import os
import pwd
import re
import socket
import stat
import sys
import tempfile
import time
from collections import namedtuple
from datetime import date, datetime
from pathlib import Path


NAME = re.compile(r"messages_(\d{4})_(\d{2})_(\d{2})(?:\.([1-9]\d*))?", re.ASCII)
STAMP = re.compile(
    rb"<\d{1,3}>1 (\d{4}-\d\d-\d\d[Tt]\d\d:\d\d:\d\d)"
    rb"(?:\.(\d+))?([Zz]|[+-](?:[01]\d|2[0-3]):[0-5]\d) \S+"
)
Log = namedtuple("Log", "day number path info")


def arguments():
    parser = argparse.ArgumentParser(description="清理 NAS 輪替紀錄")
    parser.add_argument("--dir", type=Path, required=True)
    parser.add_argument("--state", type=Path, required=True)
    parser.add_argument("--host", required=True)
    parser.add_argument("--port", type=int, default=514)
    parser.add_argument("--days", type=int, default=180)
    parser.add_argument("--percent", type=int, default=90)
    parser.add_argument("--user")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    if args.days < 1 or not 1 <= args.percent <= 99 or not 1 <= args.port <= 65535:
        parser.error("天數至少為 1，百分比須為 1 到 99，連接埠須為 1 到 65535")
    try:
        address = ipaddress.ip_address(args.host)
    except ValueError:
        parser.error("--host 請填 NAS 的區域網路 IP")
    if address.version == 6 and address.ipv4_mapped:
        address = address.ipv4_mapped
    if address.is_loopback or address.is_unspecified:
        parser.error("--host 請填 NAS 的區域網路 IP")
    if args.user is not None and os.geteuid() == 0:
        try:
            user = pwd.getpwnam(args.user)
        except KeyError:
            parser.error("找不到帳號 {}".format(args.user))
        os.setgroups([])
        os.setgid(user.pw_gid)
        os.setuid(user.pw_uid)
    if not args.dir.is_dir():
        parser.error("找不到紀錄目錄 {}".format(args.dir))
    return args


def candidates(folder, now):
    for path in folder.iterdir():
        match = NAME.fullmatch(path.name)
        if not match:
            continue
        try:
            day = date(*map(int, match.groups()[:3]))
            info = path.lstat()
        except (ValueError, FileNotFoundError):
            continue
        if stat.S_ISREG(info.st_mode) and now - info.st_mtime >= 600:
            yield Log(day, int(match[4] or 0), path, info)


def newest_timestamp(path):
    newest = None
    with open(path, "rb", opener=lambda name, flags: os.open(name, flags | os.O_NOFOLLOW)) as lines:
        for line in lines:
            match = STAMP.match(line)
            if not match:
                continue
            base, fraction, zone = match.groups()
            if fraction:
                base += b"." + fraction[:6].ljust(6, b"0")
            if zone.upper() == b"Z":
                zone = b"+00:00"
            try:
                stamp = datetime.fromisoformat((base + zone).decode("ascii")).timestamp()
            except ValueError:
                continue
            if newest is None or stamp > newest:
                newest = stamp
    return newest


def send(args, priority, message):
    stamp = time.strftime("%b %e %H:%M:%S")
    line = f"<{priority}>{stamp} {socket.gethostname()} syslog-cleanup: {message}\n"
    try:
        with socket.create_connection((args.host, args.port), timeout=2) as conn:
            conn.sendall(line.encode())
        return True
    except OSError as error:
        print(f"傳送失敗：{error} {message}", file=sys.stderr)
        return False


def alert(args, now, oldest, deleted):
    try:
        last = json.loads(args.state.read_text())["last_active"]
    except (OSError, ValueError, KeyError, TypeError):
        last = None
    if type(last) not in (float, int) or not now - 7 * 86400 <= last <= now:
        if deleted:
            message = (f"Syslog storage: old logs were deleted early because space reached "
                       f"{args.percent}%; the oldest log left is from {oldest} (target {args.days} days).")
        else:
            message = (f"Syslog storage: space reached {args.percent}% and there are no old logs "
                       "left to delete; new logs may be lost.")
        if not send(args, 27, message):
            return
    with tempfile.NamedTemporaryFile("w", dir=str(args.state.parent), delete=False) as tmp:
        json.dump({"last_active": now}, tmp)
    os.replace(tmp.name, args.state)


def cleanup(args):
    now = time.time()
    cutoff = now - args.days * 86400
    cutoff_day = date.fromtimestamp(cutoff)
    failures = []

    def delete(log, reason):
        try:
            if not os.path.samestat(log.info, log.path.lstat()):
                return False
            if args.dry_run:
                print(f"試跑：{reason}，將刪除 {log.path}")
            else:
                log.path.unlink()
            return True
        except OSError as error:
            print(f"刪除失敗：{error}", file=sys.stderr)
            failures.append(log.day)
            return False

    remaining = []
    invalid = []
    expired = 0
    simulated = 0
    for log in sorted(candidates(args.dir, now)):
        if log.day < cutoff_day and log.info.st_mtime < cutoff:
            try:
                newest = newest_timestamp(log.path)
            except OSError as error:
                print(f"讀取失敗：{error}", file=sys.stderr)
            else:
                if newest is None:
                    invalid.append(log.path.name)
                elif newest < cutoff:
                    if delete(log, "過期"):
                        expired += 1
                        if args.dry_run:
                            simulated += log.info.st_blocks * 512
                    continue
        remaining.append(log)
    if invalid:
        print("警告：找不到有效時間戳記：" + "、".join(invalid), file=sys.stderr)

    fs = os.statvfs(args.dir)
    used = (fs.f_blocks - fs.f_bfree) * fs.f_frsize - simulated
    threshold = fs.f_blocks * fs.f_frsize * args.percent
    early = 0
    if fs.f_blocks and used * 100 >= threshold:
        left = failures.copy()
        for log in remaining:
            if used * 100 < threshold:
                left.append(log.day)
                break
            if delete(log, "空間不足"):
                used -= log.info.st_blocks * 512
                early += 1
            else:
                left.append(log.day)
        if not args.dry_run:
            alert(args, now, min(left, default=date.fromtimestamp(now)), early)
    if not args.dry_run and (expired or early):
        send(args, 30, f"刪除過期紀錄 {expired} 個，因空間不足提前刪除 {early} 個")
    return int(bool(failures))


def main():
    args = arguments()
    with open(str(args.state) + ".lock", "a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return 0
        return cleanup(args)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except OSError as error:
        sys.exit(f"清理失敗：{error}")
