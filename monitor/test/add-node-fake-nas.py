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
    saved = root / "settings.json"
    settings = json.loads(saved.read_text())
    data = re.sub(r"#.*", "", (folder / "nodes.yml").read_text())
    entries = re.findall(r"- targets: \['([^']+)'\]\s+labels: \{([^}]+)\}", data)
    gpu_count = 0
    for target, raw in entries:
        labels = dict(pair.strip().split(": ", 1) for pair in raw.split(","))
        name = labels["host"]
        gpu = labels.get("gpu")
        gpu_count += bool(gpu)
        current = [target, labels]
        if name not in hosts:
            hosts.append(name)
            action = "created"
        elif settings.get(name) != current:
            action = "updated"
        else:
            action = None
        settings[name] = current
        if action:
            event = f"host {action}: {name}"
            record(event)
            suffix = f" (gpu: {gpu})" if gpu else ""
            print(f"2025-01-01 12:00:00 {event}{suffix}")
    state.write_text("".join(name + "\n" for name in hosts))
    saved.write_text(json.dumps(settings))
    if mode == "error":
        print("2025-01-01 12:00:00 error: 設定失敗", file=sys.stderr)
    if mode != "no-done":
        print(f"2025-01-01 12:00:00 setup done: {len(entries)} hosts ({gpu_count} with gpu), 1 access entries")
    if mode == "concurrent":
        (folder / "nodes.yml").write_bytes((root / "other").read_bytes())
        record("external-write")
        sys.exit(1)
    if mode == "nonzero":
        sys.exit(1)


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
    if q["func"] != "download":
        assert q["sid"] == sid
    op = q["func"]
    directory = "/Container/monitor/zabbix"
    if op == "get_list":
        assert q["path"] == directory
        paths = sorted(folder.iterdir())
        start = int(q.get("start", -1))
        limit = int(q.get("limit", 0))
        page = []
        if (start >= 0 and limit > 0 and q.get("sort") == "filename"
                and q.get("dir") == "ASC" and q.get("list_mode") == "all"):
            page = paths[start:start + limit]
        record(f"get_list {start} {limit} {len(page)}")
        entries = [dict(filename=p.name, isfolder=int(p.is_dir()), filesize=str(p.stat().st_size),
                        group="everyone", owner="owner") for p in page]
        print(json.dumps(dict(medialib=1, total=len(paths), max_item_limit=2520000,
                              real_total=len(paths), exceed_max=0, acl=7, datas=entries)))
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
        if q.get("sid") != sid or (mode == "expired" and name == "nodes.yml"):
            print(json.dumps({"status": 3, "success": "true"}))
            return 200
        if not path.exists():
            return 404
        if mode == "redirect" and name == "nodes.yml":
            return 302
        data = path.read_bytes()
        if name == "nodes.yml" and mode == "changed" and (root / "events").read_text().count("download nodes.yml\n") == 2:
            data += b"\n"
        if name == "nodes.yml" and mode == "bad-read" and not (root / "bad-read").exists():
            if "upload nodes.yml" in (root / "events").read_text().splitlines():
                (root / "bad-read").touch()
                data += b"\n"
        sys.stdout.buffer.write(data)
        return
    if op == "upload":
        if name == "nodes.yml" and mode == "corrupt" and not (root / "corrupted").exists():
            (root / "corrupted").touch()
            body += b"\n"
        path.write_bytes(body)
    elif q.get("force") == "1":
        if mode != "retry-delete" or (root / "events").read_text().splitlines().count(f"delete {name}") > 1:
            path.unlink(missing_ok=True)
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
    names = os.getenv("FAKE_HOSTGROUPS", "Nodes/team").split()
    groups = [dict(groupid=str(i), name=name) for i, name in enumerate(names, 11)]
    if method == "host.get":
        if mode == "missing-host" and "start" in (root / "events").read_text().splitlines():
            ids = {i: name for i, name in ids.items() if name != "box-02"}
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


def http(options):
    config = args[args.index("-K") + 1]
    raw = sys.stdin.buffer.read() if config == "-" else Path(config).read_bytes()
    stdin = sys.stdin.buffer.read()
    record(raw.decode(), "curl-config")
    record(stdin.decode(), "curl-stdin")
    body = b""
    for line in raw.decode().splitlines():
        match = re.match(r'^\s*-*([\w-]+)[\s=:]+(.+)$', line)
        if line.strip().lstrip("-") == "fail":
            options["fail"] = True
        if match:
            options[match[1]] = shlex.split(match[2])[0]
    for key in ("data", "data-binary", "data-raw", "d"):
        if key in options:
            body = stdin if options[key] == "@-" else options[key].encode()
    if "file=@-" in options.get("form", ""):
        body = stdin
    url = urlsplit(options["url"])
    if url.path == "/api_jsonrpc.php":
        assert url.scheme == "http" and url.netloc == "127.0.0.1:8081"
        request = json.loads(body)
        result = rpc(request["method"], request["params"], raw.decode())
        if request["method"] == "user.logout" and (root / "fail-zbx-logout").exists():
            record("zbx-logout-broken")
            print("[]")
            return
        print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}))
        return
    assert url.scheme == "https" and url.netloc == "127.0.0.1:443"
    q = dict(parse_qsl(url.query))
    if url.path == "/cgi-bin/filemanager/utilRequest.cgi":
        return files(q, raw.decode().replace(r'\"', '"'), body)
    q.update(parse_qsl(body.decode().strip()))
    if url.path == "/cgi-bin/authLogin.cgi":
        login(q)
    else:
        assert url.path == "/cgi-bin/authLogout.cgi" and q == dict(logout="1", sid=sid)
        if (root / "fail-logout").exists():
            record("logout-failed")
            sys.exit(1)
        record("logout")
        print("<QDocRoot/>")


args = sys.argv[1:]
tool = Path(sys.argv[0]).name
record(" ".join([tool, *args]).replace("\n", r"\n"), "argv")
if tool == "ssh":
    if "-G" in args:
        print("hostname nas.lab.example")
        sys.exit(0)
    if "-O" in args or any(re.fullmatch(r"-[MfNnq]*N[MfNnq]*", a) for a in args):
        sys.exit(0)
    command = " ".join(args[args.index("nas.lab.example") + 1:])
    os.environ["PATH"] = str(root / "remote") + os.pathsep + os.environ["PATH"]
    os.environ["TMPDIR"] = str(root / "remote-tmp")
    os.execlp("sh", "sh", "-c", command)
elif tool in ("mkdir", "rmdir"):
    lock = root / "remote-tmp/add-node.lock"
    assert args == ["/tmp/add-node.lock"]
    if tool == "mkdir":
        lock.mkdir()
        record("lock")
    else:
        if (root / "fail-rmdir").exists():
            record("unlock-failed")
            sys.exit(1)
        lock.rmdir()
        record("unlock")
elif tool == "curl":
    options = {}
    code = http(options) or 200
    if code != 200:
        record(f"HTTP {code}")
    fmt = options.get("write-out", options.get("w", ""))
    fmt = fmt.replace(r"\n", "\n").replace(r"\t", "\t")
    sys.stdout.write(fmt.replace("%{http_code}", str(code)).replace("%{response_code}", str(code)))
    if code >= 400 and options.get("fail"):
        sys.exit(22)
elif tool == "docker" and args == ["start", "-a", "zabbix-setup"]:
    setup()
elif tool == "docker" and args == ["inspect", "-f", "{{.State.Running}}", "zabbix-setup"]:
    record("inspect")
    print("true" if mode == "running" else "false")
else:
    sys.exit(2)
