import argparse
import csv
import hashlib
import http.client
import base64
import fcntl
import ipaddress
import json
import os
import re
import shutil
import ssl
import stat
import subprocess
import sys
import time
import urllib.request
from pathlib import Path
from urllib.parse import urlencode

IP = ipaddress.IPv4Address
Net = ipaddress.IPv4Network
PRIVATE = [Net((n, bits)) for n, bits in [(0x0a000000, 8), (0xac100000, 12), (0xc0a80000, 16)]]
ROOT = Path("/etc/lab-split")
CONF = ROOT / "corp-routes.conf"
LOCK = Path("/run/corp-routes.lock")
STATE = Path("/var/lib/lab-split/corp-routes.json")
METRIC = Path("/var/lib/node-exporter-textfile/corp_routes.prom")
SYSTEM = Path("/etc/systemd/system")
SET = ["inet", "lab_egress", "corp_dyn"]


def config(path):
    cfg = dict(ROUTE_PREFIX="corp-", GRACE_SEC="3600", MAX_ROUTES="60", FULL_SEC="3600",
               FAIL_ALERT="5", CORP_NETS_FILE="/etc/lab-split/corp-nets.csv", ROUTER_CACERT="", ROUTER_FPR="")
    allowed = set(cfg).union("GW JUMP LAB_NET ROUTER_USER ROUTER_PW_FILE".split())
    for line in path.read_text().splitlines():
        if not line.strip():
            continue
        k, sep, v = line.partition("=")
        if k in ("CORP_NETS", "EXTRA_ROUTES"):
            raise ValueError("CORP_NETS/EXTRA_ROUTES 已改用 CORP_NETS_FILE")
        if not sep or k not in allowed or re.search(r"""["'`$;\\\x00-\x1f]""", v):
            raise ValueError("設定檔格式錯誤")
        cfg[k] = v
    Net(cfg["LAB_NET"])
    for k in ("GW", "JUMP"):
        IP(cfg[k])
    for k in ("GRACE_SEC", "MAX_ROUTES", "FULL_SEC", "FAIL_ALERT"):
        if not cfg[k].isdigit() or int(cfg[k]) < 1:
            raise ValueError(k)
    if not re.fullmatch(r"[\w-]+", cfg["ROUTE_PREFIX"]) or not cfg["ROUTER_USER"] or not Path(cfg["ROUTER_PW_FILE"]).is_absolute():
        raise ValueError("路由名稱或帳密設定錯誤")
    cfg["networks"] = read_networks(Path(cfg["CORP_NETS_FILE"]), int(cfg["MAX_ROUTES"]))
    trust(cfg)
    return cfg


def read_networks(path, limit):
    if not path.is_absolute():
        raise ValueError("CORP_NETS_FILE 必須是絕對路徑")
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, encoding="utf-8-sig", newline="") as f:
        mode = os.fstat(fd).st_mode
        if not stat.S_ISREG(mode) or mode & 0o022:
            raise ValueError("公司網段必須是一般檔案且群組與其他人不可寫")
        rows = csv.reader(f, strict=True)
        if next(rows, None) != ["網段", "用途", "申請人", "日期", "備註"]:
            raise ValueError("公司網段 CSV 表頭錯誤")
        nets = set()
        for row in rows:
            if len(row) != 5:
                raise ValueError(f"第 {rows.line_num} 行欄數錯誤")
            net = Net(row[0])
            if net in nets:
                raise ValueError(f"網段重複 {net}")
            nets.add(net)
            if len(nets) > limit:
                raise ValueError("固定路由超過 MAX_ROUTES")
        if not nets:
            raise ValueError("公司網段名單不可為空")
        return sorted(nets)


def fixed(cfg):
    return cfg["networks"]


def log(message, level="info"):
    subprocess.run(["logger", "-t", "corp-routes", "-p", f"daemon.{level}", message], check=True)


def secret(path):
    with open(path, "rb") as f:
        st = os.fstat(f.fileno())
        data = f.read().rstrip(b"\r\n")
        if st.st_uid or stat.S_IMODE(st.st_mode) != 0o600 or not stat.S_ISREG(st.st_mode) or not data or b"\n" in data:
            raise ValueError("路由器密碼檔錯誤")
        return data.decode()


