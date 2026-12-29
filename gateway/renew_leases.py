import argparse
import ipaddress
import json
import os
import stat
import re
import shlex
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path


def hosts(cfg):
    rows = []
    for line in Path(cfg["HOSTS_LIST"]).read_text().splitlines():
        if line.strip():
            name, host = line.split()
            if host in (cfg["JUMP_SSH"], cfg["NAS_SSH"]) or not re.fullmatch(r"[\w][\w.@-]*", host):
                raise ValueError("主機清單錯誤")
            rows.append((name, host))
    if not rows:
        raise ValueError("主機清單空白")
    return rows


def credential(cfg):
    path = Path(cfg["SUDO_PW_FILE"])
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NONBLOCK), "rb") as f:
        meta = os.fstat(f.fileno())
        if not stat.S_ISREG(meta.st_mode) or meta.st_uid != os.getuid() or stat.S_IMODE(meta.st_mode) != 0o600:
            raise ValueError("sudo 密碼檔須為本人擁有的 600 一般檔案")
        value = f.read().rstrip(b"\r\n")
    if not value or b"\n" in value or b"\r" in value:
        raise ValueError("sudo 密碼檔錯誤")
    return value + b"\n"


def ssh(cfg, host, args, root=False, timeout=45):
    cmd = ["ssh", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", host]
    if root:
        args = ["sudo", "-k", "-S", "-p", "", "--", *args]
    result = subprocess.run(cmd + [shlex.join(args)], stdout=subprocess.PIPE,
                            input=credential(cfg) if root else b"", timeout=timeout)
    if result.returncode == 255:
        raise ConnectionError(host)
    if result.returncode:
        raise RuntimeError(host)
    return result.stdout.decode()


RENEW = r"""
set -eu
dev=$1
test -n "$dev"
if systemctl is-active --quiet NetworkManager && con=$(nmcli -e no -g GENERAL.CONNECTION device show "$dev") && test -n "$con" && test "$con" != --; then
    set -- nmcli connection up "$con"
elif systemctl is-active --quiet systemd-networkd; then
    set -- networkctl renew "$dev"
else
    echo 無支援的網路管理程式 >&2
    exit 1
fi
systemd-run --collect --unit="renew-$(date +%s)-$$" --on-active=2 "$@"
"""


def lab(cfg, host):
    net = ipaddress.IPv4Network(cfg["LAB_NET"])
    data = json.loads(ssh(cfg, host, ["ip", "-j", "-4", "addr", "show"]))
    matches = [(link["ifname"], addr["local"]) for link in data for addr in link["addr_info"]
               if ipaddress.IPv4Address(addr["local"]) in net]
    if len(matches) != 1:
        raise ValueError("找不到唯一的實驗室位址")
    return matches[0]


def baseline(cfg, rows):
    def reachable(host):
        try:
            ssh(cfg, host, ["true"])
            return True
        except (ConnectionError, subprocess.TimeoutExpired):
            return False

    with ThreadPoolExecutor(max_workers=4) as pool:
        return {host for (_, host), ok in zip(rows, pool.map(reachable, [h for _, h in rows])) if ok}


def batch(cfg, rows, action, offline=False, required=None):
    def visit(row, renew):
        name, host = row
        if required is not None and host not in required:
            return "待驗證"
        try:
            dev, src = lab(cfg, host)
            if renew:
                ssh(cfg, host, ["sh", "-c", RENEW, "_", dev], True)
                return "成功"
            route = ssh(cfg, host, ["ip", "-4", "route", "show", "default"])
            expected = ["via", cfg["GW"], "dev", dev]
            defaults = [line.split() for line in route.splitlines() if f" dev {dev} " in line + " "]
            if not defaults or any(line[1:5] != expected for line in defaults):
                return "失敗"
            probe = cfg["PROBE_IP"]
            path = ssh(cfg, host, ["ip", "-4", "route", "get", probe]).split()
            if path[1:5] != expected or path[path.index("src")+1] != src:
                return "失敗"
            if not offline:
                ssh(cfg, host, ["curl", "--noproxy", "*", "--interface", src, "-fsS", "-m", "8", "-o", "/dev/null", "https://" + probe])
                ssh(cfg, host, ["getent", "ahostsv4", cfg["CORP_NAME"]])
            return "成功"
        except ConnectionError:
            return "待驗證" if required is None else "失敗"
        except Exception:
            return "失敗"

    with ThreadPoolExecutor(max_workers=4) as pool:
        initial = ["成功"] * len(rows)
        if action == "renew":
            credential(cfg)
            initial = list(pool.map(lambda row: visit(row, True), rows))
            time.sleep(20)
        results = {}
        for (name, host), first, final in zip(rows, initial, pool.map(lambda row: visit(row, False), rows)):
            results[host] = final if first == "成功" else first
            print(name, results[host], sep="\t")
    print(*(f"{key} {list(results.values()).count(key)}" for key in ("成功", "失敗", "待驗證")))
    return results


def passed(results):
    return "成功" in results.values() and "失敗" not in results.values()


def main():
    from cutover import read_kv, validate
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["renew", "verify"], default="renew", nargs="?")
    parser.add_argument("--config", type=Path, default=Path(__file__).resolve().parents[2] / "conf/cutover.conf")
    args = parser.parse_args()
    cfg = read_kv(args.config)
    validate(cfg)
    if not passed(batch(cfg, hosts(cfg), args.action)):
        sys.exit("部分主機驗證失敗")


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        sys.exit(f"續租工具失敗（{type(error).__name__}）")
