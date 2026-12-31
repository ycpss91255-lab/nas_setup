import argparse
import copy
import fcntl
import hashlib
import ipaddress
import json
import logging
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
RESOLVED = Path("/etc/systemd/resolved.conf.d/90-jump-gateway.conf")
UPLINK = Path("/etc/default/lab-split")
DISPATCH = Path("/etc/NetworkManager/dispatcher.d/92-lab-nohairpin")
SRC_DISPATCH = Path("/etc/NetworkManager/dispatcher.d/91-lab-corp-src")
ROUTES_TIMER = "corp-routes.timer"
PROBE_TIMER = "lab-uplink-probe.timer"
FIELDS = ("ipv4.never-default", "ipv4.gateway", "ipv4.route-metric")


def target(cfg):
    return dict(zip(FIELDS, ("no", cfg["GW"], cfg["GW_METRIC"])))


def options(fields):
    return [part for pair in fields.items() for part in pair]


def require(ok, message):
    if not ok:
        raise ValueError(message)


def config(path):
    cfg = dict(GW_METRIC="40", CORP_NETPLAN="none",
               CORP_SRC_RULE_PRIORITY="215", CORP_SRC_TABLE="217", ROLLBACK_MIN="15", SETTLE_SEC="3")
    keys = set(cfg).union("LAB_MAC LAB_CON LAB_NET GW JUMP_DNS CORP_NAME UPLINK_CON CORP_IF CORP_ADDR CORP_NETS PROBE_IP PROBE_NAME PROBE_UNIT".split())
    for line in path.read_text().splitlines():
        if not line.strip():
            continue
        key, sep, value = line.partition("=")
        require(key in keys and sep and re.fullmatch(r"[a-zA-Z0-9_./: ,@-]+", value), "設定格式錯誤")
        cfg[key] = value
    require(re.fullmatch(r"(?:[\da-fA-F]{2}:){5}[\da-fA-F]{2}", cfg["LAB_MAC"]), "MAC 錯誤")
    for key in ("PROBE_UNIT", "CORP_IF", "PROBE_NAME", "CORP_NAME"):
        require(re.fullmatch(r"[\w][\w.-]*", cfg[key]), key)
    for key in ("LAB_CON", "UPLINK_CON"):
        require(not cfg[key].startswith("-"), key)
    for key in ("JUMP_DNS", "PROBE_IP"):
        ipaddress.IPv4Address(cfg[key])
    require(ipaddress.IPv4Address(cfg["GW"]) in ipaddress.IPv4Network(cfg["LAB_NET"]), "閘道不在實驗室")
    for net in cfg["CORP_NETS"].split(","):
        ipaddress.IPv4Network(net)
    require(0 < int(cfg["GW_METRIC"]) < 50 and int(cfg["SETTLE_SEC"]) >= 0 and int(cfg["ROLLBACK_MIN"]) > 0, "計時或路由錯誤")
    if cfg["CORP_NETPLAN"] != "none":
        require(re.fullmatch(r"/etc/netplan/[\w.-]+\.yaml", cfg["CORP_NETPLAN"]), "netplan 路徑錯誤")
        if cfg["CORP_ADDR"] != "auto":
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
    for key in ("routes",) if cfg["CORP_ADDR"] == "auto" else ("routes", "routing-policy"):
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


def readd(current, doc, expected, cfg):
    merged = copy.deepcopy(current)
    eth = merged["network"]["ethernets"][cfg["CORP_IF"]]
    for key in ("routes", "routing-policy"):
        old = doc["network"]["ethernets"][cfg["CORP_IF"]].get(key, [])
        kept = expected["network"]["ethernets"][cfg["CORP_IF"]].get(key, [])
        for item in old:
            if item not in kept and item not in eth.setdefault(key, []):
                eth[key].append(item)
    return merged


