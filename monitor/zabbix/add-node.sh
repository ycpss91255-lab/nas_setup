#!/usr/bin/env bash
set -euo pipefail
exec python3 -I -B - "${BASH_SOURCE[0]}" "$@" <<'PY'
import argparse
import base64
import getpass
import importlib.util
import json
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import sys
import tempfile
import time
import warnings
from urllib.parse import urlencode
import xml.etree.ElementTree as ET


class Error(Exception):
    pass


class Parser(argparse.ArgumentParser):
    def error(self, message):
        raise Error("參數錯誤，請用 --help 查看用法")


def options():
    parser = Parser(add_help=False, allow_abbrev=False)
    parser.add_argument("action", choices=["add", "check", "remove"])
    parser.add_argument("--host", action="append", required=True)
    parser.add_argument("--config", default=os.getenv("ADD_HOST_CONF") or
                        Path(sys.argv[1]).resolve().parents[3] / "conf/add-host.conf")
    parser.add_argument("--nas")
    parser.add_argument("--user")
    parser.add_argument("--no-user-prompt", action="store_true")
    parser.add_argument("--password-file", type=Path)
    parser.add_argument("--target")
    parser.add_argument("--gpu", choices=["auto", "nvidia", "jetson"])
    access = parser.add_mutually_exclusive_group()
    access.add_argument("--access")
    access.add_argument("--groups")
    parser.add_argument("--dir", default="/Container/monitor/zabbix")
    parser.add_argument("--zabbix-port", type=int, default=8081)
    parser.add_argument("--wait", type=int, default=300)
    parser.add_argument("--yes", action="store_true")
    if any(x in sys.argv[2:] for x in ("-h", "--help")):
        print("""用法：bash monitor/zabbix/add-node.sh add|check|remove --host 名稱 [--host 名稱 ...] [選項]
  add 新增主機並檢查，check 只檢查，remove 移除主機與歷史資料
  --config 檔案          讀取 NAS_SSH、NAS_USER、DOMAIN，預設用 ADD_HOST_CONF 或上層 conf/add-host.conf
  --nas SSH              覆蓋 NAS 的 SSH 名稱
  --user 帳號            NAS 管理員預設帳號
  --no-user-prompt       不問 NAS 帳號，直接用 --user 或設定檔的 NAS_USER
  --password-file 檔案   NAS 管理員密碼檔，權限 600 或 400，省略時在終端機輸入
  --target 位址:埠       限單台，預設 主機.DOMAIN:9100
  --gpu nvidia|jetson|auto  指定或自動探測 GPU 類型
  --access 名稱          指定非 super 的存取規則
  --groups 群組清單      add 依登入群組套用所有相符規則，add 和 check 都會核對 Zabbix 範圍
                         LDAP 群組用逗號分隔，不能與 --access 同用
  --dir 路徑             File Station 目錄，預設 /Container/monitor/zabbix
  --zabbix-port 埠       Zabbix 網頁埠，預設 8081
  --wait 秒數            新增後最多等候幾秒，預設 300
  --yes                  移除時略過確認
  -h, --help             顯示說明""")
        sys.exit(0)
    a = parser.parse_args(sys.argv[2:])
    if a.target is not None and len(a.host) != 1:
        raise Error("--target 只適用於單台主機")
    if len(set(a.host)) != len(a.host) or any(
            not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]*", h) for h in a.host):
        raise Error("主機名稱重複或格式錯誤")
    a.poll = float(os.getenv("ADD_NODE_POLL", "15"))
    if not 0 < a.zabbix_port <= 65535 or a.wait < 0 or not 0 <= a.poll < float("inf"):
        raise Error("埠號或等候時間錯誤")
    config = {}
    for line in Path(a.config).read_text().splitlines():
        key, sep, value = line.partition("=")
        if sep and key in ("NAS_SSH", "NAS_USER", "DOMAIN"):
            config[key] = value.strip()
    a.nas = a.nas or config.get("NAS_SSH", "")
    a.user = a.user or config.get("NAS_USER", "")
    a.domain = config.get("DOMAIN", "")
    if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9._@-]*", a.nas):
        raise Error("請設定正確的 NAS_SSH 或 --nas")
    return a


