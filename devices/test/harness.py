import contextlib
import ctypes
import fcntl
import importlib.machinery
import importlib.util
import io
import json
import os
from pathlib import Path
import pwd
import re
import select
import signal
import stat
import sys
import time
from types import SimpleNamespace
from unittest.mock import patch

here = Path(__file__).resolve().parent
root = Path(os.environ["S"])
loader = importlib.machinery.SourceFileLoader("lab_device", str(here.parent / "lab-device"))
lab = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
sys.modules[loader.name] = lab
libc_init = ctypes.CDLL.__init__
statx_calls = []


def watch_libc(lib, *args, **kwargs):
    libc_init(lib, *args, **kwargs)
    if hasattr(lib, "statx"):
        def capture_code(result, func, arguments):
            statx_calls.append(arguments)
            return result
        lib.statx.errcheck = capture_code


if sys.argv[1] == "no_sync_stat":
    ctypes.CDLL.__init__ = watch_libc
loader.exec_module(lab)
paths = dict(TABLE="/etc/lab-device/devices.csv", CONFIG="/etc/lab-device/config",
             STATE="/var/lib/lab-device/state.json", SYNC_LOCK="/run/lab-device-sync.lock",
             STATE_LOCK="/run/lab-device-state.lock", RULES="/etc/udev/rules.d/71-lab-device.rules",
             SERVICE="/etc/systemd/system/lab-device-sync.service",
             TIMER="/etc/systemd/system/lab-device-sync.timer", DEV="/dev",
             SYS="/sys", PROC="/proc", SUBUID="/etc/subuid")
for key, path in paths.items():
    assert Path(getattr(lab, key)) == Path(path), key
    setattr(lab, key, root / path[1:])
for folder in (lab.DEV, lab.PROC, lab.SYS / "bus/usb/devices", lab.RULES.parent,
               lab.TIMER.parent, lab.SYNC_LOCK.parent, root / "bin"):
    folder.mkdir(parents=True, exist_ok=True)
for tool in "udevadm sssctl sss_cache getent logger systemctl setfacl".split():
    (root / "bin" / tool).symlink_to(here / "fake/host")
os.environ.update(PATH=str(root / "bin"), DEVPATH="/devices/usb1/1-2.3/interface/ttyX7", TZ="UTC")
time.tzset()
lab.SUBUID.touch()
devnum = lab.SYS / os.environ["DEVPATH"][1:] / "dev"
header = "host,name,vendor,product,serial,port"
first = "box1,cam,ab12,0123,S-1,1-2.3"
second = "box1,mic,beef,0002,,2-3"
table = root / "input.csv"
config = root / "input.conf"
group_config = "GROUP=example-group\n"
config.write_text(group_config)
trace = root / "trace"
node = lab.DEV / "ttyX7"
epoch = 1700000000
now = epoch
cfg = dict(groups={"example-group": "2000:member1"},
           users=dict(member1=1201, member2=1202, localfake=1300, low=999),
           statuses=["Online"], db=[])
events = []
holders = {}
pidfds = {}


def rows(*entries):
    table.write_text("\n".join([header, *entries, ""]))


def usb(row=first, port=None, kind="00"):
    _, _, vendor, product, serial, default = row.split(",")
    port = port or default
    parent = lab.SYS / "devices" / ("usb" + port.split("-")[0]) / port
    parent.mkdir(parents=True, exist_ok=True)
    link = lab.SYS / "bus/usb/devices" / port
    if not link.exists():
        link.symlink_to(parent)
    for key, value in dict(idVendor=vendor, idProduct=product, serial=serial, bDeviceClass=kind).items():
        if value:
            (parent / key).write_text(value + "\n")
    return parent


def attach(path=node, name="cam", minor=7, port=None):
    parent = usb(second if name == "mic" else first, port)
    base = parent / "interface" / path.name
    base.mkdir(parents=True, exist_ok=True)
    (base / "dev").write_text(f"188:{minor}\n")
    path.touch()
    path.chmod(0o666)
    (root / ("acl-" + path.name)).write_text("u:1300:rw-")
    cfg["db"].append(dict(LAB_DEVICE=name, DEVNAME=str(path), MAJOR="188",
                          MINOR=str(minor), DEVPATH="/" + str(base.relative_to(lab.SYS))))


def acl(path=node):
    return (root / ("acl-" + Path(path).resolve().name)).read_text()


def record(line):
    with trace.open("a") as stream:
        print(line, file=stream)


def audit(event, args):
    if event == "open" and cfg.get("action") == "apply" and isinstance(args[0], str):
        path = Path(args[0])
        if path in (lab.STATE, lab.TABLE, lab.CONFIG, devnum) or (path.is_relative_to(lab.SYS) and path.name == "idVendor"):
            if sys.argv[1] == "apply_ok":
                with lab.STATE_LOCK.open("a") as lock:
                    try:
                        fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
                    except BlockingIOError:
                        record("鎖內驗證 " + path.name)
                    else:
                        record("驗證鎖錯誤")
    if event == "open" and args[0] in (str(lab.STATE), str(devnum)):
        record("讀 " + Path(args[0]).name)
        if args[0] == str(lab.STATE) and args[2] & (os.O_WRONLY | os.O_RDWR):
            record("直接寫入狀態錯誤")
    if event in ("os.rename", "os.remove"):
        target = args[1] if event == "os.rename" else args[0]
        if target in map(str, (lab.STATE, lab.TABLE, lab.CONFIG, lab.RULES, lab.TIMER, lab.SERVICE)):
            record(event + " " + str(target))
        if event == "os.rename" and target == str(lab.STATE):
            record("來源 " + args[0])
            if stat.S_IMODE(os.stat(args[0]).st_mode) != 0o600:
                record("暫存權限錯誤")
            with lab.STATE_LOCK.open() as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
                except BlockingIOError:
                    pass
                else:
                    record("寫入鎖錯誤")
    if event == "fcntl.flock" and args[1] & fcntl.LOCK_EX:
        record("鎖 " + Path(os.readlink(f"/proc/self/fd/{args[0]}")).name)


real_open, real_stat, real_fstat = os.open, os.stat, os.fstat
real_chown, real_chmod, real_fsync = os.chown, os.chmod, os.fsync


def open_file(path, flags, *args, **kwargs):
    if Path(path).is_relative_to(lab.DEV):
        record("開 " + str(path))
        if not flags & os.O_PATH or not flags & os.O_NOFOLLOW:
            record("旗標錯誤")
    fd = real_open(path, flags, *args, **kwargs)
    if Path(path) == node and cfg.pop("swap", False):
        original = node.with_name("original")
        node.rename(original)
        (root / "acl-ttyX7").rename(root / "acl-original")
        cfg["db"][0]["DEVNAME"] = str(original)
        os.close(real_open(node, os.O_CREAT | os.O_WRONLY))
        real_chmod(node, 0o644)
        (root / "acl-ttyX7").write_text("不相干的節點")
    return fd


def simulated(result):
    for entry in cfg["db"]:
        if "DEVNAME" not in entry:
            continue
        path = entry["DEVNAME"]
        if os.path.samestat(real_stat(path), result) and not cfg.get("regular"):
            return SimpleNamespace(**{k: getattr(result, k) for k in dir(result)
                                      if k.startswith("st_") and k not in ("st_mode", "st_rdev")},
                                   st_mode=stat.S_IFCHR | stat.S_IMODE(result.st_mode),
                                   st_rdev=os.makedev(188, cfg.get("minor", int(entry.get("MINOR", 7)))))
    return result


def inspect_path(path, *args, **kwargs):
    proc_path = isinstance(path, (str, Path)) and Path(path).is_relative_to(lab.PROC)
    if proc_path and Path(path).parent.name == "fd" and sys.argv[1] == "fd_identity":
        raise AssertionError(f"不可對 {path} 呼叫 stat")
    result = real_stat(path, *args, **kwargs)
    if proc_path:
        if Path(path).parent == lab.PROC and Path(path).name.isdigit():
            fields = list(result)
            fields[stat.ST_UID] = holders[int(Path(path).name)]
            return os.stat_result(fields)
        return simulated(result)
    return result


