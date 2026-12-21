#!/usr/bin/env python3
import argparse
import contextlib
import difflib
import fcntl
import ipaddress
import os
import re
import sys
import tempfile

REQUIRED = ("domain", "subnet", "pool", "gateway", "dns")
SETTINGS = REQUIRED + ("lease",)
TYPES = ("nas", "gateway", "router", "node", "other")
NFS_TYPES = ("node", "gateway", "other")
GPUS = ("nvidia", "jetson")
OPTIONS = ("alias", "monitor", "gpu", "gpu_port", "nfs")
LABEL = re.compile(r"(?!-)[A-Za-z0-9-]{1,63}(?<!-)")
MAC = re.compile(r"[0-9a-f]{2}(:[0-9a-f]{2}){5}")


class Failure(Exception):
    pass


def is_name(text):
    return bool(LABEL.fullmatch(text)) and not text.isdigit()


def standard_mac(text):
    text = text.lower()
    return text.replace("-", ":") if re.fullmatch(r"[0-9a-f]{2}(-[0-9a-f]{2}){5}", text) else text


def is_mac(text):
    return bool(MAC.fullmatch(text)) and int(text[:2], 16) % 2 == 0 and text.strip("0:") != ""


def is_port(text):
    return bool(re.fullmatch(r"[1-9][0-9]{0,4}", text)) and int(text) <= 65535


def read_text(path):
    try:
        with open(path, encoding="utf-8-sig", newline="") as f:
            return f.read()
    except (OSError, UnicodeDecodeError) as e:
        raise Failure(f"讀不到清單 {path}:{e}")


