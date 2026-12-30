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
state = {"hostgroup": {}, "usergroup": {"Disabled": "9"}}
existing = json.loads(os.environ.get("FAKE_DASHBOARDS", "{}"))
seed = json.loads(os.environ.get("FAKE_OBJECTS", "{}"))
dashboards = seed.setdefault("dashboard", [{"dashboardid": "1", "name": "Global view"}])
dashboards.extend({"dashboardid": i, "name": name} for name, i in existing.items())
settings = {
    "authentication": dict.fromkeys(("authentication_type", "ldap_auth_enabled", "ldap_jit_status",
                                     "ldap_userdirectoryid", "disabled_usrgrpid"), "0"),
    "housekeeping": dict.fromkeys(("hk_history_global", "hk_trends_global"), "0"),
}
passwords = json.loads(os.environ.get("FAKE_PASSWORDS", "null"))


def snapshot():
    token = os.path.join(os.environ.get("SECRETS_DIR", ""), "provision", "token")
    return copy.deepcopy(dict(settings, dashboards=dashboards, token_exists=os.path.isfile(token)))


def values(value):
    return value if isinstance(value, list) else [value]


def fake_call(method, params, auth=None):
    calls.append({"method": method, "params": params})
    obj, _, verb = method.partition(".")
    if method == "apiinfo.version":
        return "8.0.0"
    if method == "user.login":
        if passwords is not None and params["password"] not in passwords:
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
    if method == "dashboard.delete":
        dashboards[:] = [d for d in dashboards if d["dashboardid"] not in params]
        return {}
    if method == "token.generate":
        return [{"token": "generated"}]
    if verb == "get" and obj in seed:
        rows = seed[obj]
        for key, value in params.get("filter", {}).items():
            rows = [r for r in rows if r[key] in values(value)]
        for key, value in params.get("search", {}).items():
            rows = [r for r in rows if r[key].startswith(value)]
        if obj == "host" and "groupids" in params:
            rows = [r for r in rows if any(g["groupid"] in values(params["groupids"]) for g in r["hostgroups"])]
        return str(len(rows)) if params.get("countOutput") else rows
    if method == "host.delete" and "host" in seed:
        seed["host"] = [r for r in seed["host"] if r["hostid"] not in params]
    if method == "user.provision":
        return {}
    if method in ("template.get", "templategroup.get"):
        return [{"templateid": "10", "groupid": "1"}]
    if method == "role.get":
        if "roleids" in params:
            return [{"roleid": params["roleids"][0], "rules": {"ui": [{"name": "monitoring.dashboard"}]}}]
        return []
    if verb == "get" and obj in ("hostgroup", "usergroup"):
        names = (params.get("filter") or {}).get("name")
        names = names if isinstance(names, list) else [names]
        key = {"hostgroup": "groupid", "usergroup": "usrgrpid"}[obj]
        return [{"name": n, key: state[obj][n]} for n in names if n in state[obj]]
    if verb == "get":
        return []
    if verb == "create":
        new = str(next(counter))
        if obj == "dashboard":
            dashboards.append(dict(params, dashboardid=new))
        if obj == "userdirectory":
            seed.setdefault(obj, []).append({"name": params["name"], "userdirectoryid": new})
        if obj in state:
            state[obj][params["name"]] = new
        return {IDS[obj]: [new]}
    if verb in ("update", "delete"):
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
        json.dump({**result, "state": snapshot(), "exit": code, "calls": calls, "groups": state["hostgroup"],
                   "usergroups": state["usergroup"]}, f)


if __name__ == "__main__":
    main()