def fd_statx(path):
    info = simulated(real_stat(path))
    return info.st_mode, info.st_dev, info.st_ino, info.st_rdev


def mutation(path, operation):
    if isinstance(path, int):
        path = f"/proc/self/fd/{path}"
        record("路徑錯誤")
    path = Path(path)
    if path.parent == Path("/proc/self/fd"):
        record(operation + " " + path.resolve().name)
    elif path.is_relative_to(lab.DEV):
        record("路徑錯誤")


def chown(path, uid, gid, **kwargs):
    mutation(path, f"擁有 {uid} {gid}")
    real_chown(path, uid, gid, **kwargs)


def chmod(path, mode, **kwargs):
    mutation(path, f"模式 {mode:o}")
    real_chmod(path, mode, **kwargs)


def fsync(fd):
    record("落盤 " + os.readlink(f"/proc/self/fd/{fd}"))
    real_fsync(fd)


def pidfd(pid, flags=0):
    record(f"pidfd {pid}")
    if pid == cfg.get("gone"):
        (lab.PROC / str(pid) / "fd/3").unlink(missing_ok=True)
    fd = real_open(os.devnull, os.O_RDONLY)
    pidfds[fd] = pid
    return fd


def send(fd, sig, *args):
    pid = pidfds[fd]
    record(f"訊號 {pid} {int(sig)}")
    if sig == signal.SIGKILL and pid in cfg.get("spawn", {}):
        hold(cfg["spawn"][pid], 1300)
    if pid == cfg.get("close") or (sig == signal.SIGKILL and pid != cfg.get("survivor")):
        (lab.PROC / str(pid) / "fd/3").unlink(missing_ok=True)


def hold(pid, uid, path=node):
    holders[pid] = uid
    base = lab.PROC / str(pid)
    (base / "fd").mkdir(parents=True)
    (base / "fd/3").symlink_to(path)
    (base / "fdinfo").mkdir()
    (base / "fdinfo/3").write_text("flags:\t0100002\n")
    (base / "comm").write_text(f"fixture{pid}\n")
    (base / "status").write_text(f"Uid:\t{uid}\t{uid}\t{uid}\t{uid}\n")


def lookup(name):
    if name not in cfg["users"]:
        raise KeyError(name)
    return SimpleNamespace(pw_uid=cfg["users"][name])


def call(action, *args, result=0, uid=0, stderr=None):
    global events
    if action in ("install", "validate"):
        args = (*args, "--table", table, "--config", config)
    cfg["action"] = action
    (root / "fixture").write_text(json.dumps(cfg))
    (root / "count").write_text("0")
    trace.write_text("")
    output = io.StringIO()
    with contextlib.ExitStack() as stack:
        stack.enter_context(contextlib.redirect_stdout(output))
        stack.enter_context(contextlib.redirect_stderr(stderr if stderr is not None else output))
        for obj, name, value in [
            (os, "open", open_file), (os, "stat", inspect_path),
            (os, "fstat", lambda fd: simulated(real_fstat(fd))),
            (os, "chown", chown), (os, "chmod", chmod), (os, "fsync", fsync),
            (os, "getuid", lambda: uid), (os, "geteuid", lambda: uid),
            (os, "pidfd_open", pidfd), (signal, "pidfd_send_signal", send),
            (os, "kill", lambda *a: record("訊號錯誤")),
            (pwd, "getpwnam", lookup), (time, "time", lambda: now),
            (time, "sleep", lambda seconds: record(f"等待 {seconds:g}")),
            (lab, "read_acl", acl)
        ]:
            stack.enter_context(patch.object(obj, name, value))
        stack.enter_context(patch.object(lab, "statx", fd_statx, create=True))
        try:
            status = lab.main([action, *map(str, args)]) or 0
        except SystemExit as exc:
            status = exc.code
    events = trace.read_text().splitlines()
    report = (action, status, output.getvalue(), events)
    assert not any(e.endswith("錯誤") for e in events), report
    if result == "失敗":
        assert isinstance(status, int) and status != 0, report
    elif result is not None:
        assert status == result, report
    return output.getvalue()


def ordered(*prefixes):
    rest = iter(events)
    for prefix in prefixes:
        assert any(e.startswith(prefix) for e in rest), (prefix, events)


def matching(prefix):
    return [e for e in events if e.startswith(prefix)]


def state(name="cam"):
    return json.loads(lab.STATE.read_text())[name]


def closed(path=node):
    info = path.stat()
    assert (info.st_uid, info.st_gid, stat.S_IMODE(info.st_mode), acl(path)) == (0, 0, 0o600, ""), events


def granted(*uids, path=node):
    entries = ["u::rw-", "g::---", "o::---", "m::rw-", *(f"u:{i}:rw-" for i in uids)]
    assert sorted(acl(path).split(",")) == sorted(entries), (acl(path), events)
    assert stat.S_IMODE(path.stat().st_mode) == 0o660


def seed(*entries):
    rows(*(entries or (first,)))
    lab.TABLE.parent.mkdir(parents=True, exist_ok=True)
    lab.TABLE.write_bytes(table.read_bytes())
    lab.CONFIG.write_bytes(config.read_bytes())


def logs():
    return "\n".join(matching("logger "))


def untouched():
    for prefix in ("擁有 ", "模式 ", "setfacl ", "訊號 ", "os.rename ", "os.remove "):
        assert not matching(prefix), events


def validation():
    rows(first, second, first.replace("box1", "box2"),
         f"box1,{'a'*31},0000,ffff,{'Z._:'+'a'*60},")
    call("validate", uid=1201)
    for field, bad in enumerate([
        ["", "bad host"], ["", "Upper", "-a", "a_b", "a"*32],
        ["123", "ABC1", "zzzz"], ["12345", "ABCD", "xxx0"],
        ["a/b", "a b", "a"*65], ["1", "1-2.", "a-1", "1-2..3"]
    ]):
        for value in bad:
            fields = first.split(",")
            fields[field] = value
            rows(second, ",".join(fields))
            call("validate", result="失敗")
    for bad in ("box1,b,ab12,0123,,", first + ",extra", first.rsplit(",", 1)[0]):
        rows(second, bad)
        call("validate", result="失敗")
    table.write_text(header.replace("product", "pid") + "\n" + first + "\n")
    call("validate", result="失敗")


def conflicts():
    for a, b in [("A,1-1", "A,1-2"), ("A,", ",1-2"), (",1-1", ",1-1"),
                 (",1-1", "A,1-1"), ("A,1-1", ",1-1")]:
        rows(f"box1,a,1234,0123,{a}", f"box1,b,1234,0123,{b}")
        call("validate", result="失敗")
    rows(first, second.replace("mic", "cam"))
    call("validate", result="失敗")
    rows(first, "box1,b,ab12,0123,S-2,1-2.3", "box1,c,ab12,0123,,1-2.4")
    call("validate")


def legacy_header():
    table.write_text(f"{header},group\n{first},example-group\n")
    assert "標題錯誤" in call("validate", result="失敗")


def required_group():
    for text in ("", "ON_STALE=keep\n", "GROUP=\n", "GROUP=  \n"):
        try:
            lab.parse_config(text)
        except ValueError:
            pass
        else:
            raise AssertionError(text)
        config.write_text(text)
        call("validate", result="失敗")
        call("install", result="失敗")
        untouched()
        assert not any(p.exists() for p in (lab.TABLE.parent, lab.RULES, lab.STATE, lab.TIMER, lab.SERVICE))
        assert not any(matching(cmd) for cmd in ("sssctl ", "sss_cache ", "getent ", "udevadm ", "systemctl "))


