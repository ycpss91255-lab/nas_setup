import argparse
import json
import os
from pathlib import Path
import urllib.request

URL = os.environ.get("ZBX_URL", "http://web:8080/api_jsonrpc.php")
SECRETS = Path(os.environ.get("SECRETS_DIR", "/run/zabbix/secrets"))


def call(method, params, auth=None):
    headers = {"Content-Type": "application/json-rpc"}
    if auth:
        headers["Authorization"] = "Bearer " + auth
    body = json.dumps({"jsonrpc": "2.0", "method": method, "params": params, "id": 1}).encode()
    with urllib.request.urlopen(urllib.request.Request(URL, body, headers), timeout=60) as resp:
        data = json.load(resp)
    if "error" in data:
        raise SystemExit(f"{method}: {data['error']['message']} {data['error'].get('data', '')}")
    return data["result"]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("old")
    parser.add_argument("new")
    parser.add_argument("--expected-hostid")
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--require-host", nargs="+")
    args = parser.parse_args()
    if args.old == args.new:
        parser.error("名稱相同")
    password = (SECRETS / "admin_password").read_text().strip()
    if not password:
        raise SystemExit("admin_password 是空的")
    auth = call("user.login", {"username": "Admin", "password": password})
    try:
        hosts = call("host.get", {"filter": {"host": [args.old, args.new]},
                                  "output": ["hostid", "host"], "selectMacros": ["macro", "value"]}, auth)
        if len(hosts) != 1:
            raise SystemExit(f"{args.old} 和 {args.new} 必須恰有一台存在")
        host = hosts[0]["host"]
        hostid = hosts[0]["hostid"]
        if args.expected_hostid and hostid != args.expected_hostid:
            raise SystemExit("Zabbix hostid 與改名狀態檔不符")
        if args.require_host:
            peers = call("host.get", {"filter": {"host": args.require_host}, "output": ["host"]}, auth)
            missing = set(args.require_host) - {peer["host"] for peer in peers}
            if missing:
                raise SystemExit("nodes.yml 主機不存在於 Zabbix: " + ", ".join(sorted(missing)))
        if host == args.old and not args.check:
            result = call("host.update", {"hostid": hostid, "host": args.new, "name": args.new}, auth)
            if result["hostids"] != [hostid]:
                raise SystemExit("host.update 回傳的 hostid 不符")
            host = args.new
        print(f"host={host} hostid={hostid}")
        for macro in hosts[0].get("macros", []):
            if macro["macro"] == "{$NODE_EXPORTER_HOST}":
                print("{$NODE_EXPORTER_HOST}=" + macro["value"])
    finally:
        call("user.logout", [], auth)


if __name__ == "__main__":
    main()