def trust(cfg):
    pin = cfg["ROUTER_FPR"]
    if pin:
        if not re.fullmatch(r"[a-fA-F0-9]{64}|(?:[a-fA-F0-9]{2}:){31}[a-fA-F0-9]{2}", pin):
            raise ValueError("ROUTER_FPR 格式錯誤")
    elif not cfg["ROUTER_CACERT"]:
        raise ValueError("需要 ROUTER_CACERT 或 ROUTER_FPR")
    return pin.replace(":", "").lower()


class HTTPS(urllib.request.HTTPSHandler):
    def __init__(self, context, pin):
        super().__init__(context=context)
        self.pin = pin

    def https_open(self, req):
        pin = self.pin

        class Connection(http.client.HTTPSConnection):
            def connect(self):
                super().connect()
                if pin and hashlib.sha256(self.sock.getpeercert(True)).hexdigest() != pin:
                    self.close()
                    raise ssl.SSLError("路由器指紋不符")

        return self.do_open(Connection, req, context=self._context)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        raise ValueError("拒絕路由器重新導向")


class Router:
    def __init__(self, cfg):
        self.cfg = cfg
        host = cfg["GW"]
        self.url = host if host.startswith("http://127.0.0.1:") else "https://" + host
        ca = cfg["ROUTER_CACERT"]
        ctx = ssl.create_default_context(cafile=ca) if ca else ssl._create_unverified_context()
        self.client = urllib.request.build_opener(urllib.request.ProxyHandler({}),
            urllib.request.HTTPCookieProcessor(), NoRedirect(), HTTPS(ctx, trust(cfg)))
        self.key = ""

    def call(self, method, oid="", body=None, index=None):
        params = {}
        headers = {"Content-Type": "application/json"}
        path = "/UserLogin"
        if self.key:
            path = "/cgi-bin/UserLogout"
            headers["CSRFToken"] = self.key
            if oid:
                path = "/cgi-bin/DAL"
                params["oid"] = oid
            if method != "GET":
                params["sessionkey"] = self.key
            if index is not None:
                params["Index"] = index
            path += "?" + urlencode(params)
        data = json.dumps(body).encode() if body else b"" if method == "POST" else None
        req = urllib.request.Request(self.url + path, data, headers, method=method)
        with self.client.open(req, timeout=15) as response:
            if "Logout" in path:
                return
            result = json.load(response)
        if method != "GET":
            self.key = result["sessionkey"]
            if not self.key:
                raise ValueError("路由器工作階段失效")
        if method == "GET":
            if not isinstance(result["Object"], list):
                raise ValueError("路由器讀取格式錯誤")
            return result["Object"]

    def __enter__(self):
        pw = secret(self.cfg["ROUTER_PW_FILE"])
        self.call("POST", body=dict(Input_Account=self.cfg["ROUTER_USER"],
            Input_Passwd=base64.b64encode(pw.encode()).decode(), currLang="en",
            RememberPassword=0, SHA512_password=False))
        return self

    def __exit__(self, *args):
        try:
            self.call("POST")
        except Exception:
            log("路由器登出失敗", "warning")


def reconcile(api, cfg, targets):
    prefix = cfg["ROUTE_PREFIX"]
    def diff():
        missing = set(targets)
        remove = []
        for row in api.call("GET", "static_route"):
            if not row["Name"].startswith(prefix):
                continue
            network = None
            try:
                network = str(Net((row["DestIPAddress"], row["DestSubnetMask"])))
            except (KeyError, ValueError):
                pass
            if network in missing and row.get("Enable") and row.get("GatewayIPAddress") == cfg["JUMP"]:
                missing.remove(network)
            else:
                remove.append(int(row["Index"]))
        return sorted(remove, reverse=True), sorted(missing)

    remove, missing = diff()
    for index in remove:
        if index < 1:
            raise ValueError("路由索引錯誤")
        api.call("DELETE", "static_route", index=index)
        log(f"刪除路由 {index}")
    for target in missing:
        net = Net(target)
        api.call("POST", "static_route", dict(Enable=True, Name=f"{prefix}{int(net.network_address):08x}-{net.prefixlen}",
            IPType=0, ipver="IPv4", DestIPAddress=str(net.network_address), DestSubnetMask=str(net.netmask),
            UseGateIpAddr=True, GatewayIPAddress=cfg["JUMP"], DestIPAddress_v6="", DestIPPrefix="",
            NextHop="", DestIPPrefixLen=1, Interface="IP.Interface.1"))
        log(f"加入路由 {net}")
    if (remove or missing) and diff() != ([], []):
        raise ValueError("路由讀回不符")