def tty_read(prompt, default=None):
    try:
        tty = open("/dev/tty", "r", encoding="utf8")
    except OSError:
        if default is None:
            raise Error("沒有終端機可以確認，確定移除請加 --yes")
        return default
    with tty:
        with open("/dev/tty", "w", encoding="utf8") as output:
            output.write(prompt)
        return tty.readline().strip() or default


def credentials(a):
    if a.password_file:
        with a.password_file.open("rb") as f:
            if stat.S_IMODE(os.fstat(f.fileno()).st_mode) not in (0o600, 0o400):
                raise Error("密碼檔權限要是 600 或 400")
            password = f.readline().rstrip(b"\r\n")
    user = a.user if a.no_user_prompt else tty_read(f"NAS 帳號 [{a.user}]: ", a.user)
    if not user:
        raise Error("請提供 NAS_USER 或 --user")
    if not a.password_file:
        try:
            with warnings.catch_warnings():
                warnings.simplefilter("error", getpass.GetPassWarning)
                password = getpass.getpass(f"NAS {user} 的密碼: ").encode()
        except (OSError, EOFError, getpass.GetPassWarning):
            raise Error("沒有終端機可以輸入密碼，請提供 --password-file")
    if not password:
        raise Error("NAS 密碼不能空白")
    return urlencode(dict(user=user, pwd=base64.b64encode(password), remme=0, serviceKey=1)).encode()


HTTP = r"""
set -eu
umask 077
f=$(mktemp)
trap 'rm -f "$f"' EXIT
trap 'exit 1' HUP INT TERM
while IFS= read -r line; do
    if [ "$line" = -- ]; then
        curl -q -sS -k --noproxy '*' --max-time 60 -K "$f"
        exit 0
    fi
    printf '%s\n' "$line" >> "$f"
done
exit 1
"""

DOCKER = """
d=$(command -v docker) || {
    for d in /share/*/.qpkg/container-station/bin/docker; do
        [ ! -x "$d" ] || break
    done
}
"""

QTS = "https://127.0.0.1:443/cgi-bin/"


