import base64
import hashlib
import renew_leases as leases
import configparser
import getpass
import http.client
import ipaddress
import json
import os
import re
import shlex
import signal
import ssl
import stat
import subprocess
import sys
import time
import xml.etree.ElementTree as ET
from datetime import datetime
from pathlib import Path
from urllib.parse import urlencode, urlsplit


class Failure(Exception):
    pass


def check(ok, message):
    if not ok:
        raise Failure(message)


def read_kv(path):
    allowed = "GW JUMP LAB_NET DNS_HOSTS DNS_SERVER DOMAIN GW_ALIAS JUMP_SSH SUDO_PW_FILE TEST_HOST PROBE_IP CORP_PROBE HOSTS_LIST ROUTER_PW_FILE ROUTER_USER SYSLOG_HOST SYSLOG_PORT WAIT_SECONDS NAS_SSH NAS_WEB NAS_USER NAS_PW_FILE NAS_CACERT DHCP_IF LEASE_SEC BACKUP_DIR".split()
    cfg = dict.fromkeys(allowed, "")
    cfg["WAIT_SECONDS"] = "30"
    cfg["LEASE_SEC"] = "3600"
    for n, line in enumerate(path.read_text().splitlines(), 1):
        if not line.strip():
            continue
        key, sep, value = line.partition("=")
        check(sep and key in cfg and not re.search(r"""["'`$;\\\x00-\x1f]""", value),
              f"設定檔第 {n} 行格式錯誤或有未知鍵")
        cfg[key] = value
    for key, pattern in {
        "NAS_SSH": r"[a-zA-Z0-9_][a-zA-Z0-9_.-]*(?:@[a-zA-Z0-9][a-zA-Z0-9_.-]*)?",
        "NAS_USER": r"[a-zA-Z0-9_.-]*",
        "DHCP_IF": r"[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,14}",
        "WAIT_SECONDS": r"[0-9]{1,4}",
        "LEASE_SEC": r"[1-9][0-9]{0,9}",
        "BACKUP_DIR": r"/.+",
    }.items():
        check(re.fullmatch(pattern, cfg[key]), f"{key} 設定錯誤")
    check(int(cfg["LEASE_SEC"]) <= 2147483647, "LEASE_SEC 過大")
    web = cfg["NAS_WEB"].rstrip("/")
    if "://" not in web:
        web = "https://" + web
    check(re.fullmatch(r"(?:https://[a-zA-Z0-9_.-]+|http://127\.0\.0\.1)(?::[0-9]+)?", web),
          "NAS_WEB 設定錯誤")
    cfg["NAS_WEB"] = urlsplit(web)
    check(cfg["NAS_WEB"].port != 0, "NAS_WEB 連接埠錯誤")
    if cfg["NAS_WEB"].scheme == "https":
        check(Path(cfg["NAS_CACERT"]).is_file(), "需要 NAS_CACERT 檔案")
    return cfg


def remote(cfg, cmd):
    timeout = 30
    if "_deadline" in cfg:
        timeout = max(0.1, min(timeout, cfg["_deadline"] - time.monotonic()))
    result = subprocess.run(["ssh", "-n", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
                             cfg["NAS_SSH"], cmd], stdout=subprocess.PIPE, timeout=timeout)
    check(result.returncode == 0 and result.stdout.strip(), f"NAS 讀取失敗或無資料 {cmd}")
    return result.stdout


def snapshot(cfg, backup=None):
    filename = f"dhcpd_{cfg['DHCP_IF']}.conf"
    commands = {
        "nm_dhcpd.conf": "cat /etc/config/nm_dhcpd.conf",
        "nm.conf": "cat /etc/config/nm.conf",
        filename: f"cat /etc/dhcp/{filename}",
        "route": "ip route",
        "rule": "ip rule",
        "route-20002": "ip route show table 20002",
    }
    data = {}
    for name, command in commands.items():
        raw = remote(cfg, command)
        if backup:
            with (backup / name).open("xb") as out:
                out.write(raw)
        data[name] = raw.decode()
    return data


def interface(raw, name):
    parser = configparser.ConfigParser(interpolation=None)
    parser.optionxform = str
    parser.read_string(raw)
    matches = [s for s in parser.sections() if re.fullmatch(r"interface[0-9]+", s)
               and parser[s].get("ifname") == name]
    check(len(matches) == 1, "找不到唯一的 DHCP 介面")
    reservations = {s: parser[s]["reserved_ip"] for s in parser.sections() if "reserved_ip" in parser[s]}
    return dict(parser[matches[0]]), reservations