class Inventory:
    def __init__(self, text):
        self.errors = []
        self.machines = []
        self.domain = self.subnet = self.pool = None
        self.gateway = self.dns = self.lease = None
        settings = {}
        rows = []
        for n, line in enumerate(text.split("\n"), 1):
            line = line.split("#", 1)[0].strip()
            setting = re.fullmatch(r"([^\s=]+)\s*=\s*(.*)", line)
            if setting:
                self.add_setting(n, setting[1], setting[2], settings)
            elif line:
                rows.append((n, line.split()))
        for key in REQUIRED:
            if key not in settings:
                self.error(0, f"缺少設定 {key}")
        self.read_settings(settings)
        seen = {}
        for n, fields in rows:
            self.add_machine(n, fields, seen)
        self.gateway = self.read_reference("gateway", settings)
        self.dns = self.read_reference("dns", settings)
        if self.gateway and self.gateway["type"] != "gateway":
            self.error(settings["gateway"][0], f"gateway 指到 {self.gateway['name']},類型要是 gateway")

    def error(self, line, text):
        self.errors.append((line, text))

    def add_setting(self, n, key, value, settings):
        if key not in SETTINGS:
            self.error(n, f"不認得的設定 {key}(可用:{'、'.join(SETTINGS)})")
        elif key in settings:
            self.error(n, f"設定 {key} 重複，第 {settings[key][0]} 行已經有了")
        else:
            settings[key] = (n, value)

    def read_settings(self, settings):
        if "domain" in settings:
            n, value = settings["domain"]
            if len(value) <= 180 and all(LABEL.fullmatch(p) for p in value.split(".")):
                self.domain = value
            else:
                self.error(n, f"domain 不是合法的網域名稱:{value}")
        if "subnet" in settings:
            n, value = settings["subnet"]
            try:
                subnet = ipaddress.IPv4Network(value)
                if "/" not in value or subnet.prefixlen > 30:
                    raise ValueError
                self.subnet = subnet
            except ValueError:
                self.error(n, f"subnet 格式錯誤，要像 192.0.2.0/24:{value}")
        if "pool" in settings:
            n, value = settings["pool"]
            try:
                first, last = (ipaddress.IPv4Address(p.strip()) for p in value.split("-"))
            except ValueError:
                self.error(n, f"pool 格式錯誤，要像 192.0.2.200-192.0.2.249:{value}")
            else:
                if first > last:
                    self.error(n, f"pool 的起始 IP 比結束 IP 大:{value}")
                elif self.subnet and not (self.usable(first) and self.usable(last)):
                    self.error(n, f"pool 超出網段 {self.subnet}:{value}")
                else:
                    self.pool = (first, last)

        if "lease" in settings:
            n, value = settings["lease"]
            if re.fullmatch(r"[1-9][0-9]*[dh]", value):
                self.lease = f"{value[:-1]} {'天' if value[-1] == 'd' else '小時'}"
            else:
                self.error(n, f"lease 格式錯誤，要像 30d(天)或 24h(小時):{value}")

    def read_reference(self, key, settings):
        if key not in settings:
            return None
        n, name = settings[key]
        for m in self.machines:
            if m["name"].lower() == name.lower():
                return m
        self.error(n, f"{key} 要寫清單裡的名稱，清單裡沒有 {name}")
        return None

    def usable(self, ip):
        return self.subnet.network_address < ip < self.subnet.broadcast_address

    def in_pool(self, ip):
        return self.pool is not None and self.pool[0] <= ip <= self.pool[1]

    def unique(self, n, kind, value, seen):
        key = (kind, value.lower())
        if seen.get(key) == n:
            self.error(n, f"{kind} {value.lower()} 在同一行重複")
        elif key in seen:
            self.error(n, f"{kind} {value.lower()} 重複，第 {seen[key]} 行已經有了")
        else:
            seen[key] = n

    def add_machine(self, n, fields, seen):
        if len(fields) < 5:
            self.error(n, "欄位不足，要有:名稱 IP MAC 類型 來源")
            return
        name, ip, mac, kind, source = fields[:5]
        mac = standard_mac(mac)
        options = self.read_options(n, fields[5:], kind)
        aliases = options["alias"].split(",") if "alias" in options else []
        for value in [name] + aliases:
            if not value:
                self.error(n, "別名是空的，檢查 alias= 後面和多餘的逗號")
            elif is_name(value):
                self.unique(n, "名稱", value, seen)
            else:
                self.error(n, f"{value} 不是合法的 DNS 名稱(只能用英文字母、數字、-，不能全是數字)")
        self.check_ip(n, ip, seen)
        if kind not in TYPES:
            self.error(n, f"類型 {kind} 不對，可用:{'、'.join(TYPES)}")
        if source not in ("static", "dhcp"):
            self.error(n, f"來源 {source} 不對，要是 static 或 dhcp")
        elif kind == "nas" and source == "dhcp":
            self.error(n, "nas 要用 static:DHCP 由 NAS 自己發，不能等自己發 IP")
        if mac != "-":
            if is_mac(mac):
                self.unique(n, "MAC", mac, seen)
            else:
                self.error(n, f"MAC 格式錯誤，要像 02:00:00:00:00:21:{mac}")
        elif source != "static":
            self.error(n, "缺 MAC,DHCP 保留一定要有(固定 IP 的機器才能用 -)")
        monitor = options.get("monitor", "yes" if kind == "node" else "no")
        self.machines.append({
            "line": n, "name": name, "ip": ip, "mac": mac, "type": kind, "source": source,
            "aliases": aliases, "options": fields[5:],
            "monitor": {"yes": "9100", "no": None}.get(monitor, monitor),
            "gpu": options.get("gpu"), "gpu_port": options.get("gpu_port"),
            "nfs": options.get("nfs", "yes" if kind == "node" else "no") == "yes",
        })

    def check_ip(self, n, text, seen):
        try:
            ip = ipaddress.IPv4Address(text)
        except ValueError:
            self.error(n, f"IP 格式錯誤:{text}")
            return
        self.unique(n, "IP", text, seen)
        if self.subnet and ip not in self.subnet:
            self.error(n, f"IP {ip} 不在網段 {self.subnet}")
        elif self.subnet and not self.usable(ip):
            self.error(n, f"IP {ip} 是網段位址或廣播位址，不能給機器用")
        elif self.in_pool(ip):
            self.error(n, f"IP {ip} 落在 DHCP 動態範圍 {self.pool[0]}-{self.pool[1]}")

    def read_options(self, n, fields, kind):
        options = {}
        for field in fields:
            key, _, value = field.partition("=")
            if key not in OPTIONS:
                self.error(n, f"不認得的選項 {key}(可用:{'、'.join(OPTIONS)})")
            elif key in options:
                self.error(n, f"選項 {key} 重複")
            else:
                options[key] = value
        monitor = options.get("monitor")
        if monitor is not None and monitor not in ("yes", "no") and not is_port(monitor):
            self.error(n, f"monitor 要是 yes、no 或埠號:{monitor}")
        if "gpu" in options:
            if options["gpu"] not in GPUS:
                self.error(n, f"gpu 要是 {' 或 '.join(GPUS)}:{options['gpu']}")
            if monitor == "no" or (monitor is None and kind != "node"):
                self.error(n, "有 gpu 就要監控，不能是 monitor=no(node 以外的類型要寫 monitor=yes)")
        if "gpu_port" in options:
            if "gpu" not in options:
                self.error(n, "gpu_port 要和 gpu 一起用")
            if not is_port(options["gpu_port"]):
                self.error(n, f"gpu_port 不是合法的埠號:{options['gpu_port']}")
        if options.get("nfs", "no") not in ("yes", "no"):
            self.error(n, f"nfs 要是 yes 或 no:{options['nfs']}")
        elif options.get("nfs") == "yes" and kind not in NFS_TYPES:
            self.error(n, f"nfs=yes 只能用在 {'、'.join(NFS_TYPES)},不能用在 {kind}")
        return options


