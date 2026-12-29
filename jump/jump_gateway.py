import argparse
import copy
import fcntl
import hashlib
import ipaddress
import json
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path
import yaml

STATE = Path("/var/lib/lab-split/jump-gw-state")
SYSTEM = Path("/etc/systemd/system")
NETPLAN = Path("/etc/netplan")
SYSCTL = Path("/etc/sysctl.d/60-jump-gateway.conf")
UNIT = SYSTEM / "lab-nohairpin.service"
TIMER = "jump-gateway-rollback"
FIELDS = ("ipv4.routes", "ipv4.dns", "ipv4.dns-search", "ipv4.dns-priority")


def require(ok, message):
    if not ok:
        raise ValueError(message)


def config(path):
    cfg = dict(GW_METRIC="40", GW_DNS_PRIORITY="-50", CORP_NETPLAN="none",
               CORP_SRC_RULE_PRIORITY="215", CORP_SRC_TABLE="217", ROLLBACK_MIN="15", SETTLE_SEC="3")
    keys = set(cfg).union("LAB_MAC LAB_CON LAB_NET GW GW_DNS UPLINK_CON CORP_IF CORP_ADDR CORP_NETS PROBE_IP PROBE_NAME PROBE_UNIT".split())
    for line in path.read_text().splitlines():
        if not line.strip():
            continue
        key, sep, value = line.partition("=")
        require(key in keys and sep and re.fullmatch(r"[a-zA-Z0-9_./: ,@-]+", value), "設定格式錯誤")
        cfg[key] = value
    require(re.fullmatch(r"(?:[\da-fA-F]{2}:){5}[\da-fA-F]{2}", cfg["LAB_MAC"]), "MAC 錯誤")
    for key in ("PROBE_UNIT", "CORP_IF", "PROBE_NAME"):
        require(re.fullmatch(r"[\w][\w.-]*", cfg[key]), key)
    for key in ("LAB_CON", "UPLINK_CON"):
        require(not cfg[key].startswith("-"), key)
    for key in ("GW_DNS", "PROBE_IP"):
        ipaddress.IPv4Address(cfg[key])
    require(ipaddress.IPv4Address(cfg["GW"]) in ipaddress.IPv4Network(cfg["LAB_NET"]), "閘道不在實驗室")
    for net in cfg["CORP_NETS"].split(","):
        ipaddress.IPv4Network(net)
    require(0 < int(cfg["GW_METRIC"]) < 50 and int(cfg["SETTLE_SEC"]) >= 0 and int(cfg["ROLLBACK_MIN"]) > 0, "計時或路由錯誤")
    int(cfg["GW_DNS_PRIORITY"])
    if cfg["CORP_NETPLAN"] != "none":
        require(re.fullmatch(r"/etc/netplan/[\w.-]+\.yaml", cfg["CORP_NETPLAN"]), "netplan 路徑錯誤")
        ipaddress.IPv4Address(cfg["CORP_ADDR"])
        for k in ("CORP_SRC_RULE_PRIORITY", "CORP_SRC_TABLE"):
            require(cfg[k].isdigit() and int(cfg[k]) > 0, k)
    cfg["path"] = str(path.resolve())
    return cfg


def run(*args, optional=False, data=None):
    result = subprocess.run(args, text=True, input=data, stdout=subprocess.PIPE, timeout=75)
    if result.returncode:
        if optional:
            return None
        raise ValueError(f"指令失敗 {' '.join(args)}")
    return result.stdout.strip()


def strip_policy(doc, cfg):
    table = int(cfg["CORP_SRC_TABLE"])
    prio = int(cfg["CORP_SRC_RULE_PRIORITY"])
    eth = doc["network"]["ethernets"][cfg["CORP_IF"]]
    for key in ("routes", "routing-policy"):
        matches = []
        for item in eth[key]:
            if str(item.get("table")) != str(table):
                continue
            if key == "routes":
                match = item.get("to") in ("default", "0.0.0.0/0")
            else:
                match = (item.get("from") in (cfg["CORP_ADDR"], cfg["CORP_ADDR"] + "/32")
                         and str(item.get("priority")) == str(prio) and "mark" not in item)
            if match:
                matches.append(item)
        require(len(matches) == 1, f"{key} 找不到唯一目標")
        eth[key].remove(matches[0])


