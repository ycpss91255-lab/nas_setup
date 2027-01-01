#!/usr/bin/env bash
set -euo pipefail
exec python3 -B -u - "$0" "$@" 3<&0 <<'PYTHON'
import argparse
import configparser
import fnmatch
import hashlib
import io
import ipaddress
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time

here = Path(sys.argv.pop(1)).resolve().parent
parser = argparse.ArgumentParser(prog="rename-host.sh")
parser.add_argument("mode", choices=["here", "check"])
parser.add_argument("old")
parser.add_argument("new")
parser.add_argument("--config", type=Path, default=here.parent.parent / "conf/rename-host.conf")
parser.add_argument("--repo", action="append", type=Path, default=[])
parser.add_argument("--dry-run", action="store_true")
parser.add_argument("--yes", action="store_true")
parser.add_argument("--user")
args = parser.parse_args()
old, new = args.old, args.new
if {old, new} & {"super", "-"}:
    parser.error("名稱不可使用 access 保留字 super 或 -")
if not all(re.fullmatch("[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?", n) for n in (old, new)):
    parser.error("名稱不合法")
if old == new:
    parser.error("新舊名稱相同")
if args.user is not None and (not args.user or args.user.startswith("-") or re.search(r"\s", args.user)):
    parser.error("--user 帳號名稱不合法")
sys.path.insert(0, str(here.parent / "network"))
import rename_state

checking = args.mode == "check"
token = re.compile(r"(?<![A-Za-z0-9_-])" + old + r"(?![A-Za-z0-9_-])")
errors = []


def config(path):
    values = {}
    for line in Path(path).read_text().splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        key, sep, value = line.rstrip().partition("=")
        if not sep or not re.fullmatch("[A-Z][A-Z0-9_]*", key):
            raise ValueError(f"{path} 格式錯誤 {line}")
        values[key] = os.path.expanduser(value)
    return values


def run(cmd, data=None, timeout=90, interactive=False):
    result = subprocess.run(cmd, input=data, stdin=3 if interactive else None,
                            stdout=None if interactive else subprocess.PIPE,
                            stderr=subprocess.STDOUT if interactive else subprocess.PIPE,
                            timeout=timeout)
    if result.returncode:
        detail = ((result.stdout or b"") + (result.stderr or b"")).decode(errors="replace")
        raise RuntimeError(f"{cmd[0]} 失敗 {result.returncode} {detail}")
    return (result.stdout or b"").decode(errors="surrogateescape")