def combo(cfg, current):
    fields = {
        "ipRange_s": "dhcp_ip_range_s", "ipRange_e": "dhcp_ip_range_e",
        "WINSserver": "netbios_name_servers", "TFTPserver": "next_server",
        "gateway": "option_routers", "mask": "dhcp_mask",
        "DNSsuffix": "domain_name", "bootFile": "file_name",
    }
    values = {"dhcp_" + k: current[v] for k, v in fields.items()}
    dns = [current[k] for k in ("DNS_primary", "DNS_secondary")]
    for address in [values["dhcp_" + k] for k in ("ipRange_s", "ipRange_e", "gateway", "mask")]:
        ipaddress.IPv4Address(address)
    for address in filter(None, dns):
        ipaddress.IPv4Address(address)
    check(re.fullmatch(r"[1-9][0-9]*", current["max_lease_time"]), "原租期錯誤")
    values.update(action="PUT", dhcp_interface=cfg["DHCP_IF"], dhcp_DNS=",".join(filter(None, dns)),
                  dhcp_leaseTime=int(cfg["LEASE_SEC"]))
    return dict(interface_setting={}, vswitch_dhcpd={}, dhcpd=values, enable_dhcpd={},
                reserved_ip=[], clear_client={})


def runtime(raw):
    raw = re.sub(r"#[^\n]*", "", raw)
    values = []
    for key in ("option\\s+routers", "default-lease-time", "max-lease-time"):
        found = re.findall(r"^\s*" + key + r"\s+([^;]+);", raw, re.M)
        check(len(found) == 1, f"dhcpd 設定缺少或重複 {key}")
        values.append(found[0].strip())
    return (*values, len(re.findall(r"\bhost\s+[^\s{}]+\s*\{", raw)))


def tty_read(prompt, hidden=True):
    with open("/dev/tty", "w") as tty:
        if hidden:
            return getpass.getpass(prompt, stream=tty)
        print(prompt, file=tty, end="", flush=True)
        with open("/dev/tty") as source:
            return source.readline().strip()


def password(path):
    if not path:
        return tty_read("NAS 管理員密碼：")
    with open(path, "rb") as file:
        meta = os.fstat(file.fileno())
        check(stat.S_ISREG(meta.st_mode) and stat.S_IMODE(meta.st_mode) == 0o600,
              "密碼檔必須是權限 600 的一般檔案")
        return file.read().decode().rstrip("\r\n")


class NAS:
    def __init__(self, cfg):
        self.cfg = cfg
        self.sid = ""
        self.web = cfg["NAS_WEB"]
        if self.web.scheme == "https":
            ca = cfg["NAS_CACERT"]
            check(Path(ca).is_file(), "需要 NAS_CACERT 檔案")
            self.context = ssl.create_default_context(cafile=ca)

    def request(self, path, body=None, content_type="application/x-www-form-urlencoded"):
        host = self.web.hostname
        port = self.web.port
        if self.web.scheme == "https":
            conn = http.client.HTTPSConnection(host, port, timeout=60, context=self.context)
        else:
            conn = http.client.HTTPConnection(host, port, timeout=60)
        try:
            conn.request("GET" if body is None else "POST", path, body, {"Content-Type": content_type})
            response = conn.getresponse()
            check(response.status == 200, f"NAS HTTP 錯誤 {response.status}")
            return response.read().decode().strip()
        finally:
            conn.close()

    def login(self):
        self.user = self.cfg["NAS_USER"] or tty_read("NAS 管理員帳號：", False)
        check(re.fullmatch(r"[a-zA-Z0-9_.-]+", self.user), "帳號錯誤")
        pw = password(self.cfg["NAS_PW_FILE"])
        check(pw and "\n" not in pw, "密碼必須為非空單行")
        form = dict(user=self.user, pwd=base64.b64encode(pw.encode()).decode(), remme=0, serviceKey=1)

        def auth():
            xml = ET.fromstring(self.request("/cgi-bin/authLogin.cgi", urlencode(form)))
            return {node.tag: (node.text or "").strip() for node in xml.iter()}

        result = auth()
        if result.get("authPassed") != "1" and "1" in (result.get("need_2sv"), result.get("need_2_step_verification")):
            code = tty_read("請輸入兩步驟驗證碼：")
            check(re.fullmatch(r"[0-9]+", code), "驗證碼格式錯誤")
            form["security_code"] = code
            result = auth()
        check(result.get("authPassed") == "1" and re.fullmatch("[a-zA-Z0-9]+", result.get("authSid", "")),
              "登入 NAS 失敗")
        self.sid = result["authSid"]
        check(result.get("isAdmin") == "1", "需要 NAS 管理員權限")

    def logout(self):
        if self.sid:
            body = urlencode(dict(logout=1, del_client=1, user=self.user, sid=self.sid))
            try:
                self.request("/cgi-bin/authLogout.cgi", body)
            except Exception:
                print("警告：NAS 登出失敗", file=sys.stderr)

    def apply(self, payload):
        api = "/netmgr/api.fcgi/api/"
        reply = json.loads(self.request(api + "dhcpd/combo?sid=" + self.sid,
                                        json.dumps(payload), "application/json"))
        if isinstance(reply, dict):
            reply = reply.get("issue_no", reply.get("data", reply))
        if re.fullmatch("[0-9]+", str(reply)):
            for _ in range(30):
                raw = self.request(f"{api}asd?sid={self.sid}&issue_no={reply}")
                if raw in ("timeout", '"timeout"'):
                    return
                if raw not in ("", "0", '"0"'):
                    reply = json.loads(raw)
                    if isinstance(reply, str):
                        reply = json.loads(reply)
                    break
                time.sleep(1)
            else:
                raise Failure("NAS 處理逾時")
        check(isinstance(reply, list) and reply and all(isinstance(r, dict) and str(r.get("err_code")) == "0"
                                                        for r in reply), "NAS 回報 DHCP 設定失敗或回應不明")