class NAS:
    def __init__(self, a, directory):
        self.args = a
        self.ssh = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
                    "-o", "ControlPath=" + directory + "/ssh"]
        self.sid = self.token = None

    def remote(self, command, body=b"", logs=False):
        result = subprocess.run([*self.ssh, self.args.nas, command], input=body,
                                stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT if logs else subprocess.PIPE)
        if logs:
            print(result.stdout.decode(errors="replace"), end="")
        if result.returncode:
            raise Error("zabbix-setup 執行失敗" if logs else "NAS 遠端指令或 HTTP 請求失敗")
        return result.stdout

    def http(self, url, body=None, filename=None, headers=()):
        config = ["fail", 'write-out = "%{http_code}"']
        def option(key, value):
            if re.search(r"[\x00-\x1f]", value):
                raise Error("請求含有不合法的控制字元")
            config.append(key + " = " + json.dumps(value, ensure_ascii=False))
        option("url", url)
        for header in headers:
            option("header", header)
        if filename:
            option("form", "file=@-;filename=" + filename)
        elif body is not None:
            option("data-binary", "@-")
        result = self.remote(HTTP, ("\n".join(config) + "\n--\n").encode() + (body or b""))
        if not re.fullmatch(rb"2[0-9]{2}", result[-3:]):
            raise Error("NAS HTTP 請求失敗")
        return result[:-3]

    def login(self, form):
        root = ET.fromstring(self.http(QTS + "authLogin.cgi", form))
        self.sid = root.findtext("authSid")
        if any(root.findtext(k) == "1" for k in ("need_2sv", "need_2_step_verification")):
            raise Error("NAS 要求兩步驟驗證，已停止")
        if root.findtext("authPassed") != "1" or not self.sid:
            raise Error("NAS 登入失敗")
        if root.findtext("isAdmin") != "1":
            raise Error("NAS 帳號沒有管理員權限")

    def close(self):
        ok = True
        try:
            try:
                if self.token:
                    self.rpc("user.logout", [])
            except Exception as exc:
                print(f"錯誤：Zabbix 登出失敗：{exc}", file=sys.stderr)
                ok = False
            try:
                if self.sid:
                    self.http(QTS + "authLogout.cgi", urlencode(dict(logout=1, sid=self.sid)).encode())
            except Exception as exc:
                print(f"錯誤：NAS 登出失敗：{exc}", file=sys.stderr)
                ok = False
        finally:
            subprocess.run([*self.ssh, "-O", "exit", self.args.nas], stderr=subprocess.DEVNULL)
        return ok

    def file(self, func, body=None, filename=None, **params):
        query = urlencode(dict(func=func, sid=self.sid, **params))
        result = self.http(QTS + "filemanager/utilRequest.cgi?" + query, body, filename)
        if func == "download":
            if result.lstrip().startswith(b"{"):
                try:
                    response = json.loads(result)
                except ValueError:
                    return result
                if str(response.get("status", 1)) != "1":
                    raise Error("File Station 下載失敗")
            return result
        response = json.loads(result)
        if func == "get_list":
            return response
        if str(response.get("status")) != "1":
            raise Error("File Station 操作失敗：" + func)
        return response

    def download(self, name):
        path = Path(self.args.dir) / name
        return self.file("download", isfolder=0, source_path=str(path.parent),
                         source_file=path.name, source_total=1)

    def upload(self, name, content):
        self.file("upload", content, name, type="standard", dest_path=self.args.dir,
                  overwrite=1, progress=time.time_ns())

    def delete_backup(self, name):
        for _ in range(2):
            try:
                self.file("delete", path=self.args.dir, file_total=1, file_name=name, force=1)
            except (Error, ValueError):
                pass
            try:
                start = 0
                while True:
                    listing = self.file("get_list", path=self.args.dir, limit=500, start=start,
                                        sort="filename", dir="ASC", list_mode="all")
                    page = listing["datas"]
                    if any(entry["filename"] == name for entry in page):
                        break
                    start += len(page)
                    if start == int(listing["total"]):
                        return
                    if not page or start > int(listing["total"]):
                        break
            except (Error, ValueError, KeyError, TypeError):
                continue
        raise Error(f"無法確認已永久刪除備份：{self.args.dir}/{name}")

    def rpc(self, method, params):
        headers = ["Content-Type: application/json"]
        if self.token:
            headers.append("Authorization: Bearer " + self.token)
        body = json.dumps(dict(jsonrpc="2.0", method=method, params=params, id=1)).encode()
        url = f"http://127.0.0.1:{self.args.zabbix_port}/api_jsonrpc.php"
        result = json.loads(self.http(url, body, headers=headers))
        if "error" in result or "result" not in result:
            raise Error("Zabbix API 失敗：" + method)
        return result["result"]

    def hosts(self):
        rows = self.rpc("host.get", dict(filter=dict(host=self.args.host),
                        output=["hostid", "host", "status"], selectHostGroups=["name"]))
        return {row["host"]: row for row in rows}


def access_rules(data):
    rules = []
    for line in data.decode().splitlines():
        parts = line.split()
        if not parts or parts[0].startswith("#"):
            continue
        if len(parts) not in (3, 4):
            raise Error("access 規則格式錯誤")
        name, groups, pattern = parts[:3]
        if pattern != "super":
            rules.append((name, set(groups.split(",")), pattern))
    return rules


def expected_access(a, rules):
    groups = {group.strip() for group in a.groups.split(",")} - {""}
    return {name for name, allowed, _ in rules if groups & allowed}


def choose_access(a, rules, host):
    if a.access is not None:
        if not any(name == a.access for name, _, _ in rules):
            raise Error("--access 必須是非 super 的規則名稱")
        return a.access
    if a.groups is None:
        return
    expected = expected_access(a, rules)
    labels = []
    for name, _, pattern in rules:
        if pattern != "-" and re.fullmatch(pattern, host):
            if name not in expected:
                raise Error(f"{name} 的群組不能登入 {host} 卻會在 Zabbix 看得到，請先修正 access 檔的正規式")
        elif name in expected:
            labels.append(name)
    if not expected:
        print(f"警告：{host} 這台只有 Super admin 看得到")
    return "+".join(labels)


