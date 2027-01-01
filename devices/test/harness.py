import contextlib
import fcntl
import importlib.machinery
import importlib.util
import io
import json
import os
from pathlib import Path
import pwd
import re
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
for folder in (lab.DEV, lab.PROC, lab.SYS / "devices/fixture", lab.RULES.parent,
               lab.TIMER.parent, lab.SYNC_LOCK.parent, root / "bin"):
    folder.mkdir(parents=True, exist_ok=True)
for tool in "udevadm sssctl sss_cache getent logger systemctl setfacl".split():
    (root / "bin" / tool).symlink_to(here / "fake/host")
os.environ.update(PATH=str(root / "bin"), DEVPATH="/devices/fixture", TZ="UTC")
time.tzset()
lab.SUBUID.touch()
devnum = lab.SYS / "devices/fixture/dev"
devnum.write_text("188:7\n")
header = "host,name,vendor,product,serial,port,group"
first = "box1,cam,ab12,0123,S-1,1-2.3,team1"
second = "box1,mic,beef,0002,,2-3,team2"
table = root / "input.csv"
config = root / "input.conf"
config.touch()
trace = root / "trace"
node = lab.DEV / "ttyX7"
epoch = 1700000000
now = epoch
cfg = dict(groups=dict(team1="2000:member1", team2="2001:member2"),
           users=dict(member1=1201, member2=1202, localfake=1300, low=999),
           statuses=["Online"], db=[])
events = []
holders = {}
pidfds = {}


def rows(*entries):
    table.write_text("\n".join([header, *entries, ""]))


def attach(path=node, name="cam", minor=7):
    path.touch()
    path.chmod(0o666)
    (root / ("acl-" + path.name)).write_text("u:1300:rw-")
    cfg["db"].append(dict(LAB_DEVICE=name, DEVNAME=str(path), MAJOR="188",
                          MINOR=str(minor), DEVPATH=f"/devices/fixture{minor}"))


def acl(path=node):
    return (root / ("acl-" + Path(path).resolve().name)).read_text()


def record(line):
    with trace.open("a") as stream:
        print(line, file=stream)


def audit(event, args):
    if event == "open" and args[0] in (str(lab.STATE), str(devnum)):
        record("讀 " + Path(args[0]).name)
        if args[0] == str(lab.STATE) and args[2] & (os.O_WRONLY | os.O_RDWR):
            record("直接寫入狀態錯誤")
    if event in ("os.rename", "os.remove"):
        target = args[1] if event == "os.rename" else args[0]
        if target in map(str, (lab.STATE, lab.TABLE, lab.RULES, lab.TIMER, lab.SERVICE)):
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
    result = real_stat(path, *args, **kwargs)
    if isinstance(path, (str, Path)) and Path(path).is_relative_to(lab.PROC):
        if Path(path).parent == lab.PROC and Path(path).name.isdigit():
            fields = list(result)
            fields[stat.ST_UID] = holders[int(Path(path).name)]
            return os.stat_result(fields)
        return simulated(result)
    return result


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
    if pid == cfg.get("close"):
        (lab.PROC / str(pid) / "fd/3").unlink(missing_ok=True)


def hold(pid, uid, path=node):
    holders[pid] = uid
    base = lab.PROC / str(pid)
    (base / "fd").mkdir(parents=True)
    (base / "fd/3").symlink_to(path)
    (base / "comm").write_text(f"fixture{pid}\n")
    (base / "status").write_text(f"Uid:\t{uid}\t{uid}\t{uid}\t{uid}\n")


def lookup(name):
    if name not in cfg["users"]:
        raise KeyError(name)
    return SimpleNamespace(pw_uid=cfg["users"][name])


def call(action, *args, result=0, uid=0):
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
        stack.enter_context(contextlib.redirect_stderr(output))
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
         f"box1,{'a'*31},0000,ffff,{'Z._:'+'a'*60},,{'_'*64}")
    call("validate", uid=1201)
    for field, bad in enumerate([
        ["", "bad host"], ["", "Upper", "-a", "a_b", "a"*32],
        ["123", "ABC1", "zzzz"], ["12345", "ABCD", "xxx0"],
        ["a/b", "a b", "a"*65], ["1", "1-2.", "a-1", "1-2..3"],
        ["", "a b", ".g", "-g", "g"*65, "g/h"]
    ]):
        for value in bad:
            fields = first.split(",")
            fields[field] = value
            rows(second, ",".join(fields))
            call("validate", result="失敗")
    for bad in ("box1,b,ab12,0123,,,g", first + ",extra", first.rsplit(",", 1)[0]):
        rows(second, bad)
        call("validate", result="失敗")
    table.write_text(header.replace("product", "pid") + "\n" + first + "\n")
    call("validate", result="失敗")


def conflicts():
    for a, b in [("A,1-1", "A,1-2"), ("A,", ",1-2"), (",1-1", ",1-1"),
                 (",1-1", "A,1-1"), ("A,1-1", ",1-1")]:
        rows(f"box1,a,1234,0123,{a},g", f"box1,b,1234,0123,{b},h")
        call("validate", result="失敗")
    rows(first, second.replace("mic", "cam"))
    call("validate", result="失敗")
    rows(first, "box1,b,ab12,0123,S-2,1-2.3,g", "box1,c,ab12,0123,,1-2.4,g")
    call("validate")


