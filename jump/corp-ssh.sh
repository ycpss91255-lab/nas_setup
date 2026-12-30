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
mode_file = state / "mode"
unit = "lab-corp-ssh-restore.service"
old_unit = "lab-corp-ssh-reset.service"
completion = root / "usr/share/bash-completion/completions/lab-corp-ssh"
filters = {"corp-ssh": "tcp dport 22 ct state new accept",
           "corp-ping": "icmp type echo-request accept",
           "corp-lo": "tcp dport 22 ct state new reject with tcp reset"}
chain = ["inet", "lab_guard", "input"]
options = {"--corp-if": "CORP_IF", "--corp-nets": "CORP_SSH_NETS",
           "--admin-user": "ADMIN_USER", "--lab-net": "LAB_NET",
           "--corp-group": "CORP_GROUP", "--sshd-dropin": "SSHD_DROPIN"}
lang = "en"
os.environ["LC_ALL"] = "C"
errors = (ValueError, OSError, KeyError, subprocess.CalledProcessError)


def t(en, zh):
    return zh if lang == "zh" else en


def scan_lang(args):
    global lang
    while "--lang" in args:
        i = args.index("--lang")
        if i + 1 == len(args) or args[i + 1] not in ("en", "zh"):
            raise ValueError(t("--lang requires en or zh", "--lang 要接 en 或 zh"))
        lang = args[i + 1]
        del args[i:i + 2]


def usage():
    return t("""Usage: lab-corp-ssh allow|deny|status|restore [--lang en|zh]
       lab-corp-ssh install --corp-if IFACE [--corp-nets any|CIDRS] --admin-user USER --lab-net CIDR --corp-group GROUP [--sshd-dropin PATH] [--dry-run] [--lang en|zh]""",
             """用法：lab-corp-ssh allow|deny|status|restore [--lang en|zh]
      lab-corp-ssh install --corp-if 網卡 [--corp-nets any|公司網段] --admin-user 管理者 --lab-net 實驗室網段 --corp-group 公司群組 [--sshd-dropin 路徑] [--dry-run] [--lang en|zh]""")


def run(*args):
    return subprocess.run(args, check=True, stdout=subprocess.PIPE, text=True).stdout


def validate(c):
    if set(c) != set(options.values()):
        raise ValueError(t("Missing or unknown configuration keys", "設定項目不完整或有未知的鍵"))
    for key, pattern in (
        ("CORP_IF", r"[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,14}"),
        ("CORP_GROUP", r"[a-z_][a-z0-9_.-]{0,31}"),
        ("ADMIN_USER", r"[a-zA-Z_][a-zA-Z0-9_-]{0,31}"),
        ("SSHD_DROPIN", r"/etc/ssh/sshd_config\.d/[a-zA-Z0-9_-][a-zA-Z0-9_.-]*\.conf"),
    ):
        if not re.fullmatch(pattern, c[key]):
            raise ValueError(t(f"Invalid {key} format", f"{key} 格式錯誤"))
    sources = c["CORP_SSH_NETS"]
    nets = [] if sources == "any" else sources.split(",")
    for net in [c["LAB_NET"], *nets]:
        try:
            if not re.fullmatch(r"[0-9.]+/[0-9]{1,2}", net):
                raise ValueError
            if ipaddress.IPv4Network(net).prefixlen < 8:
                raise ValueError
        except ValueError:
            raise ValueError(t("Expected valid IPv4 CIDRs with prefix lengths of at least 8", "網段必須是前綴長度至少為 8 的有效 IPv4 CIDR")) from None
    lab = ipaddress.IPv4Network(c["LAB_NET"])
    if lab.num_addresses > 1024:
        raise ValueError(t("LAB_NET exceeds 1024 addresses", "LAB_NET 超過 1024 個位址"))
    loopback = ipaddress.IPv4Network("127.0.0.0/8")
    for net in map(ipaddress.IPv4Network, nets):
        if net.overlaps(lab) or net.overlaps(loopback):
            raise ValueError(t("Corporate network overlaps LAB_NET or loopback", "公司網段與 LAB_NET 或回送網段重疊"))
    return c


def read_config():
    c = {}
    for line in config.read_text().splitlines():
        key, sep, value = line.partition("=")
        if not sep or key in c:
            raise ValueError(t("Expected one unique KEY=VALUE per line", "設定檔須逐行使用 KEY=VALUE，鍵不可重複"))
        c[key] = value
    return validate(c)


