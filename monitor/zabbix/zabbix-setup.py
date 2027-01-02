import hashlib
import json
import os
import re
import secrets
import sys
import time
import urllib.error
import urllib.request

URL = os.environ.get("ZBX_URL", "http://web:8080/api_jsonrpc.php")
ACCESS = os.environ.get("ACCESS_FILE", "/run/zabbix/access")
NODES = os.environ.get("NODES_FILE", "/run/zabbix/nodes.yml")
SECRETS = os.environ.get("SECRETS_DIR", "/run/zabbix/secrets")
LDAP_HOST = os.environ.get("LDAP_HOST", "")
LDAP_PORT = os.environ.get("LDAP_PORT", "636")
LDAP_BASE_DN = os.environ.get("LDAP_BASE_DN", "")
LDAP_BIND_USER = os.environ.get("LDAP_BIND_USER", "")
TEMPLATE = os.environ.get("ZBX_TEMPLATE", "Linux by Prom")
HOST_DOWN_TAG = {"tag": "lab-mail", "value": "host-down"}
DISK_FULL_TAG = {"tag": "lab-mail", "value": "disk-full"}
DISK_TRIGGER = "Linux: FS [{#FSNAME}]: Space is critically low"
DISK_FULL_MACRO = "{$VFS.FS.PUSED.MAX.CRIT}"
DISK_FULL_PERCENT = "80"
HISTORY = os.environ.get("ZBX_HISTORY", "7d")
TRENDS = os.environ.get("ZBX_TRENDS", "365d")
GROUP_PREFIX = "Nodes/"
UNASSIGNED = GROUP_PREFIX + "unassigned"
USERGROUP_PREFIX = "LDAP "
READONLY_ROLE = "Read-only user"
SERVICE_ROLE = "Provisioner"
SERVICE_GROUP = "API service"
SERVICE_USER = "zbx-provision"
TOKEN_NAME = "provision"
TOKEN_FILE = os.path.join(SECRETS, "provision", "token")
DIRECTORY_NAME = "LDAP"
BIND_DN = f"uid={LDAP_BIND_USER},ou=people,{LDAP_BASE_DN}"
DASHBOARD_ID = "1"
DASHBOARD_NAME = "Nodes overview"
DASHBOARD_NAME_PREFIX = "Nodes: "
DEFAULT_ADMIN_PASSWORD = "zabbix"
LOGIN_TRIES = int(os.environ.get("LOGIN_TRIES", "10"))
LOGIN_RETRY_DELAY = int(os.environ.get("LOGIN_RETRY_DELAY", "35"))
SUPER_ADMIN_ROLE_ID = "3"
USER_ROLE_ID = "1"
TEMPLATE_GROUP = "Templates"
GPU_MASTER_KEY = "gpu.exporter.metrics"
EXTRA_TEMPLATE = "Node extras by Prom"
SWAP_TOTAL = "last(//system.swap.total[node_exporter])"
SWAP_FREE = "last(//system.swap.free[node_exporter])"
NODE_TCP_KEY = "net.tcp.service[tcp,{$NODE_EXPORTER_HOST},{$NODE_EXPORTER_PORT}]"
EXTRA_ITEMS = [{
    "name": "Node exporter TCP", "key_": NODE_TCP_KEY, "type": "3", "value_type": "3", "delay": "1m",
}, {
    "name": "Swap utilization", "key_": "system.swap.pused", "type": "15", "value_type": "0",
    "units": "%", "delay": "1m",
    "params": f"100*({SWAP_TOTAL}-{SWAP_FREE})/({SWAP_TOTAL}+({SWAP_TOTAL}=0))",
}]
GPU_ITEMS = [
    ("GPU utilization", "gpu.utilization", "%"),
    ("GPU memory used", "gpu.memory.used", "B"),
    ("GPU memory total", "gpu.memory.total", "B"),
    ("GPU temperature", "gpu.temperature", "°C"),
    ("GPU power", "gpu.power", "W"),
]
GPU_KINDS = {
    "nvidia": {
        "template": "GPU NVIDIA by Prom",
        "port": "9835",
        "metrics": {
            "gpu.utilization": ("nvidia_smi_utilization_gpu_ratio", "avg", "100"),
            "gpu.memory.used": ("nvidia_smi_memory_used_bytes", "sum", None),
            "gpu.memory.total": ("nvidia_smi_memory_total_bytes", "sum", None),
            "gpu.temperature": ("nvidia_smi_temperature_gpu", "max", None),
            "gpu.power": ("nvidia_smi_power_draw_watts", "sum", None),
        },
    },
    "jetson": {
        "template": "GPU Jetson by Prom",
        "port": "9101",
        "metrics": {
            "gpu.utilization": ("jetson_gpu_usage_percent", "max", None),
            "gpu.memory.used": ("jetson_gpu_memory_used_bytes", "max", None),
            "gpu.memory.total": ("jetson_gpu_memory_total_bytes", "max", None),
            "gpu.temperature": ('jetson_temperature_celsius{zone=~"gpu|tj"}', "max", None),
            "gpu.power": ("jetson_power_total_watts", "max", None),
        },
    },
}

