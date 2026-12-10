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
DIRECTORY_NAME = "LDAP"
DASHBOARD_ID = "1"
DASHBOARD_NAME = "Nodes overview"
DEFAULT_ADMIN_PASSWORD = "zabbix"
SUPER_ADMIN_ROLE_ID = "3"
USER_ROLE_ID = "1"

READONLY_UI = [
    "monitoring.dashboard",
    "monitoring.problems",
    "monitoring.hosts",
    "monitoring.latest_data",
]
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
        if len(parts) != 3:
            die(f"{ACCESS}:{n}: expected '<name> <ldap groups> <host regex|super>'")
        name, groups, hosts = parts
        if not re.fullmatch(r"[A-Za-z0-9_.-]+", name):
            die(f"{ACCESS}:{n}: bad name {name}")
        if name in names or name == "unassigned":
            die(f"{ACCESS}:{n}: name {name} is duplicated or reserved")
        names.add(name)
        ldap_groups = [g for g in groups.split(",") if g]
        if not ldap_groups:
            die(f"{ACCESS}:{n}: no LDAP group")
        if hosts == "super":
            pattern = None
        else:
            try:
                pattern = re.compile(hosts)
            except re.error as e:
                die(f"{ACCESS}:{n}: bad regex: {e}")
        entries.append({"name": name, "ldap": ldap_groups, "pattern": pattern})
    if not any(e["pattern"] is None for e in entries):
        die(f"{ACCESS}: needs one 'super' line")
    return entries


def parse_nodes():
    try:
        with open(NODES) as f:
            text = f.read()
    except (FileNotFoundError, IsADirectoryError):
        die(f"{NODES} not found")
    nodes = []
    target = None
    for line in text.splitlines():
        line = line.split("#", 1)[0]
        m = re.search(r"targets:\s*\[\s*['\"]?([^'\",\]\s]+)", line)
        if m:
            target = m.group(1)
            continue
        m = re.search(r"host:\s*['\"]?([A-Za-z0-9_.-]+)", line)
        if m and target:
            addr, _, port = target.rpartition(":")
            if not addr:
                addr, port = target, "9100"
            nodes.append({"host": m.group(1), "addr": addr, "port": port})
            target = None
    if not nodes:
        die(f"{NODES} has no node")
    return nodes


def wait_api():
    for _ in range(120):
        try:
            return call("apiinfo.version", {})
        except (urllib.error.URLError, ConnectionError, TimeoutError, ApiError, ValueError):
            time.sleep(5)
    die(f"{URL} not reachable")


def admin_login():
    password = read_secret("admin_password")
    if len(password) < 16:
        die("admin_password must be at least 16 characters")
    try:
        return call("user.login", {"username": "Admin", "password": password})
    except ApiError:
        pass
    try:
        auth = call("user.login", {"username": "Admin", "password": DEFAULT_ADMIN_PASSWORD})
    except ApiError:
        die("Admin login failed with admin_password and with the default password")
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
            existing[name] = call("hostgroup.create", {"name": name}, auth)["groupids"][0]
            log(f"host group created: {name}")
    return existing


def sync_hosts(auth, entries, nodes, groupids):
    tpl = call("template.get", {"output": ["templateid"], "filter": {"host": TEMPLATE}}, auth)
    if not tpl:
        die(f"template {TEMPLATE} not found")
    tplid = tpl[0]["templateid"]
    managed = set(groupids.values())
    current = {h["host"]: h for h in call("host.get", {
        "output": ["hostid", "host"], "selectHostGroups": ["groupid"],
        "selectParentTemplates": ["templateid"], "selectMacros": ["hostmacroid", "macro", "value"],
    }, auth)}
    seen = set()
    for node in nodes:
        name = node["host"]
        seen.add(name)
        wanted = [groupids[GROUP_PREFIX + e["name"]] for e in entries
                  if e["pattern"] is not None and e["pattern"].fullmatch(name)]
        if not wanted:
            wanted = [groupids[UNASSIGNED]]
        macros = {"{$NODE_EXPORTER_HOST}": node["addr"]}
        if node["port"] != "9100":
            macros["{$NODE_EXPORTER_PORT}"] = node["port"]
        host = current.get(name)
        if host is None:
            call("host.create", {
                "host": name,
                "groups": [{"groupid": g} for g in wanted],
                "templates": [{"templateid": tplid}],
                "macros": [{"macro": k, "value": v} for k, v in macros.items()],
            }, auth)
            log(f"host created: {name}")
            continue
        other = [g["groupid"] for g in host["hostgroups"] if g["groupid"] not in managed]
        groups = sorted(set(wanted) | set(other))
        templates = {t["templateid"] for t in host["parentTemplates"]} | {tplid}
        old_macros = {m["macro"]: m["value"] for m in host["macros"]}
        new_macros = dict(old_macros)
        new_macros.update(macros)
        if node["port"] == "9100":
            new_macros.pop("{$NODE_EXPORTER_PORT}", None)
        old_groups = sorted(g["groupid"] for g in host["hostgroups"])
        if old_groups == groups and new_macros == old_macros and tplid in {
                t["templateid"] for t in host["parentTemplates"]}:
            continue
        call("host.update", {
            "hostid": host["hostid"],
            "groups": [{"groupid": g} for g in groups],
            "templates": [{"templateid": t} for t in sorted(templates)],
            "macros": [{"macro": k, "value": v} for k, v in new_macros.items()],
        }, auth)
        log(f"host updated: {name}")
    for name, host in current.items():
        if name not in seen and any(g["groupid"] in managed for g in host["hostgroups"]):
            log(f"warning: host {name} is not in nodes.yml (not deleted)")


