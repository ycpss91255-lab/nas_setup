import copy
import importlib.util
import itertools
import json
import os
import re
import sys

IDS = {
    "hostgroup": "groupids", "host": "hostids", "template": "templateids", "item": "itemids",
    "trigger": "triggerids", "role": "roleids", "usergroup": "usrgrpids",
    "userdirectory": "userdirectoryids", "user": "userids", "token": "tokenids",
    "dashboard": "dashboardids", "action": "actionids", "mediatype": "mediatypeids",
    "usermacro": "hostmacroids", "itemprototype": "itemids", "triggerprototype": "triggerids", "graph": "graphids", "graphprototype": "graphids",
}
counter = itertools.count(100)
calls = []
fail_save = False
remove_started = False
members = json.loads(os.environ.get("FAKE_MEMBERS", "{}"))
existing = json.loads(os.environ.get("FAKE_DASHBOARDS", "{}"))
seed = json.loads(os.environ.get("FAKE_OBJECTS", "{}"))
seed.setdefault("role", []).extend(
    {"roleid": i, "name": name, "type": "1"} for name, i in json.loads(os.environ.get("FAKE_ROLES", "{}")).items())
modules = [{"moduleid": str(i + 1), "id": m} for i, m in enumerate(
    ("problems", "problemsbysv", "problemhosts", "trigover", "tophosts", "svggraph",
     "toptriggers", "hostcard", "hostnavigator", "itemnavigator", "topitems", "itemcard",
     "geomap", "navtree", "map", "gauge", "item", "piechart"))]
seed.setdefault("usergroup", [{"name": "Disabled", "usrgrpid": "9"}])
seed.setdefault("user", [{"username": "Admin", "userid": "1", "userdirectoryid": "0"}])
seed.setdefault("template", [{"templateid": "10", "host": os.environ.get("ZBX_TEMPLATE", "Linux by Prom")}])

dashboards = seed.setdefault("dashboard", [{"dashboardid": "1", "name": "Global view"}])
dashboards.extend({"dashboardid": i, "name": name} for name, i in existing.items())
for obj in IDS:
    seed.setdefault(obj, [])
if "FAKE_HOST_DOWN" in os.environ:
    seed["template"].append({"templateid": "11", "host": "Node extras by Prom", "macros": []})
    if os.environ["FAKE_HOST_DOWN"] == "1":
        seed["usermacro"].append({"hostmacroid": "81", "hostid": "11", "macro": "{$NODE_EXPORTER_PORT}", "value": "9200"})
        seed["item"].append({"itemid": "82", "hostid": "11", "name": "Old TCP", "delay": "3m", "type": "3",
                             "value_type": "3", "key_": "net.tcp.service[tcp,{$NODE_EXPORTER_HOST},{$NODE_EXPORTER_PORT}]"})
        seed["trigger"].append({"triggerid": "83", "hostid": "11", "description": "Host down: no response for 3m",
                                "expression": "max(/Node extras by Prom/net.tcp.service[tcp,{$NODE_EXPORTER_HOST},"
                                              "{$NODE_EXPORTER_PORT}],#3)=0", "priority": "3", "tags": [{"tag": "old", "value": "yes"}]})
if "FAKE_NO_DISK" not in os.environ and not seed["triggerprototype"]:
    seed["triggerprototype"].append({
        "triggerid": "90", "hostid": "10", "description": "Linux: FS [{#FSNAME}]: Space is critically low",
        "expression": 'last(/Linux by Prom/vfs.fs.pused[node_exporter,"{#FSNAME}"])>90', "recovery_mode": "0",
        "recovery_expression": "", "priority": "3",
        "tags": [{"tag": "scope", "value": "capacity"}, {"tag": "lab-mail", "value": "old"}]})
if os.environ.get("FAKE_DISK_MACRO", "90"):
    seed["usermacro"].append({"hostmacroid": "85", "hostid": "10", "macro": "{$VFS.FS.PUSED.MAX.CRIT}",
                              "value": os.environ.get("FAKE_DISK_MACRO", "90")})
