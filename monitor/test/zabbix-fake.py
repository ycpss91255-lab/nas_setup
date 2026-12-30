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
state = {"hostgroup": {}, "usergroup": {"Disabled": "9"}, "dashboard": {}}
existing = json.loads(os.environ.get("FAKE_DASHBOARDS", "{}"))
state["dashboard"].update(existing)
seed = json.loads(os.environ.get("FAKE_OBJECTS", "{}"))


def values(value):
    return value if isinstance(value, list) else [value]


def fake_call(method, params, auth=None):
    calls.append({"method": method, "params": params})
    obj, _, verb = method.partition(".")
    if method == "apiinfo.version":
        return "8.0.0"
    if method == "user.login":
        return "token"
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
    if verb == "get" and obj in ("hostgroup", "usergroup", "dashboard"):
        names = (params.get("filter") or {}).get("name")
        names = names if isinstance(names, list) else [names]
        key = {"hostgroup": "groupid", "usergroup": "usrgrpid", "dashboard": "dashboardid"}[obj]
        return [{"name": n, key: state[obj][n]} for n in names if n in state[obj]]
    if verb == "get":
        return []
    if verb == "create":
        new = str(next(counter))
        if obj in state:
            state[obj][params["name"]] = new
        return {IDS[obj]: [new]}
    if verb in ("update", "delete"):
        return {}
    raise RuntimeError(f"unexpected {method}")


def main():
    script, output, *args = sys.argv[1:]
    sys.argv = [script] + args
    spec = importlib.util.spec_from_file_location("zabbix_setup", script)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    mod.call = fake_call
    code = 0
    try:
        mod.main()
    except SystemExit as e:
        code = e.code or 0
    with open(output, "w") as f:
        json.dump({"exit": code, "calls": calls, "groups": state["hostgroup"],
                   "usergroups": state["usergroup"]}, f)


if __name__ == "__main__":
    main()