def reapply(dev, con):
    if run("nmcli", "device", "reapply", dev, optional=True) is None:
        run("nmcli", "connection", "up", con)


def netplan(cfg, restore=False):
    if cfg["CORP_NETPLAN"] == "none":
        return
    path = Path(cfg["CORP_NETPLAN"])
    original = (STATE.resolve() / "original.yaml").read_bytes()
    doc = yaml.safe_load(original)
    expected = copy.deepcopy(doc)
    strip_policy(expected, cfg)
    current = yaml.safe_load(path.read_bytes())
    require(current in (doc, expected), "netplan 已有其他變更")
    target = doc if restore else expected
    raw = original if restore else yaml.safe_dump(expected, sort_keys=False).encode()
    require(yaml.safe_load(raw) == target, "netplan 其他內容異動")
    if path.read_bytes() != raw:
        tmp = path.with_suffix(".tmp")
        shutil.copy2(path, tmp)
        tmp.write_bytes(raw)
        tmp.replace(path)
    require(yaml.safe_load(path.read_bytes()) == target, "netplan 讀回失敗")
    dev = cfg["CORP_IF"]
    con = run("nmcli", "-g", "GENERAL.CONNECTION", "device", "show", dev)
    run("netplan", "generate")
    run("nmcli", "connection", "reload")
    reapply(dev, con)
    rule = re.search(r"^" + cfg["CORP_SRC_RULE_PRIORITY"] + ":", run("ip", "rule"), re.M)
    routes = run("ip", "route", "show", "table", "all")
    table = re.search(r"\btable " + cfg["CORP_SRC_TABLE"] + r"\b", routes)
    require(bool(rule) == bool(table) == restore, "公司來源路由讀回不符")


def normalize(text):
    text = re.sub(r"counter packets \d+ bytes \d+", "counter", text)
    return re.sub(r"(set corp_dyn\s*\{[^{}]*?)\s*elements\s*=\s*\{[^{}]*\}", r"\1", text)


def protected(cfg):
    result = {}
    for file in NETPLAN.glob("*.yaml"):
        if str(file) != cfg["CORP_NETPLAN"]:
            result[str(file)] = hashlib.sha256(file.read_bytes()).hexdigest()
    for name in ("lab_egress", "lab_split", "lab_guard"):
        text = normalize(run("nft", "list", "table", "inet", name))
        result[name] = hashlib.sha256(text.encode()).hexdigest()
    result["sshd"] = hashlib.sha256(run("sshd", "-T").encode()).hexdigest()
    return result


def settings(con, field):
    return run("nmcli", "-e", "no", "-g", field, "connection", "show", con)


def redirects(cfg):
    return [f"net.ipv4.conf.{dev}.send_redirects" for dev in ("all", cfg["LAB_IF"])]


def dropin(cfg):
    return SYSTEM / (cfg["PROBE_UNIT"] + ".d") / "50-jump-gateway.conf"


def route_value(raw):
    if "{" not in raw:
        return raw
    values = []
    for item in re.findall(r"\{([^{}]+)\}", raw):
        attrs = dict(part.strip().split(" = ") for part in item.split(","))
        ip = attrs.pop("ip")
        gw = attrs.pop("nh", "0.0.0.0")
        metric = attrs.pop("mt", "-1")
        require(not attrs, "無法安全還原特殊路由")
        values.append(f"{ip} {gw}" + ("" if metric == "-1" else " " + metric))
    require(values, "無法解析原路由")
    return ",".join(values)