for obj in ("token", "item", "trigger"):
    for row in seed[obj]:
        row.setdefault("status", "0")
for d in dashboards:
    for k, v in dict(private="0", users=[], userGroups=[], pages=[]).items():
        d.setdefault(k, v)
for u in seed["user"]:
    u.setdefault("medias", [])
settings = {
    "authentication": dict.fromkeys(("authentication_type", "ldap_auth_enabled", "ldap_jit_status",
                                     "ldap_userdirectoryid", "disabled_usrgrpid", "saml_jit_status"), "0"),
    "housekeeping": dict.fromkeys(("hk_history_global", "hk_trends_global"), "0"),
}
settings["authentication"]["jit_provision_interval"] = "3h"
settings["housekeeping"].update(hk_history="31d", hk_trends="90d")
settings["housekeeping"].update(seed.pop("housekeeping", {}))
settings["authentication"].update(seed.pop("authentication", {}))
login_fails = int(os.environ.get("FAKE_LOGIN_FAILS", "0"))
attempts = itertools.count()
passwords = json.loads(os.environ.get("FAKE_PASSWORDS", "null"))


def snapshot():
    token = os.path.join(os.environ.get("SECRETS_DIR", ""), "provision", "token")
    return copy.deepcopy(dict(settings, token_exists=os.path.isfile(token), **seed))


def update(row, obj, params):
    params = copy.deepcopy(params)
    if obj == "userdirectory" and row.get("bind_password") and "bind_password" not in params:
        if "host" in params and params["host"] != row.get("host"):
            raise mod.ApiError("bind_password is missing")
    if obj == "user" and row.get("userdirectoryid", "0") != "0":
        for field in ("roleid", "usrgrps", "medias", "username"):
            if field in params and params[field] != row.get(field):
                raise mod.ApiError(f"{field} is read-only")
    if obj == "action":
        for condition in params.get("filter", {}).get("conditions", []):
            if "value2" in condition and condition["conditiontype"] != "26":
                raise mod.ApiError('unexpected parameter "value2"')
            if "value" in condition and condition["conditiontype"] == "16":
                raise mod.ApiError('unexpected parameter "value"')
        for operation in params.get("recovery_operations", []):
            extra = {"evaltype", "esc_period", "esc_step_from", "esc_step_to", "opconditions"} & operation.keys()
            if extra:
                raise mod.ApiError(f"unexpected parameter {sorted(extra)}")
        for operation in params.get("operations", []) + params.get("recovery_operations", []):
            message = operation.get("opmessage", {})
            extra = {"subject", "message"} if message.get("default_msg") == "1" else set()
            if operation["operationtype"] == "11":
                extra.add("mediatypeid")
            if extra & message.keys():
                raise mod.ApiError(f"unexpected parameter {sorted(extra & message.keys())}")
            if operation["operationtype"] == "11" and {"opmessage_grp", "opmessage_usr"} & operation.keys():
                raise mod.ApiError('unexpected parameter "opmessage_grp"')
            for condition in operation.get("opconditions", []):
                if {"opconditionid", "operationid"} & condition.keys():
                    raise mod.ApiError('unexpected parameter "opconditionid"')
    if obj == "trigger" and "triggerid" in row and row in seed["trigger"]:
        for _, name, key, _ in FUNCTION.findall(params.get("expression", "")):
            if not find_item(name, key):
                raise mod.ApiError(f'Incorrect item key "{key}" provided for trigger expression on "{name}"')
    if obj == "token":
        token = {**row, **params}
        if any(t is not row and t["userid"] == token["userid"] and t["name"] == token["name"]
               for t in seed["token"]):
            raise mod.ApiError("duplicate token name")
    if obj in ("host", "template"):
        for macro in params.get("macros", []):
            if macro.get("type") == "1" and "value" not in macro:
                old = next((m for m in row.get("macros", []) if m.get("hostmacroid")
                            and m["hostmacroid"] == macro.get("hostmacroid")), None)
                if not old:
                    raise mod.ApiError("secret macro requires hostmacroid")
                macro["value"] = old["value"]
    if obj == "host":
        for k, field in (("groups", "hostgroups"), ("templates", "parentTemplates")):
            if k in params:
                params[field] = params.pop(k)
        params.pop("templates_clear", None)
        for i in params.get("interfaces", []):
            if "interfaceid" not in i:
                i["interfaceid"] = str(next(counter))
    row.update(params)