def source_dispatcher(cfg, restore):
    if cfg["CORP_ADDR"] != "auto":
        return
    saved = STATE / "corp-src-dispatcher"
    if restore:
        if saved.exists():
            shutil.move(str(saved), str(SRC_DISPATCH))
            SRC_DISPATCH.chmod(0o755)
        if SRC_DISPATCH.exists():
            run(str(SRC_DISPATCH), cfg["CORP_IF"], "up")
        return
    if SRC_DISPATCH.exists():
        shutil.move(str(SRC_DISPATCH), str(saved))
    prio = cfg["CORP_SRC_RULE_PRIORITY"]
    for _ in range(16):
        if not any(line.startswith(prio + ":") for line in run("ip", "rule").splitlines()):
            break
        run("ip", "-4", "rule", "del", "pref", prio)


def netplan(cfg, restore=False):
    if cfg["CORP_NETPLAN"] == "none":
        return
    path = Path(cfg["CORP_NETPLAN"])
    original = (STATE.resolve() / "original.yaml").read_bytes()
    doc = yaml.safe_load(original)
    expected = copy.deepcopy(doc)
    strip_policy(expected, cfg)
    current = yaml.safe_load(path.read_bytes())
    if restore and current not in (doc, expected):
        target = readd(current, doc, expected, cfg)
        raw = yaml.safe_dump(target, sort_keys=False).encode()
    else:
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
    source_dispatcher(cfg, restore)
    policy(cfg, restore)


def policy(cfg, restore):
    if cfg["CORP_NETPLAN"] == "none":
        return
    rules = [line.split() for line in run("ip", "rule").splitlines()
             if line.startswith(cfg["CORP_SRC_RULE_PRIORITY"] + ":")]
    routes = run("ip", "route", "show", "table", "all")
    table = cfg["CORP_SRC_TABLE"]
    entries = [line for line in routes.splitlines() if f" table {table} " in line + " "]
    if restore:
        if cfg["CORP_ADDR"] == "auto":
            addr = rules[0][2] if len(rules) == 1 and len(rules[0]) >= 3 else ""
            good = re.fullmatch(r"\d+\.\d+\.\d+\.\d+(?:/32)?", addr) is not None
        else:
            good = len(rules) == 1 and len(rules[0]) >= 3 and rules[0][2] in (cfg["CORP_ADDR"], cfg["CORP_ADDR"] + "/32")
        require(good and len(rules[0]) >= 5 and rules[0][1] == "from"
                and rules[0][3:5] == ["lookup", table], "公司來源規則還原不符")
        require(any(line.startswith("default ") and f" dev {cfg['CORP_IF']} " in line + " "
                    for line in entries), "公司來源路由還原不符")
    else:
        require(not rules and not entries, "公司來源路由仍存在")


def normalize(text):
    text = re.sub(r"counter packets \d+ bytes \d+", "counter", text)
    return re.sub(r"(set corp_dyn\s*\{[^{}]*?)\s*elements\s*=\s*\{[^{}]*\}", r"\1", text)


def protected(cfg):
    result = {str(UPLINK): hashlib.sha256(UPLINK.read_bytes()).hexdigest() if UPLINK.exists() else None}
    excluded = {"90-NM-" + settings(cfg[k], "connection.uuid") + ".yaml" for k in ("LAB_CON", "UPLINK_CON")}
    for file in NETPLAN.glob("*.yaml"):
        if file.name not in excluded and str(file) != cfg["CORP_NETPLAN"]:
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


def defaults():
    return run("ip", "-4", "route", "show", "default")


def global_dns():
    return [line for kind in ("dns", "domain") for line in run("resolvectl", kind).splitlines()
            if line.startswith("Global:")]


