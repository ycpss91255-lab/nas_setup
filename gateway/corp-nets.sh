#!/usr/bin/env bash
set -euo pipefail
umask 077
exec python3 -I - "$@" <<'PY'
import argparse
import csv
import datetime
import io
import ipaddress
import json
import os
import shlex
import stat
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

HEADER = ["網段", "用途", "申請人", "日期", "備註"]
Net = ipaddress.IPv4Network
DEFAULT_DIR = "/share/nas-backup/vault/corp-routes"


def configuration():
    home = Path(os.getenv("XDG_CONFIG_HOME") or Path.home() / ".config")
    path = Path(os.getenv("CORP_NETS_CONF") or home / "nas_setup/corp-nets.conf")
    cfg = dict(DIR=DEFAULT_DIR, NOTION_API="https://api.notion.com")
    for line in path.read_text().splitlines():
        if not line.strip():
            continue
        key, sep, value = line.partition("=")
        if not sep or not value or key not in "NAS DIR JUMP SUDO_PW_FILE NOTION_TOKEN_FILE NOTION_DATA_SOURCE NOTION_API".split():
            raise ValueError(f"設定檔格式錯誤 {path}")
        cfg[key] = value
    if not Path(cfg["DIR"]).is_absolute() or Path(cfg["DIR"]).parent == Path(cfg["DIR"]) or ".." in Path(cfg["DIR"]).parts:
        raise ValueError("DIR 須為專用資料夾的絕對路徑")
    return cfg


def secret(name):
    path = Path(name)
    mode = path.lstat().st_mode
    if not stat.S_ISREG(mode) or stat.S_IMODE(mode) != 0o600:
        raise ValueError(f"{path} 必須是權限 600 的一般檔案")
    value = path.read_bytes().rstrip(b"\r\n")
    if not value or b"\n" in value or b"\r" in value:
        raise ValueError(f"{path} 必須有一行內容")
    return value


def parse(data, allow_empty=False):
    reader = csv.reader(io.StringIO(data.decode("utf-8-sig"), newline=""), strict=True)
    if next(reader, None) != HEADER:
        raise ValueError("CSV 表頭應為 " + ",".join(HEADER))
    rows = {}
    for row in reader:
        if len(row) != len(HEADER):
            raise ValueError(f"第 {reader.line_num} 行欄數錯誤")
        net = Net(row[0])
        if net in rows:
            raise ValueError(f"網段重複 {net}")
        rows[net] = row
    if not rows and not allow_empty:
        raise ValueError("公司網段名單不可為空")
    if len(rows) > 60:
        raise ValueError("超過預設 MAX_ROUTES 60")
    return rows


def ssh(host, script, data=b""):
    result = subprocess.run(["ssh", "-o", "BatchMode=yes", "--", host, "set -eu\numask 077\n" + script],
                            input=data, stdout=subprocess.PIPE)
    if result.returncode:
        raise RuntimeError(f"{host} 執行失敗")
    return result.stdout


NAS = """
f=corp-nets.csv
checksum() {
    if [ -L "$f" ]; then exit 1; fi
    if [ -e "$f" ]; then
        [ -f "$f" ] || exit 1
        cksum < "$f"
    else
        echo missing
    fi
}
"""

READ = """
mkdir -p "$d"
[ ! -L "$d" ] || exit 1
chmod 700 "$d"
cd "$d"
checksum
if [ -f "$f" ]; then
    chmod 600 "$f"
    cat "$f"
fi
"""

WRITE = """
cd "$d"
mkdir .corp-nets.lock
tmp=.corp-nets.lock/new
trap 'rm -f "$tmp"; rmdir .corp-nets.lock' EXIT
cat > "$tmp"
[ "$(wc -c < "$tmp")" -eq "$size" ] || exit 1
chmod 600 "$tmp"
actual=$(checksum)
if [ "$actual" != "$expected" ]; then
    echo 'NAS 正本已變動，請重新讀取' >&2
    exit 1
fi
if [ -f "$f" ]; then
    mkdir -p backup
    backup="backup/$f.$(date +%Y%m%d-%H%M%S)"
    while [ -e "$backup" ]; do
        sleep 1
        backup="backup/$f.$(date +%Y%m%d-%H%M%S)"
    done
    cp "$f" "$backup"
fi
actual=$(checksum)
[ "$actual" = "$expected" ] || exit 1
mv "$tmp" "$f"
"""

APPLY = """
IFS= read -r pw
root() {
    printf '%s\\n' "$pw" | sudo -S -p '' "$@"
}
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
cat > "$tmp"
[ "$(wc -c < "$tmp")" -eq "$size" ] || exit 1
f=/etc/lab-split/corp-nets.csv
bak=$(root sh -eu -c '
    f=$1
    if [ -e "$f" ]; then
        [ -f "$f" ] || exit 1
        backup="$f.bak-$(date +%Y%m%d-%H%M%S)"
        while [ -e "$backup" ]; do
            sleep 1
            backup="$f.bak-$(date +%Y%m%d-%H%M%S)"
        done
        cp -p "$f" "$backup"
        echo "$backup"
    fi
' sh "$f")
if root install -o root -g root -m 600 "$tmp" "$f" && root /etc/lab-split/corp-routes.sh sync --full; then
    exit 0
fi
if [ -n "$bak" ]; then
    root cp -p "$bak" "$f"
else
    root rm -f "$f"
fi
echo '套用失敗，已回復跳板機 CSV' >&2
exit 1
"""