def ui_names(auth, roleid):
    roles = call("role.get", {"output": ["roleid"], "selectRules": ["ui"], "roleids": [roleid]}, auth)
    return [u["name"] for u in roles[0]["rules"]["ui"]]


def role_rules(all_ui, ui, api_access, api_methods, default_ui):
    return {
        "ui": [{"name": n, "status": "1" if n in ui else "0"} for n in all_ui],
        "ui.default_access": default_ui,
        "modules.default_access": "1",
        "api.access": api_access,
        "api.mode": "1" if api_methods else "0",
        "api": api_methods,
        "actions": [{"name": a, "status": "0"} for a in ACTIONS],
        "actions.default_access": "0",
    }


def ensure_role(auth, name, rtype, rules):
    found = call("role.get", {"output": ["roleid", "type"], "filter": {"name": name}}, auth)
    if found:
        roleid = found[0]["roleid"]
        if found[0]["type"] != rtype:
            die(f"role {name} exists with type {found[0]['type']}")
        call("role.update", {"roleid": roleid, "rules": rules}, auth)
        return roleid
    roleid = call("role.create", {"name": name, "type": rtype, "rules": rules}, auth)["roleids"][0]
    log(f"role created: {name}")
    return roleid


def ensure_usergroup(auth, name, params):
    found = call("usergroup.get", {"output": ["usrgrpid"], "filter": {"name": name}}, auth)
    if found:
        call("usergroup.update", dict(params, usrgrpid=found[0]["usrgrpid"]), auth)
        return found[0]["usrgrpid"]
    grpid = call("usergroup.create", dict(params, name=name), auth)["usrgrpids"][0]
    log(f"user group created: {name}")
    return grpid