def validation_config():
    rows(first)
    for group in ("_"*64, "9a_.-Z"):
        config.write_text(f"GROUP={group}\n")
        call("validate", uid=1201)
    for group in ("a b", ".g", "-g", "g"*65, "g/h"):
        config.write_text(f"GROUP={group}\n")
        call("validate", result="失敗")
    for line in ("BAD=1", "ON_STALE=kill", "ON_REVOKE=keep", "MAX_STALE_HOURS=-1",
                 "MAX_STALE_HOURS=abc", "ON_STALE", f"ON_STALE=$(touch {root}/ran)"):
        config.write_text(group_config + line + "\n")
        call("validate", result="失敗")
        assert not (root / "ran").exists()
    config.write_text(group_config + "ON_STALE=keep\nON_REVOKE=kill\nMAX_STALE_HOURS=9\n")
    call("validate", uid=1201)
    assert not lab.TABLE.exists() and not events


def privileges():
    seed()
    for action in ("install", "sync", "check", "remove-all"):
        call(action, uid=1201, result="失敗")
        assert not events and lab.TABLE.exists()


def listing():
    cases = (({}, False), ({"LANG": "zh_TW.UTF-8"}, True), ({"LANG": "zh_CN"}, True), ({"LANG": "C"}, False),
             ({"LANG": "en_US.UTF-8"}, False), ({"LANG": "en_US.UTF-8", "LANGUAGE": "zh_TW:en"}, True),
             ({"LANG": "C", "LANGUAGE": "zh_TW"}, False), ({"LANG": "zh_TW.UTF-8", "LC_MESSAGES": "en_US.UTF-8"}, False),
             ({"LANG": "en_US.UTF-8", "LC_ALL": "zh_TW.UTF-8"}, True))

    def outputs(*args):
        found = []
        for env, zh in cases:
            with patch.dict(os.environ, env):
                for key in {"LANG", "LANGUAGE", "LC_ALL", "LC_MESSAGES"} - env.keys():
                    os.environ.pop(key, None)
                found.append((zh, call("list", *args, uid=1201)))
        return found

    for zh, out in outputs():
        assert out.strip() == ("目前沒有設備" if zh else "No devices")
    assert all(out.strip() == "目前沒有設備" for _, out in outputs("--lang", "zh"))
    assert all(out.strip() == "No devices" for _, out in outputs("--lang", "en"))
    attach()
    alias = lab.DEV / "lab-cam-tty01"
    alias.symlink_to(node)
    answers = []
    for allowed in (True, False):
        with patch.object(os, "access", return_value=allowed) as access:
            out = call("list", uid=1201)
            assert alias.name in out and node.name in out
            modes = [c.args[1] for c in access.call_args_list if Path(c.args[0]) in (node, alias)]
            assert all(any(m & flag for m in modes) for flag in (os.R_OK, os.W_OK))
            answers.append(out)
    assert answers[0] != answers[1]
    with patch.object(os, "access", return_value=True):
        assert all(("可讀寫" in out) == zh and ("read and write" in out) != zh for zh, out in outputs())
    with patch.object(os, "access", return_value=False):
        assert all(("無讀寫權限" in out) == zh and ("cannot read and write" in out) != zh for zh, out in outputs())
    for env, text in (({"LANG": "en_US.UTF-8"}, "Failed: boom"), ({"LANG": "zh_TW.UTF-8"}, "執行失敗：boom")):
        with patch.dict(os.environ, env), patch.object(os, "access", side_effect=OSError("boom")):
            for key in ("LANGUAGE", "LC_ALL", "LC_MESSAGES"):
                os.environ.pop(key, None)
            assert call("list", result=1, uid=1201).strip() == text


def ldap():
    seed()
    attach()
    cfg["groups"]["example-group"] = "1000:member2,low,missing,member1"
    call("sync")
    ordered("鎖 lab-device-sync", "sssctl domain-list", "sss_cache -g example-group",
            "sssctl domain-status fixture.test --online", "getent -s sss group example-group",
            "sssctl domain-status fixture.test --online")
    for member in ("member1", "member2", "low", "missing"):
        assert f"getent -s sss passwd {member}" in events
    assert "missing" in logs()
    assert sorted(state()["uids"]) == [1201, 1202]
    granted(1201, 1202)
    cfg["groups"]["example-group"] = "999:member1"
    call("sync", result=None)
    assert state()["uids"] == []
    closed()


def atomic():
    seed()
    attach()
    call("sync")
    ordered("鎖 lab-device-state", "落盤 ", "os.rename " + str(lab.STATE),
            "開 " + str(node), "udevadm info --name", "擁有 0 0", "模式 600", "setfacl --set")
    assert len(matching("setfacl --set")) == 1
    source, = matching("來源 ")
    ordered("落盤 " + source[3:], "os.rename " + str(lab.STATE))
    assert stat.S_IMODE(lab.STATE.stat().st_mode) == 0o600
    assert state()["last_success"] == epoch
    granted(1201)
    assert all(s in logs() for s in ("授權", "cam", "1201"))
    call("sync")
    assert not logs() and not matching("setfacl") and not matching("模式") and not matching("擁有")
    cfg["groups"]["example-group"] = "2000:"
    call("sync")
    closed()
    assert all(s in logs() for s in ("撤", "cam", "1201"))
    assert state()["uids"] == [] and state()["failures"] == 0


def shared_group():
    seed(first, second)
    attach()
    other = lab.DEV / "mic"
    attach(other, "mic", 8)
    for member, uid in (("member1", 1201), ("member2", 1202)):
        cfg["groups"]["example-group"] = f"2000:{member}"
        call("sync")
        assert matching("sss_cache ") == ["sss_cache -g example-group"]
        assert matching("getent -s sss group ") == ["getent -s sss group example-group"]
        assert matching("getent -s sss passwd ") == [f"getent -s sss passwd {member}"]
        for name, row, path in (("cam", first, node), ("mic", second, other)):
            entry = state(name)
            assert entry["group"] == "example-group" and entry["device"] == row.split(",")
            assert entry["uids"] == [uid]
            granted(uid, path=path)
            assert sum(name in e and "授權" in e and str(uid) in e for e in matching("logger ")) == 1
            if uid == 1202:
                assert sum(name in e and "撤權" in e and "1201" in e for e in matching("logger ")) == 1


def offline():
    global now
    seed(first, second)
    attach()
    other = lab.DEV / "mic"
    attach(other, "mic", 8)
    del cfg["groups"]["example-group"]
    call("sync", result=None)
    closed()
    closed(other)
    assert state()["uids"] == state("mic")["uids"] == []
    assert logs().count("群組查詢失敗") == 1
    cfg["groups"]["example-group"] = "2000:member1"
    call("sync")
    assert logs().count("恢復") == 1
    granted(1201)
    granted(1201, path=other)

    def retained():
        for name, path in (("cam", node), ("mic", other)):
            assert state(name)["last_success"] == epoch and state(name)["uids"] == [1201]
            granted(1201, path=path)

    for statuses in (["Offline", "Online"], ["Online", "Offline"], ["Onlineish"], ["Not Online"]):
        now += 10
        cfg.update(statuses=statuses)
        cfg["groups"]["example-group"] = "2000:member2"
        call("sync", result=None)
        retained()
    cfg.update(statuses=["Online"])
    for failure in ("sssctl domain-list", "sss_cache -g example-group", "getent -s sss group example-group"):
        cfg["fail"] = failure
        call("sync", result=None)
        retained()
    now += 73 * 3600
    call("sync", result=None)
    for name, path in (("cam", node), ("mic", other)):
        closed(path)
        assert sum(name in e and re.search("逾期|超過|上限", e) is not None for e in matching("logger ")) == 1


def changed_group_offline():
    seed()
    attach()
    call("sync")
    granted(1201)
    lab.CONFIG.write_text("GROUP=example-group-new\nON_STALE=keep\n")
    call("sync", result=None)
    assert matching("getent -s sss group ") == ["getent -s sss group example-group-new"]
    assert state()["group"] == "example-group-new" and state()["device"] == first.split(",")
    assert state()["uids"] == [] and state()["last_success"] == 0 and state()["failures"] == 1
    closed()
    assert not matching("setfacl --set")


