#!/usr/bin/env bash
set -euo pipefail
if (( EUID != 0 )); then
    exec sudo bash "$0" "$@"
fi
exec python3 -I - "$0" "$@" <<'PY'
import fcntl
import ipaddress
import json
import os
from pathlib import Path
import pwd
import re
import subprocess
import sys
import tempfile

root = Path(os.environ.get("SR_ROOT") or "/")
config = root / "etc/lab-corp-ssh.conf"
main = root / "etc/ssh/sshd_config"
state = root / "var/lib/lab-corp-ssh"
backup = state / "original"
target = "/usr/local/sbin/lab-corp-ssh"
unit = "lab-corp-ssh-reset.service"
chain = ["inet", "lab_guard", "input"]
options = {"--corp-if": "CORP_IF", "--corp-nets": "CORP_SSH_NETS",
           "--admin-user": "ADMIN_USER", "--lab-net": "LAB_NET",
           "--sshd-dropin": "SSHD_DROPIN"}
usage = """用法：lab-corp-ssh allow|deny|status
      lab-corp-ssh install --corp-if 網卡 --corp-nets 公司網段 --admin-user 管理者 --lab-net 實驗室網段 [--sshd-dropin 路徑] [--dry-run]"""
errors = (ValueError, OSError, KeyError, subprocess.CalledProcessError)


def run(*args):
    return subprocess.run(args, check=True, stdout=subprocess.PIPE, text=True).stdout


def validate(c):
    if set(c) != set(options.values()):
        raise ValueError("設定項目不完整或有未知的鍵")
    for key, pattern in (
        ("CORP_IF", r"[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,14}"),
        ("ADMIN_USER", r"[a-zA-Z_][a-zA-Z0-9_-]{0,31}"),
        ("SSHD_DROPIN", r"/etc/ssh/sshd_config\.d/[a-zA-Z0-9_-][a-zA-Z0-9_.-]*\.conf"),
    ):
        if not re.fullmatch(pattern, c[key]):
            raise ValueError(f"{key} 格式錯誤")
    for net in [c["LAB_NET"], *c["CORP_SSH_NETS"].split(",")]:
        try:
            if not re.fullmatch(r"[0-9.]+/[0-9]{1,2}", net):
                raise ValueError
            if ipaddress.IPv4Network(net).prefixlen < 8:
                raise ValueError
        except ValueError:
            raise ValueError("網段必須是前綴長度至少為 8 的有效 IPv4 CIDR") from None
    return c


def read_config():
    c = {}
    for line in config.read_text().splitlines():
        key, sep, value = line.partition("=")
        if not sep or key in c:
            raise ValueError("設定檔須逐行使用 KEY=VALUE，鍵不可重複")
        c[key] = value
    return validate(c)


def write(path, data, mode=0o644):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        name = Path(tmp.name)
        try:
            tmp.write(data)
            tmp.flush()
            os.fchmod(tmp.fileno(), mode)
            name.replace(path)
        finally:
            name.unlink(missing_ok=True)


def install(args):
    c = {}
    dry = False
    while args:
        flag = args.pop(0)
        if flag == "--dry-run":
            dry = True
        elif flag in options and args and options[flag] not in c:
            c[options[flag]] = args.pop(0)
        else:
            raise ValueError(usage)
    user = c["ADMIN_USER"]
    c.setdefault("SSHD_DROPIN", f"/etc/ssh/sshd_config.d/50-{user}.conf")
    validate(c)
    changed((root / c["SSHD_DROPIN"][1:]).read_bytes(), c)
    print(f"安裝 {target}（root，0755），建立 ~{user}/bin/lab-corp-ssh 連結")
    print(f"寫入 {config}（0644），安裝並啟用 {unit}")
    if dry:
        return
    try:
        home = Path(pwd.getpwnam(user).pw_dir)
    except KeyError:
        raise ValueError("找不到管理者帳號") from None
    if backup.exists():
        raise ValueError("請先執行 deny 再重新安裝")
    binary = root / target[1:]
    binary.parent.mkdir(parents=True, exist_ok=True)
    write(binary, Path(sys.argv[1]).read_bytes(), 0o755)
    write(config, "".join(f"{k}={v}\n" for k, v in c.items()).encode())
    directory = root / home.relative_to("/") / "bin"
    prefix = ["runuser", "-u", user, "--"] if root == Path("/") else []
    run(*prefix, "mkdir", "-p", directory)
    link = directory / "lab-corp-ssh"
    if not link.is_symlink() or os.readlink(link) != target:
        run(*prefix, "ln", "-sT", target, link)
    write(root / "etc/systemd/system" / unit, f"""[Unit]
Description=開機關閉公司端 SSH 登入
DefaultDependencies=no
After=sysinit.target lab-guard.service
Before=ssh.service ssh.socket

[Service]
Type=oneshot
Environment=LAB_CORP_SSH_BOOT=1
ExecStart={target} deny

[Install]
WantedBy=multi-user.target
""".encode())
    run("systemctl", "daemon-reload")
    run("systemctl", "enable", unit)