def verify(cfg, before, hosts, target=None):
    name = cfg["DHCP_IF"]
    old, reservations = before
    new, reserved = interface(remote(cfg, "cat /etc/config/nm_dhcpd.conf").decode(), name)
    lease = cfg["LEASE_SEC"]
    check(new == dict(old, max_lease_time=lease), "介面設定讀回不符")
    check(reserved == reservations, "保留位址讀回不符")
    actual = runtime(remote(cfg, f"cat /etc/dhcp/dhcpd_{name}.conf").decode())
    check(actual == (old["option_routers"], lease, lease, hosts), "dhcpd 閘道、租期或 host 數讀回不符")
    if target:
        for cmd in ("ip route", "ip route show table 20002"):
            defaults = [line.split()[1:3] for line in remote(cfg, cmd).decode().splitlines() if line.startswith("default ")]
            check(defaults == [["via", target]], f"{cmd} 預設閘道不符")
    return pid(cfg)


def pid(cfg):
    name = cfg["DHCP_IF"]
    number = remote(cfg, f"cat /var/lib/dhcpd/{name}.pid").decode().strip()
    check(re.fullmatch("[1-9][0-9]*", number), "PID 格式錯誤")
    args = remote(cfg, f"cat /proc/{number}/cmdline").decode().replace(chr(0), " ").split()
    check(any(Path(a).name == f"dhcpd_{name}.conf" for a in args), "dhcpd 介面不符")
    return number


def wait_verify(cfg, *args):
    seconds = int(cfg["WAIT_SECONDS"])
    deadline = time.monotonic() + seconds
    if seconds:
        cfg = dict(cfg, _deadline=deadline)
    while True:
        try:
            return verify(cfg, *args)
        except (Failure, ValueError, configparser.Error, subprocess.TimeoutExpired):
            if time.monotonic() >= deadline:
                raise
            time.sleep(1)


def record_pid(backup, stage, number):
    print(f"{stage} dhcpd PID {number}")
    (backup / stage).write_text(number + "\n")


def validate(cfg):
    net = ipaddress.IPv4Network(cfg["LAB_NET"])
    for key in ("GW", "JUMP"):
        check(ipaddress.IPv4Address(cfg[key]) in net, f"{key} 不在實驗室網段")
    check(cfg["GW"] != cfg["JUMP"], "閘道重複")
    for key in ("TEST_HOST", "JUMP_SSH", "GW_ALIAS", "DOMAIN"):
        check(re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_.@-]*", cfg[key]), f"{key} 格式錯誤")
    check(re.fullmatch(r"/[\w./-]+", cfg["DNS_HOSTS"]), "DNS_HOSTS 格式錯誤")
    addr, port = cfg["CORP_PROBE"].split(":")
    check(port.isdigit() and 0 < int(port) <= 65535, "公司測試連接埠錯誤")
    for ip in (addr, cfg["PROBE_IP"], cfg["DNS_SERVER"]):
        ipaddress.IPv4Address(ip)