def write(path, data, mode=0o644):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        name = Path(tmp.name)
        try:
            tmp.write(data)
            tmp.flush()
            if path == mode_file:
                os.fchown(tmp.fileno(), 0, 0)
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
            raise ValueError(usage())
    if "ADMIN_USER" not in c:
        raise ValueError(usage())
    user = c["ADMIN_USER"]
    c.setdefault("CORP_SSH_NETS", "any")
    c.setdefault("SSHD_DROPIN", f"/etc/ssh/sshd_config.d/50-{user}.conf")
    validate(c)
    current = (root / c["SSHD_DROPIN"][1:]).read_bytes()
    if backup.exists():
        if read_config() != c:
            raise ValueError(t("Run deny before changing settings", "請先執行 deny 再變更設定"))
        original = backup.read_bytes()
        if current not in (original, changed(original, c)):
            raise ValueError(t("Administrator configuration differs from backup", "管理者設定與備份不符"))
    else:
        changed(current, c)
    print(t(f"Install {target} (root, 0755) and link ~{user}/bin/lab-corp-ssh",
            f"安裝 {target}（root，0755），建立 ~{user}/bin/lab-corp-ssh 連結"))
    print(t(f"Write {config} (0644), install and enable {unit}",
            f"寫入 {config}（0644），安裝並啟用 {unit}"))
    print(t(f"Install Bash completion at {completion} (0644)",
            f"安裝 Bash 補全至 {completion}（0644）"))
    if dry:
        return
    try:
        home = Path(pwd.getpwnam(user).pw_dir)
    except KeyError:
        raise ValueError(t("Administrator account not found", "找不到管理者帳號")) from None
    source = Path(sys.argv[1]).resolve()
    binary = root / target[1:]
    completion_source = source.with_name("lab-corp-ssh.bash-completion")
    if source == binary and not completion_source.exists():
        completion_source = completion
    completion_data = completion_source.read_bytes()
    completion.parent.mkdir(parents=True, exist_ok=True)
    write(completion, completion_data)
    binary.parent.mkdir(parents=True, exist_ok=True)
    write(binary, source.read_bytes(), 0o755)
    write(config, "".join(f"{k}={v}\n" for k, v in c.items()).encode())
    directory = root / home.relative_to("/") / "bin"
    prefix = ["runuser", "-u", user, "--"] if root == Path("/") else []
    run(*prefix, "mkdir", "-p", directory)
    link = directory / "lab-corp-ssh"
    if not link.is_symlink() or os.readlink(link) != target:
        run(*prefix, "ln", "-sT", target, link)
    if not mode_file.exists():
        save_mode("allow" if backup.exists() else "deny")
    units = root / "etc/systemd/system"
    if (units / old_unit).exists():
        run("systemctl", "disable", old_unit)
        (units / old_unit).unlink()
    write(units / unit, f"""[Unit]
Description=Restore corporate SSH and ping access
DefaultDependencies=no
After=sysinit.target lab-guard.service
Before=ssh.service ssh.socket

[Service]
Type=oneshot
Environment=LAB_CORP_SSH_BOOT=1
ExecStart={target} restore

[Install]
WantedBy=multi-user.target
""".encode())
    run("systemctl", "daemon-reload")
    run("systemctl", "enable", unit)


def rules():
    listing = run("nft", "-a", "list", "chain", *chain)
    result = {tag: {} for tag in filters}
    for line in listing.splitlines():
        for tag in filters:
            if f'comment "{tag}"' in line:
                match = re.fullmatch(rf'\s*(.*?)\s+comment "{tag}"\s+# handle (\d+)\s*', line)
                if not match:
                    raise ValueError(t(f"Cannot parse {tag} rule", f"無法辨識 {tag} 規則"))
                result[tag][match[2]] = match[1]
    return result


def expected_rule(c, tag):
    source = f' ip saddr != {c["LAB_NET"]}' if tag == "corp-ssh" else ""
    iface = "lo" if tag == "corp-lo" else c["CORP_IF"]
    return f'iifname "{iface}"{source} {filters[tag]}'


def matches_rule(existing, c, tag):
    return list(existing.values()) == [expected_rule(c, tag)]


def permit_open(lab):
    return " ".join(f"{host}:22" for host in lab.hosts())


def changed(original, c):
    admin = c["ADMIN_USER"]
    lab = c["LAB_NET"]
    sources = c["CORP_SSH_NETS"]
    extra = b",!0.0.0.0/0" if sources == "any" else (",!" + sources.replace(",", ",!")).encode()
    data = original
    for user in (admin, f"*,!{admin}"):
        pattern = rb"(?m)^([ \t]*Match[ \t]+User[ \t]+" + re.escape(user.encode())
        pattern += rb"[ \t]+Address[ \t]+\*,!" + re.escape(lab.encode()) + rb")([ \t]*\r?)$"
        if user == admin:
            count = len(re.findall(pattern, data))
        else:
            data, count = re.subn(pattern, rb"\1" + extra + rb"\2", data)
        if count != 1:
            raise ValueError(t(f"Expected exactly one Match User {user} Address directive",
                               f"找不到唯一符合設定的 Match User {user} Address 條件"))
    addresses = f"0.0.0.0/0,!{lab},!127.0.0.0/8" if sources == "any" else sources
    block = f"""Match Address 127.0.0.0/8
    DenyUsers *
Match Address {addresses}
    AllowGroups {c["CORP_GROUP"]}
    PasswordAuthentication yes
    PubkeyAuthentication yes
    AllowTcpForwarding local
    PermitOpen {permit_open(ipaddress.IPv4Network(lab))}
""".encode()
    data, count = re.subn(rb"(?m)^[ \t]*Match[ \t]+all[ \t]*\r?$", block + rb"\g<0>", data)
    if count != 1:
        raise ValueError(t("Expected exactly one Match all directive", "找不到唯一的 Match all 條件"))
    return data