def changed_device_offline():
    seed(first, second)
    call("sync")
    assert state()["uids"] == state("mic")["uids"] == [1201]
    changed = first.replace("1-2.3", "1-2.4")
    seed(changed, second)
    attach(port="1-2.4")
    other = lab.DEV / "mic"
    attach(other, "mic", 8)
    cfg["groups"].clear()
    call("sync", result=None)
    assert state()["device"] == changed.split(",") and state()["uids"] == []
    assert state("mic")["uids"] == [1201]
    closed()
    granted(1201, path=other)


def stale():
    global now
    seed()
    attach()
    call("sync")
    cfg["groups"].clear()
    for count, hours in enumerate((1, -100, 72, 73), 1):
        now = epoch + 3600 * hours
        call("sync", result=None)
        entry = state()
        assert entry["failures"] == count and entry["failed_since"] == epoch + 3600
        assert entry["last_success"] == epoch
        if count == 1:
            assert "失敗" in logs()
        elif count < 4:
            assert not logs()
        if hours <= 72:
            granted(1201)
    closed()
    assert state()["uids"] == [] and re.search("逾期|超過|上限", logs())
    cfg["groups"]["example-group"] = "2000:member2"
    call("sync")
    assert state()["failures"] == 0 and state()["last_success"] == now
    assert "恢復" in logs()
    granted(1202)
    lab.CONFIG.write_text(group_config + "ON_STALE=keep\nMAX_STALE_HOURS=1\n")
    cfg["statuses"] = ["Offline"]
    now += 100 * 3600
    call("sync", result=None)
    granted(1202)


def race():
    seed()
    attach()
    for replacement in (dict(LAB_DEVICE="mic"), dict(MAJOR="189"), dict(MINOR="8")):
        cfg["live"] = replacement
        call("sync")
        ordered("udevadm info --export-db", "開 ", "udevadm info --name")
        assert not matching("setfacl") and not matching("擁有") and not matching("模式")
    cfg["live"] = {}
    cfg["minor"] = 9
    call("sync")
    assert not matching("setfacl") and not matching("擁有")
    cfg.pop("minor")
    original = cfg["db"][0]
    (lab.DEV / "lab-cam-usb").symlink_to(node)
    for key in ("MAJOR", "MINOR", "LAB_DEVICE", "DEVNAME"):
        cfg["db"] = [{k: v for k, v in original.items() if k != key}]
        call("sync")
        assert not matching("開 ") and not matching("setfacl")
    cfg["db"] = [original]
    other = lab.DEV / "videoX"
    attach(other, minor=8)
    call("sync")
    granted(1201)
    granted(1201, path=other)


def apply_ok():
    seed()
    call("sync")
    attach()
    os.chown(node, 1234, 1234)
    call("apply", "cam", node)
    ordered("開 ", "擁有 0 0", "模式 600", "setfacl -b", "鎖 lab-device-state",
            "讀 state.json", "setfacl --set")
    ordered("鎖 lab-device-state", "讀 dev", "setfacl --set")
    for item in ("state.json", lab.TABLE.name, "config", "idVendor"):
        ordered("鎖內驗證 " + item, "setfacl --set")
    assert len(matching("開 ")) == 1 and len(matching("setfacl --set")) == 1
    assert node.stat().st_uid == node.stat().st_gid == 0
    granted(1201)


def reused():
    seed()
    call("sync")
    attach()
    cfg["swap"] = True
    call("apply", "cam", node)
    granted(1201, path=node.with_name("original"))
    assert acl() == "不相干的節點" and stat.S_IMODE(node.stat().st_mode) == 0o644
    assert len(matching("開 ")) == 1


def apply_fail():
    seed()
    call("sync")
    snapshot = lab.STATE.read_bytes()
    attach()
    for case in ("major", "minor", "missing", "corrupt", "unknown", "partial"):
        lab.STATE.write_bytes(snapshot)
        node.chmod(0o666)
        os.chown(node, 1234, 1234)
        (root / "acl-ttyX7").write_text("u:1300:rw-")
        devnum.write_text({"major": "189:7", "minor": "188:8"}.get(case, "188:7"))
        cfg["partial"] = case == "partial"
        if case == "missing":
            lab.STATE.unlink()
        if case == "corrupt":
            lab.STATE.write_text("{")
        call("apply", "bad" if case == "unknown" else "cam", node, result="失敗")
        closed()
        if case == "partial":
            ordered("setfacl --set", "setfacl -b")
        else:
            assert not matching("setfacl --set")
        if case in ("major", "minor"):
            ordered("鎖 lab-device-state", "讀 dev", "鎖內關閉")
            assert not matching("讀 state.json")


def invalid_node():
    seed()
    call("sync")
    attach()
    alias = lab.DEV / "link"
    alias.symlink_to(node)
    outside = root / "outside"
    os.link(node, outside)
    for path in (alias, outside, lab.DEV / "../outside", node):
        cfg["regular"] = path == node
        call("apply", "cam", path, result="失敗")
        untouched()


def timeout():
    seed()
    call("sync")
    attach()
    elapsed = [0]

    def busy(fd, flags):
        assert flags & fcntl.LOCK_NB
        elapsed[0] += 0.1
        if elapsed[0] > 11:
            raise AssertionError("超過期限")
        raise BlockingIOError(11, "忙碌")

    with patch.object(fcntl, "flock", busy), patch.object(time, "monotonic", lambda: elapsed[0]):
        call("apply", "cam", node, result="失敗")
    assert 9.9 <= elapsed[0] <= 10.3
    closed()
    assert not matching("讀 state")


def processes():
    seed()
    attach()
    lab.SUBUID.write_text("member1:100000:100\n1201:200000:100\nunknown:300000:100\n")
    for pid, uid in enumerate((0, 1201, 100000, 100099, 200015, 100100, 300001, 1202), 41):
        hold(pid, uid)
    unrelated = root / "ordinary"
    unrelated.touch()
    hold(49, 1202, unrelated)
    hold(50, 1202)
    call("sync")
    assert "仍在使用" in logs()
    assert "47" not in logs()
    for pid in (46, 48, 50):
        assert str(pid) in logs()
    assert not matching("訊號")
    call("sync")
    assert not logs() and not matching("訊號")
    cfg.update(gone=46, close=50)
    call("sync", "--kill")
    ordered("pidfd 46")
    ordered("pidfd 50", "訊號 50 15")
    ordered("pidfd 48", "訊號 48 15", "等待 5", "訊號 48 9")
    assert sorted(matching("訊號")) == ["訊號 48 15", "訊號 48 9", "訊號 50 15"]


def auto_kill():
    global now
    config.write_text(group_config + "ON_REVOKE=kill\nMAX_STALE_HOURS=2\n")
    seed()
    attach()
    hold(71, 1201)
    call("sync")
    assert not matching("訊號")
    cfg["statuses"] = ["Offline"]
    now += 7201
    for _ in range(2):
        call("sync", result=None)
        closed()
        assert not matching("訊號")
    call("sync", "--kill", result=None)
    ordered("訊號 71 15", "等待 5", "訊號 71 9")
    cfg["statuses"] = ["Online"]
    (lab.PROC / "71/fd/3").symlink_to(node)
    call("sync")
    granted(1201)
    cfg["groups"]["example-group"] = "2000:"
    call("sync")
    ordered("setfacl -b", "pidfd 71", "訊號 71 15", "等待 5", "訊號 71 9")