FUNCTION = re.compile(r"(\w+)\(/([^/]+)/([^,\[\)]+(?:\[[^\]]*\])?)((?:,[^\)]*)?)\)")


def find_item(name, key):
    owner = next((h for h in seed["host"] + seed["template"] if h["host"] == name), {})
    hostid = owner.get("hostid", owner.get("templateid"))
    return next((i for i in seed["item"] if hostid and i["hostid"] == hostid and i["key_"] == key), None)


def read_trigger(row, params):
    expression = row.get("expression", "")
    if params.get("expandExpression"):
        for macro in seed["usermacro"]:
            if macro["hostid"] == row["hostid"]:
                expression = expression.replace(macro["macro"], macro["value"])
        row["expression"] = expression
        return
    functions = []

    def collapse(match):
        name, host, key, rest = match.groups()
        item = find_item(host, key)
        if not item:
            return match.group(0)
        functions.append({"functionid": str(len(functions) + 1), "itemid": item["itemid"],
                          "function": name, "parameter": "$" + rest})
        return "{" + functions[-1]["functionid"] + "}"

    row["expression"] = FUNCTION.sub(collapse, expression)
    if "selectFunctions" in params:
        row["functions"] = functions
    if "selectItems" in params:
        ids = {f["itemid"] for f in functions}
        row["items"] = [{k: i[k] for k in ("itemid", "hostid", "key_")} for i in seed["item"] if i["itemid"] in ids]
    if "selectHosts" in params:
        row["hosts"] = [{"hostid": h.get("hostid", h.get("templateid")), "host": h["host"]}
                        for h in seed["host"] + seed["template"]
                        if h.get("hostid", h.get("templateid")) == row["hostid"]]


def ldap_groups(directory, name):
    broken = remove_started and (os.environ.get("FAKE_LDAP_DOWN") or os.environ.get("FAKE_LDAP_EMPTY"))
    names = [] if broken else members.get(name, [])
    groups = [g for g in directory.get("provision_groups", [])
              if any(re.fullmatch(re.escape(g["name"]).replace(r"\*", ".*"), n) for n in names)]
    levels = {"1": 1, "2": 2, "3": 3, "4": 1}
    levels.update({r["roleid"]: int(r["type"]) for r in seed["role"] if "type" in r})
    roleid = max((g["roleid"] for g in groups), key=lambda rid: levels.get(rid, 0), default=0)
    ids = dict.fromkeys(g["usrgrpid"] for mapping in groups for g in mapping["user_groups"])
    return {"roleid": roleid, "usrgrps": [{"usrgrpid": i} for i in ids]}


REFERENCES = {
    "user": (("medias", "mediatype", "mediatypeid"), ("usrgrps", "usergroup", "usrgrpid")),
    "host": (("groups", "hostgroup", "groupid"), ("templates", "template", "templateid")),
    "dashboard": (("users", "user", "userid"), ("userGroups", "usergroup", "usrgrpid")),
}


