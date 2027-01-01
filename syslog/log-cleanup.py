import fcntl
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


NAME = re.compile(r"messages_(\d{4})_(\d{2})_(\d{2})(?:\.([1-9]\d*))?", re.ASCII)
STAMP = re.compile(
    rb"<\d{1,3}>1 (\d{4}-\d\d-\d\d[Tt]\d\d:\d\d:\d\d)"
    rb"(?:\.(\d+))?([Zz]|[+-](?:[01]\d|2[0-3]):[0-5]\d) \S+"
)
Log = namedtuple("Log", "day mtime number path info")
Options = namedtuple("Options", "dir state host port days percent user dry_run space_only")


def arguments():
    values = dict(port="514", days="180", percent="90", user=None, dry_run=False, space_only=False)
    tokens = iter(sys.argv[1:])
    for option in tokens:
        if option in ("--dry-run", "--space-only"):
            values[option[2:].replace("-", "_")] = True
            continue
        key = option[2:]
        if not option.startswith("--") or key not in Options._fields[:-2]:
            sys.exit(f"未知參數：{option}")
        value = next(tokens, "")
        if not value or value.startswith("--"):
            sys.exit(f"{option} 缺少參數值")
        values[key] = value
    if not all(key in values for key in ("dir", "state", "host")):
        sys.exit("請指定 --dir、--state 和 --host")
    try:
        for key in ("days", "percent", "port"):
            values[key] = int(values[key])
    except ValueError:
        sys.exit(f"--{key} 須為整數")
    args = Options(**values)
    if args.days < 1 or not 1 <= args.percent <= 99 or not 1 <= args.port <= 65535:
        sys.exit("天數至少為 1，百分比須為 1 到 99，連接埠須為 1 到 65535")
    try:
        address = socket.inet_pton(socket.AF_INET, args.host)
    except OSError:
        address = None
    if not address or address[0] == 127 or not any(address):
        sys.exit("--host 請填 NAS 的內網 IPv4 位址")
    if args.user is not None and os.geteuid() == 0:
        try:
            user = pwd.getpwnam(args.user)
        except KeyError:
            sys.exit("找不到帳號 {}".format(args.user))
        if user.pw_uid == 0:
            sys.exit("清理帳號的 UID 不可為 0")
        os.setgroups([])
        os.setgid(user.pw_gid)
        os.setuid(user.pw_uid)
    return args


def candidates(folder, now):
    for name in os.listdir(folder):
        match = NAME.fullmatch(name)
        if not match:
            continue
        try:
            day = date(*map(int, match.groups()[:3]))
            path = os.path.join(folder, name)
            info = os.lstat(path)
        except (ValueError, FileNotFoundError):
            continue
        if stat.S_ISREG(info.st_mode) and now - info.st_mtime >= 600:
            yield Log(day, info.st_mtime_ns, int(match[4] or 0), path, info)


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


def read_state(path, now):
    try:
        with open(path) as src:
            state = json.load(src)
        started = state["started"]
        last = state["last_active"]
        pending = state["pending"]
        if pending is not None and (not isinstance(pending, str) or
                                    not re.fullmatch(r"Syslog storage: [^\r\n]+", pending)):
            return None, None, None
        if (type(started) in (float, int) and type(last) in (float, int)
                and 0 < started <= last <= now + 86400):
            return float(started), float(last), pending
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None, None, None


def save_state(path, started, last, pending):
    tmp = tempfile.NamedTemporaryFile("w", dir=os.path.dirname(path) or ".", delete=False)
    try:
        with tmp:
            json.dump({"started": started, "last_active": last, "pending": pending}, tmp)
        os.replace(tmp.name, path)
    finally:
        if os.path.exists(tmp.name):
            os.unlink(tmp.name)


def alert_message(args, oldest, deleted, failures):
    if deleted:
        return (f"Syslog storage: old logs were deleted early because space reached "
                f"{args.percent}%; the oldest log left is from {oldest} (target {args.days} days).")
    reason = "but old logs could not be deleted" if failures else "and there are no old logs left to delete"
    return f"Syslog storage: space reached {args.percent}% {reason}; new logs may be lost."


def update_alert(args, now, active, oldest, early, failures):
    started, last, pending = read_state(args.state, now)
    stale = started is not None and now - last > 7 * 86400
    recovery = "Syslog storage: back to normal;"
    if active:
        if started is None or stale:
            started = now
            pending = alert_message(args, oldest, early, failures)
        last = max(last or now, now)
    elif not pending:
        if not stale:
            return
        pending = (f"{recovery} space was at or above {args.percent}% "
                   f"between {date.fromtimestamp(started)} and {date.fromtimestamp(last)}.")

    save_state(args.state, started, last, pending)
    if pending and send(args, 27, pending):
        if pending.startswith(recovery):
            started = last = None
        save_state(args.state, started, last, None)


def cleanup(args):
    now = time.time()
    cutoff = now - args.days * 86400
    cutoff_day = date.fromtimestamp(cutoff)
    failures = []
    warnings = []

    fs = os.statvfs(args.dir)
    used = (fs.f_blocks - fs.f_bfree) * fs.f_frsize
    threshold = fs.f_blocks * fs.f_frsize * args.percent

    def delete(log, reason):
        nonlocal used
        try:
            if not os.path.samestat(log.info, os.lstat(log.path)):
                raise OSError(f"檔案已更換：{log.path}")
            if args.dry_run:
                print(f"試跑：{reason}，將刪除 {log.path}")
            else:
                os.unlink(log.path)
            used -= log.info.st_blocks * 512
            return True
        except OSError as error:
            warnings.append(f"刪除失敗：{error}")
            failures.append(log.day)
            return False

    remaining = []
    expired = 0
    logs = candidates(args.dir, now) if not args.space_only or used * 100 >= threshold else ()
    for log in sorted(logs):
        if log.day < cutoff_day and log.info.st_mtime < cutoff:
            try:
                newest = newest_timestamp(log.path)
            except OSError as error:
                warnings.append(f"讀取失敗：{error}")
            else:
                if newest is None:
                    warnings.append(f"找不到有效時間戳記：{log.path}")
                elif newest < cutoff:
                    if delete(log, "過期"):
                        expired += 1
                    continue
        remaining.append(log)

    early = 0
    active = fs.f_blocks > 0 and used * 100 >= threshold
    left = failures.copy()
    if active:
        for log in remaining:
            if used * 100 < threshold:
                left.append(log.day)
                break
            if delete(log, "空間不足"):
                early += 1
            else:
                left.append(log.day)
    if not args.dry_run:
        oldest = min(left, default=date.fromtimestamp(now))
        try:
            update_alert(args, now, active, oldest, early, failures)
        except OSError as error:
            warnings.append(f"狀態寫入失敗：{error}")
    if warnings:
        message = "警告：" + "、".join(warnings)
        print(message, file=sys.stderr)
        if not args.dry_run and not args.space_only:
            send(args, 28, message)
    if not args.dry_run and (expired or early):
        send(args, 30, f"刪除過期紀錄 {expired} 個，因空間不足提前刪除 {early} 個")
        time.sleep(15)
    return int(bool(failures))


def main():
    args = arguments()
    try:
        if not os.path.isdir(args.dir):
            raise OSError(f"找不到紀錄目錄 {args.dir}")
        with open(args.state + ".lock", "a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return 0
            return cleanup(args)
    except OSError as error:
        message = f"清理失敗：{error}"
        if not args.dry_run and not args.space_only:
            send(args, 28, message)
        sys.exit(message)


if __name__ == "__main__":
    sys.exit(main())