def ssh(target, command, data=None, opts=(), **kwargs):
    return run(["ssh", *opts, "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                "-o", "UpdateHostKeys=no", "-o", "ConnectTimeout=10", target, command], data, **kwargs)


def nas(command, data=None, **kwargs):
    return ssh(c["NAS_SSH"], command, data, **kwargs)


def report(label, stale):
    if stale:
        errors.append(label)
        print("舊名仍在:" + str(label) + "（或缺少正確的新名設定）")
    else:
        print("OK", label)


def inspect_item(label, test):
    try:
        report(label, test())
    except Exception as exc:
        errors.append(label)
        print(f"無法檢查:{label} {exc}")


def read_nas(path):
    return nas("cat " + shlex.quote(path))


def overwrite(path, before, after):
    if before == after:
        return
    f = shlex.quote(path)
    nas(f"""set -e
t=$(mktemp)
backup=$(mktemp)
trap 'rm -f "$t" "$backup"' EXIT
cat > "$t"
[ "$(wc -c < "$t")" -eq {len(after.encode())} ]
cat {f} > "$backup"
[ "$(sha256sum < "$backup" | cut -d' ' -f1)" = {hashlib.sha256(before.encode()).hexdigest()} ]
cmp "$backup" {f}
restore() {{
    trap - EXIT HUP INT TERM
    rm -f "$t"
    if cat "$backup" > {f} && cmp "$backup" {f}; then
        rm -f "$backup"
    else
        echo "還原失敗，備份 $backup" >&2
    fi
    exit 1
}}
trap restore EXIT HUP INT TERM
cat "$t" > {f}
cmp "$t" {f}
trap - EXIT HUP INT TERM
rm -f "$t" "$backup" """, after.encode())


def access(text, verify, matches=None, peers=()):
    before, after = set(), set()
    lines = []
    for number, line in enumerate(text.splitlines(True), 1):
        match = re.match(r"(\s*\S+\s+\S+\s+)(\S+)", line)
        if match and not line.lstrip().startswith("#") and match[2] not in ("super", "-"):
            pattern = match[2]
            for hit in token.finditer(pattern):
                prefix = pattern[:hit.start()]
                if (prefix.rfind("[") > prefix.rfind("]") or prefix.endswith(("\\", "{", "(?P<", "(?P="))
                        or pattern[hit.end():].startswith(("{", "*", "+", "?"))):
                    raise ValueError(f"access 第 {number} 行的舊名位於正規式語法中")
            updated = token.sub(new, pattern)
            if updated in ("super", "-"):
                raise ValueError(f"access 第 {number} 行變成保留字")
            for peer in peers:
                if bool(re.fullmatch(pattern, peer)) != bool(re.fullmatch(updated, peer)):
                    raise ValueError(f"access 第 {number} 行會改變 {peer} 的權限")
            if re.fullmatch(pattern, old):
                before.add(number)
            if re.fullmatch(updated, new):
                after.add(number)
            line = match[1] + updated + line[match.end():]
        lines.append(line)
    result = "".join(lines)
    if matches is not None:
        matches.extend(sorted(after))
    if verify and before != after:
        raise ValueError(f"access 權限不同 {sorted(before)} -> {sorted(after)}")
    return result


def access_fields(text, matches, label):
    rows = [line.split() for line in text.splitlines()]
    if not any(len(row) == 3 and not row[0].startswith("#") and row[2] == "super" for row in rows):
        raise ValueError("access 缺少 super 規則")
    explicit = [row for row in rows if len(row) >= 3 and row[0] == label and row[2] != "super"]
    if label and len(explicit) != 1:
        raise ValueError(f"access 找不到唯一的非 super 規則 {label}")
    if state and state.get("explicit_access", explicit) != explicit:
        raise ValueError("nodes.yml labels.access 或對應的 access 規則與狀態檔不同")
    return explicit, [rows[n - 1][:2] + rows[n - 1][3:] for n in matches]


def node_items(text):
    masked = re.sub(r"(?m)(?:^|[ \t])#.*$", lambda m: " " * len(m[0]), text)
    indent = start = None
    for dash in re.finditer(r"(?m)^([ \t]*)-(?=\s|$)", masked):
        if indent is None or len(dash[1]) <= indent:
            if start is not None:
                yield start, masked[start:dash.start()]
            indent, start = len(dash[1]), dash.start()
    if start is not None:
        yield start, masked[start:]


def nodes(text, address, expected):
    peers = set()
    edits = []
    found = False
    for offset, item in node_items(text):
        targets = list(re.finditer(r"""\btargets:\s*(?:(\[)\s*|-\s+)['"]?([^'",\]\s]+)['"]?""", item))
        if len(targets) != 1:
            raise ValueError("nodes.yml 每筆須有一個 target")
        target = targets[0]
        tail = item[target.end():].lstrip()
        if (target[1] and not re.match(r",?\s*\]", tail)) or (not target[1] and tail.startswith("-")):
            raise ValueError("nodes.yml 每筆須有一個 target")
        host = re.search(r"""\bhost:\s*['"]?([A-Za-z0-9_.-]+)""", item)
        name = host[1] if host else None
        addr = target[2].rpartition(":")[0] or target[2]
        if name not in (old, new):
            if addr in aliases() or addr in aliases().values() or addr == address:
                raise ValueError("nodes.yml 其他項目共用改名目標")
            if name:
                peers.add(name)
            continue
        if found or (expected and name != expected) or addr not in (name, name + "." + c["DOMAIN"], address):
            raise ValueError("nodes.yml 主機重複或 target 與 labels.host 不符")
        found = True
        exporter = address if addr == address else new + addr[len(name):]
        label = re.search(r"""\baccess:\s*['"]?([A-Za-z0-9_.-]+)""", item)
        if name == old:
            edits.append(offset + host.start(1))
            if addr != address:
                edits.append(offset + target.start(2))
    if not found:
        raise ValueError("nodes.yml 缺少改名主機")
    for start in sorted(edits, reverse=True):
        text = text[:start] + new + text[start + len(old):]
    return text, peers, label[1] if label else None, exporter


def zabbix(expected_hostid=None, peers=(), exporter_host=None, expected_exporter=None):
    option = "--check" if expected_hostid is None else f"--expected-hostid {expected_hostid}"
    if exporter_host:
        option += " --exporter-host " + shlex.quote(exporter_host)
    if peers:
        option += " --require-host " + shlex.join(sorted(peers))
    path = shlex.quote(c["ZBX_DIR"].rstrip("/") + "/.rename.XXXXXX")
    secrets = shlex.quote(c["SECRETS_DIR"] + ":/run/zabbix/secrets:ro")
    command = f"""set -e
p=$(mktemp {path})
trap 'rm -f "$p"' EXIT
cat > "$p"
image=$({docker} inspect -f '{{{{.Image}}}}' zabbix-setup)
net=$({docker} inspect -f '{{{{.HostConfig.NetworkMode}}}}' zabbix-setup)
{docker} run --rm --network "$net" -v {secrets} -v "$p:/zabbix-rename-host.py:ro" "$image" python /zabbix-rename-host.py {old} {new} {option}"""
    out = nas(command, (here.parent / "monitor/zabbix/zabbix-rename-host.py").read_bytes())
    print(out.strip())
    found = re.search(r"^host=(\S+) hostid=(\d+)$", out, re.M)
    if not found or found[1] not in (old, new):
        raise ValueError("Zabbix 查不到 hostid")
    if expected_exporter and "{$NODE_EXPORTER_HOST}=" + expected_exporter not in out.splitlines():
        raise ValueError("Zabbix {$NODE_EXPORTER_HOST} 應為 " + expected_exporter)
    return found[1], found[2]


def verify_mounts():
    mounts = json.loads(nas(f"{docker} inspect -f '{{{{json .Mounts}}}}' zabbix-setup"))
    for key, name in (("NODES_FILE", "nodes.yml"), ("ACCESS_FILE", "access")):
        sources = [m["Source"] for m in mounts if m["Type"] == "bind"
                   and m["Destination"] == "/run/zabbix/" + name]
        if sources != [c[key]]:
            raise ValueError(f"zabbix-setup 的 {name} 掛載來源與 {key} 不符")


def setup_ok(out):
    return "setup done:" in out and "error:" not in out and "host created:" not in out


def wait_setup():
    limit = int(c.get("ZBX_WAIT", "120"))
    command = f"""set -e
i=0
while :; do
    state=$({docker} inspect -f '{{{{.State.Running}}}}' zabbix-setup)
    [ "$state" != false ] || break
    [ "$state" = true ] || exit 1
    [ "$i" -lt {limit} ] || {{ echo 'zabbix-setup 等待逾時' >&2; exit 1; }}
    sleep 1
    i=$((i+1))
done"""
    nas(command, timeout=limit + 90)


def start_setup():
    out = nas(f"{docker} start -a zabbix-setup 2>&1", timeout=900)
    print(out)
    if not setup_ok(out):
        raise RuntimeError("zabbix-setup 驗證失敗")


scan = r"""
import os, re, stat, sys
pattern = re.compile(rb"(?<![A-Za-z0-9_-])" + sys.argv[1].encode() + rb"(?![A-Za-z0-9_-])")
bad = False

def unreadable(exc):
    if sys.argv[2] == "here" or not isinstance(exc, PermissionError):
        raise exc
    print("略過無權讀取", exc.filename)

for directory, dirs, files in os.walk(os.environ.get("RENAME_ROOT", "") + "/etc", onerror=unreadable):
    for name in files:
        path = os.path.join(directory, name)
        try:
            if ".bak" in name or not stat.S_ISREG(os.lstat(path).st_mode):
                continue
            with open(path, "rb") as f:
                if any(pattern.search(line) for line in f):
                    print("舊名仍在:" + path)
                    bad = True
        except PermissionError as exc:
            unreadable(exc)
sys.exit(int(bad))
"""

wrapper = r"""
set -euo pipefail
old=$1
new=$2
etc=${RENAME_ROOT:-}/etc
current=$(hostname -s)
case "$current" in "$old"|"$new") ;; *) exit 1 ;; esac
bak="$etc/hosts.bak-$(date +%Y%m%d)"
[ ! -e "$bak" ] || bak=""
change=yes
if [ "$current" = "$new" ] && bash hostname.sh check --name "$new"; then
    change=no
fi
python3 - "$etc/hosts" "$old" "$new" "$change" <<'HOSTS'
from pathlib import Path
import json, re, subprocess, sys

path = Path(sys.argv[1])
old, new = (arg.encode() for arg in sys.argv[2:4])
row = re.compile(rb"^127\.0\.1\.1[ \t]+(.*)$", re.M)
aliases = []
saved = json.loads(Path("aliases.json").read_text())
for line in [s.encode(errors="surrogateescape") for s in saved] + row.findall(path.read_bytes()):
    for name in line.partition(b"#")[0].split():
        if name.startswith(old + b"."):
            name = new + name[len(old):]
        if name not in (old, new) and name not in aliases:
            aliases.append(name)
try:
    if sys.argv[4] == "yes":
        subprocess.run(["bash", "hostname.sh", "here", "--name", new], check=True)
finally:
    if aliases:
        data = path.read_bytes()
        entry = b" ".join([b"127.0.1.1", new, *aliases])
        if row.findall(data) == [new]:
            path.write_bytes(row.sub(lambda m: entry, data))
HOSTS
if [[ "$(dpkg-query -W -f='${Status}' avahi-daemon 2>/dev/null || true)" != *" ok installed" ]]; then
    echo "略過 mDNS（未安裝）"
elif [ "$current" != "$new" ] || ! bash mdns.sh check; then
    bash mdns.sh here
fi
for file in "$etc"/rancher/k3s/config.yaml.d/*.yaml; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    if grep -Eq "ci-cluster/host=$old([^[:alnum:]_-]|$)" "$file"; then
        sed -Ei "s#(ci-cluster/host=)$old([^[:alnum:]_-]|$)#\1$new\2#g" "$file"
    fi
done
for file in "$etc"/ssh/ssh_host_*_key.pub; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    if grep -Eq "@$old([^[:alnum:]_-]|$)" "$file"; then
        sed -Ei "s/^([^ ]+ +[^ ]+ +.*@)$old([^[:alnum:]_-]|$)/\1$new\2/" "$file"
    fi
done
if systemctl is-active --quiet rsyslog; then
    started=$(systemctl show rsyslog -p ActiveEnterTimestamp --value)
    if [ "$current" != "$new" ] || [ -z "$started" ] || [ "$(date -d "$started" +%s)" -le "$(stat -c %Y "$etc/hostname")" ]; then
        systemctl restart rsyslog
    fi
fi
python3 - "$old" here <<'SCAN'
""" + scan + """
SCAN
[ -z "$bak" ] || rm -f "$bak"
"""


def connect(names, address=None):
    deadline = time.monotonic() + 45
    for name in dict.fromkeys(names):
        for target in (c["SSH_PREFIX"] + "." + name, name):
            aliases = [None, c["HOSTS_PREFIX"] + "." + old, c["SSH_PREFIX"] + "." + old,
                       old, old + "." + c["DOMAIN"]]
            for alias in aliases:
                options = ["-o", "HostKeyAlias=" + alias] if alias else []
                if args.user:
                    options.extend(["-l", args.user])
                if time.monotonic() > deadline:
                    raise RuntimeError("SSH 連線逾時")
                if address:
                    options.extend(["-o", "HostName=" + address])
                try:
                    actual = ssh(target, "hostname -s", opts=options).strip()
                except RuntimeError:
                    continue
                if actual not in (old, new):
                    raise ValueError(f"{target} 主機名稱不符 {actual}")
                return target, options
    raise RuntimeError(f"SSH 連不上 {old} 或 {new}")


def module(connection, script, params):
    target, opts = connection
    ssh(target, "bash -s -- " + params, (here / script).read_bytes(), opts)


def change_machine(address):
    target, opts = connect([new, old], address)
    progress = rename_state.load(state_path, old, new)
    if "hosts_aliases" not in progress:
        hosts = ssh(target, 'cat "${RENAME_ROOT:-}/etc/hosts"', opts=opts)
        progress["hosts_aliases"] = re.findall(r"^127\.0\.1\.1[ \t]+([^#\n]*)", hosts, re.M)
        rename_state.save(state_path, progress)
    directory = ssh(target, "umask 077; mktemp -d /tmp/rename-host.XXXXXX", opts=opts).strip()
    if not re.fullmatch(r"/tmp/rename-host\.[a-zA-Z0-9]+", directory):
        raise ValueError("遠端暫存目錄格式錯誤")
    try:
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode="w") as tar:
            for script in ("hostname.sh", "mdns.sh"):
                tar.add(here / script, arcname=script)
            for name, content in (("root.sh", wrapper), ("aliases.json", json.dumps(progress["hosts_aliases"]))):
                info = tarfile.TarInfo(name)
                info.size = len(content.encode())
                tar.addfile(info, io.BytesIO(content.encode()))
        ssh(target, f"tar -xf - -C {directory}", data.getvalue(), opts)
        ssh(target, f"cd {directory} && sudo bash root.sh {old} {new}",
            opts=["-t", *opts], interactive=True, timeout=None)
    finally:
        ssh(target, "rm -rf " + directory, opts=opts)
    return target, opts


def aliases():
    names = {old: new, old + "." + c["DOMAIN"]: new + "." + c["DOMAIN"]}
    for key in ("HOSTS_PREFIX", "SSH_PREFIX"):
        names[c[key] + "." + old] = c[key] + "." + new

    return names


host_field = re.compile(r"^([ \t]*(?:@\S+[ \t]+)?)([^#\s]\S*)", re.M)


def key_names(text, saved=()):
    names = aliases()
    ports = set(saved)
    for match in host_field.finditer(text):
        ports.update(match[2].split(","))
    reverse = {v: k for k, v in names.items()}
    for field in ports:
        match = re.fullmatch(r"\[([^]]+)\](:[0-9]+)", field)
        if match:
            source = reverse.get(match[1], match[1])
            if source in names:
                names[f"[{source}]{match[2]}"] = f"[{names[source]}]{match[2]}"
    return names


def matches_extra(connection, address, baseline, extra, port):
    if not baseline or not connection or not address or any(marker for marker, _, _ in extra):
        return False
    alias = "rename-host-baseline"
    with tempfile.NamedTemporaryFile(mode="w") as keys:
        for marker, kind, key in baseline:
            prefix = marker + " " if marker else ""
            keys.write(f"{prefix}{alias} {kind} {key}\n")
        keys.flush()
        opts = ["-o", "UserKnownHostsFile=" + keys.name, "-o", "GlobalKnownHostsFile=/dev/null",
                "-o", "HostKeyAlias=" + alias, "-o", "HostName=" + address,
                "-o", "ControlPath=none", "-o", "KnownHostsCommand=none", "-o", "VerifyHostKeyDNS=no"]
        if port:
            opts.extend(["-p", port])
        if args.user:
            opts.extend(["-l", args.user])
        try:
            public = ssh(connection[0], 'cat "${RENAME_ROOT:-}/etc/ssh"/ssh_host_*_key.pub', opts=opts)
        except (RuntimeError, subprocess.TimeoutExpired):
            return False
    host_keys = {tuple(fields[:2]) for line in public.splitlines()
                 if len(fields := line.split()) >= 2}
    return all((kind, key) in host_keys for _, kind, key in extra)


def verify_keys(connection, address, saved=None, final=False):
    def lookup(path, name, moving=False):
        result = subprocess.run(["ssh-keygen", "-F", name, "-f", str(path)], capture_output=True, text=True)
        if result.returncode not in (0, 1) or result.stderr:
            raise ValueError(f"無法檢查 {path} {result.stderr}")
        keys = set()
        for line in result.stdout.splitlines():
            fields = line.split()
            if not fields or fields[0].startswith("#"):
                continue
            marker = fields.pop(0) if fields[0].startswith("@") else ""
            if moving and name not in fields[0].split(","):
                continue
            keys.add((marker, fields[1], fields[2]))
        return keys

    if saved is None:
        saved = (state or {}).get("keys")
    trusted = {}
    for filename in ("known_hosts", "known_hosts.old"):
        path = Path.home() / ".ssh" / filename
        trusted[filename] = {}
        prior = saved[filename] if saved is not None else {}
        text = path.read_text(errors="surrogateescape") if path.exists() else ""
        for source, dest in key_names(text, prior).items():
            before = lookup(path, source, moving=True) if path.exists() else set()
            after = lookup(path, dest) if path.exists() else set()
            if checking and saved is None:
                if before:
                    raise ValueError(f"{filename} 仍有 {source}")
                baseline = lookup(path, dest, moving=True) if after else set()
            else:
                baseline = {tuple(k) for k in prior.get(source, ())} if saved is not None else before
            extra = after - baseline
            match = re.fullmatch(r"\[[^]]+\]:([0-9]+)", dest)
            port = match[1] if match else None
            if (before - baseline or baseline - (before | after)
                    or ((checking or final) and baseline - after)
                    or (extra and not matches_extra(connection, address, baseline, extra, port))):
                raise ValueError(f"{filename} 的 {dest} 或別名金鑰不同")
            trusted[filename][source] = sorted(after if checking and saved is None else baseline)
    if checking and saved is None and not any(trusted["known_hosts"].values()):
        raise ValueError("known_hosts 找不到新名金鑰")
    return trusted


def known(text):
    names = key_names(text)

    def field(match):
        if match[2].startswith("|"):
            print("雜湊 known_hosts 項目保留")
        return match[1] + ",".join(names.get(k, k) for k in match[2].split(","))

    return host_field.sub(field, text)


def edit(path, transform, history=False, moved=False):
    raw = path.read_bytes()
    text = raw.decode(errors="surrogateescape")
    updated = transform(text).encode(errors="surrogateescape") if b"\0" not in raw else raw
    if history:
        if raw != updated or moved or token.search(str(path)):
            print("歷史(不改)", path)
    elif checking:
        report(path, raw != updated or moved)
    elif raw != updated:
        print("更新", path)
        if not args.dry_run:
            target = path.resolve(strict=True)
            attrs = target.stat()
            with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as tmp:
                try:
                    tmp.write(updated)
                    tmp.flush()
                    os.fchown(tmp.fileno(), attrs.st_uid, attrs.st_gid)
                    os.fchmod(tmp.fileno(), attrs.st_mode)
                    os.fsync(tmp.fileno())
                    os.replace(tmp.name, target)
                finally:
                    Path(tmp.name).unlink(missing_ok=True)


def reject_links(directory):
    for part in (directory, *directory.parents):
        if part.is_symlink():
            raise ValueError(f"路徑含符號連結 {part}")


def repo_files(root, preflight=False):
    reject_links(root)
    git = ["git", "-C", str(root)]
    if Path(run(git + ["rev-parse", "--show-toplevel"]).strip()).resolve() != root.resolve():
        raise ValueError(f"{root} 不是 Git 工作目錄根目錄")
    excludes = c.get("REPO_EXCLUDE", "").split()
    destinations = set()
    directories = set()
    for name in run(git + ["ls-files", "-z"]).split("\0"):
        if not name:
            continue
        path = root / name
        reject_links(path.parent)
        excluded = any(fnmatch.fnmatchcase(name, pattern) for pattern in excludes)
        dest = Path(*(new if part == old else part for part in Path(name).parts))
        if path.name.startswith(old + "."):
            if token.search(path.name[len(old) + 1:]) and not excluded and not (path.is_symlink() or path.is_dir()):
                raise ValueError(f"{name} 的副檔名含舊名，無法判斷怎麼改，請先手動改名")
            dest = dest.with_name(new + path.name[len(old):])
        moved = str(dest) != name
        if moved:
            reject_links((root / dest).parent)
        if path.is_symlink() or path.is_dir():
            print("略過連結或子模組", path)
            continue
        if moved and not excluded and not checking:
            target = root / dest
            if target in directories or destinations.intersection(target.parents):
                raise ValueError(f"git mv 目的地的檔案與目錄衝突 {target}")
            if target in destinations or target.exists() or target.is_symlink() or not target.resolve().is_relative_to(root.resolve()):
                raise ValueError(f"無法移到 {target}")
            destinations.add(target)
            directories.update(target.parents)
        if preflight:
            continue
        edit(path, lambda s: token.sub(new, s), excluded, moved)
        if moved and not excluded and not checking:
            print("git mv", name, dest)
            if not args.dry_run:
                target.parent.mkdir(parents=True, exist_ok=True)
                run(git + ["mv", "--", name, str(dest)])


def known_files(connection, address, saved=None):
    tasks = [("known_hosts", lambda: verify_keys(connection, address, saved))]
    for name in ("known_hosts", "known_hosts.old"):
        path = Path.home() / ".ssh" / name
        if path.exists():
            tasks.append((path, lambda p=path: edit(p, known)))
    run_tasks(tasks)


def local_files():
    tasks = []
    for root in args.repo:
        tasks.append((root, lambda r=root: repo_files(r)))
    for name in c.get("LOCAL_FILES", "").split():
        tasks.append((name, lambda p=Path(name): edit(p, lambda s: token.sub(new, s))))
    run_tasks(tasks)


def run_tasks(tasks):
    for label, task in tasks:
        try:
            task()
        except Exception as exc:
            if not checking:
                raise
            errors.append(label)
            print(f"無法檢查:{label} {exc}")


def reservations():
    conf = configparser.ConfigParser(interpolation=None)
    conf.read_string(read_nas(net.get("DHCP_CONF", "/etc/config/nm_dhcpd.conf")))
    for section in conf.values():
        if section.get("ifname") == net["DHCP_IF"] and "reserved_ip" in section:
            return [r for r in json.loads(section["reserved_ip"] or "[]")
                    if r.get("ifname", net["DHCP_IF"]) == net["DHCP_IF"]]
    raise ValueError("DHCP 找不到介面")


def stale(names):
    if old in names:
        return True
    if new not in names:
        raise ValueError("找不到新名 " + new)
    return False


def scan_machine(connection):
    target, opts = connection
    try:
        result = ssh(target, f"python3 - {old} check", scan.encode(), opts)
    except RuntimeError as exc:
        if "舊名仍在:" not in str(exc):
            raise
        print(exc)
        return True
    print(result.strip())
    return False


def check_dhcp(rows):
    found = [r for r in rows if r["Device_name"] == new]
    if len(found) != 1 or any(r["Device_name"] == old for r in rows):
        return None
    row = found[0]
    address = str(ipaddress.IPv4Address(row["IP_address"]))
    mac = row["MAC_address"].lower()
    if not mac or sum(r["IP_address"] == address or r["MAC_address"].lower() == mac for r in rows) != 1:
        return None
    if state and (mac, address) != (state["mac"], state["ip"]):
        return None
    return address


def records_in(text):
    return [line.partition("#")[0].split() for line in text.splitlines()]


def check_dns(address):
    def query(*args):
        return rename_state.dns_query(net.get("DNS_SERVER"), *args)

    records = records_in(read_nas(net["DNS_HOSTS"]))
    fqdn = new + "." + c["DOMAIN"]
    if any(token.search(name) for record in records for name in record[1:]):
        return True
    if not address or [r[0] for r in records if fqdn in r[1:]] != [address]:
        return True
    alias = c["HOSTS_PREFIX"] + "." + new
    if [r[0] for r in records if alias in r[1:]] != [address] or not any(
            fqdn in r[1:] and alias in r[1:] for r in records):
        return True

    def stale():
        ptr = {name.rstrip(".").lower() for name in query("-x", address)}
        return (query(fqdn, "A") != [address] or query(alias, "A") != [address]
                or fqdn.lower() not in ptr or (old + "." + c["DOMAIN"]).lower() in ptr
                or (c["HOSTS_PREFIX"] + "." + old).lower() in ptr
                or bool(query(old + "." + c["DOMAIN"], "A") or query(c["HOSTS_PREFIX"] + "." + old, "A")))

    deadline = time.monotonic() + dns_wait
    while stale():
        left = deadline - time.monotonic()
        if left <= 0:
            return True
        print(f"NAS DNS 快取尚未更新，最多再等 {int(left + 0.999)} 秒")
        time.sleep(min(10, left))
    return False


def check_local(key, path):
    text = path.read_text()
    if token.search(text):
        return True
    rows = records_in(text)
    if key == "HOSTS_LIST":
        found = [row for row in rows if row and row[0] == new]
        expected = (state or {}).get("listed", bool(found))
        return found != ([[new, c["SSH_PREFIX"] + "." + new]] if expected else [])
    if key == "SSH_CONF":
        profile = rename_state.profile(path, c["SSH_PREFIX"], c["DOMAIN"], new, new)
        if state and profile != state["profile"]:
            return True
        for row in rows:
            if not row or row[0].lower() != "host":
                continue
            for name in aliases().values():
                if any(fnmatch.fnmatchcase(name, p[1:]) for p in row[1:] if p.startswith("!")):
                    continue
                if any(fnmatch.fnmatchcase(name, p) for p in row[1:]):
                    return False
        return True
    return False


def check_nodes(address):
    nodes(read_nas(c["NODES_FILE"]), address, new)
    return False


def check_access(address):
    text = read_nas(c["ACCESS_FILE"])
    matches = []
    if not any(records_in(text)) or access(text, False, matches) != text:
        return True
    _, _, label, _ = nodes(read_nas(c["NODES_FILE"]), address, new)
    _, fields = access_fields(text, matches, label)
    if state and "access" in state:
        return matches != state["access"] or fields != state.get("access_fields", fields)
    return False


def check_zabbix():
    if state and "zabbix-setup" in state["pending"]:
        raise ValueError("zabbix-setup 尚未完成")
    host, hostid = zabbix()
    return host != new or state and state["hostid"] and hostid != state["hostid"]


def check_mdns(connection):
    if "ok installed" in ssh(connection[0], "dpkg-query -W -f='${Status}' avahi-daemon 2>/dev/null || true", opts=connection[1]):
        module(connection, "mdns.sh", "check")
    else:
        print("略過 mDNS（未安裝）")
    return False


def check():
    connection = None
    try:
        connection = connect([new, old])
    except Exception as exc:
        print("無法檢查:hostname /etc mDNS", exc)
        errors.append("SSH")
    else:
        inspect_item("hostname", lambda: stale([ssh(connection[0], "hostname -s", opts=connection[1]).strip()]))
        inspect_item("/etc/hosts", lambda: module(connection, "hostname.sh", "check --name " + new))
        inspect_item("mDNS", lambda: check_mdns(connection))
        inspect_item("/etc", lambda: scan_machine(connection))
    address = None
    try:
        address = check_dhcp(reservations())
        report("DHCP", not address)
    except Exception as exc:
        errors.append("DHCP")
        print("無法檢查:DHCP", exc)
    inspect_item("NAS DNS", lambda: check_dns(address))
    for key in ("SSH_CONF", "HOSTS_LIST"):
        if not net.get(key) and (key != "HOSTS_LIST" or (state or {}).get("listed")):
            print(f"無法檢查:未設定 {key}")
            errors.append(key)
        elif net.get(key):
            path = Path(net[key])
            inspect_item(path, lambda: check_local(key, path))
    inspect_item("Zabbix", check_zabbix)
    inspect_item(c["NODES_FILE"], lambda: check_nodes(address))
    inspect_item(c["ACCESS_FILE"], lambda: check_access(address))
    known_files(connection, address)
    count = len(errors)
    local_files()
    if len(errors) > count and (state or {}).get("status") == "done":
        print("改名完成後不會再修改文件，第一次執行就要給 --repo 並設定好 LOCAL_FILES；請手動修改上列檔案")
    return int(bool(errors))


def apply():
    if Path(c["ADD_HOST"]).read_bytes() != (here.parent / "network/add-host.sh").read_bytes():
        raise ValueError("ADD_HOST 與同一 repo 的 network/add-host.sh 版本不同")
    print(f"{old} -> {new} 依序更新 Zabbix 監控位址、DHCP、NAS DNS、SSH、主機清單、主機、監控、known_hosts 和文件")
    host, hostid = zabbix()
    if state and state["hostid"] and hostid != state["hostid"]:
        raise ValueError("Zabbix hostid 與狀態檔不符")
    records = reservations()
    rows = [row for row in records if row["Device_name"] in (old, new)]
    if not rows and state and state["dhcp"] == "running":
        current, mac, ip = old, state["mac"], state["ip"]
    elif (state and len(rows) == 2 and {r["Device_name"] for r in rows} == {old, new}
          and all((r["MAC_address"].lower(), r["IP_address"]) == (state["mac"], state["ip"]) for r in rows)):
        current, mac, ip = old, state["mac"], state["ip"]
    elif len(rows) == 1 and rows[0].get("MAC_address"):
        current = rows[0]["Device_name"]
        mac, ip = rows[0]["MAC_address"].lower(), rows[0]["IP_address"]
    else:
        raise ValueError(f"DHCP 找不到唯一的 {old} 或 {new} 保留")
    address = str(ipaddress.IPv4Address(ip))
    if (not state and current != old) or (host != old and not (state and state["hostid"])):
        raise ValueError(f"{new} 已存在，缺少改名狀態檔")
    if state and (mac, address) != (state["mac"], state["ip"]):
        raise ValueError("DHCP MAC/IP 與狀態檔不符")
    if superseded and (mac, hostid) != (superseded["mac"], superseded["hostid"]):
        raise ValueError("DHCP 或 Zabbix 身分與舊的完成紀錄不符")
    if any(r not in rows and (r["MAC_address"].lower() == mac or r["IP_address"] == ip) for r in records):
        raise ValueError("DHCP MAC/IP 已被其他名稱使用")
    rename_state.dns_preflight(net.get("DNS_SERVER"), new, c["DOMAIN"], c["HOSTS_PREFIX"], address)
    connection = connect([current, new, old], address)
    trusted = verify_keys(connection, address)
    module(connection, "mdns.sh", "check --name " + new)
    data = read_nas(c["NODES_FILE"])
    changed, peers, label, exporter = nodes(data, address, old if host == old else None)
    original = read_nas(c["ACCESS_FILE"])
    matches = []
    updated = access(original, host == old or access(original, False) != original, matches, peers)
    explicit, fields = access_fields(updated, matches, label)
    if state and "access" in state and (matches != state["access"] or fields != state.get("access_fields", fields)):
        raise ValueError("access 權限與狀態檔不同")
    if peers and zabbix(peers=peers) != (host, hostid):
        raise ValueError("Zabbix 主機已變動")
    verify_mounts()
    for root in args.repo:
        repo_files(root, preflight=True)
    if not args.dry_run and not args.yes:
        print("確定要改名嗎？[y/N] ", end="", flush=True)
        with open("/dev/tty") as tty:
            if tty.readline().strip().lower() != "y":
                raise ValueError("已取消")
    cmd = ["bash", c["ADD_HOST"], "rename", old, new, "--config", c["ADD_HOST_CONF"], "--yes"]
    pin_exporter = hostid and host == old
    if args.dry_run:
        if pin_exporter:
            print("先把 {$NODE_EXPORTER_HOST} 改成 " + address)
        with tempfile.TemporaryDirectory() as tmp:
            if superseded:
                conf = Path(tmp) / "add-host.conf"
                text = Path(c["ADD_HOST_CONF"]).read_text()
                conf.write_text(re.sub(r"^BACKUP_DIR=.*$", lambda m: "BACKUP_DIR=" + tmp, text, flags=re.M))
                cmd[cmd.index("--config") + 1] = str(conf)
            subprocess.run([*cmd, "--dry-run"], stdin=3, check=True,
                           env=dict(os.environ, RENAME_HOSTID=state["hostid"] if state else ""))
        print(f"hostname 和 /etc/hosts: {old} -> {new}")
        print(f"mDNS: 有安裝才更新 {old}.local -> {new}.local")
        print(f"k3s 標籤: ci-cluster/host={old} -> ci-cluster/host={new}")
        print(f"SSH .pub 註解: @{old} -> @{new}")
        print("rsyslog: 執行中且需要套用新名時重啟")
        print("掃描 /etc 舊名，成功後清除本次 hosts 備份")
        print("等待 zabbix-setup 停止，確認 nodes.yml 和 access 可寫")
        print(f"Zabbix 改名: {host} -> {new} hostid={hostid}")
        for key, before, after in (("NODES_FILE", data, changed), ("ACCESS_FILE", original, updated)):
            print(c[key])
            for left, right in zip(before.splitlines(), after.splitlines()):
                if left != right:
                    print("-", left)
                    print("+", right)
        print("必要時執行 zabbix-setup，核對 hostid")
        known_files(connection, address, trusted)
        local_files()
        return
    marker = directory / f".rename-{old}.{new}.{hostid}.backups"
    if marker.is_symlink():
        raise ValueError("備份紀錄不可為符號連結")
    if state is None:
        initial = rename_state.initial(old, new, mac, address, hostid, net["SSH_CONF"], c["SSH_PREFIX"], c["DOMAIN"])
    elif not state["hostid"]:
        initial = state
        initial["hostid"] = hostid
        initial["status"] = "running"
        initial["pending"].append("zabbix-setup")
    else:
        initial = None
    if initial:
        if net.get("HOSTS_LIST"):
            rows = records_in(Path(net["HOSTS_LIST"]).read_text())
            initial["listed"] = any(row and row[0] in (old, new) for row in rows)
        initial["keys"] = trusted
        initial["explicit_access"] = explicit
        initial["access"] = matches
        initial["access_fields"] = fields
        if superseded:
            print("清除舊的完成紀錄", state_path)
        rename_state.save(state_path, initial, create=state is None and not superseded)
    try:
        if pin_exporter:
            wait_setup()
            if zabbix(hostid, exporter_host=address) != (host, hostid):
                raise ValueError("Zabbix 主機已變動")
        subprocess.run(cmd, stdin=3, env=dict(os.environ, ADD_HOST_BACKUP_RECORD=str(marker),
                                             RENAME_HOSTID=hostid), check=True)
        connection = change_machine(address)
        wait_setup()
        verify_mounts()
        for key in ("NODES_FILE", "ACCESS_FILE"):
            path = shlex.quote(c[key])
            nas(f"test -f {path} && : >> {path} || {{ echo 無法寫入 {path} >&2; exit 1; }}")
        progress = rename_state.load(state_path, old, new)
        if progress["hostid"] != hostid:
            raise ValueError("Zabbix hostid 不符")
        if (host == old or data != changed or original != updated) and "zabbix-setup" not in progress["pending"]:
            progress["pending"].append("zabbix-setup")
            rename_state.save(state_path, progress)
        if zabbix(hostid if host == old else None, peers) != (new, hostid):
            raise ValueError("Zabbix hostid 不符")
        overwrite(c["NODES_FILE"], data, changed)
        overwrite(c["ACCESS_FILE"], original, updated)
        if "zabbix-setup" in progress["pending"]:
            if read_nas(c["NODES_FILE"]) != changed:
                raise ValueError("setup 前 nodes.yml 已變動")
            if read_nas(c["ACCESS_FILE"]) != updated:
                raise ValueError("setup 前 access 已變動")
            verify_mounts()
            start_setup()
        if zabbix(expected_exporter=exporter) != (new, hostid):
            raise ValueError("Zabbix 最終 hostid 不符")
        if "zabbix-setup" in progress["pending"]:
            progress["pending"].remove("zabbix-setup")
            rename_state.save(state_path, progress)
        if progress["pending"]:
            raise ValueError("改名進度尚未完成")
        known_files(connection, address, trusted)
        verify_keys(connection, address, trusted, final=True)
        local_files()
        if marker.exists():
            for line in marker.read_text().splitlines():
                backup = Path(line)
                if backup.parent.resolve() != directory.resolve() or not re.fullmatch(
                        r"\d{8}-\d{6}-rename-" + old + r"-\d+", backup.name):
                    raise ValueError("備份路徑不符")
                if backup.exists():
                    shutil.rmtree(backup)
            marker.unlink()
        progress["status"] = "done"
        rename_state.save(state_path, progress)
    except Exception:
        if marker.exists():
            print("保留備份", marker.read_text().strip())
        raise


try:
    c = config(args.config)
    net = config(c["ADD_HOST_CONF"])
    for key in ("NAS_SSH", "DOMAIN", "HOSTS_PREFIX", "SSH_PREFIX"):
        if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9._@-]*", net[key]) or c.get(key, net[key]) != net[key]:
            raise ValueError(f"兩份設定的 {key} 不同")
        c[key] = net[key]
    docker = shlex.quote(c["DOCKER"]) if c.get("DOCKER") else (
        'd=$(command -v docker || for f in /share/*/.qpkg/container-station/bin/docker; do '
        'if [ -x "$f" ]; then echo "$f"; break; fi; done); "$d"')
    directory = Path(net["BACKUP_DIR"])
    state_path = directory / "rename-host" / f"{old}-{new}.state"
    state = rename_state.load(state_path, old, new)
    try:
        dns_wait = float(c.get("DNS_WAIT") or 310)
    except ValueError:
        dns_wait = -1
    if not 0 <= dns_wait < float("inf"):
        raise ValueError("DNS_WAIT 必須是秒數")
    superseded = None
    if not checking and state and state["hostid"] and state.get("status") == "done":
        reverse_path = directory / "rename-host" / f"{new}-{old}.state"
        try:
            reverse = rename_state.load(reverse_path, new, old)
            replaced = (reverse and reverse.get("status") == "done"
                        and (reverse.get("hostid"), reverse.get("mac")) == (state["hostid"], state["mac"])
                        and reverse_path.stat().st_mtime_ns > state_path.stat().st_mtime_ns)
        except Exception:
            replaced = False
        if replaced:
            print("已改回舊名，預檢和確認通過後才清除舊的完成紀錄", state_path)
            superseded, state = state, None
    if state and state["hostid"] and state.get("status") == "done":
        checking = True
    sys.exit(check() if checking else apply())
except Exception as exc:
    sys.exit(("無法檢查:" if checking else "錯誤:") + str(exc))
PYTHON