READONLY_ACTIONS = []
READONLY_UI = [
    "monitoring.dashboard",
    "monitoring.hosts",
    "monitoring.latest_data",
]
READONLY_DENIED_WIDGETS = ["problems", "toptriggers"]
ACTIONS = [
    "edit_dashboards",
    "edit_maps",
    "acknowledge_problems",
    "suppress_problems",
    "close_problems",
    "change_severity",
    "add_problem_comments",
    "execute_scripts",
    "manage_api_tokens",
    "invoke_execute_now",
    "change_problem_ranking",
    "edit_own_media",
]
ADMIN_ACTIONS = [
    "edit_maintenance",
    "manage_scheduled_reports",
    "manage_sla",
    "select_server_for_monitoring",
]
SUPER_ADMIN_ACTIONS = ["edit_user_media"]


class ApiError(Exception):
    pass


def die(msg):
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(1)


def log(msg):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), msg, flush=True)


def call(method, params, auth=None):
    headers = {"Content-Type": "application/json-rpc"}
    if auth:
        headers["Authorization"] = "Bearer " + auth
    body = json.dumps({"jsonrpc": "2.0", "method": method, "params": params, "id": 1}).encode()
    req = urllib.request.Request(URL, body, headers)
    with urllib.request.urlopen(req, timeout=60) as resp:
        data = json.load(resp)
    if "error" in data:
        err = data["error"]
        raise ApiError(f"{method}: {err.get('message')} {err.get('data')}")
    return data["result"]


def read_secret(name, required=True):
    path = os.path.join(SECRETS, name)
    try:
        with open(path) as f:
            value = f.read().strip()
    except FileNotFoundError:
        value = ""
    except IsADirectoryError:
        die(f"{path} is a directory, not a file (docker creates one when the file is missing at "
            f"container start); remove it and put the secret file there")
    if required and not value:
        die(f"{path} is missing or empty")
    return value


def write_secret(path, value):
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    tmp = path + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(value + "\n")
    os.replace(tmp, path)