def desired(cfg, seen, live, now):
    nets = fixed(cfg)
    excluded = nets + [Net(cfg["LAB_NET"]), Net(cfg["GW"]), Net(cfg["JUMP"])]
    def eligible(ip):
        addr = IP(ip)
        return any(addr in n for n in PRIVATE) and not any(addr in n for n in excluded)
    for ip in live:
        if eligible(ip):
            item = seen.setdefault(ip, dict(first=now))
            item["last"] = now
            item.pop("missing", None)
    for ip in list(seen):
        if not eligible(ip) or (ip not in live and now - seen[ip].setdefault("missing", now) >= int(cfg["GRACE_SEC"])):
            del seen[ip]
    recent = sorted(seen, key=lambda ip: (-seen[ip]["last"], ip))
    limit = int(cfg["MAX_ROUTES"]) - len(nets)
    if len(recent) > limit:
        log("超過路由上限，略過較舊位址 " + ", ".join(recent[limit:]), "warning")
    return [str(n) for n in nets] + sorted(ip + "/32" for ip in recent[:limit])


def sync(cfg, state, now, full=False):
    raw = subprocess.check_output(["nft", "-j", "list", "set", *SET])
    rows = next(x["set"] for x in json.loads(raw)["nftables"] if "set" in x)
    live = set()
    for elem in rows.get("elem", []):
        obj = elem["elem"] if isinstance(elem, dict) else dict(val=elem)
        live.add(obj["val"])
    seen = state.setdefault("seen", {})
    targets = desired(cfg, seen, live, now)
    signature = [cfg["GW"], cfg["JUMP"], cfg["ROUTE_PREFIX"], targets]
    if full or state.get("signature") != signature or now - state.get("success", 0) >= int(cfg["FULL_SEC"]) or state.get("failures"):
        with Router(cfg) as api:
            reconcile(api, cfg, targets)
        state.update(signature=signature, success=now, count=len(targets))


def write(path, text, mode):
    if not path.parent.exists():
        path.parent.mkdir(parents=True, mode=0o755)
        path.parent.chmod(0o755)
    tmp = path.with_suffix(".tmp")
    with tmp.open("w") as f:
        f.write(text)
        f.flush()
        os.fchmod(f.fileno(), mode)
        os.fsync(f.fileno())
    tmp.replace(path)


class SyncFailure(ValueError):
    pass


def read_state():
    def nonnegative(value):
        return type(value) is int and value >= 0

    state = json.loads(STATE.read_text())
    if not isinstance(state, dict) or not nonnegative(state.get("failures")):
        raise ValueError
    alerted = state.get("alerted", False)
    if type(alerted) is not bool or (alerted and state["failures"] == 0):
        raise ValueError
    if not all(nonnegative(state.get(key, 0)) for key in ("count", "success", "since")):
        raise ValueError
    if state.get("since", 0) > 4294967295:
        raise ValueError
    seen = state.get("seen", {})
    if not isinstance(seen, dict):
        raise ValueError
    for ip, item in seen.items():
        IP(ip)
        if not isinstance(item, dict) or not nonnegative(item.get("last")):
            raise ValueError
        if not all(nonnegative(item.get(key, 0)) for key in ("first", "missing")):
            raise ValueError
    return state


def alert_time(timestamp):
    return time.strftime("%Y-%m-%d %H:%M", time.localtime(timestamp))


def track(cfg, full=False):
    try:
        state = read_state()
    except FileNotFoundError:
        state = {}
    except (OSError, ValueError):
        state = {}
        log("狀態檔損毀已重建", "warning")
    failures = state.get("failures", 0)
    state.setdefault("alerted", False)
    now = int(time.time())
    if failures:
        state.setdefault("since", now)
    notice = None
    try:
        sync(cfg, state, now, full)
    except Exception:
        failures += 1
        state["failures"] = failures
        if failures == 1:
            state["since"] = now
        if failures >= int(cfg["FAIL_ALERT"]) and not state["alerted"]:
            notice = f"Corp routes sync failing: {failures} failures in a row since {alert_time(state['since'])}.", "err"
            state["alerted"] = True
        else:
            notice = f"路由同步連續失敗 {failures} 次", "info"
        raise SyncFailure from None
    else:
        if state["alerted"]:
            notice = f"Corp routes sync recovered at {alert_time(now)} (failing since {alert_time(state['since'])}).", "err"
        elif failures:
            notice = "路由同步已恢復", "info"
        state.update(failures=0, alerted=False)
        state.pop("since", None)
    finally:
        write(STATE, json.dumps(state), 0o600)
        if notice:
            log(*notice)
        write(METRIC, f"""corp_routes_sync_ok {int(not state['failures'])}
corp_routes_consecutive_failures {state['failures']}
corp_routes_count {state.get('count', 0)}
corp_routes_last_success_timestamp_seconds {state.get('success', 0)}
""", 0o644)