def rules():
    rows(first, second, "box1,sensor,dcba,1234,S2,")
    call("install")
    lines = [set(re.split(r",\s*", line.strip().replace("%n", "$number"))) for line in
             lab.RULES.read_text().replace("\\\n", "").splitlines() if line.strip()]
    assert len(lines) == 24
    for entry in table.read_text().splitlines()[1:]:
        _, name, vendor, product, serial, port = entry.split(",")
        common = {'ACTION!="remove"', 'SUBSYSTEMS=="usb"', 'ATTRS{bDeviceClass}!="09"',
                  f'ATTRS{{idVendor}}=="{vendor}"', f'ATTRS{{idProduct}}=="{product}"'}
        if serial:
            common.add(f'ATTRS{{serial}}=="{serial}"')
        if port:
            common.add(f'KERNELS=="{port}"')
        group = [line for line in lines if common <= line]
        assert len(group) == 8, group
        subsystem = 'SUBSYSTEM=="usb|tty|video4linux|hidraw|media|iio"'
        guard = {'ENV{DEVNAME}!=""', 'ENV{DEVNAME}=="?*"', 'DEVNAME!=""', 'DEVNAME=="?*"'}
        assert group[0] & guard
        assert group[0] - guard == common | {subsystem, 'OWNER:="root"', 'GROUP:="root"',
            'MODE:="0600"', f'ENV{{LAB_DEVICE}}="{name}"', 'ENV{ID_MM_DEVICE_IGNORE}="1"',
            'TAG-="uaccess"', f'RUN+="/usr/local/bin/lab-device apply {name} $devnode"'}
        assert group[1] - guard == common | {subsystem, 'IMPORT{builtin}="usb_id"'}
        for sub, suffix in dict(usb="usb", tty="tty$env{ID_USB_INTERFACE_NUM}",
                                video4linux="video$env{ID_USB_INTERFACE_NUM}-$attr{index}",
                                hidraw="hidraw$env{ID_USB_INTERFACE_NUM}",
                                media="media$env{ID_USB_INTERFACE_NUM}",
                                iio="iio$env{ID_USB_INTERFACE_NUM}-$number").items():
            expected = common | {f'SUBSYSTEM=="{sub}"', f'SYMLINK+="lab-{name}-{suffix}"'}
            if sub != "usb":
                expected.add('ENV{ID_USB_INTERFACE_NUM}=="?*"')
            assert any(line - guard == expected for line in group[2:]), (expected, group)


def iio():
    call("install")
    imu = lab.DEV / "iio:device12"
    other = lab.DEV / "iio:device13"
    attach(imu, minor=12)
    attach(other, name="mic", minor=13)
    attribute = lab.SYS / cfg["db"][0]["DEVPATH"].lstrip("/") / "in_accel_x_raw"
    attribute.write_text("42\n")
    attribute.chmod(0o444)
    for entry in cfg["db"]:
        entry["SUBSYSTEM"] = "iio"
        name = entry.pop("LAB_DEVICE")
        for line in lab.RULES.read_text().splitlines():
            if f'ENV{{LAB_DEVICE}}="{name}"' in line and re.search(r'SUBSYSTEM=="[^"]*\biio\b', line):
                entry["LAB_DEVICE"] = name
    before = (other.stat().st_mode, acl(other))
    call("sync")
    granted(1201, path=imu)
    assert imu.name in call("check")
    imu.chmod(0o666)
    assert imu.name in call("check", result=1)
    untouched()
    group, = cfg["groups"]
    members = cfg["groups"][group]
    cfg["groups"][group] = "2000:"
    call("sync")
    closed(imu)
    cfg["groups"][group] = members
    call("sync")
    granted(1201, path=imu)
    call("remove-all")
    assert (imu.stat().st_gid, stat.S_IMODE(imu.stat().st_mode), acl(imu)) == (2000, 0o660, "")
    assert (other.stat().st_mode, acl(other)) == before
    assert (stat.S_IMODE(attribute.stat().st_mode), attribute.read_text()) == (0o444, "42\n")


def installation():
    rows(first)
    config.write_text(group_config + "ON_STALE=keep\n")
    attach()
    call("install")
    assert lab.TABLE.read_bytes() == table.read_bytes()
    assert lab.CONFIG.read_bytes() == config.read_bytes()
    assert {"OnBootSec=30s", "OnUnitActiveSec=5min", "AccuracySec=15s"} <= set(lab.TIMER.read_text().splitlines())
    assert {"Type=oneshot", "TimeoutStartSec=4min", "ExecStart=/usr/local/bin/lab-device sync"} <= set(lab.SERVICE.read_text().splitlines())
    assert any("enable" in e and "--now" in e and "lab-device-sync.timer" in e for e in matching("systemctl "))
    ordered("鎖 lab-device-sync", "udevadm control --reload", "getent -s sss group example-group",
            "setfacl --set", "udevadm trigger --action=change", "udevadm settle")
    granted(1201)
    for path in (lab.TABLE, lab.RULES):
        os.utime(path, (epoch, epoch))
    cfg["groups"]["example-group"] = "2000:member2"
    call("install")
    granted(1202)
    assert lab.TABLE.stat().st_mtime == lab.RULES.stat().st_mtime == epoch


def install_group():
    attach()
    call("install")
    granted(1201)
    cfg["groups"]["example-group-new"] = "2001:member2"
    config.write_text("GROUP=example-group-new\n")
    call("install")
    assert lab.CONFIG.read_bytes() == config.read_bytes()
    assert state()["group"] == "example-group-new" and state()["uids"] == [1202]
    assert not matching("udevadm trigger --action=add")
    ordered("getent -s sss group example-group-new", "setfacl --set", "udevadm trigger --action=change")
    granted(1202)


def preflight():
    rows(first)
    for tool in ("setfacl", "udevadm", "sssctl", "sss_cache", "getent"):
        binary = root / "bin" / tool
        binary.unlink()
        call("install", result="失敗")
        binary.symlink_to(here / "fake/host")
        assert not any(p.exists() for p in (lab.TABLE.parent, lab.RULES, lab.STATE, lab.TIMER, lab.SERVICE))
        assert not matching("udevadm ") and not matching("systemctl ")
    attach()
    call("install")
    original = {p: p.read_bytes() for p in (lab.TABLE, lab.CONFIG, lab.RULES, lab.STATE, lab.TIMER)}
    for bad, conf in [("invalid", ""), (second, "ON_STALE=bad")]:
        rows(first, bad)
        config.write_text(group_config + conf)
        call("install", result="失敗")
        untouched()
        assert not matching("udevadm ") and all(p.read_bytes() == data for p, data in original.items())
    rows(first)
    config.write_text(group_config)
    cfg["groups"]["example-group"] = "2000:member2"
    cfg["fail"] = "udevadm settle"
    call("install", result="失敗")
    assert "1202" not in acl() and 1202 not in json.loads(lab.STATE.read_text()).get("cam", {}).get("uids", [])


def deletion():
    rows(first)
    attach()
    call("install")
    hold(73, 1201)
    rows(second)
    mic = usb(second)
    call("install", "--kill")
    restored()
    assert "cam" not in json.loads(lab.STATE.read_text()) and "cam" not in lab.RULES.read_text()
    ordered("setfacl -b", "原規則存在", "訊號 73 15", "udevadm control --reload", "getent -s sss group example-group",
            f"udevadm trigger --action=change --parent-match={mic}", "udevadm settle",
            f"udevadm trigger --action=add --parent-match={devnum.parents[2]}", "udevadm settle")
    assert len(matching("udevadm trigger")) == 2
    seed(first)
    call("sync")
    granted(1201)
    seed(second)
    call("sync")
    closed()
    assert "cam" not in json.loads(lab.STATE.read_text())


def empty_last():
    rows(first)
    attach()
    call("install")
    hold(73, 1201)
    rows()
    call("install", "--kill")
    restored()
    assert json.loads(lab.STATE.read_text()) == {} and "cam" not in lab.RULES.read_text()
    assert lab.TIMER.exists() and not matching("systemctl disable")
    ordered("setfacl -b", "訊號 73 15", "systemctl enable --now lab-device-sync.timer",
            f"udevadm trigger --action=add --parent-match={devnum.parents[2]}")
    for entry in cfg["db"]:
        entry.pop("LAB_DEVICE", None)
    call("check")


def add_failure():
    attach()
    call("install")
    rows(second)
    other = lab.DEV / "mic"
    attach(other, "mic", 8)
    cfg["fail"] = f"udevadm trigger --action=add --parent-match={devnum.parents[2]}"
    handlers = {sig: signal.getsignal(sig) for sig in (signal.SIGTERM, signal.SIGHUP)}
    run = lab.run

    def command(*args, **kwargs):
        if "--action=add" in args:
            assert all(signal.getsignal(sig) == handler for sig, handler in handlers.items())
        return run(*args, **kwargs)

    stderr = io.StringIO()
    with patch.object(lab, "run", command):
        call("install", stderr=stderr)
    ordered("udevadm trigger --action=change", "udevadm settle", cfg["fail"])
    assert re.search("警告|失敗|無法|warning", stderr.getvalue(), re.I)
    assert len(matching("systemctl daemon-reload")) == 1
    assert lab.TABLE.read_bytes() == table.read_bytes()
    assert set(json.loads(lab.STATE.read_text())) == {"mic"}
    granted(1201, path=other)