def check_references(obj, params):
    roles = {"1", "2", "3", "4"} | {r["roleid"] for r in seed["role"]}
    usergroups = {g["usrgrpid"] for g in seed["usergroup"]}
    if obj == "userdirectory":
        for mapping in params.get("provision_groups", []):
            if mapping["roleid"] not in roles or {g["usrgrpid"] for g in mapping["user_groups"]} - usergroups:
                raise mod.ApiError("provision_groups: object does not exist")
        if params.get("provision_groups") == []:
            raise mod.ApiError("provision_groups: cannot be empty")
    if obj == "authentication" and params.get("disabled_usrgrpid", "0") not in usergroups | {"0"}:
        raise mod.ApiError("disabled_usrgrpid: object does not exist")
    for field, target, key in REFERENCES.get(obj, ()):
        for entry in params.get(field, []):
            if not any(r[key] == entry[key] for r in seed[target]):
                raise mod.ApiError(f"{obj} {field}: object does not exist, or you have no permissions to it")
    if obj == "host" and "interfaces" in params:
        host = next(h for h in seed["host"] if h["hostid"] == params["hostid"])
        known = {i["interfaceid"] for i in host.get("interfaces", [])}
        sent = {i["interfaceid"] for i in params["interfaces"] if "interfaceid" in i}
        if sent - known:
            raise mod.ApiError("interface does not exist")
        if any(i.get("interfaceid") in known - sent for i in seed["item"]):
            raise mod.ApiError("Interface is linked to item")


def check_delete(obj, ids):
    for user in seed["user"]:
        if obj == "role" and user.get("roleid") in ids:
            raise mod.ApiError("Cannot delete assigned user role")
        if obj == "usergroup" and user.get("userdirectoryid", "0") != "0":
            if any(g["usrgrpid"] in ids for g in user.get("usrgrps", [])):
                raise mod.ApiError("Cannot delete user group with provisioned users")


def values(value):
    return value if isinstance(value, list) else [value]


def fake_call(method, params, auth=None):
    global fail_save
    calls.append({"method": method, "params": copy.deepcopy(params)})
    result = api(method, params)
    gone = os.environ.get("FAKE_RELINK_ON_PASSWD")
    if gone and method == "user.update" and "current_passwd" in params:
        item = next(i for i in seed["item"] if i["itemid"] == gone)
        item["itemid"] = gone + "0"
        for dashboard in seed["dashboard"]:
            for page in dashboard["pages"]:
                for widget in page["widgets"]:
                    widget["fields"] = [f for f in widget["fields"] if f["value"] != gone]
    if method == os.environ.get("FAKE_SAVE_FAIL"):
        fail_save = True
        del os.environ["FAKE_SAVE_FAIL"]
    return result