def install(path, remove):
    timer = SYSTEM / "corp-routes.timer"
    service = SYSTEM / "corp-routes.service"
    script = ROOT / "corp_routes.py"
    if remove:
        for item in (timer, service):
            item.unlink(missing_ok=True)
    else:
        ROOT.mkdir(exist_ok=True)
        for src, dst in ((path, CONF), (Path(__file__), script)):
            if src.resolve() != dst.resolve():
                shutil.copyfile(src, dst)
                dst.chmod(0o600)
        write(service, f"[Service]\nType=oneshot\nSuccessExitStatus=75\nExecStart=/usr/bin/python3 {script} sync\n", 0o644)
        write(timer, "[Timer]\nOnBootSec=1min\nOnUnitActiveSec=1min\nAccuracySec=1s\n[Install]\nWantedBy=timers.target\n", 0o644)
    subprocess.run(["systemctl", "daemon-reload"], check=True)
    if remove:
        script.unlink(missing_ok=True)
    else:
        subprocess.run(["systemctl", "enable", "--now", timer.name], check=True)


def uninstall(cfg):
    try:
        signature = json.loads(STATE.read_text()).get("signature")
    except (FileNotFoundError, ValueError):
        signature = None
    if signature is not None and (signature[0] != cfg["GW"] or signature[2] != cfg["ROUTE_PREFIX"]):
        sys.exit("GW 或 ROUTE_PREFIX 與上次同步不同，請先改回原設定再移除")
    timer = SYSTEM / "corp-routes.timer"
    service = SYSTEM / "corp-routes.service"
    if timer.exists():
        subprocess.run(["systemctl", "disable", "--now", timer.name], check=True)
    if service.exists():
        subprocess.run(["systemctl", "stop", service.name], check=True)
    with LOCK.open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        with Router(cfg) as api:
            reconcile(api, cfg, [])
        STATE.unlink(missing_ok=True)
        METRIC.unlink(missing_ok=True)
        install(CONF, True)
        log("已移除受管路由、狀態檔與 metric")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("action", choices=["sync", "status", "router-status", "install", "uninstall"])
    p.add_argument("--config", type=Path, default=CONF)
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--full", action="store_true")
    args = p.parse_args()
    try:
        cfg = config(args.config)
    except (ValueError, csv.Error, OSError, KeyError) as exc:
        sys.exit(f"設定錯誤（{exc}）")
    if args.dry_run:
        print("預覽固定路由", *fixed(cfg), "動態路由合計上限", cfg["MAX_ROUTES"])
        return
    if os.geteuid():
        sys.exit("需要 root")
    if args.action == "install":
        return install(args.config, False)
    if args.action == "uninstall":
        return uninstall(cfg)
    with LOCK.open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if args.action == "sync":
            if not Path(__file__).exists():
                sys.exit("corp_routes.py 已移除，取消同步")
            track(cfg, args.full)
        else:
            with Router(cfg) as api:
                row = api.call("GET", "cellwan_status")[0]
                sim, link = row["USIM_Status"], row["INTF_Status"]
                print("SIM", sim, "介面", link)
                if args.action == "status":
                    print(json.dumps(api.call("GET", "static_route"), ensure_ascii=False))
                elif link != "Up" or not sim or re.search("NO_SIM|ERROR|FAIL|INVALID|UNKNOWN|LOCK|PIN|PUK|NOT_READY", sim, re.I):
                    sys.exit("SIM 尚未就緒")


if __name__ == "__main__":
    os.umask(0o077)
    try:
        main()
    except SyncFailure:
        print("路由同步失敗", file=sys.stderr)
        sys.exit(75)
    except Exception as exc:
        sys.exit(f"路由器操作失敗（{type(exc).__name__}）")