def parse_access():
    try:
        with open(ACCESS) as f:
            lines = f.read().splitlines()
    except (FileNotFoundError, IsADirectoryError):
        die(f"{ACCESS} not found (copy access.example)")
    entries = []
    names = set()
    for n, line in enumerate(lines, 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if len(parts) not in (3, 4) or (len(parts) == 4 and parts[3] != "dashboard"):
            die(f"{ACCESS}:{n}: expected '<name> <ldap groups> <host regex|-|super> [dashboard]'")
        name, groups, hosts = parts[:3]
        dashboard = len(parts) == 4
        if not re.fullmatch(r"[A-Za-z0-9_.-]+", name):
            die(f"{ACCESS}:{n}: bad name {name}")
        if name in names or name == "unassigned":
            die(f"{ACCESS}:{n}: name {name} is duplicated or reserved")
        names.add(name)
        ldap_groups = [g for g in groups.split(",") if g]
        if not ldap_groups:
            die(f"{ACCESS}:{n}: no LDAP group")
        if hosts == "super" and dashboard:
            die(f"{ACCESS}:{n}: a super line has no dashboard")
        if hosts in ("super", "-"):
            pattern = None
        else:
            try:
                pattern = re.compile(hosts)
            except re.error as e:
                die(f"{ACCESS}:{n}: bad regex: {e}")
        entries.append({"name": name, "ldap": ldap_groups, "pattern": pattern,
                        "super": hosts == "super", "dashboard": dashboard})
    if not any(e["super"] for e in entries):
        die(f"{ACCESS}: needs one 'super' line")
    return entries


def parse_nodes():
    try:
        with open(NODES) as f:
            text = f.read()
    except (FileNotFoundError, IsADirectoryError):
        die(f"{NODES} not found")
    items = []
    indent = None
    for line in text.splitlines():
        line = re.sub(r"(^|\s)#.*", "", line).rstrip()
        if not line or line == "---":
            continue
        dash = re.match(r"(\s*)-(?:\s|$)", line)
        if dash and (indent is None or len(dash.group(1)) <= indent):
            indent = len(dash.group(1))
            items.append(line)
        elif items:
            items[-1] += "\n" + line
    entries = []
    for item in items:
        m = re.search(r"\btargets:\s*(?:\[\s*|-\s+)['\"]?([^'\",\]\s]+)", item)
        if not m:
            die(f"{NODES}: entry without targets: {' '.join(item.split())}")
        entry = {"target": m.group(1)}
        for key, value in re.findall(r"\b(host|gpu|gpu_port):\s*['\"]?([A-Za-z0-9_.-]+)", item):
            entry.setdefault(key, value)
        access = re.search(r"\baccess:\s*['\"]?([^,}'\"\n]*)", item)
        entry["access"] = access.group(1).strip().split("+") if access else []
        if "" in entry["access"]:
            die(f"{NODES}: {entry['target']} 的 access 名稱不能空白")
        entries.append(entry)
    nodes = []
    for e in entries:
        if "host" not in e:
            log(f"warning: {NODES}: {e['target']} has no host label, skipped")
            continue
        if any(n["host"] == e["host"] for n in nodes):
            die(f"{NODES}: host {e['host']} is duplicated")
        addr, _, port = e["target"].rpartition(":")
        if not addr:
            addr, port = e["target"], "9100"
        gpu = e.get("gpu")
        if gpu is not None and gpu not in GPU_KINDS:
            die(f"{NODES}: host {e['host']}: unknown gpu '{gpu}' (use {', '.join(GPU_KINDS)})")
        gpu_port = e.get("gpu_port")
        if gpu_port is not None and (gpu is None or not gpu_port.isdigit()):
            die(f"{NODES}: host {e['host']}: gpu_port needs gpu and must be a number")
        nodes.append({"host": e["host"], "addr": addr, "port": port, "gpu": gpu,
                      "gpu_port": gpu_port or (GPU_KINDS[gpu]["port"] if gpu else None),
                      "access": e["access"]})
    if not nodes:
        die(f"{NODES} has no node")
    return nodes


def gpu_item_params(kind, key, name, units, masterid):
    pattern, func, mult = GPU_KINDS[kind]["metrics"][key]
    steps = [{"type": "22", "params": f"{pattern}\nfunction\n{func}",
              "error_handler": "0", "error_handler_params": ""}]
    if mult:
        steps.append({"type": "1", "params": mult, "error_handler": "0", "error_handler_params": ""})
    return {"name": name, "key_": key, "type": "18", "master_itemid": masterid, "value_type": "0",
            "units": units, "preprocessing": steps}


def sync_items(auth, tplid, wanted):
    current = {i["key_"]: i["itemid"] for i in call("item.get", {
        "output": ["itemid", "key_"], "templateids": [tplid], "inherited": False}, auth)}
    for params in wanted:
        if params["key_"] in current:
            state.write("item.update", dict(params, itemid=current[params["key_"]]), auth)
        else:
            current[params["key_"]] = state.write("item.create", dict(params, hostid=tplid), auth)["itemids"][0]
    return current


def ensure_template_trigger(auth, tplid, desc, expression, priority, *old_names, tags=None):
    params = {"description": desc, "expression": expression, "priority": priority}
    if tags is not None:
        params["tags"] = tags
    for name in (desc, *old_names):
        trig = call("trigger.get", {"output": ["triggerid"], "templateids": [tplid], "inherited": False,
                                    "filter": {"description": name}}, auth)
        if trig:
            break
    if trig:
        state.write("trigger.update", dict(params, triggerid=trig[0]["triggerid"]), auth)
    else:
        state.write("trigger.create", params, auth)


def ensure_gpu_templates(auth):
    group = call("templategroup.get", {"output": ["groupid"], "filter": {"name": TEMPLATE_GROUP}}, auth)
    if not group:
        die(f"template group {TEMPLATE_GROUP} not found")
    keys = {key for _, key, _ in GPU_ITEMS}
    tplids = {}
    for kind, spec in GPU_KINDS.items():
        name = spec["template"]
        macros = [{"macro": "{$GPU_EXPORTER_PORT}", "value": spec["port"]}]
        found = call("template.get", {"output": ["templateid"], "filter": {"host": name}}, auth)
        if found:
            tplid = found[0]["templateid"]
            state.write("template.update", {"templateid": tplid, "macros": macros}, auth)
        else:
            tplid = state.write("template.create", {
                "host": name, "groups": [{"groupid": group[0]["groupid"]}], "macros": macros,
                "description": f"GPU metrics from the {kind} GPU exporter, managed by zabbix-setup.",
            }, auth)["templateids"][0]
            log(f"template created: {name}")
        master = {"name": "GPU exporter: Get metrics", "key_": GPU_MASTER_KEY, "type": "19",
                  "url": "http://{$NODE_EXPORTER_HOST}:{$GPU_EXPORTER_PORT}/metrics",
                  "value_type": "4", "history": "0", "trends": "0", "delay": "1m", "timeout": "10s"}
        ids = sync_items(auth, tplid, [master])
        ids = sync_items(auth, tplid, [gpu_item_params(kind, key, label, units, ids[GPU_MASTER_KEY])
                                       for label, key, units in GPU_ITEMS])
        stale = [i for k, i in ids.items() if k != GPU_MASTER_KEY and k not in keys]
        if stale:
            state.write("item.delete", stale, auth)
        desc = "GPU exporter: no data for 5m"
        params = {"description": desc, "expression": f"nodata(/{name}/gpu.utilization,5m)=1",
                  "priority": "2"}
        trig = call("trigger.get", {"output": ["triggerid"], "templateids": [tplid], "inherited": False,
                                    "filter": {"description": desc}}, auth)
        if trig:
            state.write("trigger.update", dict(params, triggerid=trig[0]["triggerid"]), auth)
        else:
            state.write("trigger.create", params, auth)
        tplids[kind] = tplid
    return tplids


def ensure_extra_template(auth):
    group = call("templategroup.get", {"output": ["groupid"], "filter": {"name": TEMPLATE_GROUP}}, auth)
    if not group:
        die(f"template group {TEMPLATE_GROUP} not found")
    found = call("template.get", {"output": ["templateid"], "selectMacros": ["macro"],
                                  "filter": {"host": EXTRA_TEMPLATE}}, auth)
    if found:
        tplid = found[0]["templateid"]
    else:
        tplid = state.write("template.create", {
            "host": EXTRA_TEMPLATE, "groups": [{"groupid": group[0]["groupid"]}],
            "description": "Items calculated from Linux by Prom, managed by zabbix-setup.",
        }, auth)["templateids"][0]
        log(f"template created: {EXTRA_TEMPLATE}")
    if not found or not any(m["macro"] == "{$NODE_EXPORTER_PORT}" for m in found[0]["macros"]):
        state.write("usermacro.create", {"hostid": tplid, "macro": "{$NODE_EXPORTER_PORT}", "value": "9100"}, auth)
    keys = {i["key_"] for i in EXTRA_ITEMS}
    ids = sync_items(auth, tplid, EXTRA_ITEMS)
    stale = [i for k, i in ids.items() if k not in keys]
    if stale:
        state.write("item.delete", stale, auth)
    ensure_template_trigger(auth, tplid, "Host down: no response for 3 checks",
                            f'count(/{EXTRA_TEMPLATE}/{NODE_TCP_KEY},#3,"eq",0)=3', "4",
                            "Host down: no response for 3m", tags=[HOST_DOWN_TAG])
    return tplid


def mail_disk_full(auth, tplid):
    found = call("triggerprototype.get", {"output": ["triggerid"], "selectTags": ["tag", "value"],
                                          "templateids": [tplid], "inherited": False,
                                          "filter": {"description": DISK_TRIGGER}}, auth)
    if not found:
        print(f"warning: template {TEMPLATE} has no trigger {DISK_TRIGGER}; disk full is not mailed",
              file=sys.stderr, flush=True)
        return
    tags = [t for t in found[0]["tags"] if t["tag"] != DISK_FULL_TAG["tag"]]
    state.write("triggerprototype.update", {
        "triggerid": found[0]["triggerid"], "tags": tags + [DISK_FULL_TAG], "recovery_mode": "1",
        "recovery_expression": (f'max(/{TEMPLATE}/vfs.fs.pused[node_exporter,"{{#FSNAME}}"],15m)'
                                '<{$VFS.FS.PUSED.MAX.CRIT:"{#FSNAME}"}-5'),
    }, auth)
    macro = call("usermacro.get", {"output": ["hostmacroid", "value"], "hostids": [tplid],
                                   "filter": {"macro": DISK_FULL_MACRO}}, auth)
    if not macro:
        state.write("usermacro.create", {"hostid": tplid, "macro": DISK_FULL_MACRO, "value": DISK_FULL_PERCENT}, auth)
    elif macro[0]["value"] != DISK_FULL_PERCENT:
        state.write("usermacro.update", {"hostmacroid": macro[0]["hostmacroid"], "value": DISK_FULL_PERCENT}, auth)


def wait_api():
    for _ in range(120):
        try:
            return call("apiinfo.version", {})
        except (urllib.error.URLError, ConnectionError, TimeoutError, ApiError, ValueError):
            time.sleep(5)
    die(f"{URL} not reachable")


def admin_login(change_password=True):
    password = read_secret("admin_password")
    if change_password and len(password) < 16:
        die("admin_password must be at least 16 characters")
    auth = None
    for attempt in range(LOGIN_TRIES * 2):
        if attempt:
            log(f"Admin login failed, retrying in {LOGIN_RETRY_DELAY}s (account may be temporarily blocked)")
            time.sleep(LOGIN_RETRY_DELAY)
        if attempt % 2 == 0:
            try:
                return call("user.login", {"username": "Admin", "password": password}), None
            except ApiError:
                continue
        try:
            auth = call("user.login", {"username": "Admin", "password": DEFAULT_ADMIN_PASSWORD})
            break
        except ApiError:
            pass
    if not auth:
        die("Admin login failed with admin_password and with the default password")
    return auth, password


def change_admin_password(auth, password):
    admin = call("user.get", {"output": ["userid"], "filter": {"username": "Admin"}}, auth)[0]
    call("user.update", {"userid": admin["userid"], "current_passwd": DEFAULT_ADMIN_PASSWORD,
                         "passwd": password}, auth)
    log("Admin password changed from the default")
    return call("user.login", {"username": "Admin", "password": password})


def ensure_hostgroups(auth, names):
    existing = {g["name"]: g["groupid"] for g in call(
        "hostgroup.get", {"output": ["groupid", "name"], "filter": {"name": names}}, auth)}
    for name in names:
        if name not in existing:
            existing[name] = state.write("hostgroup.create", {"name": name}, auth)["groupids"][0]
            log(f"host group created: {name}")
    return existing


def sync_hosts(auth, entries, nodes, groupids, gpu_tplids, extra_tplid):
    tpl = call("template.get", {"output": ["templateid"], "filter": {"host": TEMPLATE}}, auth)
    if not tpl:
        die(f"template {TEMPLATE} not found")
    mail_disk_full(auth, tpl[0]["templateid"])
    base = {tpl[0]["templateid"], extra_tplid}
    gpu_managed = set(gpu_tplids.values())
    managed = set(groupids.values())
    current = {h["host"]: h for h in call("host.get", {
        "output": ["hostid", "host"], "selectHostGroups": ["groupid"],
        "selectParentTemplates": ["templateid"], "selectMacros": ["hostmacroid", "macro", "value", "type", "description"],
    }, auth)}
    seen = set()
    unassigned = []
    for node in nodes:
        name = node["host"]
        seen.add(name)
        wanted = [groupids[GROUP_PREFIX + e["name"]] for e in entries if not e["super"] and (
            e["name"] in node["access"] or (e["pattern"] is not None and e["pattern"].fullmatch(name)))]
        if not wanted:
            wanted = [groupids[UNASSIGNED]]
            unassigned.append(name)
        gpu_tpl = {gpu_tplids[node["gpu"]]} if node["gpu"] else set()
        gpu_note = f" (gpu: {node['gpu']})" if node["gpu"] else ""
        macros = {"{$NODE_EXPORTER_HOST}": node["addr"]}
        if node["port"] != "9100":
            macros["{$NODE_EXPORTER_PORT}"] = node["port"]
        custom_gpu_port = bool(node["gpu"]) and node["gpu_port"] != GPU_KINDS[node["gpu"]]["port"]
        if custom_gpu_port:
            macros["{$GPU_EXPORTER_PORT}"] = node["gpu_port"]
        host = current.get(name)
        if host is None:
            state.write("host.create", {
                "host": name,
                "groups": [{"groupid": g} for g in wanted],
                "templates": [{"templateid": t} for t in sorted(base | gpu_tpl)],
                "macros": [{"macro": k, "value": v} for k, v in macros.items()],
            }, auth)
            log(f"host created: {name}{gpu_note}")
            continue
        other = [g["groupid"] for g in host["hostgroups"] if g["groupid"] not in managed]
        groups = sorted(set(wanted) | set(other))
        old_templates = {t["templateid"] for t in host["parentTemplates"]}
        templates = (old_templates - gpu_managed) | base | gpu_tpl
        clear = (old_templates & gpu_managed) - gpu_tpl
        old_macros = {m["macro"]: m for m in host["macros"]}
        new_macros = dict(old_macros)
        for key, value in macros.items():
            if old_macros.get(key, {}).get("value") != value:
                new_macros[key] = {"macro": key, "value": value}
        if node["port"] == "9100":
            new_macros.pop("{$NODE_EXPORTER_PORT}", None)
        if not custom_gpu_port:
            new_macros.pop("{$GPU_EXPORTER_PORT}", None)
        old_groups = sorted(g["groupid"] for g in host["hostgroups"])
        if old_groups == groups and new_macros == old_macros and templates == old_templates:
            continue
        params = {
            "hostid": host["hostid"],
            "groups": [{"groupid": g} for g in groups],
            "templates": [{"templateid": t} for t in sorted(templates)],
            "macros": list(new_macros.values()),
        }
        if clear:
            params["templates_clear"] = [{"templateid": t} for t in sorted(clear)]
        state.write("host.update", params, auth)
        log(f"host updated: {name}{gpu_note}")
    for name, host in current.items():
        if name not in seen and any(g["groupid"] in managed for g in host["hostgroups"]):
            log(f"warning: host {name} is not in nodes.yml (not deleted)")
    if unassigned:
        log(f"warning: {len(unassigned)} host(s) in {UNASSIGNED}, not matched by any access regex "
            f"and not on the Nodes overview: {', '.join(unassigned)}")


def check_node_access(entries, nodes):
    names = {e["name"] for e in entries if not e["super"]}
    for node in nodes:
        for a in node["access"]:
            if a not in names:
                die(f"{NODES}: host {node['host']}: access '{a}' is not a non-super name in {ACCESS}")


def ui_names(auth, roleid):
    roles = call("role.get", {"output": ["roleid"], "selectRules": ["ui"], "roleids": [roleid]}, auth)
    return [u["name"] for u in roles[0]["rules"]["ui"]]


def role_actions(rtype):
    names = list(ACTIONS)
    if rtype in ("2", "3"):
        names += ADMIN_ACTIONS
    if rtype == "3":
        names += SUPER_ADMIN_ACTIONS
    return names


def role_rules(all_ui, ui, api_access, api_methods, default_ui, actions=(), rtype="1"):
    return {
        "ui": [{"name": n, "status": "1" if n in ui else "0"} for n in all_ui],
        "ui.default_access": default_ui,
        "modules.default_access": "1",
        "api.access": api_access,
        "api.mode": "1" if api_methods else "0",
        "api": api_methods,
        "actions": [{"name": a, "status": "1" if a in actions else "0"} for a in role_actions(rtype)],
        "actions.default_access": "0",
    }


def ensure_role(auth, name, rtype, rules):
    found = call("role.get", {"output": ["roleid", "type"], "filter": {"name": name}}, auth)
    if found:
        roleid = found[0]["roleid"]
        if found[0]["type"] != rtype:
            die(f"role {name} exists with type {found[0]['type']}")
        state.write("role.update", {"roleid": roleid, "rules": rules}, auth)
        return roleid
    roleid = state.write("role.create", {"name": name, "type": rtype, "rules": rules}, auth)["roleids"][0]
    log(f"role created: {name}")
    return roleid


def ensure_usergroup(auth, name, params):
    found = call("usergroup.get", {"output": ["usrgrpid"], "filter": {"name": name}}, auth)
    if found:
        state.write("usergroup.update", dict(params, usrgrpid=found[0]["usrgrpid"]), auth)
        return found[0]["usrgrpid"]
    grpid = state.write("usergroup.create", dict(params, name=name), auth)["usrgrpids"][0]
    log(f"user group created: {name}")
    return grpid


def ensure_directory(auth, mappings, found):
    for value, label in ((LDAP_HOST, "LDAP_HOST"), (LDAP_BASE_DN, "LDAP_BASE_DN"),
                         (LDAP_BIND_USER, "LDAP_BIND_USER")):
        if not value:
            die(f"{label} is not set")
    params = {
        "idp_type": "1",
        "host": "ldaps://" + LDAP_HOST,
        "port": LDAP_PORT,
        "base_dn": "ou=people," + LDAP_BASE_DN,
        "search_attribute": "uid",
        "bind_dn": BIND_DN,
        "bind_password": read_secret("ldap_bind_password"),
        "start_tls": "0",
        "group_basedn": "ou=group," + LDAP_BASE_DN,
        "group_name": "cn",
        "group_member": "memberUid",
        "group_filter": "(memberUid=%{user})",
        "user_username": "cn",
        "provision_status": "1",
        "provision_groups": mappings,
    }
    if found:
        dirid = found[0]["userdirectoryid"]
        state.write("userdirectory.update", dict(params, userdirectoryid=dirid), auth)
        return dirid
    dirid = state.write("userdirectory.create", dict(params, name=DIRECTORY_NAME), auth)["userdirectoryids"][0]
    log("LDAP user directory created")
    return dirid


def ensure_service_user(auth):
    rules = role_rules(ui_names(auth, SUPER_ADMIN_ROLE_ID), ["monitoring.dashboard"], "1",
                       ["user.get", "user.provision"], "0", rtype="3")
    rules["modules.default_access"] = "0"
    roleid = ensure_role(auth, SERVICE_ROLE, "3", rules)
    grpid = ensure_usergroup(auth, SERVICE_GROUP, {"gui_access": "3", "users_status": "0"})
    found = call("user.get", {"output": ["userid"], "filter": {"username": SERVICE_USER}}, auth)
    if found:
        userid = found[0]["userid"]
        state.write("user.update", {"userid": userid, "roleid": roleid,
                             "usrgrps": [{"usrgrpid": grpid}]}, auth)
    else:
        userid = state.write("user.create", {
            "username": SERVICE_USER, "passwd": secrets.token_urlsafe(32), "roleid": roleid,
            "usrgrps": [{"usrgrpid": grpid}],
        }, auth)["userids"][0]
        log(f"service user created: {SERVICE_USER}")
    path = TOKEN_FILE
    try:
        with open(path) as f:
            token = f.read().strip()
    except FileNotFoundError:
        token = ""
    if token:
        try:
            call("user.get", {"output": ["userid"], "limit": 1}, token)
            return
        except ApiError:
            pass
    old = call("token.get", {"output": ["tokenid"], "userids": [userid],
                             "filter": {"name": TOKEN_NAME}}, auth)
    if old:
        state.write("token.delete", [t["tokenid"] for t in old], auth)
    tokenid = state.write("token.create", {"name": TOKEN_NAME, "userid": userid}, auth)["tokenids"][0]
    token = state.write("token.generate", [tokenid], auth)[0]["token"]
    state.data["token_digest"] = hashlib.sha256(token.encode()).hexdigest()
    state.save()
    write_secret(path, token)
    log(f"provision token written to {path}")


OVERVIEW_COLUMNS = [
    ("CPU %", "CPU utilization", "2", True),
    ("Memory %", "Memory utilization", "2", True),
    ("Swap %", "Swap utilization", "2", True),
    ("Root FS %", "FS [/]: Space: Used, in %", "2", True),
    ("GPU %", "GPU utilization", "2", True),
    ("Load 1m", "Load average (1m avg)", "1", False),
    ("Uptime", "System uptime", "1", False),
]
GROUP_COLUMNS = [
    ("CPU %", "CPU utilization", "2", True),
    ("Memory %", "Memory utilization", "2", True),
    ("Root FS %", "FS [/]: Space: Used, in %", "2", True),
    ("GPU %", "GPU utilization", "2", True),
    ("GPU temp", "GPU temperature", "1", False),
    ("GPU power", "GPU power", "1", False),
    ("GPU memory", "GPU memory used", "1", False),
    ("Load 1m", "Load average (1m avg)", "1", False),
    ("Uptime", "System uptime", "1", False),
]


def widget_fields(groupids, cols=OVERVIEW_COLUMNS):
    fields = [
        {"type": "0", "name": "show_lines", "value": "100"},
        {"type": "0", "name": "column", "value": "0"},
        {"type": "0", "name": "order", "value": "2"},
        {"type": "0", "name": "rf_rate", "value": "60"},
        {"type": "1", "name": "columns.0.name", "value": "Host"},
        {"type": "0", "name": "columns.0.data", "value": "2"},
    ]
    for i, (label, item, display, percent) in enumerate(cols, 1):
        fields += [
            {"type": "1", "name": f"columns.{i}.name", "value": label},
            {"type": "0", "name": f"columns.{i}.data", "value": "1"},
            {"type": "1", "name": f"columns.{i}.item", "value": item},
            {"type": "0", "name": f"columns.{i}.display", "value": display},
        ]
        if percent:
            fields += [
                {"type": "1", "name": f"columns.{i}.min", "value": "0"},
                {"type": "1", "name": f"columns.{i}.max", "value": "100"},
                {"type": "1", "name": f"columnsthresholds.{i}.color.0", "value": "FFFF00"},
                {"type": "1", "name": f"columnsthresholds.{i}.threshold.0", "value": "70"},
                {"type": "1", "name": f"columnsthresholds.{i}.color.1", "value": "FF4000"},
                {"type": "1", "name": f"columnsthresholds.{i}.threshold.1", "value": "90"},
            ]
    fields += [{"type": "2", "name": f"groupids.{i}", "value": g} for i, g in enumerate(groupids)]
    return fields


def dashboard_pages(groupids, cols=OVERVIEW_COLUMNS):
    return [{"widgets": [
        {"type": "tophosts", "name": "Nodes", "x": "0", "y": "0", "width": "72", "height": "8",
         "fields": widget_fields(groupids, cols)},
    ]}]


def sync_dashboard(auth, groupids):
    state.write("dashboard.update", {
        "dashboardid": DASHBOARD_ID,
        "name": DASHBOARD_NAME,
        "private": "0",
        "users": [],
        "userGroups": [],
        "pages": dashboard_pages(groupids),
    }, auth)


def sync_group_dashboard(auth, name, groupid, usrgrpid):
    title = DASHBOARD_NAME_PREFIX + name
    params = {
        "private": "1",
        "users": [],
        "userGroups": [{"usrgrpid": usrgrpid, "permission": "2"}],
        "pages": dashboard_pages([groupid], GROUP_COLUMNS),
    }
    found = call("dashboard.get", {"output": ["dashboardid"], "filter": {"name": title}}, auth)
    if found:
        state.write("dashboard.update", dict(params, dashboardid=found[0]["dashboardid"]), auth)
        return
    state.write("dashboard.create", dict(params, name=title), auth)
    log(f"dashboard created: {title}")


def main():
    from zabbix_state import StateError

    try:
        run()
    except StateError as e:
        die(str(e))


def run():
    from zabbix_state import State, read, restore

    global state
    path = os.environ.get("SETUP_STATE", "/run/zabbix/state/setup.json")
    if sys.argv[1:] == ["remove"]:
        data = read(path)
        if data is None:
            log(f"No setup state at {path}, nothing to remove")
            return
        log(f"Zabbix API {wait_api()}")
        auth, _ = admin_login(change_password=False)
        if data["before"].get("userdirectory"):
            password = read_secret("ldap_bind_password", required=False)
            if password:
                for directory in data["before"]["userdirectory"].values():
                    directory["bind_password"] = password
        problems = restore(call, auth, data, ("dashboard", "token", "user", "userdirectory", "usergroup",
                                              "role", "host", "triggerprototype", "trigger", "item", "usermacro",
                                              "template", "hostgroup"), log)
        if problems:
            die("\n".join(problems))
        if "token_digest" in data:
            try:
                with open(TOKEN_FILE, "rb") as f:
                    digest = hashlib.sha256(f.read().strip()).hexdigest()
                if digest == data["token_digest"]:
                    os.unlink(TOKEN_FILE)
            except FileNotFoundError:
                pass
        os.unlink(path)
        log("setup remove done")
        return
    entries = parse_access()
    nodes = parse_nodes()
    check_node_access(entries, nodes)
    version = wait_api()
    log(f"Zabbix API {version}")
    auth, password = admin_login()
    state = State(path, call, log, lambda: call("user.get", {
        "output": ["userid"], "filter": {"username": SERVICE_USER}}, auth), setup_auth=auth)
    found = [d for d in call("userdirectory.get", {"output": [
                 "userdirectoryid", "name", "bind_dn", "provision_status", "group_filter", "group_membership"]}, auth)
             if d["name"] == DIRECTORY_NAME]
    if (found and found[0]["userdirectoryid"] not in state.data["created"].get("userdirectory", [])
            and found[0].get("bind_dn") != BIND_DN):
        die("LDAP bind_dn differs. The API cannot read the old bind password and remove cannot restore it. "
            "Set the existing bind_dn to the configured value or rename the directory first.")
    if (found and found[0]["userdirectoryid"] not in state.data["created"].get("userdirectory", [])
            and found[0]["userdirectoryid"] not in state.data["before"].get("userdirectory", {})):
        if found[0].get("provision_status") == "0":
            if any(u["userdirectoryid"] == found[0]["userdirectoryid"] for u in
                   call("user.get", {"output": ["userid", "userdirectoryid"]}, auth)):
                die("Provisioning is off for the existing LDAP directory. remove cannot restore user roles and "
                    "groups. Enable provisioning or rename the directory first.")
        else:
            group_filter = found[0].get("group_filter") or ""
            if found[0].get("group_membership") or "%{ref}" in group_filter or "%{user}" not in group_filter:
                die("remove cannot check LDAP before restoring roles and groups. Clear the group membership attribute "
                    "and use a group filter containing %{user} but no %{ref}, or rename the directory first.")
    titles = [DASHBOARD_NAME_PREFIX + e["name"] for e in entries if e["dashboard"]]
    for board in call("dashboard.get", {"output": ["dashboardid", "name"]}, auth):
        if board["dashboardid"] == DASHBOARD_ID or board["name"] in titles:
            state.keep_dashboard(board["dashboardid"], auth)
    state.save()
    if password:
        auth = change_admin_password(auth, password)
    names = [GROUP_PREFIX + e["name"] for e in entries if not e["super"]] + [UNASSIGNED]
    groupids = ensure_hostgroups(auth, names)
    sync_hosts(auth, entries, nodes, groupids, ensure_gpu_templates(auth), ensure_extra_template(auth))
    all_ui = ui_names(auth, USER_ROLE_ID)
    rules = role_rules(all_ui, READONLY_UI, "0", [], "0", READONLY_ACTIONS)
    modules = call("module.get", {"output": ["moduleid", "id"]}, auth)
    rules["modules"] = [{"moduleid": m["moduleid"], "status": "0"} for m in modules
                        if m["id"] in READONLY_DENIED_WIDGETS]
    roleid = ensure_role(auth, READONLY_ROLE, "1", rules)
    mappings = []
    usrgrpids = {}
    for e in entries:
        if e["super"]:
            grpid = ensure_usergroup(auth, USERGROUP_PREFIX + e["name"],
                                     {"gui_access": "0", "users_status": "0", "hostgroup_rights": []})
            role = SUPER_ADMIN_ROLE_ID
        else:
            grpid = ensure_usergroup(auth, USERGROUP_PREFIX + e["name"], {
                "gui_access": "0", "users_status": "0",
                "hostgroup_rights": [{"id": groupids[GROUP_PREFIX + e["name"]], "permission": "2"}],
            })
            role = roleid
        usrgrpids[e["name"]] = grpid
        for g in e["ldap"]:
            mappings.append({"name": g, "roleid": role, "user_groups": [{"usrgrpid": grpid}]})
    dirid = ensure_directory(auth, mappings, found)
    disabled = call("usergroup.get", {"output": ["usrgrpid"], "filter": {"name": "Disabled"}}, auth)
    if not disabled:
        die("user group Disabled not found")
    state.write("authentication.update", {
        "ldap_auth_enabled": "1",
        "ldap_userdirectoryid": dirid,
        "ldap_jit_status": "1",
        "jit_provision_interval": "1d",
        "disabled_usrgrpid": disabled[0]["usrgrpid"],
        "authentication_type": "1",
    }, auth)
    state.write("housekeeping.update", {"hk_history_global": "1", "hk_history": HISTORY,
                                 "hk_trends_global": "1", "hk_trends": TRENDS}, auth)
    ensure_service_user(auth)
    sync_dashboard(auth, [groupids[GROUP_PREFIX + e["name"]] for e in entries if not e["super"]])
    for e in entries:
        if e["dashboard"]:
            sync_group_dashboard(auth, e["name"], groupids[GROUP_PREFIX + e["name"]], usrgrpids[e["name"]])
    log(f"setup done: {len(nodes)} hosts ({sum(1 for n in nodes if n['gpu'])} with gpu), {len(entries)} access entries")


if __name__ == "__main__":
    try:
        main()
    except ApiError as e:
        die(str(e))