def ensure_directory(auth, mappings):
    for value, label in ((LDAP_HOST, "LDAP_HOST"), (LDAP_BASE_DN, "LDAP_BASE_DN"),
                         (LDAP_BIND_USER, "LDAP_BIND_USER")):
        if not value:
            die(f"{label} is not set")
    params = {
        "idp_type": "1",
        "host": "ldaps://" + LDAP_HOST if LDAP_PORT == "636" else "ldap://" + LDAP_HOST,
        "port": LDAP_PORT,
        "base_dn": "ou=people," + LDAP_BASE_DN,
        "search_attribute": "uid",
        "bind_dn": f"uid={LDAP_BIND_USER},ou=people,{LDAP_BASE_DN}",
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
    found = [d for d in call("userdirectory.get", {"output": ["userdirectoryid", "name"]}, auth)
             if d["name"] == DIRECTORY_NAME]
    if found:
        dirid = found[0]["userdirectoryid"]
        call("userdirectory.update", dict(params, userdirectoryid=dirid), auth)
        return dirid
    dirid = call("userdirectory.create", dict(params, name=DIRECTORY_NAME), auth)["userdirectoryids"][0]
    log("LDAP user directory created")
    return dirid


def ensure_service_user(auth):
    rules = role_rules(ui_names(auth, SUPER_ADMIN_ROLE_ID), ["monitoring.dashboard"], "1",
                       ["user.get", "user.provision"], "0")
    rules["modules.default_access"] = "0"
    roleid = ensure_role(auth, SERVICE_ROLE, "3", rules)
    grpid = ensure_usergroup(auth, SERVICE_GROUP, {"gui_access": "3", "users_status": "0"})
    found = call("user.get", {"output": ["userid"], "filter": {"username": SERVICE_USER}}, auth)
    if found:
        userid = found[0]["userid"]
        call("user.update", {"userid": userid, "roleid": roleid,
                             "usrgrps": [{"usrgrpid": grpid}]}, auth)
    else:
        userid = call("user.create", {
            "username": SERVICE_USER, "passwd": secrets.token_urlsafe(32), "roleid": roleid,
            "usrgrps": [{"usrgrpid": grpid}],
        }, auth)["userids"][0]
        log(f"service user created: {SERVICE_USER}")
    path = os.path.join(SECRETS, "provision", "token")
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
        call("token.delete", [t["tokenid"] for t in old], auth)
    tokenid = call("token.create", {"name": TOKEN_NAME, "userid": userid}, auth)["tokenids"][0]
    token = call("token.generate", [tokenid], auth)[0]["token"]
    write_secret(path, token)
    log(f"provision token written to {path}")


def widget_fields(groupids):
    fields = [
        {"type": "0", "name": "show_lines", "value": "100"},
        {"type": "0", "name": "column", "value": "0"},
        {"type": "0", "name": "order", "value": "3"},
        {"type": "0", "name": "rf_rate", "value": "60"},
        {"type": "1", "name": "columns.0.name", "value": "Host"},
        {"type": "0", "name": "columns.0.data", "value": "2"},
    ]
    cols = [
        ("CPU %", "CPU utilization", "2", True),
        ("Memory %", "Memory utilization", "2", True),
        ("Root FS %", "FS [/]: Space: Used, in %", "2", True),
        ("Load 1m", "Load average (1m avg)", "1", False),
        ("Uptime", "System uptime", "1", False),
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


def sync_dashboard(auth, groupids):
    problems = [{"type": "2", "name": f"groupids.{i}", "value": g} for i, g in enumerate(groupids)]
    call("dashboard.update", {
        "dashboardid": DASHBOARD_ID,
        "name": DASHBOARD_NAME,
        "private": "0",
        "pages": [{"widgets": [
            {"type": "tophosts", "name": "Nodes", "x": "0", "y": "0", "width": "72", "height": "8",
             "fields": widget_fields(groupids)},
            {"type": "problems", "name": "Problems", "x": "0", "y": "8", "width": "72", "height": "5",
             "fields": problems},
        ]}],
    }, auth)


def main():
    entries = parse_access()
    nodes = parse_nodes()
    version = wait_api()
    log(f"Zabbix API {version}")
    auth = admin_login()
    names = [GROUP_PREFIX + e["name"] for e in entries if e["pattern"] is not None] + [UNASSIGNED]
    groupids = ensure_hostgroups(auth, names)
    sync_hosts(auth, entries, nodes, groupids)
    all_ui = ui_names(auth, USER_ROLE_ID)
    roleid = ensure_role(auth, READONLY_ROLE, "1", role_rules(all_ui, READONLY_UI, "0", [], "0"))
    mappings = []
    for e in entries:
        if e["pattern"] is None:
            grpid = ensure_usergroup(auth, USERGROUP_PREFIX + e["name"],
                                     {"gui_access": "0", "users_status": "0", "hostgroup_rights": []})
            role = SUPER_ADMIN_ROLE_ID
        else:
            grpid = ensure_usergroup(auth, USERGROUP_PREFIX + e["name"], {
                "gui_access": "0", "users_status": "0",
                "hostgroup_rights": [{"id": groupids[GROUP_PREFIX + e["name"]], "permission": "2"}],
            })
            role = roleid
        for g in e["ldap"]:
            mappings.append({"name": g, "roleid": role, "user_groups": [{"usrgrpid": grpid}]})
    dirid = ensure_directory(auth, mappings)
    disabled = call("usergroup.get", {"output": ["usrgrpid"], "filter": {"name": "Disabled"}}, auth)
    if not disabled:
        die("user group Disabled not found")
    call("authentication.update", {
        "ldap_auth_enabled": "1",
        "ldap_userdirectoryid": dirid,
        "ldap_jit_status": "1",
        "jit_provision_interval": "1h",
        "disabled_usrgrpid": disabled[0]["usrgrpid"],
        "authentication_type": "1",
    }, auth)
    call("housekeeping.update", {"hk_history_global": "1", "hk_history": HISTORY,
                                 "hk_trends_global": "1", "hk_trends": TRENDS}, auth)
    ensure_service_user(auth)
    sync_dashboard(auth, [groupids[GROUP_PREFIX + e["name"]] for e in entries if e["pattern"] is not None])
    log(f"setup done: {len(nodes)} hosts, {len(entries)} access entries")


if __name__ == "__main__":
    try:
        main()
    except ApiError as e:
        die(str(e))
