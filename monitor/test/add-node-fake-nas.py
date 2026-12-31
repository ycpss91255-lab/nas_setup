#!/usr/bin/env python3
import base64
import json
import os
from pathlib import Path
import re
import shlex
import sys
import time
from urllib.parse import parse_qsl, urlsplit

root = Path(os.environ["FAKE"])
folder = root / "nas"
state = root / "hosts"
hosts = state.read_text().splitlines()
mode = os.getenv("SCENARIO", "")
sid = "sampleQtsSession"
token = "sampleZabbixSession"


def record(event, name="events"):
    with (root / name).open("a") as log:
        print(event, file=log)


def setup():
    record("start")
    names = re.findall(r"\bhost: ([\w.-]+)", (folder / "nodes.yml").read_text())
    for name in names:
        action = "updated" if name in hosts else "created"
        if mode != "missing-log":
            print(f"2025-01-01 12:00:00 host {action}: {name}")
    if mode == "error":
        print("2025-01-01 12:00:00 error: 設定失敗", file=sys.stderr)
    if mode != "no-done":
        print(f"2025-01-01 12:00:00 setup done: {len(names)} hosts (0 with gpu), 1 access entries")
    if mode == "nonzero":
        sys.exit(1)
    if mode not in ("error", "no-done", "missing-log"):
        state.write_text("\n".join(dict.fromkeys(hosts + names)) + "\n")


def login(fields):
    record("login")
    password = (root / "password").read_bytes().rstrip(b"\n")
    passed = fields == dict(user="owner", pwd=base64.b64encode(password).decode(),
                            remme="0", serviceKey="1")
    extra = ""
    if mode in ("need_2sv", "need_2_step_verification"):
        extra = f"<{mode}>1</{mode}>"
        passed = False
    if mode == "bad-password":
        passed = False
    print("<QDocRoot>", f"<authPassed>{int(passed)}</authPassed>", extra,
          f"<isAdmin>{int(passed and mode != 'nonadmin')}</isAdmin>",
          f"<authSid><![CDATA[{sid if passed else ''}]]></authSid>",
          "</QDocRoot>", sep="\n")


def files(q, config, body):
    assert q["sid"] == sid
    op = q["func"]
    directory = "/Container/monitor/zabbix"
    if op == "get_list":
        assert q["path"] == directory
        entries = [{"filename": p.name} for p in folder.iterdir()]
        print(json.dumps(dict(datas=entries, total=len(entries), status=1)))
        return
    if op == "upload":
        assert q["dest_path"] == directory and q["overwrite"] == "1"
        assert q["type"] == "standard" and q["progress"]
        name = re.search(r'file=@-;filename=["\x27]?([\w.-]+)', config)[1]
    elif op == "delete":
        assert q["path"] == directory and q["file_total"] == "1"
        name = q["file_name"]
    else:
        assert op == "download"
        name = q["source_file"]
        if q["source_path"] == directory + "/secrets":
            name = "secrets/" + name
        else:
            assert q["source_path"] == directory
    assert name in ("access", "nodes.yml", "secrets/admin_password") or re.fullmatch(
        r"nodes\.yml\.bak-add-node-\d{8}-\d{6}-\d+", name)
    path = folder / name
    record(f"{op} {name}")
    if op == "download":
        if not path.exists():
            sys.exit(22)
        data = path.read_bytes()
        if name == "nodes.yml" and mode == "changed" and (root / "events").read_text().count("download nodes.yml\n") == 2:
            data += b"\n"
        sys.stdout.buffer.write(data)
        return
    if op == "upload":
        if name == "nodes.yml" and mode == "corrupt" and not (root / "corrupted").exists():
            (root / "corrupted").touch()
            body += b"\n"
        path.write_bytes(body)
    elif q.get("force") == "1":
        path.unlink()
    else:
        path.rename(root / "recycle" / name)
    print(json.dumps({"status": 1}))


def as_list(value):
    return value if isinstance(value, list) else [value]