def jump(cfg, action):
    if action in ("sync", "status", "router-status"):
        args = ["python3", "/etc/lab-split/corp_routes.py", action]
    else:
        args = ["/etc/lab-split/jump-gateway.sh", action]
    print(leases.ssh(cfg, cfg["JUMP_SSH"], args, True, 600).strip(), flush=True)


PROBE = r"""
set -eu
dst="$1/32"
gw=$2
port=$3
unit=lab-probe-$$-$(date +%s)
test -z "$(ip -4 route show exact "$dst")"
systemd-run --collect --unit="$unit" --on-active=30 ip route del "$dst" via "$gw" metric 39
cleanup() {
    if ip route del "$dst" via "$gw" metric 39; then
        systemctl stop "$unit.timer"
    else
        exit 1
    fi
}
trap cleanup EXIT
ip route add "$dst" via "$gw" metric 39
ip route get "$1" | grep -F "via $gw "
if test "$port" = web; then
    curl --noproxy '*' -fsS -m 8 -o /dev/null "https://$1"
else
    timeout 8 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$1" "$port"
fi
"""


def preflight(cfg):
    try:
        jump(cfg, "router-status")
    except Exception:
        print("SIM NG")
        raise
    print("SIM OK")
    for ip, port in [(cfg["PROBE_IP"], "web"), cfg["CORP_PROBE"].split(":")]:
        try:
            leases.ssh(cfg, cfg["TEST_HOST"], ["sh", "-c", PROBE, "_", ip, cfg["GW"], port], True)
        except Exception:
            print(ip, "NG")
            raise
        print(ip, "OK")


def move_alias(raw, alias, src, dst):
    lines = raw.splitlines(keepends=True)
    addresses = {}
    owners = []
    for i, line in enumerate(lines):
        tokens = line.partition("#")[0].split()
        if not tokens:
            continue
        if tokens[0] in (src, dst):
            check(tokens[0] not in addresses, "DNS 位址重複")
            addresses[tokens[0]] = i
        owners.extend([tokens[0]] * tokens[1:].count(alias))
    check(owners in ([src], [dst]) and len(addresses) == 2, "找不到唯一 DNS 別名或位址")
    if owners == [dst]:
        return raw
    for ip in (src, dst):
        i = addresses[ip]
        data, marker, comment = lines[i].partition("#")
        if ip == src:
            data = re.sub(r"\s+" + re.escape(alias) + r"(?=\s|$)", "", data, count=1)
        else:
            n = len(data.rstrip())
            data = data[:n] + " " + alias + data[n:]
        lines[i] = data + marker + comment
    return "".join(lines)


def dns(cfg, target, backup):
    path = cfg["DNS_HOSTS"]
    def root(*args):
        return leases.ssh(cfg, cfg["NAS_SSH"], list(args), True)
    raw = root("cat", path)
    (backup / "hosts").write_text(raw)
    src = cfg["JUMP"] if target == cfg["GW"] else cfg["GW"]
    new = move_alias(raw, cfg["GW_ALIAS"], src, target)
    if new != raw:
        encoded = base64.b64encode(new.encode()).decode()
        digest = hashlib.sha256(raw.encode()).hexdigest()
        script = r"""
set -eu
test "$(sha256sum "$1" | cut -d' ' -f1)" = "$2"
tmp="$1.tmp.$$"
trap 'rm -f "$tmp"' EXIT
cp -p "$1" "$tmp"
printf %s "$3" | base64 -d > "$tmp"
cat "$tmp" > "$1"
"""
        root("sh", "-c", script, "_", path, digest, encoded)
        check(root("cat", path) == new, "DNS 檔案讀回不符")
    name = cfg["GW_ALIAS"]
    if "." not in name:
        name += "." + cfg["DOMAIN"]
    for _ in range(int(cfg["WAIT_SECONDS"]) + 1):
        result = subprocess.run(["dig", "+short", "+tries=1", "+time=2", "@" + cfg["DNS_SERVER"],
                                 name, "A"], capture_output=True, text=True)
        if not result.returncode and result.stdout.split() == [target]:
            return
        time.sleep(1)
    raise Failure("DNS 正解不符")