def restored():
    info = node.stat()
    assert (info.st_uid, info.st_gid, stat.S_IMODE(info.st_mode), acl()) == (0, 2000, 0o660, "")


def removal():
    rows(first)
    attach()
    call("install")
    hold(74, 1201)
    call("remove-all", "--kill")
    restored()
    ordered("鎖 lab-device-sync", "setfacl -b", "移除前檔案齊全", "訊號 74 15", "udevadm control --reload",
            "移除後僅保留設定與表", f"udevadm trigger --action=add --parent-match={devnum.parents[2]}",
            "udevadm settle")
    assert any("disable" in e and "--now" in e and "lab-device-sync.timer" in e for e in matching("systemctl "))
    assert not any(p.exists() for p in (lab.TABLE.parent, lab.STATE.parent, lab.RULES, lab.TIMER, lab.SERVICE))


def diagnostics():
    rows(first.replace("1-2.3", ""), second)
    attach()
    call("install")
    before = {p: p.read_bytes() for p in (lab.TABLE, lab.CONFIG, lab.STATE, lab.RULES)}
    out = call("check")
    untouched()
    assert all(p.read_bytes() == data for p, data in before.items())
    for token in ("cam", "mic", node.name, "1201"):
        assert token in out
    assert re.search("未接|未連|未插|未偵測|未接上|離線", out)
    assert re.search("1700000000|2023-11-14", out)
    for damage in ("mode", "owner", "acl", "rules"):
        if damage == "mode":
            node.chmod(0o666)
        elif damage == "owner":
            os.chown(node, 1234, 1234)
        elif damage == "acl":
            (root / "acl-ttyX7").write_text("u:1300:rw-")
        else:
            lab.RULES.write_text("broken")
        out = call("check", result=1)
        untouched()
        assert re.search(dict(mode="模式|權限|0666", owner="擁有|所有|1234", acl="ACL|1300", rules="規則")[damage], out)
        if damage == "rules":
            assert lab.RULES.read_text() == "broken"
            lab.RULES.write_bytes(before[lab.RULES])
        else:
            call("sync")
            granted(1201)
            assert node.stat().st_uid == node.stat().st_gid == 0
    hold(81, 1377)
    out = call("check", result=1)
    untouched()
    assert "81" in out and "1377" in out and "fixture81" in out
    attach(lab.DEV / "other", minor=9, port="1-2.4")
    out = call("check", result=1)
    untouched()
    assert re.search("警告|重複|多個|多台", out)
    assert all(p.read_bytes() == data for p, data in before.items() if p != lab.STATE)


def cache_codes():
    seed()
    cfg["cache_status"] = 2
    call("sync")
    assert state()["uids"] == [1201] and not state()["failures"]
    cfg["groups"]["example-group"] = "2000:member2"
    for code in (1, 3, 127):
        cfg["cache_status"] = code
        call("sync", result=None)
        assert state()["uids"] == [1201] and state()["failures"]
    cfg["cache_status"] = 0
    call("sync")
    assert state()["uids"] == [1202] and not state()["failures"]


def lock_modes():
    seed()
    old = os.umask(0)
    fchmod = os.fchmod
    changed = set()

    def track(fd, mode):
        if mode == 0o600:
            changed.add(Path(os.readlink(f"/proc/self/fd/{fd}")))
        fchmod(fd, mode)

    try:
        for existing in (False, True):
            locks = (lab.SYNC_LOCK, lab.STATE_LOCK)
            if existing:
                for path in locks:
                    path.chmod(0o666)
            changed.clear()
            with patch.object(os, "fchmod", track):
                call("sync")
            assert all(stat.S_IMODE(p.stat().st_mode) == 0o600 for p in locks)
            if existing:
                assert set(locks) <= changed
    finally:
        os.umask(old)


def no_sync_stat():
    hold(91, 1300, Path(os.devnull))
    path = lab.PROC / "91/fd/3"
    info = path.stat()
    with patch.object(os, "stat", side_effect=AssertionError("不可呼叫 stat")):
        result = lab.statx(path)
    assert result == (info.st_mode, info.st_dev, info.st_ino, info.st_rdev)
    args, = statx_calls
    assert tuple(getattr(v, "value", v) for v in args[:4]) == (-100, bytes(path), 0x4000, 0xfff)
    path.unlink()
    try:
        lab.statx(path)
    except OSError:
        return
    raise AssertionError("消失的 fd")


def scan_errors():
    seed()
    attach()
    for pid in (91, 92, 93):
        hold(pid, 1300)
    base = lab.PROC / "91"
    (base / "status").unlink()
    (base / "status").mkdir()
    base = lab.PROC / "92"
    (base / "fd/4").symlink_to(node)
    (base / "fdinfo/4").write_text("flags:\t02\n")
    (base / "fd/3").unlink()
    (base / "fd/3").symlink_to("3")
    base = lab.PROC / "93"
    for path in (base / "comm", base / "status", base / "fdinfo/3"):
        path.write_bytes(path.read_bytes() + b"\xff\n")
    call("sync")
    assert sorted(state()["pids"]) == [92, 93]
    out = call("check", result=1)
    assert "fixture92" in out and "fixture93" in out


def fd_identity():
    attach()
    call("install")
    lab.SUBUID.write_text("unknown:1300:1\n")
    hold(91, 1300)
    for pid in range(92, 97):
        hold(pid, 1301)
    (lab.PROC / "92/fdinfo/3").write_text("flags:\t010000000\n")
    original = fd_statx

    def altered(path):
        mode, dev, ino, rdev = original(path)
        pid = int(Path(path).parents[1].name)
        return mode, dev + (pid == 93), ino + (pid == 94), rdev + (pid == 95)

    with patch.object(sys.modules[__name__], "fd_statx", altered):
        out = call("check", result=1)
        assert "fixture96" in out and all(f"fixture{i}" not in out for i in range(91, 96))
        call("sync", "--kill")
        assert matching("訊號") == ["訊號 96 15", "訊號 96 9"]


def physical():
    attach()
    call("install")
    hold(91, 1300)
    parent = devnum.parents[2]
    for key in ("idVendor", "idProduct", "serial", "bDeviceClass"):
        path = parent / key
        original = path.read_bytes()
        path.write_text("09" if key == "bDeviceClass" else "ffff")
        out = call("check", result=1)
        untouched()
        assert "cam" in out
        call("sync", "--kill")
        closed()
        assert not matching("訊號") and not matching("setfacl --set")
        call("apply", "cam", node, result="失敗")
        closed()
        assert not matching("setfacl --set")
        path.write_bytes(original)
        call("sync")
        granted(1201)
    interface = parent / "interface"
    (interface / "idVendor").write_text("ffff")
    (interface / "idProduct").write_text("0000")
    (interface / "bDeviceClass").write_text("00")
    call("apply", "cam", node, result="失敗")
    closed()
    (interface / "bDeviceClass").write_text("09")
    call("apply", "cam", node)
    granted(1201)
    wrong = usb(port="1-2.4") / "interface/ttyX7"
    wrong.mkdir(parents=True)
    (wrong / "dev").write_text("188:7")
    cfg["db"][0]["DEVPATH"] = "/" + str(wrong.relative_to(lab.SYS))
    with patch.dict(os.environ, DEVPATH=cfg["db"][0]["DEVPATH"]):
        call("apply", "cam", node, result="失敗")
        closed()
        call("sync", "--kill")
        closed()
        assert not matching("訊號")


