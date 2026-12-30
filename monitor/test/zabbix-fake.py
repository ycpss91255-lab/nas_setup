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
    "dashboard": "dashboardids",
}
counter = itertools.count(100)
calls = []
names = dict.fromkeys(("hostgroup", "role", "usergroup", "token", "userdirectory"), "name")
names.update(host="host", template="host", user="username")
existing = json.loads(os.environ.get("FAKE_DASHBOARDS", "{}"))
seed = json.loads(os.environ.get("FAKE_OBJECTS", "{}"))
seed.setdefault("usergroup", [{"name": "Disabled", "usrgrpid": "9"}])
seed.setdefault("user", [{"username": "Admin", "userid": "1", "userdirectoryid": "0"}])
seed.setdefault("template", [{"templateid": "10", "host": os.environ.get("ZBX_TEMPLATE", "Linux by Prom")}])
for obj in names:
    seed.setdefault(obj, [])
dashboards = seed.setdefault("dashboard", [{"dashboardid": "1", "name": "Global view"}])
dashboards.extend({"dashboardid": i, "name": name} for name, i in existing.items())
settings = {
    "authentication": dict.fromkeys(("authentication_type", "ldap_auth_enabled", "ldap_jit_status",
                                     "ldap_userdirectoryid", "disabled_usrgrpid", "saml_jit_status"), "0"),
    "housekeeping": dict.fromkeys(("hk_history_global", "hk_trends_global"), "0"),
}
settings["authentication"].update(seed.pop("authentication", {}))
login_fails = int(os.environ.get("FAKE_LOGIN_FAILS", "0"))
attempts = itertools.count()
passwords = json.loads(os.environ.get("FAKE_PASSWORDS", "null"))


def snapshot():
    token = os.path.join(os.environ.get("SECRETS_DIR", ""), "provision", "token")
    objects = {obj: sorted(r[key] for r in seed[obj]) for obj, key in names.items()}
    return copy.deepcopy(dict(settings, dashboards=dashboards, token_exists=os.path.isfile(token), **objects))


def values(value):
    return value if isinstance(value, list) else [value]


def fake_call(method, params, auth=None):
    calls.append({"method": method, "params": params})
    obj, _, verb = method.partition(".")
    if method == "apiinfo.version":
        return "8.0.0"
    if method == "user.login":
        if next(attempts) < login_fails or (passwords is not None and params["password"] not in passwords):
            raise mod.ApiError("invalid credentials")
        return "token"
    if method == "host.massremove":
        return {"hostids": params["hostids"]}
    if method == "host.massadd":
        return {"hostids": [h["hostid"] for h in params["hosts"]]}
    if obj in settings and verb == "update":
        settings[obj].update({k: params[k] for k in settings[obj] if k in params})
        return {}
    if method == "dashboard.update":
        next(d for d in dashboards if d["dashboardid"] == params["dashboardid"]).update(params)
        return {}
    if obj in settings and verb == "get":
        return {k: settings[obj][k] for k in params["output"]}
    if method == "role.get" and "roleids" in params:
        return [{"roleid": params["roleids"][0], "rules": {"ui": [{"name": "monitoring.dashboard"}]}}]
    if method == "templategroup.get":
        return [{"groupid": "1"}]
    if method == "token.generate":
        return [{"token": "generated"}]
    if verb == "get" and obj in seed:
        rows = seed[obj]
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
        return rows
    if method == "user.provision":
        return {}
    if verb == "get":
        return []
    if verb == "create":
        new = str(next(counter))
        if obj in names or obj == "dashboard":
            row = dict(params, **{IDS[obj][:-1]: new})
            if obj == "host":
                row.update(hostgroups=params["groups"], parentTemplates=params.get("templates", []))
            if obj == "user":
                row.setdefault("userdirectoryid", "0")
            seed[obj].append(row)
        return {IDS[obj]: [new]}
    if verb == "delete":
        key = IDS.get(obj, obj + "ids")[:-1]
        rows = seed.setdefault(obj, [])
        rows[:] = [r for r in rows if r[key] not in params]
        return {}
    if verb == "update":
        return {}
    raise RuntimeError(f"unexpected {method}")


def main():
    global mod
    script, output, *args = sys.argv[1:]
    sys.argv = [script] + args
    spec = importlib.util.spec_from_file_location("zabbix_setup", script)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    mod.call = fake_call
    result = {}
    code = 0
    try:
        if os.environ.get("FAKE_ROUNDTRIP"):
            result["initial"] = snapshot()
            mod.main()
            result["applied"] = snapshot()
            sys.argv = [script, "remove"]
        mod.main()
    except SystemExit as e:
        code = e.code or 0
    with open(output, "w") as f:
        json.dump({**result, "state": snapshot(), "exit": code, "calls": calls,
                   "groups": {r["name"]: r["groupid"] for r in seed["hostgroup"]},
                   "usergroups": {r["name"]: r["usrgrpid"] for r in seed["usergroup"]}}, f)


if __name__ == "__main__":
    main()