def parse(text, path):
    inventory = Inventory(text)
    if inventory.errors:
        raise Failure("\n".join(
            f"{path} 第 {n} 行:{message}" if n else f"{path}:{message}"
            for n, message in sorted(inventory.errors, key=lambda e: e[0])))
    return inventory


def gen_dns(inventory):
    return "".join(
        f"{m['ip']:<11} {' '.join(f'{name}.{inventory.domain}' for name in [m['name']] + m['aliases'])}\n"
        for m in inventory.machines)


def gen_dhcp(inventory):
    rows = [
        "| 欄位 | 值 |", "|---|---|",
        f"| 起始 IP | `{inventory.pool[0]}` |",
        f"| 結束 IP | `{inventory.pool[1]}` |",
        f"| 子網路遮罩 | `{inventory.subnet.netmask}` |",
        f"| 租用時間 | {inventory.lease or '清單沒有寫 lease'} |",
        f"| 預設閘道 | 選手動，填 `{inventory.gateway['ip']}` |",
        f"| 主要 DNS | `{inventory.dns['ip']}` |",
        "| 次要 DNS | 空白 |",
        f"| DNS 尾碼 | `{inventory.domain}` |",
        "", "預設閘道不能用網頁的預設選項，那是 NAS 自己的 IP。",
        "", "| 名稱 | MAC | IP |", "|---|---|---|",
    ]
    rows += [f"| {m['name']} | `{m['mac']}` | `{m['ip']}` |"
             for m in inventory.machines if m["source"] == "dhcp"]
    return "\n".join(rows) + "\n"


def gen_zabbix(inventory):
    text = ""
    for m in inventory.machines:
        if m["monitor"]:
            labels = f"host: {m['name']}"
            if m["gpu"]:
                labels += f", gpu: {m['gpu']}"
            if m["gpu_port"]:
                labels += f", gpu_port: '{m['gpu_port']}'"
            text += f"- targets: ['{m['ip']}:{m['monitor']}']\n  labels: {{{labels}}}\n"
    return text


def gen_ssh(inventory):
    return "\n".join(
        f"Host {' '.join([m['name']] + m['aliases']).lower()}\n"
        f"    HostName {m['name'].lower()}.{inventory.domain.lower()}\n"
        for m in inventory.machines if m["type"] in ("node", "nas", "gateway"))


def gen_nfs(inventory):
    return "".join(f"{m['ip']}\n" for m in inventory.machines if m["nfs"])