def snapshot(cfg):
    if STATE.exists():
        return
    require(not SYSCTL.exists() and not dropin(cfg).exists(), "切換檔案已存在")
    directory = STATE.parent / f"jump-gw-{time.time_ns()}"
    directory.mkdir(mode=0o700, parents=True)
    lab, up = cfg["LAB_CON"], cfg["UPLINK_CON"]
    for name, args in dict(nft="nft list ruleset", rules="ip rule", routes="ip route show table all",
                           dns="resolvectl status").items():
        (directory / name).write_text(run(*args.split()))
    for name, con in (("lab", lab), ("uplink", up)):
        (directory / name).write_text(run("nmcli", "-t", "connection", "show", con))
    fields = {key: settings(lab, key) for key in FIELDS}
    route_value(fields["ipv4.routes"])
    state = dict(fields=fields, auto=settings(up, "connection.autoconnect"),
                 active=active(up), redirects=[run("sysctl", "-n", key) for key in redirects(cfg)],
                 hashes=protected(cfg))
    if cfg["CORP_NETPLAN"] != "none":
        shutil.copy2(cfg["CORP_NETPLAN"], directory / "original.yaml")
        strip_policy(yaml.safe_load((directory / "original.yaml").read_bytes()), cfg)
    (directory / "state").write_text(json.dumps(state))
    STATE.symlink_to(directory)


def active(con):
    return con in run("nmcli", "-e", "no", "-g", "NAME", "connection", "show", "--active").splitlines()


def strict_off():
    if UNIT.exists():
        run("systemctl", "disable", "--now", UNIT.name)
        UNIT.unlink()
        run("systemctl", "daemon-reload")
    if "table inet lab_nohairpin" in run("nft", "list", "tables").splitlines():
        run("nft", "delete", "table", "inet", "lab_nohairpin")


def strict(cfg):
    dev = cfg["LAB_IF"]
    rule = f"""table inet lab_nohairpin
delete table inet lab_nohairpin
table inet lab_nohairpin {{
 chain forward {{
  type filter hook forward priority filter - 20; policy accept;
  iifname "{dev}" oifname "{dev}" ip daddr != {cfg['LAB_NET']} reject
 }}
}}
"""
    run("nft", "-f", "-", data=rule)
    require("reject" in run("nft", "list", "table", "inet", "lab_nohairpin"), "拒絕規則未生效")


def enable(cfg):
    require(STATE.exists(), "切換快照不存在，請檢查是否已自動還原")
    default(cfg)
    UNIT.write_text(f"""[Unit]
After=network-online.target nftables.service
Wants=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/bin/python3 "{Path(__file__).resolve()}" --config "{cfg['path']}" load
[Install]
WantedBy=multi-user.target
""")
    run("systemctl", "daemon-reload")
    run("systemctl", "enable", UNIT.name)
    run("systemctl", "restart", UNIT.name)
    require("reject" in run("nft", "list", "table", "inet", "lab_nohairpin"), "拒絕規則未生效")


def confirm():
    if run("systemctl", "is-active", TIMER + ".timer", optional=True):
        run("systemctl", "stop", TIMER + ".timer")


def rollback(cfg):
    failures = []
    def attempt(fn, *args):
        try:
            fn(*args)
        except Exception as exc:
            failures.append(str(exc))
    attempt(strict_off)
    if STATE.exists():
        state = json.loads((STATE / "state").read_text())
        lab, up = cfg["LAB_CON"], cfg["UPLINK_CON"]
        for key, val in state["fields"].items():
            attempt(run, "nmcli", "connection", "modify", lab, key, route_value(val) if key == "ipv4.routes" else val)
        attempt(reapply, cfg["LAB_IF"], lab)
        attempt(netplan, cfg, True)
        attempt(run, "nmcli", "connection", "modify", up, "connection.autoconnect", state["auto"])
        if state["active"]:
            if run("nmcli", "connection", "up", up, optional=True) is None:
                print("警告：手機熱點未上線，請將 SIM 插回手機")
        elif active(up):
            attempt(run, "nmcli", "connection", "down", up)
        for path in (dropin(cfg), SYSCTL):
            path.unlink(missing_ok=True)
        attempt(run, "systemctl", "daemon-reload")
        for key, value in zip(redirects(cfg), state["redirects"]):
            attempt(run, "sysctl", "-w", key + "=" + value)
        for key, expected in state["fields"].items():
            attempt(require, settings(lab, key) == expected, f"{key} 還原讀回不符")
        attempt(require, settings(up, "connection.autoconnect") == state["auto"], "熱點自動連線還原讀回不符")
        if not failures:
            STATE.unlink()
    attempt(confirm)
    require(not failures, "還原失敗 " + "、".join(failures))


def default(cfg):
    text = run("ip", "route", "show", "default")
    require(any(line.split()[:5] == ["default", "via", cfg["GW"], "dev", cfg["LAB_IF"]]
                for line in text.splitlines()), "預設路由沒有生效")