def rules():
    listing = run("nft", "-a", "list", "chain", *chain)
    result = {}
    for line in listing.splitlines():
        if 'comment "corp-ssh"' in line:
            match = re.fullmatch(r'\s*(.*?)\s+comment "corp-ssh"\s+# handle (\d+)\s*', line)
            if not match:
                raise ValueError("無法辨識公司端 SSH 規則")
            result[match[2]] = match[1]
    return result


def rule(c):
    nets = ", ".join(c["CORP_SSH_NETS"].split(","))
    return f'iifname "{c["CORP_IF"]}" ip saddr {{ {nets} }} tcp dport 22 ct state new accept'


def matches_rule(existing, c):
    if len(existing) != 1:
        return False
    prefix = f'iifname "{c["CORP_IF"]}" ip saddr '
    suffix = " tcp dport 22 ct state new accept"
    line = next(iter(existing.values()))
    if not line.startswith(prefix) or not line.endswith(suffix):
        return False
    sources = line[len(prefix):-len(suffix)].strip()
    if sources.startswith("{") and sources.endswith("}"):
        sources = sources[1:-1]
    try:
        actual = {ipaddress.IPv4Network(net.strip()) for net in sources.split(",")}
    except ValueError:
        return False
    return actual == {ipaddress.IPv4Network(net) for net in c["CORP_SSH_NETS"].split(",")}


def changed(original, c):
    pattern = rb"(?m)^([ \t]*Match[ \t]+User[ \t]+" + re.escape(c["ADMIN_USER"].encode())
    pattern += rb"[ \t]+Address[ \t]+\*,!" + re.escape(c["LAB_NET"].encode()) + rb")([ \t]*\r?)$"
    extra = (",!" + c["CORP_SSH_NETS"].replace(",", ",!")).encode()
    data, count = re.subn(pattern, rb"\1" + extra + rb"\2", original)
    if count != 1:
        raise ValueError("找不到唯一符合設定的管理者 Match 條件")
    return data


def verify_access(c):
    admin = c["ADMIN_USER"]
    addr = next(ipaddress.IPv4Network(c["CORP_SSH_NETS"].split(",")[0]).hosts())

    def effective(user):
        context = f"user={user},addr={addr},host=x,laddr=127.0.0.1,lport=22"
        return run("sshd", "-T", "-f", main, "-C", context).splitlines()

    lines = effective(admin)
    if any(line.startswith("denyusers ") for line in lines):
        raise ValueError("管理者仍受 DenyUsers 限制")
    if "allowtcpforwarding no" not in lines or "permittunnel no" not in lines:
        raise ValueError("SSH 轉送或隧道未關閉")
    while True:
        probe = "corp-probe-" + os.urandom(8).hex()
        if probe == admin:
            continue
        try:
            pwd.getpwnam(probe)
        except KeyError:
            break
    if not any(line.startswith("denyusers ") and "*" in line.split()[1:] for line in effective(probe)):
        raise ValueError("其他使用者未被 DenyUsers * 拒絕")


def reload_ssh(c=None):
    boot = os.environ.get("LAB_CORP_SSH_BOOT") == "1"
    if boot:
        (root / "run/sshd").mkdir(mode=0o755, exist_ok=True)
    run("sshd", "-t", "-f", main)
    if c is not None:
        verify_access(c)
    if not boot:
        active = subprocess.run(["systemctl", "is-active", "--quiet", "ssh.service"])
        if active.returncode == 0:
            run("systemctl", "reload", "ssh")
        elif active.returncode != 3:
            active.check_returncode()


def audit(action):
    actor = os.environ.get("SUDO_USER") or pwd.getpwuid(os.getuid()).pw_name
    run("logger", "-t", "lab-corp-ssh", "-p", "authpriv.notice", f"{action} 執行者={actor}")


