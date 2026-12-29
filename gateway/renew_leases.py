import argparse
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
    value = path.read_bytes().rstrip(b"\r\n")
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
dev=$(ip -4 route show default | awk 'NR==1 {for(i=1;i<NF;i++) if($i=="dev")print $(i+1)}')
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


def batch(cfg, rows, action, offline=False):
    def visit(row, renew):
        name, host = row
        try:
            if renew:
                ssh(cfg, host, ["sh", "-c", RENEW], True)
                return True
            route = ssh(cfg, host, ["ip", "-4", "route", "show", "default"])
            match = re.match(r"default via (\S+)", route)
            gateway = match[1] if match else "-"
            internet = "略過"
            if not offline:
                try:
                    ssh(cfg, host, ["curl", "-fsS", "-m", "8", "-o", "/dev/null", "https://" + cfg["PROBE_IP"]])
                    internet = "OK"
                except RuntimeError:
                    internet = "NG"
            ok = gateway == cfg["GW"] and internet != "NG"
            print(name, "OK" if ok else "NG", gateway, internet, "-", sep="\t")
            return ok
        except ConnectionError:
            print(name, "離線/待驗證", "-", "-", "待上線後驗證", sep="\t")
            return True
        except Exception:
            print(name, "NG", "-", "-", "續租或查詢失敗", sep="\t")
            return False

    print("名稱\t狀態\t閘道\t上網\t備註")
    with ThreadPoolExecutor(max_workers=4) as pool:
        results = []
        if action == "renew":
            credential(cfg)
            results.extend(pool.map(lambda row: visit(row, True), rows))
            time.sleep(20)
        results.extend(pool.map(lambda row: visit(row, False), rows))
    return all(results)


def main():
    from cutover import read_kv, validate
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["renew", "verify"], default="renew", nargs="?")
    parser.add_argument("--config", type=Path, default=Path(__file__).resolve().parents[2] / "conf/cutover.conf")
    args = parser.parse_args()
    cfg = read_kv(args.config)
    validate(cfg)
    if not batch(cfg, hosts(cfg), args.action):
        sys.exit("部分主機驗證失敗")


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        sys.exit(f"續租工具失敗（{type(error).__name__}）")