def rpc(method, p, headers):
    record(method)
    if method == "user.login":
        password = (folder / "secrets/admin_password").read_text().splitlines()[0]
        assert p == dict(username="Admin", password=password)
        return token
    assert f"authorization: bearer {token}".lower() in headers.lower()
    if method == "user.logout":
        return True
    ids = {str(i): name for i, name in enumerate(hosts, 101)}
    groups = [{"groupid": "11", "name": "Nodes/team"}]
    if method == "host.get":
        return [dict(hostid=i, host=name, name=name, status=str(int(mode == "disabled")),
                     hostgroups=groups, groups=groups)
                for i, name in ids.items() if name in as_list(p["filter"]["host"])]
    if method == "host.delete":
        for i in p:
            hosts.remove(ids[str(i)])
        state.write_text("".join(name + "\n" for name in hosts))
        return {"hostids": p}
    selected = as_list(p["hostids"])
    assert selected and all(str(i) in ids for i in selected)
    if method == "trigger.get":
        assert p["inherited"] is True
        assert p["tags"] == [{"tag": "lab-mail", "value": "host-down", "operator": "1"}]
        if mode == "no-trigger":
            return []
        return [dict(triggerid="42", description="範例", status=str(int(mode == "trigger-off")))]
    assert method == "item.get"
    now = int(time.time())
    uptime = "system.uptime[node_exporter]"
    keys = p.get("filter", {}).get("key_")
    search = p.get("search", {}).get("key_", "")
    rows = []
    for key in (uptime, "gpu.exporter.metrics", "gpu.temperature"):
        if keys and key not in as_list(keys):
            continue
        if not any(s.rstrip("*") in key for s in as_list(search)):
            continue
        stale = mode == "gpu-stale" and key == "gpu.temperature"
        if key == uptime:
            record("uptime")
            stale = mode == "stale" or (mode == "retry" and
                    (root / "events").read_text().splitlines().count("uptime") <= 2)
        for i in selected:
            rows.append(dict(hostid=str(i), key_=key, lastclock=str(now - (900 if stale else 1))))
    return rows


def http():
    raw, separator, body = sys.stdin.buffer.read().partition(b"\n--\n")
    assert separator
    options = {}
    for line in raw.decode().splitlines():
        match = re.match(r'^\s*-*([\w-]+)[\s=:]+(.+)$', line)
        if match:
            options[match[1]] = shlex.split(match[2])[0]
    for key in ("data", "data-binary", "data-raw", "d"):
        if key in options and options[key] != "@-":
            body = options[key].encode()
    url = urlsplit(options["url"])
    if url.path == "/api_jsonrpc.php":
        assert url.scheme == "http" and url.netloc == "127.0.0.1:8081"
        request = json.loads(body)
        result = rpc(request["method"], request["params"], raw.decode())
        print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}))
        return
    assert url.scheme == "https" and url.netloc == "127.0.0.1:443"
    q = dict(parse_qsl(url.query))
    if url.path == "/cgi-bin/filemanager/utilRequest.cgi":
        files(q, raw.decode().replace(r'\"', '"'), body)
        return
    q.update(parse_qsl(body.decode().strip()))
    if url.path == "/cgi-bin/authLogin.cgi":
        login(q)
    else:
        assert url.path == "/cgi-bin/authLogout.cgi" and q == dict(logout="1", sid=sid)
        record("logout")
        print("<QDocRoot/>")


args = sys.argv[1:]
cmd = " ".join(args)
record("ssh " + cmd, "argv")
if "-G" in args:
    print("hostname nas.lab.example")
elif "-O" in args or any(re.fullmatch(r"-[MfNnq]*N[MfNnq]*", a) for a in args):
    sys.exit(0)
elif "curl" in cmd:
    http()
elif "zabbix-setup" in cmd and "start -a" in cmd and (
        "inspect" not in cmd or re.search(r"\bstart['\"]?\s*$", cmd)):
    setup()
elif "inspect" in cmd and "zabbix-setup" in cmd:
    record("inspect")
    print("true" if mode == "running" else "false")
elif args[-1] not in ("true", ":", "nas.lab.example"):
    sys.exit(2)