def outside_address(networks):
    for example in ("198.51.100.1", "203.0.113.1", "192.0.2.1"):
        addr = ipaddress.IPv4Address(example)
        if all(addr not in net for net in networks):
            return addr
    addr = ipaddress.IPv4Address(0)
    for net in sorted(networks):
        if addr < net.network_address:
            break
        if addr in net:
            addr = net.broadcast_address + 1
    return addr


def verify_access(c):
    admin = c["ADMIN_USER"]
    lab = ipaddress.IPv4Network(c["LAB_NET"])
    sources = c["CORP_SSH_NETS"]
    nets = [] if sources == "any" else [ipaddress.IPv4Network(net) for net in sources.split(",")]

    def effective(user, addr):
        context = f"user={user},addr={addr},host=x,laddr=127.0.0.1,lport=22"
        return run("sshd", "-T", "-f", main, "-C", context).splitlines()

    while True:
        probe = "corp-probe-" + os.urandom(8).hex()
        if probe == admin:
            continue
        try:
            pwd.getpwnam(probe)
        except KeyError:
            break

    def denied(lines):
        return any(line.startswith("denyusers ") and {"*", probe}.intersection(line.split()[1:]) for line in lines)

    required = {"allowtcpforwarding local", "permittunnel no", "passwordauthentication yes",
                "pubkeyauthentication yes", f'allowgroups {c["CORP_GROUP"]}', f"permitopen {permit_open(lab)}"}
    addresses = [next(iter(net.hosts())) for net in nets] or [outside_address([lab])]
    for addr in addresses:
        if f"denyusers {admin}" not in effective(admin, addr):
            raise ValueError(t("Administrator can log in from corporate network", "管理帳號可從公司端登入"))
        lines = effective(probe, addr)
        if denied(lines):
            raise ValueError(t("DenyUsers restricts corporate access", "公司端登入仍受 DenyUsers 限制"))
        if not required.issubset(lines):
            raise ValueError(t("Unexpected corporate SSH forwarding settings", "公司端 SSH 轉送設定不符"))
    for addr in ("127.0.0.1", "::1", "fe80::1"):
        lines = effective(probe, addr)
        if not denied(lines) or "allowtcpforwarding no" not in lines:
            raise ValueError(t(f"Unexpected SSH access from {addr}", f"來自 {addr} 的 SSH 存取設定不符"))
    if "allowtcpforwarding no" not in effective(probe, next(iter(lab.hosts()))):
        raise ValueError(t("Lab SSH forwarding is enabled", "實驗室來源的 SSH 轉送未關閉"))
    if nets:
        lines = effective(probe, outside_address([lab, *nets]))
        if not denied(lines):
            raise ValueError(t("DenyUsers * missing outside corporate networks", "指定網段外未套用 DenyUsers *"))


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


def save_mode(value):
    state.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chown(state, 0, 0)
    state.chmod(0o700)
    write(mode_file, (value + "\n").encode())


def audit(action):
    actor = os.environ.get("SUDO_USER") or pwd.getpwuid(os.getuid()).pw_name
    run("logger", "-t", "lab-corp-ssh", "-p", "authpriv.notice", t(f"{action} actor={actor}", f"{action} 執行者={actor}"))


def deny():
    failures = []
    try:
        audit("deny")
    except errors as exc:
        failures.append(exc)
    try:
        for group in rules().values():
            for handle in group:
                try:
                    run("nft", "delete", "rule", *chain, "handle", handle)
                except errors as exc:
                    failures.append(exc)
    except errors as exc:
        failures.append(exc)
    try:
        if backup.exists():
            name = (state / "filename").read_text()
            if not re.fullmatch(r"[a-zA-Z0-9_-][a-zA-Z0-9_.-]*\.conf", name):
                raise ValueError(t("Invalid backup filename", "備份檔名無效"))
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
    save_mode("deny")