def apply_guard():
    global now
    config.write_text(group_config + "MAX_STALE_HOURS=1\nON_STALE=revoke\n")
    seed()
    attach()
    call("sync")
    now += 3600
    call("apply", "cam", node)
    granted(1201)
    now += 1
    call("apply", "cam", node, result=None)
    closed()
    assert not matching("setfacl --set")
    lab.CONFIG.write_text(group_config + "MAX_STALE_HOURS=1\nON_STALE=keep\n")
    call("apply", "cam", node)
    granted(1201)
    lab.CONFIG.unlink()
    call("apply", "cam", node, result="失敗")
    closed()
    ordered("鎖 lab-device-state", "鎖內關閉")
    lab.CONFIG.write_text(group_config + "ON_STALE=keep\n")
    lab.STATE.write_text(json.dumps({"cam": dict(state(), last_success=0, uids=[])}))
    call("apply", "cam", node, result=None)
    closed()
    assert not matching("setfacl --set")


def apply_group():
    seed()
    attach()
    call("sync")
    call("apply", "cam", node)
    granted(1201)
    lab.CONFIG.write_text("GROUP=example-group-new\n")
    call("apply", "cam", node, result=None)
    closed()
    assert not matching("setfacl --set")


def apply_table():
    seed()
    attach()
    call("sync")
    for row in (first.replace("box1", "box2"), first.replace("S-1", "S-2"), second, None):
        seed(second, first)
        call("apply", "cam", node)
        granted(1201)
        if row is None:
            lab.TABLE.unlink()
        else:
            seed(row)
        call("apply", "cam", node, result=None)
        closed()
        assert not matching("setfacl --set"), row


def apply_lock():
    seed()
    attach()
    call("sync")
    original = lab.load

    def raced():
        real_chmod(node, 0o666)
        (root / "acl-ttyX7").write_text("u:1300:rw-")
        return original()

    lab.STATE.write_text("{")
    with patch.object(lab, "load", raced):
        call("apply", "cam", node, result="失敗")
    ordered("setfacl -b", "鎖 lab-device-state", "讀 state.json", "鎖內關閉")
    closed()


def state_schema():
    seed()
    call("sync")
    valid = state()
    missing = dict(valid)
    del missing["device"]
    no_group = dict(valid)
    del no_group["group"]
    assert lab.load()["cam"] == valid
    for bad in (missing, no_group, dict(valid, group=123),
                dict(valid, device=first.split(",")[:5]),
                dict(valid, device=first.split(",") + ["example-group"]),
                dict(valid, device=[1] + first.split(",")[1:]),
                dict(valid, device="123456"), dict(valid, device="1234567"), dict(valid, last_success=0)):
        lab.STATE.write_text(json.dumps({"cam": bad}))
        try:
            lab.load()
        except ValueError:
            continue
        raise AssertionError(bad)


def damaged_state():
    attach()
    other = lab.DEV / "other"
    attach(other, minor=8)
    call("install")
    for action in ("sync", "install", "remove-all"):
        lab.STATE.write_text("{")
        call(action)
        assert len([e for e in matching("logger ") if "狀態" in e or "state" in e]) == 1
        if action == "remove-all":
            restored()
            assert not lab.STATE.exists()
        else:
            for path in (node, other):
                ordered("修改 " + path.name, "getent -s sss group", "setfacl --set")
                granted(1201, path=path)
            assert state()["uids"] == [1201]


def logger_failure():
    seed()
    attach()
    cfg["groups"]["example-group"] = "2000:member1,member2"
    call("sync")
    granted(1201, 1202)
    cfg["groups"]["example-group"] = "2000:"
    cfg["logger_failure"] = True
    stderr = io.StringIO()
    with patch.object(lab, "run", wraps=lab.run) as run:
        call("sync", stderr=stderr)
    closed()
    assert all(token in stderr.getvalue() for token in ("cam", "1201", "1202"))
    assert len(matching("logger ")) == 1
    assert [c.kwargs.get("timeout") for c in run.call_args_list if c.args[0] == "logger"] == [5]


def close_errors():
    ref = Path("/proc/self/fd/123")
    for failed in ({"chown", "chmod", "setfacl", "xattr"}, {"chmod"}, {"setfacl", "xattr"}):
        calls = []

        def step(name):
            def attempt(*args, **kwargs):
                calls.append(name)
                if name in failed:
                    raise OSError(name)
            return attempt
        with patch.object(os, "chown", step("chown")), patch.object(os, "chmod", step("chmod")), \
                patch.object(lab, "run", step("setfacl")), patch.object(os, "removexattr", step("xattr")):
            try:
                lab.close_node(123, ref)
            except OSError as exc:
                assert str(exc) == next(name for name in calls if name in failed)
            else:
                raise AssertionError(calls)
        assert {"chown", "chmod", "setfacl"} | failed <= set(calls)


def partial_reconcile():
    seed(first, second)
    attach()
    other = lab.DEV / "mic"
    attach(other, "mic", 8)
    hold(92, 1300, other)
    cfg["broken"] = node.name
    call("sync", "--kill", result=1)
    closed()
    granted(1201, path=other)
    assert "仍在使用" in logs() and "92" in logs()
    ordered("訊號 92 15", "訊號 92 9")


def failed_query():
    config.write_text(group_config + "ON_REVOKE=kill\n")
    seed(first, second)
    attach()
    other = lab.DEV / "mic"
    attach(other, "mic", 8)
    call("sync")
    hold(91, 1300)
    hold(92, 1300, other)
    for failure in ("sss_cache -g example-group", "getent -s sss group example-group", "getent -s sss passwd member1",
                    "sssctl domain-list"):
        cfg["fail"] = failure
        call("sync", result=None)
        assert not matching("訊號 ") and state()["failures"] and state("mic")["failures"]
        granted(1201)
        granted(1201, path=other)
    call("sync", "--kill", result=None)
    ordered("訊號 91 15", "訊號 91 9")
    ordered("訊號 92 15", "訊號 92 9")
    cfg.pop("fail")
    hold(93, 1201)
    seed(second)
    call("sync")
    ordered("訊號 93 15", "訊號 93 9")


def never_synced():
    attach()
    cfg["fail"] = "getent -s sss group example-group"
    call("install", result=None)
    assert "尚未成功" in call("check", result=1)
    cfg.pop("fail")
    call("sync")
    call("check")


def failed_term():
    for error in (PermissionError(), ProcessLookupError()):
        with patch.object(os, "pidfd_open", return_value=123), patch.object(os, "close") as close, \
                patch.object(lab, "violations", return_value={"cam": 1300}), \
                patch.object(signal, "pidfd_send_signal", side_effect=error) as send_signal, \
                patch.object(time, "sleep") as sleep:
            lab.interrupt({91: {"cam"}}, {}, {}, [])
        close.assert_called_once_with(123)
        sleep.assert_not_called()
        assert [c.args[:2] for c in send_signal.call_args_list] == [(123, signal.SIGTERM)]


def kill_wait():
    elapsed = 0
    killed = set()
    watching = set()
    polled = set()

    def deliver(fd, sig, *args):
        if sig == signal.SIGKILL:
            killed.add(fd)
        else:
            send(fd, sig, *args)

    def register(fd, mask=select.POLLIN):
        assert mask & select.POLLIN
        watching.add(fd)

    def poll(timeout):
        nonlocal elapsed
        assert watching and watching <= killed
        polled.update(watching)
        for fd in watching:
            real_fstat(fd)
        assert 0 < timeout <= 5000 - elapsed
        if elapsed < 2000 <= elapsed + timeout:
            elapsed = 2000
            return [(min(watching), select.POLLIN)]
        elapsed += timeout
        return []

    def scan(*args):
        if killed:
            record(f"重掃 {elapsed}")
            return {}
        return {"cam": {91: (1300, "one"), 92: (1300, "two")}}

    with patch.object(lab, "scan", scan), patch.object(lab, "violations", return_value={"cam": 1300}), \
            patch.object(os, "pidfd_open", pidfd), patch.object(signal, "pidfd_send_signal", deliver), \
            patch.object(time, "sleep"), patch.object(time, "monotonic", lambda: elapsed / 1000), \
            patch.object(select, "poll") as factory:
        factory.return_value.register.side_effect = register
        factory.return_value.unregister.side_effect = watching.remove
        factory.return_value.poll.side_effect = poll
        lab.enforce({}, {"cam": {"pids": [91, 92]}}, True)
    assert polled == killed and {pidfds[fd] for fd in killed} == {91, 92}
    assert 4999 <= elapsed <= 5000 and f"重掃 {elapsed}" in trace.read_text().splitlines()


