import glob
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile


def load(path, old, new):
    if path.is_symlink():
        raise ValueError("狀態檔不可為符號連結")
    if not path.exists():
        return None
    if path.stat().st_mode & 0o777 != 0o600:
        raise ValueError("狀態檔權限必須是 600")
    state = json.loads(path.read_text())
    if (state["old"], state["new"]) != (old, new):
        raise ValueError("狀態檔名稱不符")
    if state["dhcp"] not in ("pending", "running", "done") or not isinstance(state["pending"], list):
        raise ValueError("改名進度格式錯誤")
    if not re.fullmatch(r"[0-9a-f]{64}", state["profile"]):
        raise ValueError("ssh -G 摘要格式錯誤")
    ipaddress.IPv4Address(state["ip"])
    if not re.fullmatch(r"[0-9a-f]{2}(:[0-9a-f]{2}){5}", state["mac"]):
        raise ValueError("狀態檔 MAC 不符")
    return state


def save(path, state, create=False):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as f:
        try:
            json.dump(state, f)
            f.flush()
            os.fsync(f.fileno())
            if create:
                os.link(f.name, path)
            else:
                os.replace(f.name, path)
        finally:
            Path(f.name).unlink(missing_ok=True)


def preview_config(conf, preview, directory):
    base = Path.home() / ".ssh"
    site = Path(conf).resolve()
    copies = {}

    def copy(path, include_base):
        path = path.resolve()
        key = (path, include_base)
        if key in copies:
            return copies[key]
        dest = Path(directory) / str(len(copies))
        copies[key] = dest
        text = preview if path == site else path.read_text()

        def include(match):
            files = []
            for pattern in shlex.split(match[1], comments=True):
                for name in sorted(glob.glob(str(include_base / Path(pattern).expanduser()))):
                    files.append('"' + str(copy(Path(name), include_base)) + '"')
            return "Include " + " ".join(files) if files else ""

        dest.write_text(re.sub(r"(?im)^[ \t]*Include(?:[ \t]*=[ \t]*|[ \t]+)(.*)$", include, text))
        return dest

    main = base / "config"
    combined = copy(main if main.exists() else site, base)
    system = Path(os.environ.get("SSH_SYSTEM_CONFIG", "/etc/ssh/ssh_config"))
    if system.exists():
        with combined.open("a") as f:
            f.write(f'\nHost *\n    Include "{copy(system, system.parent)}"\n')
    return combined


def check_identity(conf, config, cmd, dest, current, proposed):
    def identity(output):
        return re.findall(r"^(?:user|identityfile|hostkeyalias) .+$", output, re.M)

    target = cmd[-1]
    selector = re.compile(r"^(?:\s*Host\s+[^#\n]*|\s*Match\s+[^#\n]*?\boriginalhost\s+\S+)", re.I | re.M)
    literal = re.compile(r"""(?<![^\s,"'!])""" + re.escape(target) + r"""(?=$|[\s,"'])""")
    preview = selector.sub(lambda m: literal.sub(dest, m[0]), config)
    if preview != config:
        with tempfile.TemporaryDirectory() as directory:
            main = preview_config(conf, preview, directory)
            proposed = subprocess.check_output([*cmd[:-1], "-F", main, dest], text=True)
    if identity(current) != identity(proposed):
        raise ValueError(f"ssh -G {dest} 帳號、金鑰或 HostKeyAlias 不同")


