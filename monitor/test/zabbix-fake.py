import copy
import importlib.util
import itertools
import json
import os
import sys

IDS = {
    "hostgroup": "groupids", "host": "hostids", "template": "templateids", "item": "itemids",
    "trigger": "triggerids", "role": "roleids", "usergroup": "usrgrpids",
    "userdirectory": "userdirectoryids", "user": "userids", "token": "tokenids",
    "dashboard": "dashboardids", "action": "actionids", "mediatype": "mediatypeids",
    "usermacro": "hostmacroids", "itemprototype": "itemids", "graph": "graphids", "graphprototype": "graphids",
}
counter = itertools.count(100)
calls = []
existing = json.loads(os.environ.get("FAKE_DASHBOARDS", "{}"))
seed = json.loads(os.environ.get("FAKE_OBJECTS", "{}"))
seed.setdefault("usergroup", [{"name": "Disabled", "usrgrpid": "9"}])
seed.setdefault("user", [{"username": "Admin", "userid": "1", "userdirectoryid": "0"}])
seed.setdefault("template", [{"templateid": "10", "host": os.environ.get("ZBX_TEMPLATE", "Linux by Prom")}])

dashboards = seed.setdefault("dashboard", [{"dashboardid": "1", "name": "Global view"}])
dashboards.extend({"dashboardid": i, "name": name} for name, i in existing.items())
for obj in IDS:
    seed.setdefault(obj, [])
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
    if obj == "userdirectory":
        params.pop("bind_password", None)
    if obj == "host":
        for k, field in (("groups", "hostgroups"), ("templates", "parentTemplates")):
            if k in params:
                params[field] = params.pop(k)
        params.pop("templates_clear", None)
        for i in params.get("interfaces", []):
            if "interfaceid" not in i:
                i["interfaceid"] = str(next(counter))
    row.update(params)


def values(value):
    return value if isinstance(value, list) else [value]


def fake_call(method, params, auth=None):
    calls.append({"method": method, "params": params})
    if method == os.environ.get("FAKE_FAIL"):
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
            links.extend(params["templates"])
        else:
            links[:] = [t for t in links if t["templateid"] not in params["templateids_clear"]]
        return {"hostids": [ident]}
    if obj in settings and verb == "update":
        settings[obj].update({k: params[k] for k in settings[obj] if k in params})
        return {}
    if obj in settings and verb == "get":
        return {k: settings[obj][k] for k in params["output"]}
    if method == "role.get" and params.get("roleids") in (["1"], ["3"]):
        return [{"roleid": params["roleids"][0], "rules": {"ui": [{"name": "monitoring.dashboard"}]}}]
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
            rows = [r for r in rows if r[key[:-1]] in values(params[key])]
        if obj in ("graph", "graphprototype") and "hostids" in params:
            rows = [r for r in rows if any(h["hostid"] in params["hostids"] for h in r["hosts"])]
        if obj in ("item", "itemprototype", "trigger"):
            for field in ("hostids", "templateids"):
                if field in params:
                    rows = [r for r in rows if r["hostid"] in params[field]]
        for key, value in params.get("filter", {}).items():
            rows = [r for r in rows if r.get(key) in values(value)]
        for key, value in params.get("search", {}).items():
            rows = [r for r in rows if r[key].startswith(value)]
        if obj == "token" and "userids" in params:
            rows = [r for r in rows if r["userid"] in values(params["userids"])]
        if obj == "host" and "groupids" in params:
            rows = [r for r in rows if any(g["groupid"] in values(params["groupids"]) for g in r.get("hostgroups", []))]
        if params.get("countOutput"):
            return str(len(rows))
        if isinstance(params.get("output"), list):
            fields = set(params["output"])
            fields.update(k[6].lower() + k[7:] for k in params if k.startswith("select"))
            if "selectHostGroups" in params:
                fields.add("hostgroups")
            return [{k: v for k, v in r.items() if k in fields} for r in rows]
        rows = copy.deepcopy(rows)
        if method == "dashboard.get" and "selectPages" in params:
            for d in rows:
                for page in d["pages"]:
                    page["dashboard_pageid"] = "30"
                    for widget in page["widgets"]:
                        widget["widgetid"] = "31"
        return rows
    if method == "user.provision":
        return {}
    if verb == "get":
        return []
    if verb == "create":
        new = str(next(counter))
        row = {IDS[obj][:-1]: new}
        update(row, obj, params)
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
        rows[:] = [r for r in rows if r[key] not in params]
        return {}
    if method == "dashboard.update":
        refs = {"4": "item", "5": "itemprototype", "6": "graph", "7": "graphprototype"}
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


def main():
    global mod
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

    mod.time.sleep = sleep
    code = 0
    try:
        if os.environ.get("FAKE_ROUNDTRIP"):
            result["initial"] = snapshot()
            try:
                mod.main()
                mod.main()
            except mod.ApiError as e:
                if str(e) != "injected failure":
                    raise
                result["failure"] = str(e)
            result["applied"] = snapshot()
            seed.update(json.loads(os.environ.get("FAKE_REPLACE", "{}")))
            if os.environ.get("FAKE_JIT"):
                directory = next(d for d in seed["userdirectory"] if d["name"] == "LDAP")
                seed["user"].append(dict(userid="88", username="jit", userdirectoryid=directory["userdirectoryid"]))
            if os.environ.get("FAKE_CHANGE_CONFIG"):
                with open(mod.CONFIG, "w") as f:
                    f.write("SELF_UNLINK=Other\n")
            result["remove_start"] = len(calls)
            sys.argv = [script, "remove"]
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