OUTPUTS = {
    "dns": ("lab.hosts", gen_dns),
    "dhcp": ("dhcp.md", gen_dhcp),
    "zabbix": ("nodes.yml", gen_zabbix),
    "ssh": ("ssh_config", gen_ssh),
    "nfs": ("nfs-hosts.txt", gen_nfs),
}


def write_files(contents):
    temporary = {}
    try:
        for path, text in contents.items():
            target = os.path.realpath(path)
            if os.path.isdir(target):
                raise IsADirectoryError(f"{path} 是資料夾")
            old = os.stat(target) if os.path.exists(target) else None
            handle, name = tempfile.mkstemp(dir=os.path.dirname(target), prefix=".inventory-")
            temporary[name] = target
            with open(handle, "w", encoding="utf-8", newline="") as f:
                f.write(text)
                f.flush()
                os.fsync(f.fileno())
            if old and os.geteuid() == 0:
                os.chown(name, old.st_uid, old.st_gid)
            os.chmod(name, old.st_mode & 0o777 if old else 0o644)
        for name in list(temporary):
            os.replace(name, temporary[name])
            del temporary[name]
    except OSError as e:
        raise Failure(f"寫不進檔案:{e}")
    finally:
        for name in temporary:
            os.unlink(name)


def lock(path):
    folder, name = os.path.split(os.path.realpath(path))
    lock_path = os.path.join(folder, f".{name}.lock")
    try:
        while True:
            handle = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o666)
            fcntl.flock(handle, fcntl.LOCK_EX)
            with contextlib.suppress(FileNotFoundError):
                if os.path.samestat(os.stat(lock_path), os.fstat(handle)):
                    return lock_path, handle
            os.close(handle)
    except OSError as e:
        raise Failure(f"沒有寫入，無法鎖定清單:{e}")


def unlock(lock_path, handle):
    os.unlink(lock_path)
    os.close(handle)


def print_diff(old, new, old_name, new_name):
    sys.stdout.writelines(
        line if line.endswith("\n") else line + "\n"
        for line in difflib.unified_diff(old.splitlines(True), new.splitlines(True), old_name, new_name))


def skip_zabbix(args, kinds):
    message = "沒有要監控的機器，不產生 nodes.yml(空的 nodes.yml 會讓 zabbix-setup 停止)"
    if args.what != "all":
        raise Failure(message)
    stale = os.path.join(args.out or args.check, OUTPUTS["zabbix"][0])
    if os.path.lexists(stale):
        raise Failure(f"{message}。舊的 {stale} 還在，請先刪除")
    print(message, file=sys.stderr)
    return [k for k in kinds if k != "zabbix"]


def cmd_gen(args):
    if args.what == "all" and not (args.out or args.check):
        raise Failure("gen all 要加 --out <資料夾> 或 --check <資料夾>")
    inventory = parse(read_text(args.file), args.file)
    kinds = OUTPUTS if args.what == "all" else [args.what]
    if "zabbix" in kinds and not any(m["monitor"] for m in inventory.machines):
        kinds = skip_zabbix(args, kinds)
    contents = {OUTPUTS[k][0]: OUTPUTS[k][1](inventory) for k in kinds}
    if args.check:
        return check_outputs(contents, args.check, args.what == "all")
    if not args.out:
        sys.stdout.write("".join(contents.values()))
        return 0
    try:
        os.makedirs(args.out, exist_ok=True)
    except OSError as e:
        raise Failure(f"寫不進資料夾 {args.out}:{e}")
    write_files({os.path.join(args.out, name): text for name, text in contents.items()})
    print(f"已寫入 {args.out}:{'、'.join(contents)}")
    return 0


def check_outputs(contents, target, many):
    outdated = []
    for name, text in contents.items():
        path = os.path.join(target, name) if many or os.path.isdir(target) else target
        try:
            with open(path, encoding="utf-8", newline="") as f:
                old = f.read()
        except FileNotFoundError:
            old = None
        except (OSError, UnicodeDecodeError) as e:
            raise Failure(f"讀不到 {path}:{e}")
        if old != text:
            outdated.append(path if old is not None else f"{path}(不存在)")
            print_diff(old or "", text, path, "依清單產生")
    if outdated:
        raise Failure(f"不是最新:{'、'.join(outdated)}")
    print("已是最新")
    return 0