def api(method, params):
    if method == os.environ.get("FAKE_FAIL"):
        if not (remove_started and os.environ.get("FAKE_RETRY")):
            del os.environ["FAKE_FAIL"]
        raise mod.ApiError("injected failure")
    obj, _, verb = method.partition(".")
    if method == "apiinfo.version":
        return "8.0.0"
    if method == "user.login":
        if next(attempts) < login_fails or (passwords is not None and params["password"] not in passwords):
            raise mod.ApiError("invalid credentials")
        return "token"
    if verb in ("massremove", "massadd"):
        add = verb == "massadd"
        ident = params["hosts"][0]["hostid"] if add else params["hostids"][0]
        links = next(h for h in seed["host"] if h["hostid"] == ident)["parentTemplates"]
        if add:
            if not any(t["templateid"] == params["templates"][0]["templateid"] for t in seed["template"]):
                raise mod.ApiError("template does not exist")
            links.extend(params["templates"])
        else:
            links[:] = [t for t in links if t["templateid"] not in params["templateids_clear"]]
        return {"hostids": [ident]}
    if obj in settings and verb == "update":
        check_references(obj, params)
        settings[obj].update({k: params[k] for k in settings[obj] if k in params})
        return {}
    if obj in settings and verb == "get":
        return {k: settings[obj][k] for k in params["output"]}
    if method == "role.get" and params.get("roleids") in (["1"], ["3"]):
        ui = [{"name": "monitoring." + name} for name in ("dashboard", "problems", "hosts", "latest_data", "maps")]
        return [{"roleid": params["roleids"][0], "rules": {"ui": ui}}]
    if method == "module.get":
        return modules
    if method == "templategroup.get":
        return [{"groupid": "1"}]
    if method == "token.generate":
        return [{"token": "generated"}]
    if verb == "get" and obj in seed:
        rows = seed[obj]
        if obj == "usermacro":
            rows = rows + [m for h in seed["host"] for m in h.get("macros", [])]
        key = IDS[obj]
        if key in params:
            rows = [r for r in rows if r.get(key[:-1]) in values(params[key])]
        if obj in ("graph", "graphprototype") and "hostids" in params:
            rows = [r for r in rows if any(h["hostid"] in params["hostids"] for h in r["hosts"])]
        if obj in ("item", "itemprototype", "trigger"):
            for field in ("hostids", "templateids"):
                if field in params:
                    rows = [r for r in rows if r["hostid"] in params[field]]
        for wanted in params.get("tags", []):
            rows = [r for r in rows if any(t["tag"] == wanted["tag"] and t["value"] == wanted["value"]
                                           for t in r.get("tags", []))]
        for key, value in params.get("filter", {}).items():
            rows = [r for r in rows if r.get(key) in values(value)]
        for key, value in params.get("search", {}).items():
            rows = [r for r in rows if r[key].startswith(value)]
        if obj == "token" and "userids" in params:
            rows = [r for r in rows if r["userid"] in values(params["userids"])]
        if obj == "host" and "groupids" in params:
            rows = [r for r in rows if any(g["groupid"] in values(params["groupids"]) for g in r.get("hostgroups", []))]
        if obj == "item" and not params.get("webitems"):
            rows = [r for r in rows if r.get("type") != "9"]
        if params.get("countOutput"):
            return str(len(rows))
        rows = copy.deepcopy(rows)
        for row in rows:
            if obj in ("template", "host") and "selectMacros" in params:
                ident = row[IDS[obj][:-1]]
                row.setdefault("macros", []).extend(m for m in seed["usermacro"] if m["hostid"] == ident)
            if obj in ("trigger", "triggerprototype"):
                read_trigger(row, params)
                if "selectDependencies" in params:
                    row.setdefault("dependencies", [])
            if obj == "action":
                for condition in row.get("filter", {}).get("conditions", []):
                    condition.setdefault("value2", "")
                    condition.setdefault("value", "")
                for operation in row.get("operations", []) + row.get("recovery_operations", []):
                    if "opmessage" in operation:
                        for field, value in (("subject", ""), ("message", ""), ("mediatypeid", "0")):
                            operation["opmessage"].setdefault(field, value)
                        operation.setdefault("opmessage_grp", [])
                        operation.setdefault("opmessage_usr", [])
                    for field, value in (("evaltype", "0"), ("esc_period", "0"), ("esc_step_from", "1"),
                                         ("esc_step_to", "1"), ("opconditions", [])):
                        operation.setdefault(field, value)
                    for condition in operation["opconditions"]:
                        condition.update(opconditionid="1", operationid="1")
            if obj == "trigger" and "selectTags" not in params:
                row.pop("tags", None)
            if obj == "userdirectory":
                row.pop("bind_password", None)
            if obj == "user" and "selectUsrgrps" not in params:
                row.pop("usrgrps", None)
            for macro in [row] if obj == "usermacro" else row.get("macros", []):
                if macro.get("type") == "1":
                    macro.pop("value", None)
        if isinstance(params.get("output"), list):
            fields = set(params["output"])
            fields.update(k[6].lower() + k[7:] for k in params if k.startswith("select"))
            if "selectHostGroups" in params:
                fields.add("hostgroups")
            return [{k: v for k, v in r.items() if k in fields} for r in rows]
        if method == "dashboard.get" and "selectPages" in params:
            for d in rows:
                for page in d["pages"]:
                    page["dashboard_pageid"] = "30"
                    for widget in page["widgets"]:
                        widget["widgetid"] = "31"
        return rows
    if method == "userdirectory.test":
        directory = next(d for d in seed["userdirectory"] if d["userdirectoryid"] == params["userdirectoryid"])
        if os.environ.get("FAKE_LDAP_DOWN"):
            raise mod.ApiError("Cannot bind to LDAP server.")
        if (params.get("base_dn"), params.get("search_filter")) != (directory["bind_dn"], "(objectClass=*)") or \
                params["test_password"] != directory["bind_password"]:
            raise mod.ApiError("Incorrect user name or password or account is temporarily blocked.")
        return {"username": params["test_username"], **ldap_groups(directory, params["test_username"])}
    if method == "user.provision":
        if os.environ.get("FAKE_LDAP_DROP") and remove_started:
            os.environ["FAKE_LDAP_DOWN"] = "1"
        for userid in params:
            user = next(u for u in seed["user"] if u["userid"] == userid)
            directory = next(d for d in seed["userdirectory"] if d["userdirectoryid"] == user["userdirectoryid"])
            if directory.get("provision_status", "1") != "1":
                raise mod.ApiError("No permissions to referred object or it does not exist!")
            user.update(ldap_groups(directory, user["username"]))
            if not user["usrgrps"]:
                user.update(roleid="0", usrgrps=[{"usrgrpid": settings["authentication"]["disabled_usrgrpid"]}])
        return {"userids": params}
    if verb == "get":
        return []
    if verb == "create":
        new = str(next(counter))
        row = {IDS[obj][:-1]: new}
        update(row, obj, params)
        if obj in ("token", "item", "trigger"):
            row.setdefault("status", "0")
        if obj == "host":
            for k in ("hostgroups", "parentTemplates", "macros", "interfaces", "tags"):
                row.setdefault(k, [])
            for m in row["macros"]:
                m["hostmacroid"] = str(next(counter))
        if obj == "user":
            row.setdefault("userdirectoryid", "0")
        if obj == "trigger":
            owner = next(h for h in seed["host"] + seed["template"] if "/" + h["host"] + "/" in row["expression"])
            row["hostid"] = owner.get("hostid", owner.get("templateid"))
        seed[obj].append(row)
        return {IDS[obj]: [new]}
    if verb == "delete":
        key = IDS.get(obj, obj + "ids")[:-1]
        rows = seed.setdefault(obj, [])
        if obj == "item":
            params = params + [r["itemid"] for r in rows if r.get("master_itemid") in params]
            deleted = [(r["hostid"], "/" + r["key_"]) for r in rows if r[key] in params]
            seed["trigger"] = [t for t in seed["trigger"] if not any(
                t["hostid"] == host and ref in t.get("expression", "") for host, ref in deleted)]
        check_delete(obj, params)
        rows[:] = [r for r in rows if r[key] not in params]
        return {}
    if verb == "update":
        check_references(obj, params)
    if method == "dashboard.update":
        refs = {"2": "hostgroup", "3": "host", "4": "item", "5": "itemprototype", "6": "graph", "7": "graphprototype"}
        for page in params.get("pages", []):
            for widget in page["widgets"]:
                for field in widget.get("fields", []):
                    target = refs.get(str(field["type"]))
                    if target and not any(r[IDS[target][:-1]] == field["value"] for r in seed[target]):
                        raise mod.ApiError(f'{target} with ID "{field["value"]}" is not available')
    if verb == "update":
        key = IDS[obj][:-1]
        rows = seed[obj]
        if obj == "usermacro":
            rows = rows + [m for h in seed["host"] for m in h.get("macros", [])]
        update(next(r for r in rows if r[key] == params[key]), obj, params)
        return {}
    raise RuntimeError(f"unexpected {method}")


