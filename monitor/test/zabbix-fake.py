import importlib.util
import itertools
import json
import os
import sys

IDS = {
    "hostgroup": "groupids", "host": "hostids", "template": "templateids", "item": "itemids",
    "trigger": "triggerids", "role": "roleids", "usergroup": "usrgrpids",
    "userdirectory": "userdirectoryids", "user": "userids", "token": "tokenids",
    "dashboard": "dashboardids", "usermacro": "hostmacroids",
}
counter = itertools.count(100)
calls = []
state = {"hostgroup": {}, "usergroup": {"Disabled": "9"}, "dashboard": {}}
existing = json.loads(os.environ.get("FAKE_DASHBOARDS", "{}"))
state["dashboard"].update(existing)
roles = json.loads(os.environ.get("FAKE_ROLES", "{}"))
modules = [{"moduleid": str(i + 1), "id": m} for i, m in enumerate(
    ("problems", "problemsbysv", "problemhosts", "trigover", "tophosts", "svggraph",
     "toptriggers", "hostcard", "hostnavigator", "itemnavigator", "topitems", "itemcard",
     "geomap", "navtree", "map", "gauge", "item", "piechart"))]


def fake_call(method, params, auth=None):
    calls.append({"method": method, "params": params})
    obj, _, verb = method.partition(".")
    if method == "apiinfo.version":
        return "8.0.0"
    if method == "user.login":
        return "token"
    if method == "token.generate":
        return [{"token": "generated"}]
    extra = "11"
    macros = []
    if os.environ.get("FAKE_HOST_DOWN"):
        macros = [{"hostmacroid": "81", "hostid": extra, "macro": "{$NODE_EXPORTER_PORT}", "value": "9200"}]
    if method == "template.get" and params.get("filter", {}).get("host") == "Node extras by Prom":
        return [{"templateid": extra, "macros": macros}]
    if method == "usermacro.get" and params.get("hostids") == [extra]:
        return macros
    if method == "usermacro.get" and params.get("hostids") == ["10"] and params.get("filter", {}).get("macro") == "{$VFS.FS.PUSED.MAX.CRIT}":
        value = os.environ.get("FAKE_DISK_MACRO", "90")
        return [{"hostmacroid": "85", "value": value}] if value else []
    if macros and method in ("item.get", "trigger.get") and params.get("templateids") == [extra]:
        if method == "item.get":
            return [{"itemid": "82", "key_": "net.tcp.service[tcp,{$NODE_EXPORTER_HOST},{$NODE_EXPORTER_PORT}]"}]
        desc = "Host down: no response for 3m"
        if method == "trigger.get" and params.get("filter", {}).get("description", desc) == desc:
            return [{"triggerid": "83", "description": desc}]
    if method in ("template.get", "templategroup.get"):
        return [{"templateid": "10", "groupid": "1"}]
    if method == "triggerprototype.get" and not os.environ.get("FAKE_NO_DISK"):
        return [{"triggerid": "90", "tags": [{"tag": "scope", "value": "capacity"},
                                             {"tag": "lab-mail", "value": "old"}]}]
    if method == "role.get":
        if "roleids" in params:
            ui = [{"name": "monitoring." + name} for name in ("dashboard", "problems", "hosts", "latest_data", "maps")]
            return [{"roleid": params["roleids"][0], "rules": {"ui": ui}}]
        name = (params.get("filter") or {}).get("name")
        return [{"roleid": roles[name], "type": "1"}] if name in roles else []
    if method == "host.get" and "groupids" in params:
        sizes = json.loads(os.environ.get("FAKE_GROUP_HOSTS", "{}"))
        return [{"hostid": f"{name}-{i}"} for name, groupid in state["hostgroup"].items()
                if groupid in params["groupids"] for i in range(sizes.get(name, 0))]
    if method == "module.get":
        return modules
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
    spec = importlib.util.spec_from_file_location("zabbix_setup", sys.argv[1])
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    mod.call = fake_call
    code = 0
    try:
        mod.main()
    except SystemExit as e:
        code = e.code or 0
    with open(sys.argv[2], "w") as f:
        json.dump({"exit": code, "calls": calls, "groups": state["hostgroup"],
                   "usergroups": state["usergroup"]}, f)


if __name__ == "__main__":
    main()