def gateway_write(cfg, nas, target, step, backup):
    name = cfg["DHCP_IF"]
    folder = backup / step
    folder.mkdir(mode=0o700)
    data = snapshot(cfg, folder)
    old, reservations = interface(data["nm_dhcpd.conf"], name)
    router, default, maximum, hosts = runtime(data[f"dhcpd_{name}.conf"])
    check(router == old["option_routers"] and default == maximum == old["max_lease_time"],
          "現行 dhcpd 與設定檔不一致")
    actual = dict(cfg, LEASE_SEC=old["max_lease_time"])
    expected = dict(old)
    if step == "dhcp":
        expected["option_routers"] = target
    payload = combo(actual, expected)
    if step == "nas":
        current = interface(data["nm.conf"], name)[0]
        ipaddress.IPv4Address(current["default_gateway"])
        payload["interface_setting"] = dict(dhcp_interface=name, interface=name, gw=target,
            dns1=current["domain_name_server4_1"], dns2=current["domain_name_server4_2"],
            dns_type=1, ip=current["ip"], ip4_type="STATIC", mask=current["subnet_mask"],
            mtu=current["mtu"], speed=current["speed"])
    record_pid(folder, "before", pid(cfg))
    nas.apply(payload)
    record_pid(folder, "after", wait_verify(actual, (expected, reservations), hosts,
                                            target if step == "nas" else None))


STEPS = dict(cutover="preflight sync apply dhcp nas renew dns verify strict".split(),
             rollback="strict-off nas dhcp dns rollback renew".split())


def sequence(action, execute):
    failures = []
    for step in STEPS[action]:
        print("執行", step, flush=True)
        try:
            execute(step)
            print(step, "OK")
        except Exception as exc:
            print(step, "NG", str(exc) if isinstance(exc, Failure) else type(exc).__name__, file=sys.stderr)
            if action != "rollback":
                raise
            failures.append(step)
    check(not failures, "還原失敗項目 " + "、".join(failures))


def operate(cfg, config, action, dry_run, yes):
    validate(cfg)
    if dry_run:
        print("預覽", " → ".join(STEPS[action]))
        return
    leases.credential(cfg)
    if action == "preflight":
        return preflight(cfg)
    back = action == "rollback"
    target = cfg["JUMP"] if back else cfg["GW"]
    if not back:
        leases.hosts(cfg)
        if not yes:
            check(tty_read(f"切換至 {target}？輸入 yes 確認：", False) == "yes", "取消切換")
    backup = Path(cfg["BACKUP_DIR"]) / datetime.now().strftime("%Y%m%d-%H%M%S-%f-" + action)
    backup.mkdir(parents=True, mode=0o700)
    print("備份目錄", backup)
    nas = NAS(cfg)
    attempted = logged_in = False

    def execute(step):
        nonlocal attempted, logged_in
        if step == "preflight":
            preflight(cfg)
        elif step in ("dhcp", "nas"):
            if not attempted:
                attempted = True
                nas.login()
                logged_in = True
            check(logged_in, "NAS 尚未登入")
            gateway_write(cfg, nas, target, step, backup)
        elif step == "dns":
            dns(cfg, target, backup)
        elif step in ("renew", "verify"):
            check(leases.batch(dict(cfg, GW=target), leases.hosts(cfg), step, back), "主機驗證失敗")
        else:
            jump(cfg, step)
            if step == "strict":
                jump(cfg, "confirm")

    try:
        sequence(action, execute)
    except BaseException:
        print("還原指令", shlex.join([str(Path(__file__).with_name("cutover.sh")), "--config", str(config), "rollback"]), file=sys.stderr)
        raise
    finally:
        nas.logout()



def arguments(here):
    args = sys.argv[1:]
    usage = "用法：cutover.sh [--config 設定檔] prepare | restore-lease --seconds N | status | preflight | cutover [--yes] | rollback [--dry-run]"
    config = here.parent.parent / "conf/cutover.conf"
    if "--config" in args:
        i = args.index("--config")
        check(i + 1 < len(args), usage)
        config = Path(args[i + 1])
        del args[i:i + 2]
    if len(args) == 3 and args[:2] == ["restore-lease", "--seconds"]:
        check(args[2].isascii() and args[2].isdecimal() and 0 < int(args[2]) <= 2147483647, usage)
        return config, args[0], False
    if args and args[0] in STEPS:
        allowed = {"--dry-run", "--yes"} if args[0] == "cutover" else {"--dry-run"}
        check(set(args[1:]) <= allowed, usage)
        return config, args[0], "--dry-run" in args
    check(args in (["status"], ["preflight"], ["prepare"], ["prepare", "--dry-run"]), usage)
    return config, args[0], "--dry-run" in args