def deny():
    failures = []
    try:
        audit("deny")
    except errors as exc:
        failures.append(exc)
    try:
        for handle in rules():
            run("nft", "delete", "rule", *chain, "handle", handle)
    except errors as exc:
        failures.append(exc)
    try:
        if backup.exists():
            name = (state / "filename").read_text()
            if not re.fullmatch(r"[a-zA-Z0-9_-][a-zA-Z0-9_.-]*\.conf", name):
                raise ValueError("備份檔名無效")
            drop = root / "etc/ssh/sshd_config.d" / name
            write(drop, backup.read_bytes(), drop.stat().st_mode & 0o777 if drop.exists() else 0o644)
        else:
            c = read_config()
            changed((root / c["SSHD_DROPIN"][1:]).read_bytes(), c)
    except errors as exc:
        failures.append(exc)
    reload_ssh()
    if failures:
        raise failures[0]
    backup.unlink(missing_ok=True)


def allow():
    audit("allow")
    c = read_config()
    drop = root / c["SSHD_DROPIN"][1:]
    current = drop.read_bytes()
    original = backup.read_bytes() if backup.exists() else current
    candidate = changed(original, c)
    if current not in (original, candidate):
        raise ValueError("管理者設定與備份不符")
    if not backup.exists():
        state.mkdir(mode=0o700, parents=True, exist_ok=True)
        write(state / "filename", drop.name.encode(), 0o600)
        write(backup, original, 0o600)
    elif (state / "filename").read_text() != drop.name:
        raise ValueError("管理者設定路徑已變更")
    run("sshd", "-t", "-f", main)
    mode = drop.stat().st_mode & 0o777
    write(drop, candidate, mode)
    try:
        reload_ssh(c)
    except errors:
        write(drop, original, mode)
        raise
    existing = rules()
    if not existing:
        run("nft", "insert", "rule", *chain, rule(c), 'comment "corp-ssh"')
    elif not matches_rule(existing, c):
        raise ValueError("公司端 SSH 規則重複或內容不符")


def status():
    c = read_config()
    iface = c["CORP_IF"]
    nft = ssh = "未知"
    try:
        existing = rules()
        if not existing:
            nft = "deny"
        elif matches_rule(existing, c):
            nft = "allow"
    except errors:
        print("無法確認防火牆規則", file=sys.stderr)
    try:
        data = (root / c["SSHD_DROPIN"][1:]).read_bytes()
        original = backup.read_bytes() if backup.exists() else data
        candidate = changed(original, c)
        if data == original:
            ssh = "deny"
        elif data == candidate:
            ssh = "allow"
    except errors:
        print("無法確認管理者登入條件", file=sys.stderr)
    print(f"nft {nft}\nsshd {ssh}")
    if nft != ssh or ssh == "未知":
        print("不一致，請執行 lab-corp-ssh deny")
    print(f"{iface} 本機位址上已建立的 SSH 連線")
    addresses = json.loads(run("ip", "-j", "address", "show", "dev", iface))
    local = {a["local"] for dev in addresses for a in dev["addr_info"]}
    for line in run("ss", "-Hnt", "state", "established", "sport", "=", ":22").splitlines():
        address = line.split()[-2].rsplit(":", 1)[0].strip("[]").split("%")[0]
        if address.removeprefix("::ffff:") in local:
            print(line)
    return int(nft != ssh or ssh == "未知")


def dispatch(args):
    if not args or args[0] not in ("allow", "deny", "status", "install"):
        raise ValueError(usage)
    action = args.pop(0)
    if action == "install" and "--dry-run" in args:
        return install(args)
    if action != "install" and args:
        raise ValueError(usage)
    with (root / "run/lab-corp-ssh.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if action == "install":
            return install(args)
        if action == "status":
            return status()
        if action == "deny":
            return deny()
        try:
            allow()
        except BaseException:
            print("開放失敗，嘗試關閉公司端 SSH", file=sys.stderr)
            try:
                deny()
            except errors as failure:
                print(f"自動關閉未完成，請檢查兩層狀態並執行 deny（{failure.cmd[0] if isinstance(failure, subprocess.CalledProcessError) else failure}）", file=sys.stderr)
            raise


try:
    sys.exit(dispatch(sys.argv[2:]))
except subprocess.CalledProcessError as error:
    sys.exit(f"錯誤：{error.cmd[0]} 執行失敗（結束碼 {error.returncode}）")
except errors as error:
    sys.exit(f"錯誤：{error}")
PY
