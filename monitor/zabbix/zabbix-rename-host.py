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
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true")
    mode.add_argument("--exporter-host")
    parser.add_argument("--require-host", nargs="+")
    args = parser.parse_args()
    if args.exporter_host is not None and not args.expected_hostid:
        parser.error("--exporter-host 需要 --expected-hostid")
    if args.old == args.new:
        parser.error("名稱相同")
    password = (SECRETS / "admin_password").read_text().strip()
    if not password:
        raise SystemExit("admin_password 是空的")
    auth = call("user.login", {"username": "Admin", "password": password})
    try:
        hosts = call("host.get", {"filter": {"host": [args.old, args.new]},
                                  "output": ["hostid", "host"], "selectMacros": ["hostmacroid", "macro", "value"]}, auth)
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
        exporter = next((m for m in hosts[0].get("macros", []) if m["macro"] == "{$NODE_EXPORTER_HOST}"), None)
        if args.exporter_host is not None:
            if exporter is None:
                raise SystemExit("Zabbix 缺少 {$NODE_EXPORTER_HOST}")
            if exporter["value"] != args.exporter_host:
                macro_id = exporter["hostmacroid"]
                result = call("usermacro.update", {"hostmacroid": macro_id, "value": args.exporter_host}, auth)
                if result["hostmacroids"] != [macro_id]:
                    raise SystemExit("usermacro.update 回傳的 hostmacroid 不符")
                exporter["value"] = args.exporter_host
        elif host == args.old and not args.check:
            result = call("host.update", {"hostid": hostid, "host": args.new, "name": args.new}, auth)
            if result["hostids"] != [hostid]:
                raise SystemExit("host.update 回傳的 hostid 不符")
            host = args.new
        print(f"host={host} hostid={hostid}")
        if exporter:
            print("{$NODE_EXPORTER_HOST}=" + exporter["value"])
    finally:
        call("user.logout", [], auth)


if __name__ == "__main__":
    main()