def main():
    here = Path(__file__).resolve().parent
    config, action, dry_run = arguments(here)
    cfg = read_kv(config)
    if action in STEPS or action == "preflight":
        try:
            return operate(cfg, config, action, dry_run, "--yes" in sys.argv)
        finally:
            if action == "rollback":
                print("要回到手機熱點，必須先把 SIM 插回手機。")
    if action == "restore-lease":
        cfg["LEASE_SEC"] = str(int(sys.argv[sys.argv.index("--seconds") + 1]))
    name = cfg["DHCP_IF"]
    backup = None
    if action != "status" and not dry_run:
        backup = Path(cfg["BACKUP_DIR"]) / datetime.now().strftime("%Y%m%d-%H%M%S-%f-" + action)
        backup.mkdir(parents=True, mode=0o700)
        print(f"備份目錄 {backup}", flush=True)
    data = snapshot(cfg, backup)
    before = interface(data["nm_dhcpd.conf"], name)
    old = before[0]
    router, default, maximum, hosts = runtime(data[f"dhcpd_{name}.conf"])
    if action == "status":
        print(f"{name} DHCP 閘道 {old['option_routers']}，租期 {old['max_lease_time']} 秒")
        print(f"dhcpd 閘道 {router}，預設及最長租期 {default}/{maximum} 秒，host 數 {hosts}")
        for table in ("route", "route-20002", "rule"):
            print(table, data[table].strip())
        print("dhcpd PID", pid(cfg))
        if cfg["JUMP_SSH"]:
            validate(cfg)
            jump(cfg, "status")
            print(leases.ssh(cfg, cfg["JUMP_SSH"], ["ip", "route", "show", "default"]))
            print(leases.ssh(cfg, cfg["JUMP_SSH"], ["systemctl", "show", "-p", "ActiveState",
                                                   "lab-nohairpin.service", "corp-routes.timer"]))
            records = leases.ssh(cfg, cfg["NAS_SSH"], ["cat", cfg["DNS_HOSTS"]], True)
            for line in records.splitlines():
                if cfg["GW_ALIAS"] in line.partition("#")[0].split()[1:]:
                    print("DNS", line)
            leases.batch(cfg, leases.hosts(cfg), "verify")
        return
    payload = combo(cfg, old)
    check(router == old["option_routers"], "現行 dhcpd 閘道與 NAS 設定不一致")
    if dry_run:
        print(json.dumps(payload, ensure_ascii=False, indent=2))
        print("寫入後檢查 API 結果、介面除 max_lease_time 外所有鍵、所有 reserved_ip、"
              "dhcpd 的 option routers、default-lease-time、max-lease-time、host 數及程序")
        return
    nas = NAS(cfg)
    try:
        nas.login()
        check(interface(remote(cfg, "cat /etc/config/nm_dhcpd.conf").decode(), name) == before,
              "登入期間設定已變動，停止寫入")
        try:
            record_pid(backup, "before", pid(cfg))
            nas.apply(payload)
            record_pid(backup, "after", wait_verify(cfg, before, hosts))
        except (Exception, KeyboardInterrupt):
            print(f"請先依備份 {backup} 核對其他欄位。僅還原原租期可執行", file=sys.stderr)
            print(f"{shlex.quote(str(here / 'cutover.sh'))} --config {shlex.quote(str(config))} "
                  f"restore-lease --seconds {old['max_lease_time']}",
                  file=sys.stderr)
            raise
    finally:
        nas.logout()
    print(f"讀回驗證通過，租期 {cfg['LEASE_SEC']} 秒，閘道維持 {router}")


def interrupted(signum, frame):
    raise KeyboardInterrupt


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGHUP, interrupted)
    try:
        main()
    except Failure as exc:
        sys.exit(f"錯誤：{exc}")
    except KeyError as exc:
        sys.exit(f"缺少必要欄位 {exc}")
    except (Exception, KeyboardInterrupt) as exc:
        sys.exit(f"執行失敗，請檢查設定、SSH 與 NAS 回應（{type(exc).__name__}）")