def profile(conf, prefix, domain, name, new):
    users = {""}
    config = Path(conf).read_text()
    for line in config.splitlines():
        line = line.partition("#")[0]
        if re.match(r"(?i)^\s*match\s", line):
            for value in re.findall(r"(?i)\buser\s+(\S+)", line):
                for u in value.strip("\"'").split(","):
                    if re.fullmatch(r"!?[\w.-]+", u):
                        users.add(u.lstrip("!"))
    rows = []
    for user in sorted(users):
        for target in (name, prefix + "." + name):
            cmd = ["ssh", "-G"] + (["-l", user] if user else []) + [target]
            out = subprocess.check_output(cmd, text=True)
            fields = []
            for line in out.splitlines():
                key, _, value = line.partition(" ")
                if key in ("hostname", "hostkeyalias") and not re.fullmatch(r"(?:\d+\.){3}\d+", value):
                    if value == name or value.endswith("." + name):
                        value = value[:-len(name)] + new
                    elif value == name + "." + domain:
                        value = new + "." + domain
                if key in ("hostname", "user", "identityfile", "hostkeyalias"):
                    fields.append((key, value))
            if name != new:
                dest = target[:-len(name)] + new
                proposed = subprocess.check_output([*cmd[:-1], dest], text=True)
                for hostname in re.findall(r"^hostname (.+)$", proposed, re.M):
                    if hostname != dest and ("hostname", hostname) not in fields:
                        raise ValueError(f"ssh -G {dest} 已指向 {hostname}")
                check_identity(conf, config, cmd, dest, out, proposed)
            if not any(k == "user" for k, _ in fields):
                raise ValueError("ssh -G 缺少 user")
            rows.append((user, fields))
    return hashlib.sha256(json.dumps(rows).encode()).hexdigest()


def initial(old, new, mac, ip, hostid, conf, prefix, domain):
    return dict(old=old, new=new, mac=mac, ip=ip, hostid=hostid,
                profile=profile(conf, prefix, domain, old, new),
                dhcp="pending", pending=["dhcp", "dns", "ssh"] + (["zabbix-setup"] if hostid else []))


def dns_query(server, *args):
    if not server:
        raise ValueError("未設定 DNS_SERVER")

    out = subprocess.check_output(["dig", "+noall", "+comments", "+answer", "+time=2", "+tries=1", "@" + server, *args], text=True, timeout=10)
    status = re.search(r"status: (\w+)", out)
    if not status or status[1] not in ("NOERROR", "NXDOMAIN"):
        raise ValueError(f"DNS 查詢 {args} 回覆 {status[1] if status else '缺少狀態碼'}")
    return [line.split()[-1] for line in out.splitlines() if line.strip() and not line.startswith(";")]


def dns_preflight(server, new, domain, prefix, address):
    for name in (new + "." + domain, prefix + "." + new):
        if any(ip != address for ip in dns_query(server, name, "A")):
            raise ValueError(f"NAS DNS {name} 已指向其他 IP")


def network(action, filename, old, new, hostid, conf, prefix, domain, current="", mac="", ip=""):
    path = Path(filename)
    state = load(path, old, new)
    if action == "preflight":
        if state and "dns" not in state["pending"] and profile(conf, prefix, domain, new, new) == state["profile"]:
            return
        current_profile = profile(conf, prefix, domain, old, new)
        if state and current_profile != state["profile"]:
            raise ValueError("ssh -G 與狀態檔不同")
        return
    if state is None:
        if current != old or hostid:
            raise ValueError("缺少改名狀態檔，無法續跑")
        if action == "init":
            candidate = initial(old, new, mac, ip, "", conf, prefix, domain)
            save(path, candidate, create=True)
        return
    if state["hostid"] != hostid:
        raise ValueError("狀態檔 hostid 不符")
    if action in ("read", "init"):
        if current:
            if (mac, ip) != (state["mac"], state["ip"]):
                raise ValueError("DHCP MAC/IP 與狀態檔不符")
        elif state["dhcp"] != "running":
            raise ValueError("找不到 DHCP 保留")
        if state.get("status") == "done":
            if current != new:
                raise ValueError("已完成的 DHCP 改名與現況不符")
            print("done")
        else:
            print(state["mac"], state["ip"])
        return
    previous = dict(state, pending=state["pending"].copy())
    if action == "running":
        state["dhcp"] = "running"
    elif action == "ssh":
        if profile(conf, prefix, domain, new, new) != state["profile"]:
            raise ValueError("ssh -G 目的地、帳號、金鑰或 HostKeyAlias 不同")
        if not hostid:
            state["status"] = "done"
    elif action == "dhcp":
        state["dhcp"] = "done"
    if action in state["pending"]:
        state["pending"].remove(action)
    if state != previous:
        save(path, state)


if __name__ == "__main__":
    try:
        if sys.argv[1] == "dns-preflight":
            dns_preflight(*sys.argv[2:])
        else:
            network(*sys.argv[1:])
    except Exception as exc:
        sys.exit(str(exc))