def validation_config():
    rows(first)
    for line in ("BAD=1", "ON_STALE=kill", "ON_REVOKE=keep", "MAX_STALE_HOURS=-1",
                 "MAX_STALE_HOURS=abc", "ON_STALE", f"ON_STALE=$(touch {root}/ran)"):
        config.write_text(line + "\n")
        call("validate", result="失敗")
        assert not (root / "ran").exists()
    config.write_text("ON_STALE=keep\nON_REVOKE=kill\nMAX_STALE_HOURS=9\n")
    call("validate", uid=1201)
    assert not lab.TABLE.exists() and not events


def privileges():
    seed()
    for action in ("install", "sync", "check", "remove-all"):
        call(action, uid=1201, result="失敗")
        assert not events and lab.TABLE.exists()


def listing():
    assert re.search("無|沒有|未", call("list", uid=1201))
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


def ldap():
    seed()
    attach()
    cfg["groups"]["team1"] = "1000:member2,low,missing,member1"
    call("sync")
    ordered("鎖 lab-device-sync", "sssctl domain-list", "sss_cache -g team1",
            "sssctl domain-status fixture.test --online", "getent -s sss group team1",
            "sssctl domain-status fixture.test --online")
    for member in ("member1", "member2", "low", "missing"):
        assert f"getent -s sss passwd {member}" in events
    assert "missing" in logs()
    assert sorted(state()["uids"]) == [1201, 1202]
    granted(1201, 1202)
    cfg["groups"]["team1"] = "999:member1"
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
    cfg["groups"]["team1"] = "2000:"
    call("sync")
    closed()
    assert all(s in logs() for s in ("撤", "cam", "1201"))
    assert state()["uids"] == [] and state()["failures"] == 0


def offline():
    global now
    seed(first, second)
    attach()
    del cfg["groups"]["team1"]
    call("sync", result=None)
    closed()
    assert state()["uids"] == [] and state("mic")["uids"] == [1202]
    cfg["groups"]["team1"] = "2000:member1"
    call("sync")
    granted(1201)
    for statuses in (["Offline", "Online"], ["Online", "Offline"], ["Onlineish"], ["Not Online"]):
        now += 10
        cfg.update(statuses=statuses)
        cfg["groups"]["team1"] = "2000:member2"
        call("sync", result=None)
        assert state()["last_success"] == epoch and state()["uids"] == [1201]
        granted(1201)
    cfg.update(statuses=["Online"])
    for failure in ("sssctl domain-list", "sss_cache -g team1", "getent -s sss group team1"):
        cfg["fail"] = failure
        call("sync", result=None)
        assert state()["last_success"] == epoch and state()["uids"] == [1201]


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
    cfg["groups"]["team1"] = "2000:member2"
    call("sync")
    assert state()["failures"] == 0 and state()["last_success"] == now
    assert "恢復" in logs()
    granted(1202)
    lab.CONFIG.write_text("ON_STALE=keep\nMAX_STALE_HOURS=1\n")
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
    ordered("開 ", "擁有 0 0", "模式 600", "setfacl -b", "讀 dev",
            "鎖 lab-device-state", "讀 state.json", "setfacl --set")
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
            assert not matching("鎖 ") and not matching("讀 state")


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
    call("sync")
    assert "仍在使用" in logs()
    for pid in (46, 47, 48):
        assert str(pid) in logs()
    assert not matching("訊號")
    call("sync")
    assert not logs() and not matching("訊號")
    cfg.update(gone=46, close=47)
    call("sync", "--kill")
    ordered("pidfd 46")
    ordered("pidfd 47", "訊號 47 15")
    ordered("pidfd 48", "訊號 48 15", "等待 5", "訊號 48 9")
    assert sorted(matching("訊號")) == ["訊號 47 15", "訊號 48 15", "訊號 48 9"]


def auto_kill():
    global now
    config.write_text("ON_REVOKE=kill\nMAX_STALE_HOURS=2\n")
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
    call("sync")
    granted(1201)
    cfg["groups"]["team1"] = "2000:"
    call("sync")
    ordered("setfacl -b", "pidfd 71", "訊號 71 15", "等待 5", "訊號 71 9")