def rescan():
    seed()
    attach()
    hold(91, 1300)
    hold(94, 1300)
    cfg.update(spawn={91: 92, 92: 93}, survivor=94)
    out = call("sync", "--kill", result=1)
    ordered("訊號 91 15", "訊號 91 9", "訊號 92 15", "訊號 92 9")
    assert matching("訊號 94") == ["訊號 94 15", "訊號 94 9"]
    assert not matching("訊號 93") and "93" in out and "94" in out


def member_changes():
    seed(first, second)
    cfg["groups"]["example-group"] = "2000:missing,low,member1"
    call("sync")
    for name in ("missing", "low", "member1"):
        ordered("getent -s sss passwd " + name, "sssctl domain-status")
    assert sorted(state()["skipped"]) == ["low", "missing"]
    assert sorted(state("mic")["skipped"]) == ["low", "missing"]
    assert "missing" in logs() and "low" in logs() and logs().count("略過成員") == 1
    cfg["groups"]["example-group"] = "2000:member1,low,missing"
    call("sync")
    assert not logs()
    cfg["groups"]["example-group"] = "2000:member1,missing"
    call("sync")
    assert state()["skipped"] == state("mic")["skipped"] == ["missing"] and "missing" in logs()
    assert logs().count("略過成員") == 1


def targeted_trigger():
    serial = first.replace("1-2.3", "")
    rows(serial, second)
    expected = [usb(), usb(port="1-2.4"), usb(second)]
    usb(port="1-2.5", kind="09")
    usb(first.replace("S-1", "S-2"), "1-2.6")
    usb(first.replace("ab12", "ffff"), "1-2.7")
    usb(first.replace("0123", "ffff"), "1-2.8")
    usb(second, "2-4")
    call("install")
    assert sorted(matching("udevadm trigger")) == sorted(
        f"udevadm trigger --action=change --parent-match={path}" for path in expected)
    for path in expected:
        ordered(f"udevadm trigger --action=change --parent-match={path}", "udevadm settle")


def unmarked():
    rows(first, second)
    attach()
    call("install")
    usb(second, "2-4")
    call("check")
    usb(second)
    out = call("check", result=1)
    untouched()
    assert "mic" in out and re.search("LAB_DEVICE|標記", out)


def remove_missing_config():
    attach()
    call("install")
    hold(74, 1201)
    lab.CONFIG.write_text(group_config + "ON_REVOKE=invalid\n")
    call("remove-all", result=1)
    untouched()
    assert lab.CONFIG.exists() and lab.TABLE.exists()
    lab.CONFIG.unlink()
    call("remove-all")
    assert not matching("訊號 ")
    restored()
    assert not any(p.exists() for p in (lab.TABLE, lab.STATE, lab.RULES, lab.TIMER, lab.SERVICE))


def retry_remove():
    attach()
    call("install")
    saved = lab.STATE.parent / "extra"
    saved.write_text("keep")
    extra = lab.TABLE.parent / "extra"
    extra.write_text("keep")
    cfg["fail"] = "udevadm settle"
    call("remove-all", result=1)
    assert lab.TABLE.exists() and lab.CONFIG.exists() and not lab.TIMER.exists()
    cfg.pop("fail")
    call("remove-all")
    assert not any("disable" in e for e in matching("systemctl "))
    assert not lab.TABLE.exists() and not lab.CONFIG.exists()
    assert extra.read_text() == saved.read_text() == "keep"
    assert not lab.STATE.exists()
    lab.RULES.touch()
    lab.SERVICE.touch()
    call("remove-all")
    assert not lab.RULES.exists() and not lab.SERVICE.exists()
    assert not any("disable" in e for e in matching("systemctl "))


def rollback_signals():
    attach()
    signals = (signal.SIGTERM, signal.SIGHUP)
    before = [signal.getsignal(sig) for sig in signals]
    run = lab.run
    for sig in signals:
        interrupted = False

        def interrupt(*args, **kwargs):
            nonlocal interrupted
            if not interrupted and args[:2] == ("udevadm", "settle"):
                assert callable(signal.getsignal(sig))
                interrupted = True
                signal.raise_signal(sig)
            if interrupted:
                assert all(signal.getsignal(s) == signal.SIG_IGN for s in signals)
            return run(*args, **kwargs)

        with patch.object(lab, "run", interrupt):
            call("install", result=1)
        assert interrupted and before == [signal.getsignal(s) for s in signals]
        assert not any(p.exists() for p in (lab.TABLE, lab.CONFIG, lab.RULES, lab.SERVICE, lab.TIMER))
        assert json.loads(lab.STATE.read_text()) == {}
        ordered("setfacl --set", "os.rename " + str(lab.STATE), "systemctl disable",
                "udevadm info --export-db", "setfacl -b", "systemctl daemon-reload",
                "udevadm control --reload", "udevadm trigger --action=change", "udevadm settle",
                "udevadm info --export-db")
        for path in (lab.TABLE, lab.CONFIG, lab.RULES, lab.SERVICE, lab.TIMER):
            ordered("systemctl disable", "os.remove " + str(path), "udevadm info --export-db",
                    "setfacl -b", "systemctl daemon-reload")
        closed()


def rollback_errors():
    attach()
    call("install")
    old = {p: p.read_bytes() for p in (lab.TABLE, lab.CONFIG, lab.RULES)}
    lab.TIMER.unlink()
    lab.SERVICE.unlink()
    mic = usb(second)
    other = lab.DEV / "mic"
    attach(other, "mic", 8)
    rows(second)
    config.write_text(group_config + "ON_REVOKE=kill\n")
    run, save, reconcile, write = lab.run, lab.save, lab.reconcile, lab.write
    recovering = False

    def command(*args, **kwargs):
        nonlocal recovering
        if not recovering and args[:2] == ("udevadm", "settle"):
            recovering = True
            record("安裝中止")
            raise OSError("最初失敗")
        if recovering and args[:2] in (("systemctl", "disable"), ("systemctl", "daemon-reload"),
                                      ("udevadm", "control")):
            record(" ".join(args[:2]))
            raise OSError("重載失敗")
        return run(*args, **kwargs)

    def restore(path, *args, **kwargs):
        if recovering and path == lab.TABLE:
            record("還原表")
            raise OSError("還原失敗")
        return write(path, *args, **kwargs)

    def clear(data):
        if recovering:
            assert data == {}
            record("清空狀態")
            raise OSError("清空失敗")
        return save(data)

    def close(*args, **kwargs):
        if recovering:
            record("回復關閉")
            if trace.read_text().count("回復關閉") == 1:
                raise OSError("關閉失敗")
        return reconcile(*args, **kwargs)

    with patch.object(lab, "run", command), patch.object(lab, "save", clear), \
            patch.object(lab, "write", restore), patch.object(lab, "reconcile", close):
        out = call("install", result=1)
    assert "最初失敗" in out
    assert not lab.STATE.exists()
    ordered("安裝中止", "清空狀態", "systemctl disable", "還原表", "回復關閉",
            "systemctl daemon-reload", "udevadm control", "udevadm trigger", "udevadm settle", "回復關閉")
    for path in (lab.CONFIG, lab.RULES):
        ordered("systemctl disable", "os.rename " + str(path), "回復關閉", "systemctl daemon-reload")
    for path in (devnum.parents[2], mic):
        ordered("安裝中止", "udevadm control", f"udevadm trigger --action=change --parent-match={path}",
                "udevadm settle", "回復關閉")
    assert all(p.read_bytes() == old[p] for p in (lab.CONFIG, lab.RULES))
    assert not lab.SERVICE.exists() and not lab.TIMER.exists()
    closed()
    closed(other)


rows(first)
sys.addaudithook(audit)
globals()[sys.argv[1]]()