def format_row(name, ip, mac, kind, source, options):
    return f"{name:<11} {ip:<16} {mac:<18} {kind:<8} {source:<7} {' '.join(options)}".rstrip()


def find(inventory, name, aliases=False):
    for m in inventory.machines:
        if name.lower() == m["name"].lower():
            return m
        if name.lower() in (n.lower() for n in m["aliases"]):
            if aliases:
                return m
            raise Failure(f"{name} 是 {m['name']} 的別名，請用 {m['name']}")
    raise Failure(f"清單裡沒有 {name}")


def suggest_ip(inventory, kind):
    used = {ipaddress.IPv4Address(m["ip"]) for m in inventory.machines}
    same = [ipaddress.IPv4Address(m["ip"]) for m in inventory.machines if m["type"] == kind]
    first = inventory.subnet.network_address + 1
    end = inventory.subnet.broadcast_address
    start = max(same) + 1 if same else first
    for low, high in ((start, end), (first, start)):
        ip = low
        while ip < high:
            if ip not in used and not inventory.in_pool(ip):
                return str(ip)
            ip += 1
    raise Failure("網段裡沒有空的 IP")


def require_plain(*values):
    for value in values:
        if not value or re.search(r"[\s#]", value):
            raise Failure(f"值不能是空的，也不能有空白或 #:{value!r}")


def save(args, old, lines):
    new = "\n".join(lines)
    if new == old:
        print("沒有變更")
        return 0
    try:
        parse(new, args.file)
    except Failure as e:
        raise Failure(f"變更後不合格，沒有寫入:\n{e}")
    print_diff(old, new, args.file, "變更後")
    if args.dry_run:
        return 0
    if not args.yes:
        print("要寫入清單嗎?[y/N] ", end="", flush=True)
        if sys.stdin.readline().strip().lower() != "y":
            raise Failure("沒有寫入")
    held = lock(args.file)
    try:
        if read_text(args.file) != old:
            raise Failure("清單在這段期間被改過，沒有寫入，請重新執行")
        write_files({args.file: new})
    finally:
        unlock(*held)
    print(f"已更新 {args.file}")
    return 0


def cmd_add(args):
    text = read_text(args.file)
    inventory = parse(text, args.file)
    if args.mac is None and not args.static:
        raise Failure("沒有寫入，缺 MAC,請加 --mac(固定 IP 的機器不知道 MAC 時改加 --static)")
    mac = standard_mac(args.mac or "-")
    ip = args.ip
    if ip is None:
        ip = suggest_ip(inventory, args.type)
        print(f"建議 IP:{ip}(清單裡沒有用到，沒有連線確認)")
        if args.yes and not args.dry_run:
            raise Failure(f"沒有寫入。確認後加上 --ip {ip} 再執行")
    require_plain(args.name, ip, mac, *args.set)
    row = format_row(args.name, ip, mac, args.type,
                     "static" if args.static else "dhcp", args.set)
    lines = text.split("\n")
    if lines[-1]:
        lines.append("")
    same = [m["line"] for m in inventory.machines if m["type"] == args.type]
    at = max(same) if same else len(lines) - 1
    lines.insert(at, row + ("\r" if "\r\n" in text else ""))
    return save(args, text, lines)


def cmd_replace(args):
    text = read_text(args.file)
    machine = find(parse(text, args.file), args.name)
    mac = standard_mac(args.mac)
    require_plain(mac)
    lines = text.split("\n")
    at = machine["line"] - 1
    if mac != machine["mac"]:
        lines[at] = re.sub(r"^(\s*\S+\s+\S+\s+)\S+", lambda m: m[1] + mac, lines[at])
    return save(args, text, lines)


def cmd_remove(args):
    text = read_text(args.file)
    machine = find(parse(text, args.file), args.name)
    lines = text.split("\n")
    del lines[machine["line"] - 1]
    return save(args, text, lines)