def verify(cfg):
    dev = cfg["LAB_IF"]
    default(cfg)
    probe = cfg["PROBE_IP"]
    require(f"via {cfg['GW']} dev {dev} " in run("ip", "route", "get", probe) + " ", "外網路由錯誤")
    run("curl", "-fsS", "-m", "8", "--interface", dev, "https://" + probe, "-o", "/dev/null")
    corp = next(iter(ipaddress.IPv4Network(cfg["CORP_NETS"].split(",")[0]).hosts()))
    require(f"dev {cfg['CORP_IF']} " in run("ip", "route", "get", str(corp)) + " ", "公司路由錯誤")
    run("resolvectl", "query", cfg["PROBE_NAME"])
    if STATE.exists():
        require(protected(cfg) == json.loads((STATE / "state").read_text())["hashes"], "防火牆或 sshd 改變")


def apply(cfg):
    confirm()
    run("systemd-run", "--collect", "--unit=" + TIMER, "--on-active=" + cfg["ROLLBACK_MIN"] + "m",
        "/usr/bin/python3", str(Path(__file__).resolve()), "--config", cfg["path"], "rollback")
    try:
        snapshot(cfg)
        lab, dev, up = cfg["LAB_CON"], cfg["LAB_IF"], cfg["UPLINK_CON"]
        run("nmcli", "connection", "modify", lab, "+ipv4.routes", f"0.0.0.0/0 {cfg['GW']} {cfg['GW_METRIC']}",
            "+ipv4.dns", cfg["GW_DNS"], "+ipv4.dns-search", "~.", "ipv4.dns-priority", cfg["GW_DNS_PRIORITY"])
        reapply(dev, lab)
        time.sleep(int(cfg["SETTLE_SEC"]))
        default(cfg)
        netplan(cfg)
        run("nmcli", "connection", "modify", up, "connection.autoconnect", "no")
        if active(up):
            run("nmcli", "connection", "down", up)
        require(not active(up) and settings(up, "connection.autoconnect") == "no", "熱點仍啟用")
        file = dropin(cfg)
        file.parent.mkdir(exist_ok=True)
        file.write_text(f"[Service]\nEnvironment=UPLINK_IF={dev}\n")
        run("systemctl", "daemon-reload")
        run("systemctl", "start", cfg["PROBE_UNIT"])
        require(run("systemctl", "show", "-p", "ExecMainStatus", "--value", cfg["PROBE_UNIT"]) == "0", "監控 NG")
        SYSCTL.write_text("".join(key + "=0\n" for key in redirects(cfg)))
        run("sysctl", "-p", str(SYSCTL))
        verify(cfg)
    except BaseException:
        rollback(cfg)
        raise


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", type=Path, default=Path("/etc/lab-split/jump-gateway.conf"))
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("action", choices=["apply", "check", "confirm", "strict", "strict-off", "rollback", "load"])
    args = parser.parse_args()
    cfg = config(args.config)
    if args.dry_run:
        print("預覽", args.action, cfg["LAB_CON"], cfg["GW"], cfg["CORP_NETPLAN"])
        return
    require(os.geteuid() == 0, "需要 root")
    if args.action in ("strict-off", "confirm"):
        with open("/run/jump-gateway.lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            if args.action == "strict-off":
                return strict_off()
            require(STATE.exists(), "找不到切換快照")
            return confirm()
    devices = [p.parent.name for p in Path("/sys/class/net").glob("*/address")
               if p.read_text().strip().lower() == cfg["LAB_MAC"].lower()]
    require(len(devices) == 1 and re.fullmatch(r"[\w.-]+", devices[0]), "找不到唯一實驗室介面")
    cfg["LAB_IF"] = devices[0]
    if args.action == "load":
        return strict(cfg)
    with open("/run/jump-gateway.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        {"apply": apply, "check": verify, "strict": enable, "rollback": rollback}[args.action](cfg)
    print(args.action, "OK")


if __name__ == "__main__":
    os.umask(0o077)
    os.environ["LC_ALL"] = "C"
    try:
        main()
    except Exception as error:
        sys.exit(f"跳板機 NG：{error}")
