import runpy
import sys
import time


def report(title, passed):
    print("ok " if passed else "NG ", title, flush=True)
    return bool(passed)


def validate():
    setup = runpy.run_path("/run/zabbix/zabbix-setup.py")
    setup["check_node_access"](setup["parse_access"](), setup["parse_nodes"]())
    alert = runpy.run_path("/run/zabbix/zabbix-alert.py")
    alert["read_config"]()


def check():
    setup = runpy.run_path("/opt/zabbix/zabbix-setup.py")
    call = setup["call"]
    password = setup["read_secret"]("admin_password")
    try:
        auth = call("user.login", {"username": "Admin", "password": password})
    except setup["ApiError"]:
        return report("Admin 登入 API", False)
    results = [report("Admin 登入 API", auth)]
    try:
        expected = {node["host"] for node in setup["parse_nodes"]()}
        hosts = call("host.get", {
            "output": ["hostid", "host"], "selectHostGroups": ["name"],
        }, auth)
        nodes = {h["host"]: h["hostid"] for h in hosts
                 if any(g["name"].startswith(setup["GROUP_PREFIX"]) for g in h["hostgroups"])}
        results.append(report(f"主機清單符合 nodes.yml（{len(nodes)} 台）", nodes.keys() == expected))
        items = call("item.get", {
            "output": ["lastclock"], "hostids": list(nodes.values()),
        }, auth) if nodes else []
        results.append(report("最近 5 分鐘有主機資料",
                              any(int(i["lastclock"]) >= time.time() - 300 for i in items)))
        for method, name in (("mediatype.get", "Lab syslog"), ("action.get", "Lab syslog: DNS, agent, uplink, certificates")):
            results.append(report(name, call(method, {"output": ["name"], "filter": {"name": name}}, auth)))
        directories = call("userdirectory.get", {"output": ["name", "host", "port"]}, auth)
        results.append(report("LDAP 主機與連接埠", any(
            d["name"] == setup["DIRECTORY_NAME"] and d.get("host") == "ldaps://" + setup["LDAP_HOST"]
            and str(d.get("port")) == setup["LDAP_PORT"] for d in directories)))
    finally:
        call("user.logout", [], auth)
    return all(results)


if __name__ == "__main__":
    try:
        if sys.argv[1:] == ["validate"]:
            validate()
        else:
            sys.exit(0 if check() else 1)
    except Exception as error:
        report(f"Zabbix 檢查失敗（{type(error).__name__}）", False)
        sys.exit(1)