def cmd_show(args):
    inventory = parse(read_text(args.file), args.file)
    if not args.name:
        for m in inventory.machines:
            print(format_row(m["name"], m["ip"], m["mac"], m["type"], m["source"], m["options"]))
        return 0
    m = find(inventory, args.name, aliases=True)
    for label, value in (
            ("名稱", f"{m['name']}.{inventory.domain}"), ("別名", "、".join(m["aliases"]) or "無"),
            ("IP", m["ip"]), ("MAC", m["mac"]), ("類型", m["type"]), ("來源", m["source"]),
            ("監控", f"埠 {m['monitor']}" if m["monitor"] else "無"),
            ("GPU", m["gpu"] or "無"), ("掛載 NFS", "是" if m["nfs"] else "否")):
        print(f"{label}:{value}")
    return 0


def cmd_check(args):
    inventory = parse(read_text(args.file), args.file)
    print(f"檢查通過:{len(inventory.machines)} 台")


class Parser(argparse.ArgumentParser):
    def __init__(self, **options):
        super().__init__(add_help=False, **options)
        self._positionals.title = "參數"
        self._optionals.title = "選項"
        self.add_argument("-h", "--help", action="help", help="顯示這個說明")

    def format_help(self):
        return super().format_help().replace("usage:", "用法:", 1)


def build_parser():
    parser = Parser(description="機器清單:檢查、產生設定、編輯")
    parser.add_argument("-f", "--file", default=os.environ.get("INVENTORY"), metavar="清單",
                        help="清單檔，預設用環境變數 INVENTORY")
    commands = parser.add_subparsers(dest="command", required=True, metavar="指令")
    check = commands.add_parser("check", help="檢查清單")
    check.set_defaults(run=cmd_check)
    gen = commands.add_parser("gen", help="產生設定，預設輸出到畫面")
    gen.add_argument("what", choices=[*OUTPUTS, "all"], help="要產生哪一種，all 是全部")
    target = gen.add_mutually_exclusive_group()
    target.add_argument("--out", metavar="資料夾", help="寫進資料夾")
    target.add_argument("--check", metavar="檔案或資料夾", help="只比對是否最新，不寫入")
    gen.set_defaults(run=cmd_gen)
    show = commands.add_parser("show", help="列出全部或一台")
    show.add_argument("name", nargs="?", metavar="名稱", help="名稱或別名，沒給就列出全部")
    show.set_defaults(run=cmd_show)
    add = commands.add_parser("add", help="新增機器")
    add.add_argument("--type", choices=TYPES, default="node", help="機器類型，預設 node")
    add.add_argument("--ip", metavar="位址", help="沒給就建議下一個空的")
    add.add_argument("--mac", metavar="位址", help="DHCP 保留一定要有")
    add.add_argument("--static", action="store_true", help="機器自己設固定 IP,不做 DHCP 保留")
    add.add_argument("--set", action="append", default=[], metavar="選項=值",
                     help=f"可重複，選項:{'、'.join(OPTIONS)}")
    replace = commands.add_parser("replace", help="換機器:名稱和 IP 不變，換 MAC")
    replace.add_argument("--mac", required=True, metavar="位址", help="新機器的 MAC")
    remove = commands.add_parser("remove", help="移除機器")
    for command, run in ((add, cmd_add), (replace, cmd_replace), (remove, cmd_remove)):
        command.add_argument("name", metavar="名稱", help="機器名稱，不含網域")
        command.add_argument("--dry-run", action="store_true", help="只顯示差異")
        command.add_argument("-y", "--yes", action="store_true", help="不詢問，直接寫入")
        command.set_defaults(run=run)
    return parser


def main():
    for stream in (sys.stdout, sys.stderr):
        stream.reconfigure(encoding="utf-8")
    args = build_parser().parse_args()
    if not args.file:
        raise Failure("沒有指定清單，用 -f <檔案> 或環境變數 INVENTORY")
    return args.run(args)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Failure as failure:
        print(failure, file=sys.stderr)
        sys.exit(1)
    except KeyboardInterrupt:
        print("\n已中斷", file=sys.stderr)
        sys.exit(130)