def notion(cfg, rows, allow):
    token = secret(cfg["NOTION_TOKEN_FILE"]).decode()
    ds = cfg["NOTION_DATA_SOURCE"]
    api = cfg["NOTION_API"].rstrip("/")
    if not api.endswith("/v1"):
        api += "/v1"

    def request(method, path, body=None):
        headers = {"Authorization": "Bearer " + token, "Notion-Version": "2025-09-03",
                   "Content-Type": "application/json"}
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(api + path, data, headers, method=method)
        for attempt in range(4):
            try:
                with urllib.request.urlopen(req, timeout=30) as response:
                    return json.load(response)
            except urllib.error.HTTPError as error:
                if error.code != 429 or attempt == 3:
                    raise
                time.sleep(int(error.headers.get("Retry-After", "1")))

    source = "/data_sources/" + ds
    schema = request("GET", source)["properties"]
    kinds = {key: "title" if key == HEADER[0] else "rich_text" for key in HEADER}
    for key, kind in kinds.items():
        if schema.get(key, {}).get("type") != kind:
            raise ValueError(f"Notion 欄位 {key} 必須是 {kind}")

    existing = {}
    removed = []
    query = {}
    while True:
        result = request("POST", source + "/query", query)
        for page in result["results"]:
            title = page["properties"]["網段"]["title"]
            key = "".join(t.get("plain_text", t.get("text", {}).get("content", "")) for t in title)
            try:
                net = Net(key)
            except ValueError:
                net = None
            if net not in rows or net in existing:
                removed.append(page["id"])
            else:
                existing[net] = page["id"]
        if not result["has_more"]:
            break
        query["start_cursor"] = result["next_cursor"]
    if not allow and (len(removed) > 3 or not rows):
        raise ValueError(f"將封存 {len(removed)} 列，請確認後加 --allow-removed")
    for net, row in rows.items():
        props = {key: {kinds[key]: [{"type": "text", "text": {"content": value}}] if value else []}
                 for key, value in zip(HEADER, row)}
        if net in existing:
            request("PATCH", "/pages/" + existing[net], {"properties": props})
        else:
            parent = {"type": "data_source_id", "data_source_id": ds}
            request("POST", "/pages", {"parent": parent, "properties": props})
    for page in removed:
        request("PATCH", "/pages/" + page, {"in_trash": True})
    print(f"Notion 已同步 {len(rows)} 列，封存 {len(removed)} 列")


def date_value(value):
    date = datetime.date.fromisoformat(value)
    if str(date) != value:
        raise argparse.ArgumentTypeError("日期須為 YYYY-MM-DD")
    return date


def arguments():
    parser = argparse.ArgumentParser(prog="corp-nets.sh", description="管理 NAS 公司網段正本與 Notion 唯讀鏡像")
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("list", help="列出 NAS 正本")
    commands.add_parser("apply", help="只部署到跳板機並同步 SIM 路由器")
    add = commands.add_parser("add", help="新增網段並套用")
    add.add_argument("--net", required=True, type=Net)
    add.add_argument("--purpose", default="", help="用途")
    add.add_argument("--applicant", default="", help="申請人")
    add.add_argument("--note", default="", help="備註")
    add.add_argument("--date", default=datetime.date.today(), type=date_value, help="YYYY-MM-DD，預設今天")
    remove = commands.add_parser("remove", help="移除網段並套用")
    remove.add_argument("--net", required=True, type=Net)
    load = commands.add_parser("import", help="首次匯入，取代正本並套用")
    load.add_argument("--csv", required=True, type=Path)
    sync = commands.add_parser("sync-to-notion", help="從正本更新 Notion")
    for command in (add, remove, load, sync):
        command.add_argument("--allow-removed", action="store_true", help="允許 Notion 封存超過三列或同步空名單")
    return parser.parse_args()


def main():
    args = arguments()
    cfg = configuration()
    nas = "d=" + shlex.quote(cfg["DIR"]) + "\n" + NAS
    snapshot = ssh(cfg["NAS"], nas + READ)
    expected, sep, data = snapshot.partition(b"\n")
    if not sep:
        raise ValueError("無法讀取 NAS 正本")
    if expected == b"missing":
        if args.action != "import":
            raise ValueError("請先用 import --csv 匯入正本")
        rows = {}
    else:
        checksum = subprocess.check_output(["cksum"], input=data)
        if checksum.split() != expected.split():
            raise ValueError("NAS 正本傳輸不完整")
        rows = parse(data, args.action == "sync-to-notion")
    if args.action == "list":
        sys.stdout.buffer.write(data)
        return
    if args.action in ("add", "remove", "import"):
        if args.action == "import":
            data = args.csv.read_bytes()
        else:
            if args.action == "add":
                if args.net in rows:
                    raise ValueError("網段重複")
                rows[args.net] = [str(args.net), args.purpose, args.applicant, str(args.date), args.note]
            else:
                if args.net not in rows:
                    raise ValueError("找不到網段")
                del rows[args.net]
            output = io.StringIO(newline="")
            csv.writer(output).writerows([HEADER, *rows.values()])
            data = output.getvalue().encode()
        rows = parse(data)
        checks = f"expected={shlex.quote(expected.decode())}\nsize={len(data)}\n"
        ssh(cfg["NAS"], nas + checks + WRITE, data)
    if args.action != "sync-to-notion":
        password = secret(cfg["SUDO_PW_FILE"])
        ssh(cfg["JUMP"], f"size={len(data)}\n" + APPLY, password + b"\n" + data)
        print("已套用公司網段")
    if args.action != "apply":
        try:
            notion(cfg, rows, args.allow_removed)
        except Exception:
            print("Notion 同步失敗，修正後請重跑 corp-nets.sh sync-to-notion", file=sys.stderr)
            raise


try:
    main()
except Exception as error:
    sys.exit(f"錯誤：{error}")
PY