def snapshot(cfg):
    if STATE.exists():
        return
    require(not DISPATCH.exists() and not UNIT.exists() and not RESOLVED.exists() and not SYSCTL.exists() and not dropin(cfg).exists(), "切換檔案已存在")
    directory = STATE.parent / f"jump-gw-{time.time_ns()}"
    directory.mkdir(mode=0o700, parents=True)
    lab, up = cfg["LAB_CON"], cfg["UPLINK_CON"]
    for name, args in dict(nft="nft list ruleset", rules="ip rule", routes="ip route show table all",
                           dns="resolvectl status").items():
        (directory / name).write_text(run(*args.split()))
    for name, con in (("lab", lab), ("uplink", up)):
        (directory / name).write_text(run("nmcli", "-t", "connection", "show", con))
    fields = {key: settings(lab, key) for key in FIELDS}
    state = dict(defaults=defaults(), dns=global_dns(), fields=fields, auto=settings(up, "connection.autoconnect"),
                 active=active(up), redirects=[run("sysctl", "-n", key) for key in redirects(cfg)],
                 hashes=protected(cfg))
    if cfg["CORP_NETPLAN"] != "none":
        shutil.copy2(cfg["CORP_NETPLAN"], directory / "original.yaml")
        strip_policy(yaml.safe_load((directory / "original.yaml").read_bytes()), cfg)
    state["had_uplink"] = UPLINK.exists()
    if state["had_uplink"]:
        shutil.copy2(UPLINK, directory / "uplink-defaults")
    (directory / "state").write_text(json.dumps(state))
    STATE.symlink_to(directory)


def active(con):
    return con in run("nmcli", "-e", "no", "-g", "NAME", "connection", "show", "--active").splitlines()


def monitor(cfg):
    dev = cfg["LAB_IF"]
    file = dropin(cfg)
    file.parent.mkdir(exist_ok=True)
    file.write_text(f"[Service]\nEnvironment=UPLINK_IF={dev}\n")
    run("systemctl", "daemon-reload")


def manage_if_installed(unit, *action):
    if run("systemctl", "show", "-p", "LoadState", "--value", unit) != "not-found":
        run("systemctl", *action, unit)


def strict_off():
    DISPATCH.unlink(missing_ok=True)
    if UNIT.exists():
        manage_if_installed(UNIT.name, "disable", "--now")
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
    applied()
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
    DISPATCH.write_text(f"""#!/bin/sh
[ "$2" = up ] || exit 0
[ "$(cat "/sys/class/net/$1/address" 2>/dev/null)" = "{cfg['LAB_MAC'].lower()}" ] || exit 0
exec systemctl --no-block restart {UNIT.name}
""")
    DISPATCH.chmod(0o755)
    run("systemctl", "enable", UNIT.name)
    run("systemctl", "restart", UNIT.name)
    require("reject" in run("nft", "list", "table", "inet", "lab_nohairpin"), "拒絕規則未生效")


def confirm():
    if run("systemctl", "is-active", TIMER + ".timer", optional=True):
        run("systemctl", "stop", TIMER + ".timer")


def profiles(cfg, fields, auto):
    for key, expected in fields.items():
        require(settings(cfg["LAB_CON"], key) == expected, f"{key} 讀回不符")
    require(settings(cfg["UPLINK_CON"], "connection.autoconnect") == auto, "熱點自動連線讀回不符")


def restore_uplink(state):
    saved = STATE / "uplink-defaults"
    if saved.exists():
        if UPLINK.exists() and UPLINK.read_bytes() == saved.read_bytes():
            return
        shutil.copy2(saved, UPLINK)
    elif state.get("had_uplink") is False and UPLINK.exists():
        UPLINK.unlink()
    else:
        return
    run("systemctl", "restart", "lab-split.service")
    run("nft", "list", "table", "inet", "lab_split")


def route_keys(routes):
    keys = []
    for line in routes.splitlines():
        fields = line.split()
        keys.append(tuple(fields[fields.index(key) + 1] if key in fields else ""
                          for key in ("via", "dev", "metric")))
    return sorted(keys)