def edit_objects(variable):
    for obj, edits in json.loads(os.environ.get(variable, "{}")).items():
        for ident, fields in edits.items():
            row = next(r for r in seed[obj] if r[IDS[obj][:-1]] == ident)
            for field, entries in fields.items():
                row[field].extend(entries)


def main():
    global mod, remove_started
    script, output, *args = sys.argv[1:]
    sys.path.insert(0, os.path.dirname(script))
    sys.argv = [script] + args
    spec = importlib.util.spec_from_file_location("zabbix_setup", script)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    mod.call = fake_call
    result = {"sleeps": []}

    def sleep(seconds):
        result["sleeps"].append(seconds)
        if script.endswith("provision.py"):
            raise SystemExit(0)

    inject_save = os.environ.get("FAKE_SAVE_FAIL")
    if script.endswith("setup.py"):
        path = os.environ.get("SETUP_STATE", "/run/zabbix/state/setup.json")
    else:
        path = os.environ.get("ALERT_STATE", "/run/zabbix/state/alert.json")
    replace = os.replace

    def save(src, dst):
        global fail_save
        if fail_save and dst == path:
            fail_save = False
            raise OSError("injected save failure")
        replace(src, dst)

    if inject_save:
        os.replace = save
    mod.time.sleep = sleep
    code = 0
    try:
        if os.environ.get("FAKE_ROUNDTRIP"):
            interim = os.environ.get("FAKE_INTERIM_CONFIG")
            if interim:
                mod.main()
                os.unlink(path)
                with open(mod.CONFIG) as f:
                    original = f.read()
                with open(mod.CONFIG, "w") as f:
                    f.write(interim)
            result["initial"] = snapshot()
            try:
                mod.main()
                if interim:
                    result["interim"] = snapshot()
                    with open(mod.CONFIG, "w") as f:
                        f.write(interim if os.environ.get("FAKE_KEEP_INTERIM") else original)
                edit_objects("FAKE_EDIT_BETWEEN")
                mod.main()
            except mod.ApiError as e:
                if str(e) != "injected failure":
                    raise
                result["failure"] = str(e)
            except SystemExit as e:
                if not inject_save:
                    raise
                result["apply_exit"] = e.code or 0
            result["applied"] = snapshot()
            if os.path.isfile(path):
                with open(path) as f:
                    result["saved"] = json.load(f)
            edit_objects("FAKE_EDIT")
            if os.environ.get("FAKE_PROVISION"):
                for user in seed["user"]:
                    if user["userdirectoryid"] != "0":
                        fake_call("user.provision", [user["userid"]])
                result["provisioned"] = snapshot()
            seed.update(json.loads(os.environ.get("FAKE_REPLACE", "{}")))
            for obj, ids in json.loads(os.environ.get("FAKE_REMOVE_ROWS", "{}")).items():
                seed[obj] = [r for r in seed[obj] if r[IDS[obj][:-1]] not in ids]
                for host in seed["host"]:
                    host["hostgroups"] = [g for g in host["hostgroups"] if obj != "hostgroup" or g["groupid"] not in ids]
            for host in seed["host"]:
                if host["hostid"] == os.environ.get("FAKE_DROP_INTERFACES"):
                    host["interfaces"] = []
            if os.environ.get("FAKE_JIT"):
                directory = next(d for d in seed["userdirectory"] if d["name"] == "LDAP")
                seed["user"].append(dict(userid="88", username="jit", userdirectoryid=directory["userdirectoryid"]))
            if os.environ.get("FAKE_CHANGE_CONFIG"):
                with open(mod.CONFIG, "w") as f:
                    f.write("SELF_UNLINK=Other\n")
            result["remove_start"] = len(calls)
            if os.environ.get("FAKE_REMOVE_FAIL"):
                os.environ["FAKE_FAIL"] = os.environ["FAKE_REMOVE_FAIL"]
            sys.argv = [script, "remove"]
            remove_started = True
            if os.environ.get("FAKE_RETRY"):
                try:
                    mod.main()
                except (SystemExit, mod.ApiError) as e:
                    result["first_exit"] = getattr(e, "code", None) or 1
                for variable in ("FAKE_FAIL", "FAKE_LDAP_DOWN", "FAKE_LDAP_DROP", "FAKE_LDAP_EMPTY"):
                    os.environ.pop(variable, None)
                result["first"] = snapshot()
                result["retry_start"] = len(calls)
        mod.main()
    except mod.ApiError as e:
        if str(e) != "injected failure":
            raise
        code = 1
    except SystemExit as e:
        code = e.code or 0
    with open(output, "w") as f:
        json.dump({**result, "state": snapshot(), "exit": code, "calls": calls,
                   "groups": {r["name"]: r["groupid"] for r in seed["hostgroup"]},
                   "usergroups": {r["name"]: r["usrgrpid"] for r in seed["usergroup"]}}, f)


if __name__ == "__main__":
    main()