def probe(address):
    for port, gpu in [(9835, "nvidia"), (9101, "jetson")]:
        result = subprocess.run(["curl", "-q", "-fs", "--noproxy", "*", "--max-time", "5",
                                 f"http://{address}:{port}/metrics"], stdout=subprocess.DEVNULL)
        if not result.returncode:
            return gpu
    raise Error(f"{address} 的 GPU exporter 沒有回應")


def desired(a, host, rules):
    target = a.target if a.target is not None else f"{host}.{a.domain}:9100"
    address, _, port = target.rpartition(":")
    if not re.fullmatch(r"[\w-]+(?:\.[\w-]+)*|\[[0-9a-fA-F:]+\]", address) or not (
            re.fullmatch(r"[0-9]{1,5}", port) and 0 < int(port) <= 65535):
        raise Error("請檢查 DOMAIN 或 --target 的位址和埠號")
    access = choose_access(a, rules, host)
    gpu = probe(address) if a.gpu == "auto" else a.gpu
    labels = "host: " + host
    if gpu:
        labels += ", gpu: " + gpu
    if access:
        if not re.fullmatch(r"[\w.-]+(?:\+[\w.-]+)*", access):
            raise Error("access 名稱格式錯誤")
        labels += ", access: " + access
    entry = f"- targets: ['{target}']\n  labels: {{{labels}}}"
    return entry, dict(addr=address, port=port, gpu=gpu, access=access.split("+") if access else [])


FLOW = re.compile(r"- targets: \['[^'\n]+'\]\n  labels: \{host: [\w.-]+"
                  r"(?:, gpu: (?:nvidia|jetson))?(?:, access: [\w.-]+(?:\+[\w.-]+)*)?\}")
HOST = re.compile(r"""(?:^|[{,\s])["']?host["']?\s*:\s*["']?([\w.-]+)["']?(?=[\s,}#]|$)""")


def entries(lines):
    starts = [i for i, line in enumerate(lines) if re.match(r"^ *-\s", line)]
    if starts:
        indent = min(len(lines[i]) - len(lines[i].lstrip()) for i in starts)
        starts = [i for i in starts if lines[i][indent] == "-"]
    nodes = {}
    for start, end in zip(starts, starts[1:] + [len(lines)]):
        block = [line.rstrip("\r\n") for line in lines[start:end]]
        while block and (not block[-1].strip() or block[-1].lstrip().startswith("#")):
            block.pop()
        raw = "\n".join(block)
        names = HOST.findall("\n".join(line.partition("#")[0] for line in block))
        for name in names:
            if name in nodes:
                raise Error(f"nodes.yml 重複定義 {name}")
            nodes[name] = (start, raw)
    return nodes


def parse_nodes(data):
    if all(line.partition(b"#")[0].strip() in (b"", b"---") for line in data.splitlines()):
        return {}
    path = Path(sys.argv[1]).resolve().with_name("zabbix-setup.py")
    spec = importlib.util.spec_from_file_location("zabbix_setup", path)
    module = importlib.util.module_from_spec(spec)
    with tempfile.NamedTemporaryFile() as file:
        file.write(data)
        file.flush()
        previous = os.environ.get("NODES_FILE")
        os.environ["NODES_FILE"] = file.name
        try:
            spec.loader.exec_module(module)
            return {row["host"]: row for row in module.parse_nodes()}
        finally:
            if previous is None:
                del os.environ["NODES_FILE"]
            else:
                os.environ["NODES_FILE"] = previous


def plan(a, original, rules):
    lines = original.decode().splitlines(keepends=True)
    nodes = entries(lines)
    additions = {}
    expected = {}
    for host in a.host:
        wanted = None
        if a.action == "add":
            wanted, expected[host] = desired(a, host, rules)
        if host in nodes:
            index, current = nodes[host]
            if wanted is not None and current != wanted:
                raise Error(f"{host} 設定不同\n現有設定\n{current}\n預期設定\n{wanted}")
            if a.action == "remove":
                if not FLOW.fullmatch(current):
                    raise Error(f"{host} 不是兩行格式，無法移除\n{current}")
                lines[index:index+2] = ["", ""]
        elif wanted:
            additions[host] = wanted
    content = "".join(lines)
    if additions:
        if content and not content.endswith("\n"):
            content += "\n"
        content += "\n".join(additions.values()) + "\n"
    content = content.encode()
    before = parse_nodes(original)
    after = before if content == original else parse_nodes(content)
    unchanged = before.copy()
    if a.action == "remove":
        for host in a.host:
            unchanged.pop(host, None)
    if after.keys() != unchanged.keys() | expected.keys() or any(
            after.get(host) != row for host, row in unchanged.items()):
        raise Error("nodes.yml 解析後的主機清單或既有設定與預期不符")
    for host, fields in expected.items():
        if any(after[host][key] != value for key, value in fields.items()):
            raise Error(f"{host} 的 target、GPU 或 access 解析結果與預期不符")
    return content, set(additions), after