def rollback(cfg):
    failures = []

    def attempt(fn, *args):
        try:
            fn(*args)
        except Exception as exc:
            failures.append(str(exc))

    attempt(manage_if_installed, ROUTES_TIMER, "disable", "--now")
    attempt(manage_if_installed, "corp-routes.service", "stop")
    if STATE.exists():
        state = json.loads((STATE / "state").read_text())
        lab, up = cfg["LAB_CON"], cfg["UPLINK_CON"]
        attempt(manage_if_installed, PROBE_TIMER, "stop")
        attempt(lambda: (STATE / "applied").unlink(missing_ok=True))
        attempt(lambda: (STATE / "confirmed").unlink(missing_ok=True))
        attempt(strict_off)
        attempt(run, "nmcli", "connection", "modify", lab, *options(state["fields"]))
        attempt(reapply, cfg["LAB_IF"], lab)
        attempt(netplan, cfg, True)
        attempt(run, "nmcli", "connection", "modify", up, "connection.autoconnect", state["auto"])
        attempt(restore_uplink, state)
        for path in (RESOLVED, dropin(cfg), SYSCTL):
            attempt(lambda: path.unlink(missing_ok=True))
        attempt(run, "systemctl", "restart", "systemd-resolved")
        attempt(run, "systemctl", "daemon-reload")
        for key, value in zip(redirects(cfg), state["redirects"]):
            attempt(run, "sysctl", "-w", key + "=" + value)
        attempt(profiles, cfg, state["fields"], state["auto"])
        attempt(lambda: require(global_dns() == state["dns"], "全域 DNS 還原不符"))
        attempt(confirm)
        waiting = False
        if state["active"]:
            try:
                run("nmcli", "connection", "up", up)
                require(active(up), "手機熱點尚未連線")
            except Exception:
                waiting = True
        else:
            attempt(lambda: active(up) and run("nmcli", "connection", "down", up))
        attempt(manage_if_installed, PROBE_TIMER, "start")
        if not waiting:
            compare = route_keys if state["active"] else str
            attempt(lambda: require(compare(defaults()) == compare(state["defaults"]), "預設路由還原不符"))
        else:
            attempt(lambda: require(not has_default(cfg), "切換路由仍存在"))
        require(not failures, "還原失敗 " + "、".join(failures))
        require(not waiting, "設定已還原，等待手機熱點")
        STATE.unlink()
    else:
        attempt(strict_off)
        attempt(confirm)
        require(not failures, "還原失敗 " + "、".join(failures))


def has_default(cfg):
    return any(line.split()[:5] == ["default", "via", cfg["GW"], "dev", cfg["LAB_IF"]]
               and " metric " + cfg["GW_METRIC"] + " " in line + " " for line in defaults().splitlines())


def names(cfg):
    answer = run("resolvectl", "query", cfg["CORP_NAME"])
    require(re.search(r"-- link:\s*" + re.escape(cfg["CORP_IF"]) + r"(?:\s|$)", answer), "公司 DNS 介面錯誤")
    run("resolvectl", "query", cfg["PROBE_NAME"])


def applied():
    require((STATE / "applied").exists() and
            run("systemctl", "is-active", TIMER + ".timer") == "active" and
            run("systemctl", "show", "-p", "SubState", "--value", TIMER + ".timer") == "waiting",
            "跳板機已還原或計時器異常，請執行 rollback")


def default(cfg):
    require(has_default(cfg), "預設路由沒有生效")


def verify(cfg, protect=True):
    dev = cfg["LAB_IF"]
    default(cfg)
    probe = cfg["PROBE_IP"]
    require(f"via {cfg['GW']} dev {dev} " in run("ip", "route", "get", probe) + " ", "外網路由錯誤")
    run("curl", "-fsS", "-m", "8", "--interface", dev, "https://" + probe, "-o", "/dev/null")
    corp = next(iter(ipaddress.IPv4Network(cfg["CORP_NETS"].split(",")[0]).hosts()))
    require(f"dev {cfg['CORP_IF']} " in run("ip", "route", "get", str(corp)) + " ", "公司路由錯誤")
    policy(cfg, False)
    profiles(cfg, target(cfg), "no")
    require(not active(cfg["UPLINK_CON"]), "熱點仍啟用")
    dns = global_dns()
    require("Global: " + cfg["JUMP_DNS"] in dns and "Global: ~." in dns, "全域 DNS 不符")
    names(cfg)
    if protect and STATE.exists() and not (STATE / "confirmed").exists():
        require(protected(cfg) == json.loads((STATE / "state").read_text())["hashes"], "受保護的設定檔、防火牆或 sshd 改變")


def backfill(cfg):
    require((STATE / "applied").exists() and
            run("systemctl", "is-active", TIMER + ".timer", optional=True) != "active" and
            run("systemctl", "show", "-p", "ActiveState", "--value", TIMER + ".service") in ("inactive", "failed"),
            "跳板機已還原或計時器異常，請執行 rollback")
    verify(cfg, False)
    (STATE / "confirmed").touch()