def allow():
    audit("allow")
    c = read_config()
    drop = root / c["SSHD_DROPIN"][1:]
    current = drop.read_bytes()
    original = backup.read_bytes() if backup.exists() else current
    candidate = changed(original, c)
    if current not in (original, candidate):
        raise ValueError(t("Administrator configuration differs from backup", "管理者設定與備份不符"))
    if not backup.exists():
        state.mkdir(mode=0o700, parents=True, exist_ok=True)
        write(state / "filename", drop.name.encode(), 0o600)
        write(backup, original, 0o600)
    elif (state / "filename").read_text() != drop.name:
        raise ValueError(t("Administrator configuration path changed", "管理者設定路徑已變更"))
    run("sshd", "-t", "-f", main)
    mode = drop.stat().st_mode & 0o777
    write(drop, candidate, mode)
    try:
        reload_ssh(c)
    except errors:
        write(drop, original, mode)
        raise
    for tag, existing in rules().items():
        rule = expected_rule(c, tag)
        if not existing:
            run("nft", "insert", "rule", *chain, rule, f'comment "{tag}"')
        elif not matches_rule(existing, c, tag):
            raise ValueError(t(f"Duplicate or mismatched {tag} rule", f"{tag} 規則重複或內容不符"))
    save_mode("allow")


def status():
    c = read_config()
    iface = c["CORP_IF"]
    unknown = t("unknown", "未知")
    ssh = unknown
    modes = dict.fromkeys(filters, unknown)
    try:
        for tag, existing in rules().items():
            if not existing:
                modes[tag] = "deny"
            elif matches_rule(existing, c, tag):
                modes[tag] = "allow"
    except errors:
        print(t("Cannot check firewall rules", "無法確認防火牆規則"), file=sys.stderr)
    try:
        data = (root / c["SSHD_DROPIN"][1:]).read_bytes()
        original = backup.read_bytes() if backup.exists() else data
        candidate = changed(original, c)
        if data == original:
            ssh = "deny"
        elif data == candidate:
            ssh = "allow"
    except errors:
        print(t("Cannot check administrator access", "無法確認管理者登入條件"), file=sys.stderr)
    print(f"nft {modes['corp-ssh']}\nicmp {modes['corp-ping']}\nsshd {ssh}")
    inconsistent = ssh == unknown or any(value != ssh for value in modes.values())
    if inconsistent:
        print(t("Inconsistent settings. Run lab-corp-ssh deny", "不一致，請執行 lab-corp-ssh deny"))
    print(t(f"Established SSH connections on local addresses of {iface}",
            f"{iface} 本機位址上已建立的 SSH 連線"))
    addresses = json.loads(run("ip", "-j", "address", "show", "dev", iface))
    local = {a["local"] for dev in addresses for a in dev["addr_info"]}
    for line in run("ss", "-Hnt", "state", "established", "sport", "=", ":22").splitlines():
        address = line.split()[-2].rsplit(":", 1)[0].strip("[]").split("%")[0]
        if address.removeprefix("::ffff:") in local:
            print(line)
    return int(inconsistent)


def apply_mode(action):
    if action == "deny":
        return deny()
    try:
        allow()
    except BaseException:
        print(t("Allow failed. Attempting to deny corporate access", "開放失敗，嘗試關閉公司端 SSH"), file=sys.stderr)
        try:
            deny()
        except errors as failure:
            detail = failure.cmd[0] if isinstance(failure, subprocess.CalledProcessError) else failure
            print(t(f"Automatic deny incomplete. Check status and run deny ({detail})",
                    f"自動關閉未完成，請檢查狀態並執行 deny（{detail}）"), file=sys.stderr)
        raise


def restore():
    action = "deny"
    result = "failed"
    try:
        try:
            if mode_file.read_bytes() in (b"allow", b"allow\n"):
                action = "allow"
        except OSError:
            pass
        apply_mode(action)
        result = "ok"
    finally:
        run("logger", "-t", "lab-corp-ssh", "-p", "authpriv.notice",
            f"restore state={action} result={result}")


def dispatch(args):
    scan_lang(args)
    if not args or args[0] not in ("allow", "deny", "restore", "status", "install"):
        raise ValueError(usage())
    action = args.pop(0)
    if action == "install" and "--dry-run" in args:
        return install(args)
    if action != "install" and args:
        raise ValueError(usage())
    with (root / "run/lab-corp-ssh.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if action == "install":
            return install(args)
        if action == "status":
            return status()
        if action == "restore":
            return restore()
        return apply_mode(action)


try:
    sys.exit(dispatch(sys.argv[2:]))
except subprocess.CalledProcessError as error:
    sys.exit(t(f"Error: {error.cmd[0]} failed (exit code {error.returncode})",
               f"錯誤：{error.cmd[0]} 執行失敗（結束碼 {error.returncode}）"))
except errors as error:
    sys.exit(t(f"Error: {error}", f"錯誤：{error}"))
PY