def setup(nas):
    log = nas.remote(DOCKER + 'exec "$d" start -a zabbix-setup', logs=True).decode()
    lines = [re.sub(r"^\d{4}-\d\d-\d\d\s+\S+\s+", "", line) for line in log.splitlines()]
    if any(line.startswith("error:") for line in lines):
        raise Error("zabbix-setup 回報錯誤")
    if not any(line.startswith("setup done:") for line in lines):
        raise Error("缺少 zabbix-setup 完成紀錄")
    missing = set(nas.args.host) - nas.hosts().keys()
    if missing:
        raise Error("Zabbix 找不到主機：" + ", ".join(sorted(missing)))


def change(nas, original, content):
    if nas.args.action == "add":
        running = nas.remote(DOCKER + """exec "$d" inspect -f '{{.State.Running}}' zabbix-setup""")
        if running.strip() != b"false":
            raise Error("zabbix-setup 正在執行或狀態不明")
    if nas.download("nodes.yml") != original:
        raise Error("nodes.yml 已被其他人修改")
    if original == content:
        setup(nas)
        return
    backup = time.strftime("nodes.yml.bak-add-node-%Y%m%d-%H%M%S-") + str(os.getpid())

    def write(data):
        nas.upload("nodes.yml", data)
        if nas.download("nodes.yml") != data:
            raise Error("nodes.yml 讀回內容不符")

    try:
        nas.upload(backup, original)
    except BaseException:
        nas.delete_backup(backup)
        raise
    try:
        write(content)
        if nas.args.action == "add":
            setup(nas)
    except BaseException:
        try:
            if nas.download("nodes.yml") != content:
                raise Error("nodes.yml 已改變")
            write(original)
        except BaseException:
            raise Error(f"無法安全還原 nodes.yml，已保留備份，請檢查 {nas.args.dir}/{backup}")
        print("已還原 nodes.yml")
        nas.delete_backup(backup)
        raise
    nas.delete_backup(backup)


def check(nas, data, hosts, parsed, rules):
    nodes = entries(data.decode().splitlines(keepends=True))
    passed = True
    for host in nas.args.host:
        def report(ok, label):
            nonlocal passed
            print("OK  " if ok else "NG  ", host, label)
            if not ok:
                passed = False

        raw = nodes.get(host, (None, ""))[1]
        report(host in parsed, "nodes.yml " + " ".join(raw.split()))
        row = hosts.get(host)
        report(row and str(row["status"]) == "0", "Zabbix 主機已啟用")
        ids = [row["hostid"]] if row else []

        def recent(gpu=False):
            if not ids:
                return False
            uptime = "system.uptime[node_exporter]"
            filters = dict(search={"key_": "gpu."}, startSearch=True) if gpu else dict(filter={"key_": uptime})
            items = nas.rpc("item.get", dict(hostids=ids, output=["key_", "lastclock"], **filters))
            now = int(time.time())
            for item in items:
                key = item["key_"]
                matches = (key.startswith("gpu.") and key != "gpu.exporter.metrics") if gpu else key == uptime
                if matches and 0 <= now - int(item.get("lastclock") or 0) <= 600:
                    return True
            return False

        report(recent(), "最近十分鐘有 uptime 資料")
        if parsed.get(host, {}).get("gpu"):
            report(recent(gpu=True), "最近十分鐘有 GPU 資料")
        triggers = nas.rpc("trigger.get", dict(hostids=ids, inherited=True, output=["status"],
                           tags=[dict(tag="lab-mail", value="host-down", operator="1")])) if ids else []
        report(any(str(t["status"]) == "0" for t in triggers), "下線告警已啟用")
        groups = [g["name"] for g in row["hostgroups"]] if row else []
        print(host, "主機群組", ", ".join(groups) or "無")
        if nas.args.groups is not None:
            expected = expected_access(nas.args, rules)
            actual = {name for name, _, _ in rules if f"Nodes/{name}" in groups}
            report(actual == expected, "Zabbix 範圍和登入群組" + ("一致" if actual == expected else "不一致"))
            if expected - actual:
                print("少了", ", ".join(sorted(expected - actual)))
            if actual - expected:
                print("多了", ", ".join(sorted(actual - expected)))
        if groups == ["Nodes/unassigned"]:
            print(f"警告：{host} 只在 Nodes/unassigned")
    return passed