def resolved(cfg):
    if not RESOLVED.parent.exists():
        RESOLVED.parent.mkdir()
        RESOLVED.parent.chmod(0o755)
    RESOLVED.write_text(f"[Resolve]\nDNS=\nDNS={cfg['JUMP_DNS']}\nDomains=\nDomains=~.\n")
    RESOLVED.chmod(0o644)
    run("systemctl", "restart", "systemd-resolved")


def apply(cfg):
    confirm()
    run("systemd-run", "--collect", "--unit=" + TIMER, "--on-active=" + cfg["ROLLBACK_MIN"] + "m",
        "/usr/bin/python3", str(Path(__file__).resolve()), "--config", cfg["path"], "rollback")
    try:
        snapshot(cfg)
        (STATE / "confirmed").unlink(missing_ok=True)
        lab, dev, up = cfg["LAB_CON"], cfg["LAB_IF"], cfg["UPLINK_CON"]
        run("systemctl", "stop", PROBE_TIMER)
        run("systemctl", "stop", cfg["PROBE_UNIT"])
        run("nmcli", "connection", "modify", lab, *options(target(cfg)))
        reapply(dev, lab)
        time.sleep(int(cfg["SETTLE_SEC"]))
        default(cfg)
        netplan(cfg)
        monitor(cfg)
        run("systemctl", "enable", "--now", ROUTES_TIMER)
        run("nmcli", "connection", "modify", up, "connection.autoconnect", "no")
        if active(up):
            run("nmcli", "connection", "down", up)
        require(not active(up) and settings(up, "connection.autoconnect") == "no", "熱點仍啟用")
        resolved(cfg)
        run("systemctl", "start", cfg["PROBE_UNIT"])
        require(run("systemctl", "show", "-p", "ExecMainStatus", "--value", cfg["PROBE_UNIT"]) == "0", "監控 NG")
        SYSCTL.write_text("".join(key + "=0\n" for key in redirects(cfg)))
        run("sysctl", "-p", str(SYSCTL))
        verify(cfg)
        run("systemctl", "start", PROBE_TIMER)
        (STATE / "applied").touch()
        applied()
    except BaseException:
        rollback(cfg)
        raise


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", type=Path, default=Path("/etc/lab-split/jump-gateway.conf"))
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("action", choices=["apply", "check", "confirm", "strict", "strict-off", "rollback", "load", "applied"])
    args = parser.parse_args()
    cfg = config(args.config)
    if args.dry_run:
        print("預覽", args.action, cfg["LAB_CON"], cfg["GW"], cfg["CORP_NETPLAN"])
        return
    require(os.geteuid() == 0, "需要 root")
    if args.action in ("strict-off", "confirm", "applied"):
        with open("/run/jump-gateway.lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            if args.action == "strict-off":
                return strict_off()
            legacy = (args.action == "confirm" and (STATE / "applied").exists() and
                      run("systemctl", "is-active", TIMER + ".timer", optional=True) != "active")
            if not legacy:
                applied()
                if args.action == "applied":
                    return
                confirm()
                (STATE / "confirmed").touch()
                return
    devices = [p.parent.name for p in Path("/sys/class/net").glob("*/address")
               if p.read_text().strip().lower() == cfg["LAB_MAC"].lower()]
    if args.action == "load" and not devices:
        logging.warning("找不到實驗室介面，等待網卡上線後重載")
        return
    require(len(devices) == 1 and re.fullmatch(r"[\w.-]+", devices[0]), "找不到唯一實驗室介面")
    cfg["LAB_IF"] = devices[0]
    if args.action == "load":
        return strict(cfg)
    with open("/run/jump-gateway.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        {"apply": apply, "check": verify, "strict": enable, "rollback": rollback, "confirm": backfill}[args.action](cfg)
    print(args.action, "OK")


if __name__ == "__main__":
    logging.basicConfig(format="<4>%(message)s")
    os.umask(0o077)
    os.environ["LC_ALL"] = "C"
    try:
        main()
    except Exception as error:
        sys.exit(f"跳板機 NG：{error}")