def rules():
    rows(first, second, "box1,sensor,dcba,1234,S2,,team3")
    cfg["groups"]["team3"] = "2002:"
    call("install")
    lines = [set(re.split(r",\s*", line.strip())) for line in
             lab.RULES.read_text().replace("\\\n", "").splitlines() if line.strip()]
    assert len(lines) == 21
    for entry in table.read_text().splitlines()[1:]:
        _, name, vendor, product, serial, port, _ = entry.split(",")
        common = {'ACTION!="remove"', 'SUBSYSTEMS=="usb"', 'ATTRS{bDeviceClass}!="09"',
                  f'ATTRS{{idVendor}}=="{vendor}"', f'ATTRS{{idProduct}}=="{product}"'}
        if serial:
            common.add(f'ATTRS{{serial}}=="{serial}"')
        if port:
            common.add(f'KERNELS=="{port}"')
        group = [line for line in lines if common <= line]
        assert len(group) == 7, group
        subsystem = 'SUBSYSTEM=="usb|tty|video4linux|hidraw|media"'
        guard = {'ENV{DEVNAME}!=""', 'ENV{DEVNAME}=="?*"', 'DEVNAME!=""', 'DEVNAME=="?*"'}
        assert group[0] & guard
        assert group[0] - guard == common | {subsystem, 'OWNER="root"', 'GROUP="root"',
            'MODE="0600"', f'ENV{{LAB_DEVICE}}="{name}"', 'ENV{ID_MM_DEVICE_IGNORE}="1"',
            'TAG-="uaccess"', f'RUN+="/usr/local/bin/lab-device apply {name} $devnode"'}
        assert group[1] - guard == common | {subsystem, 'IMPORT{builtin}="usb_id"'}
        for sub, suffix in dict(usb="usb", tty="tty$env{ID_USB_INTERFACE_NUM}",
                                video4linux="video$env{ID_USB_INTERFACE_NUM}-$attr{index}",
                                hidraw="hidraw$env{ID_USB_INTERFACE_NUM}",
                                media="media$env{ID_USB_INTERFACE_NUM}").items():
            expected = common | {f'SUBSYSTEM=="{sub}"', f'SYMLINK+="lab-{name}-{suffix}"'}
            assert any(line - guard == expected for line in group[2:]), (expected, group)


def installation():
    rows(first)
    config.write_text("ON_STALE=keep\n")
    attach()
    call("install")
    assert lab.TABLE.read_bytes() == table.read_bytes()
    assert lab.CONFIG.read_bytes() == config.read_bytes()
    assert {"OnBootSec=30s", "OnUnitActiveSec=5min", "AccuracySec=15s"} <= set(lab.TIMER.read_text().splitlines())
    assert {"Type=oneshot", "ExecStart=/usr/local/bin/lab-device sync"} <= set(lab.SERVICE.read_text().splitlines())
    assert any("enable" in e and "--now" in e and "lab-device-sync.timer" in e for e in matching("systemctl "))
    ordered("鎖 lab-device-sync", "udevadm control --reload", "getent -s sss group team1",
            "setfacl --set", "udevadm trigger --action=change", "udevadm settle")
    granted(1201)
    for path in (lab.TABLE, lab.RULES):
        os.utime(path, (epoch, epoch))
    cfg["groups"]["team1"] = "2000:member2"
    call("install")
    granted(1202)
    assert lab.TABLE.stat().st_mtime == lab.RULES.stat().st_mtime == epoch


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
        config.write_text(conf)
        call("install", result="失敗")
        untouched()
        assert not matching("udevadm ") and all(p.read_bytes() == data for p, data in original.items())
    rows(first)
    config.write_text("")
    cfg["groups"]["team1"] = "2000:member2"
    cfg["fail"] = "udevadm settle"
    call("install", result="失敗")
    assert "1202" not in acl() and 1202 not in json.loads(lab.STATE.read_text()).get("cam", {}).get("uids", [])


def deletion():
    rows(first)
    attach()
    call("install")
    hold(73, 1201)
    rows(second)
    call("install", "--kill")
    closed()
    assert "cam" not in json.loads(lab.STATE.read_text()) and "cam" not in lab.RULES.read_text()
    ordered("setfacl -b", "原規則存在", "訊號 73 15", "udevadm control --reload", "getent -s sss group team2",
            "udevadm trigger --action=change", "udevadm settle")
    triggers = " ".join(matching("udevadm trigger --action=change"))
    assert all(s in triggers for s in ("ab12", "0123", "beef", "0002")), triggers
    seed(first)
    call("sync")
    granted(1201)
    seed(second)
    call("sync")
    closed()
    assert "cam" not in json.loads(lab.STATE.read_text())


def removal():
    rows(first)
    attach()
    call("install")
    hold(74, 1201)
    call("remove-all", "--kill")
    closed()
    ordered("鎖 lab-device-sync", "setfacl -b", "移除前檔案齊全", "訊號 74 15", "udevadm control --reload",
            "移除後檔案已清空",
            "udevadm trigger --action=change")
    assert any("disable" in e and "--now" in e and "lab-device-sync.timer" in e for e in matching("systemctl "))
    assert not any(p.exists() for p in (lab.TABLE.parent, lab.STATE, lab.RULES, lab.TIMER, lab.SERVICE))


def diagnostics():
    rows(first, second)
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
    attach(lab.DEV / "other", minor=9)
    out = call("check", result=1)
    untouched()
    assert re.search("警告|重複|多個|多台", out)
    assert all(p.read_bytes() == data for p, data in before.items() if p != lab.STATE)


rows(first)
sys.addaudithook(audit)
globals()[sys.argv[1]]()