def run(nas):
    a = nas.args
    original = nas.download("nodes.yml")
    need_rules = a.action == "add" or (a.action == "check" and a.groups is not None)
    rules = access_rules(nas.download("access")) if need_rules else []
    content, additions, parsed = plan(a, original, rules)
    password = nas.download("secrets/admin_password").decode().splitlines()
    if not password or not password[0]:
        raise Error("Zabbix Admin 密碼是空的")
    nas.token = nas.rpc("user.login", dict(username="Admin", password=password[0]))
    hosts = nas.hosts()
    if a.action == "remove":
        if not hosts and original == content:
            print("不用改")
            return True
        nodes = entries(original.decode().splitlines(keepends=True))
        for host in a.host:
            if host in nodes:
                print(f"將從 nodes.yml 移除 {host}")
            if host in hosts:
                print(f"將從 Zabbix 刪除 {host} 和歷史資料")
        if not a.yes and (tty_read("確定移除？[y/N] ") or "").lower() != "y":
            raise Error("已取消")
        if original != content:
            change(nas, original, content)
        if hosts:
            nas.rpc("host.delete", [row["hostid"] for row in hosts.values()])
        return True
    if a.action == "check":
        return check(nas, original, hosts, parsed, rules)
    required = additions | (set(a.host) - hosts.keys())
    if not required:
        print("不需要修改")
        return check(nas, original, hosts, parsed, rules)
    change(nas, original, content)
    deadline = time.monotonic() + a.wait
    while not check(nas, content, nas.hosts(), parsed, rules):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            print("等候逾時，請檢查上述 NG 項目")
            return False
        time.sleep(min(a.poll, remaining))
    return True


def run_locked(nas):
    lock = "/tmp/add-node.lock"
    try:
        nas.remote("mkdir " + lock)
    except Error:
        raise Error(f"無法取得 NAS 上的鎖 {lock}，確認沒有其他 add-node 在執行後可用 rmdir {lock} 移除")
    try:
        passed = run(nas)
    finally:
        try:
            nas.remote("rmdir " + lock)
        except (Error, OSError) as exc:
            print(f"錯誤：無法釋放 NAS 上的鎖 {lock}：{exc}", file=sys.stderr)
            passed = False
    return passed


def main():
    a = options()
    form = credentials(a)
    with tempfile.TemporaryDirectory() as directory:
        nas = NAS(a, directory)
        subprocess.run([*nas.ssh, "-M", "-fN", a.nas], check=True)
        try:
            nas.login(form)
            passed = run(nas) if a.action == "check" else run_locked(nas)
        finally:
            closed = nas.close()
        return 0 if passed and closed else 1


def interrupt(signum, frame):
    raise KeyboardInterrupt


signal.signal(signal.SIGTERM, interrupt)
signal.signal(signal.SIGHUP, interrupt)
try:
    sys.exit(main())
except (Error, OSError) as exc:
    print("錯誤：" + str(exc), file=sys.stderr)
except subprocess.CalledProcessError:
    print("錯誤：無法建立 NAS SSH 連線", file=sys.stderr)
except KeyboardInterrupt:
    print("操作中斷", file=sys.stderr)
except (ValueError, KeyError, TypeError, AttributeError, ET.ParseError, re.error):
    print("錯誤：設定檔或 NAS 回應格式不正確", file=sys.stderr)
sys.exit(1)
PY
