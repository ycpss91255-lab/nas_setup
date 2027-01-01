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
hosts = json.loads(os.environ.get("FAKE_HOSTS", "{}"))
existing = json.loads(os.environ.get("FAKE_DASHBOARDS", "{}"))
state["dashboard"].update(existing)


def fake_call(method, params, auth=None):
    calls.append({"method": method, "params": params})
    obj, _, verb = method.partition(".")
    if method == "apiinfo.version":
        return "8.0.0"
    if method == "user.login":
        return "token"
    if method == "user.logout":
        return True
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
    if macros and method in ("item.get", "trigger.get") and params.get("templateids") == [extra]:
        if method == "item.get":
            return [{"itemid": "82", "key_": "net.tcp.service[tcp,{$NODE_EXPORTER_HOST},{$NODE_EXPORTER_PORT}]"}]
        desc = "Host down: no response for 3m"
        if method == "trigger.get" and params.get("filter", {}).get("description", desc) == desc:
            return [{"triggerid": "83", "description": desc}]
    if method in ("template.get", "templategroup.get"):
        return [{"templateid": "10", "groupid": "1"}]
    if method == "role.get":
        if "roleids" in params:
            return [{"roleid": params["roleids"][0], "rules": {"ui": [{"name": "monitoring.dashboard"}]}}]
        return []
    if method == "host.get":
        names = params.get("filter", {}).get("host", list(hosts))
        names = names if isinstance(names, list) else [names]
        result = [{"hostid": hosts[n], "host": n, "name": n} for n in names if n in hosts]
        if "FAKE_EXPORTER_HOST" in os.environ and "selectMacros" in params:
            for host in result:
                host["macros"] = [
                    {"hostmacroid": "81", "macro": "{$NODE_EXPORTER_PORT}", "value": "9100"},
                    {"hostmacroid": "82", "macro": "{$NODE_EXPORTER_HOST}", "value": os.environ["FAKE_EXPORTER_HOST"]},
                ]
        return result
    if method == "usermacro.update" and "FAKE_EXPORTER_HOST" in os.environ:
        return {"hostmacroids": [params["hostmacroid"]]}
    if method == "host.update" and "FAKE_HOSTS" in os.environ:
        old = next(n for n, hid in hosts.items() if hid == params["hostid"])
        hosts[params["host"]] = hosts.pop(old)
        return {"hostids": [params["hostid"]]}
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
    script, report, *args = sys.argv[1:]
    sys.argv = [script, *args]
    spec = importlib.util.spec_from_file_location("zabbix_setup", script)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    mod.call = fake_call
    code = 0
    try:
        code = mod.main() or 0
    except SystemExit as e:
        code = e.code or 0
        if isinstance(code, str):
            print(code, file=sys.stderr)
            code = 1
    with open(report, "w") as f:
        json.dump({"exit": code, "calls": calls, "groups": state["hostgroup"],
                   "usergroups": state["usergroup"]}, f)
    if args:
        sys.exit(code)


if __name__ == "__main__":
    main()
