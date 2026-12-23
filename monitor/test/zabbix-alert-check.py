import json
import os
import sys
import time
import urllib.request

URL = os.environ.get("ZBX_URL", "http://web:8080/api_jsonrpc.php")
MAIL = os.environ.get("MAIL_API", "http://mail:8025/api/v1/messages")


def call(method, params, auth=None):
    headers = {"Content-Type": "application/json-rpc"}
    if auth:
        headers["Authorization"] = "Bearer " + auth
    body = json.dumps({"jsonrpc": "2.0", "method": method, "params": params, "id": 1}).encode()
    with urllib.request.urlopen(urllib.request.Request(URL, body, headers), timeout=60) as resp:
        data = json.load(resp)
    if "error" in data:
        raise SystemExit(f"{method}: {data['error']}")
    return data["result"]


def login():
    with open("/run/zabbix/secrets/admin_password") as f:
        return call("user.login", {"username": "Admin", "password": f.read().strip()})


def host(auth, name):
    found = call("host.get", {"output": ["hostid"], "filter": {"host": name},
                              "selectParentTemplates": ["name"]}, auth)
    return found[0] if found else None


def snapshot(auth):
    out = {}
    for name in ("Lab DNS", "NAS"):
        h = host(auth, name)
        if not h:
            continue
        out[name + " items"] = sorted((i["itemid"], i["key_"]) for i in call(
            "item.get", {"output": ["itemid", "key_"], "hostids": [h["hostid"]]}, auth))
        out[name + " triggers"] = sorted((t["triggerid"], t["description"], t["expression"]) for t in call(
            "trigger.get", {"output": ["triggerid", "description", "expression"],
                            "hostids": [h["hostid"]]}, auth))
    out["mediatypes"] = sorted(m["mediatypeid"] for m in call(
        "mediatype.get", {"output": ["mediatypeid"], "filter": {"name": "Lab mail"}}, auth))
    out["actions"] = sorted(a["actionid"] for a in call(
        "action.get", {"output": ["actionid"], "filter": {"name": "Lab mail: Average and above"}}, auth))
    admin = call("user.get", {"output": ["userid"], "selectMedias": "extend",
                              "filter": {"username": "Admin"}}, auth)[0]
    out["admin medias"] = sorted((m["mediatypeid"], tuple(m["sendto"])) for m in admin["medias"])
    return out


def check_config(auth):
    errors = []
    dns = host(auth, "Lab DNS")
    if not dns:
        return ["host Lab DNS missing"]
    keys = {i["key_"]: i for i in call("item.get", {"output": ["key_", "type", "status"],
                                                     "hostids": [dns["hostid"]]}, auth)}
    for k in ("net.dns[{$LAB_DNS_SERVER},{$LAB_DNS_NAME},A,2,2,udp]",
              "net.dns[{$LAB_DNS_SERVER},{$LAB_DNS_NAME},A,2,2,tcp]",
              "net.dns.record[{$LAB_DNS_SERVER},{$LAB_DNS_NAME},A,2,2,udp]"):
        if k not in keys or keys[k]["type"] != "0":
            errors.append(f"agent check {k} missing")
    trig = {t["description"]: t for t in call("trigger.get", {
        "output": ["description", "priority"], "hostids": [dns["hostid"]]}, auth)}
    for d in ("Lab DNS: no answer over UDP", "Lab DNS: no answer over TCP", "Lab DNS: wrong answer"):
        if d not in trig or int(trig[d]["priority"]) < 3:
            errors.append(f"trigger {d} missing or below Average")
    nas = host(auth, "NAS")
    if not nas:
        errors.append("host NAS missing")
    else:
        nkeys = {i["key_"] for i in call("item.get", {"output": ["key_"], "hostids": [nas["hostid"]]}, auth)}
        if "icmpping[{$NAS_ADDRESS},3]" not in nkeys:
            errors.append("NAS icmpping missing")
        if "net.tcp.service[tcp,{$NAS_ADDRESS},1025]" not in nkeys:
            errors.append("NAS tcp check missing")
    srv = host(auth, "Zabbix server")
    names = {t["name"] for t in srv["parentTemplates"]}
    if "Zabbix server health" not in names:
        errors.append("Zabbix server health not linked")
    if "Linux by Zabbix agent" in names:
        errors.append("Linux by Zabbix agent still linked")
    mt = call("mediatype.get", {"output": ["mediatypeid", "status", "smtp_server", "smtp_port", "smtp_security"],
                                "selectMessageTemplates": ["eventsource"],
                                "filter": {"name": "Lab mail"}}, auth)
    if not mt or mt[0]["status"] != "0":
        errors.append("media type Lab mail missing or disabled")
    elif not mt[0]["message_templates"]:
        errors.append("media type Lab mail has no message templates")
    act = call("action.get", {"output": ["status"], "selectFilter": "extend",
                              "selectOperations": "extend", "selectRecoveryOperations": "extend",
                              "filter": {"name": "Lab mail: Average and above"}}, auth)
    if not act or act[0]["status"] != "0":
        errors.append("action missing or disabled")
    else:
        conds = {(c["conditiontype"], c["operator"], c["value"]) for c in act[0]["filter"]["conditions"]}
        if ("4", "5", "3") not in conds:
            errors.append("action has no severity >= Average condition")
        if not act[0]["recovery_operations"]:
            errors.append("action has no recovery operation")
    admin = call("user.get", {"output": ["userid"], "selectMedias": "extend",
                              "filter": {"username": "Admin"}}, auth)[0]
    if not mt or not any(m["mediatypeid"] == mt[0]["mediatypeid"] and m["active"] == "0"
                         for m in admin["medias"]):
        errors.append("Admin has no active Lab mail media")
    return errors


def trigger_value(auth, hostname, description):
    h = host(auth, hostname)
    t = call("trigger.get", {"output": ["value", "state", "error"], "hostids": [h["hostid"]],
                             "filter": {"description": description}}, auth)
    return t[0]["value"] if t else None


def item_values(auth, hostname):
    h = host(auth, hostname)
    return {i["key_"]: (i["lastvalue"], i["state"], i["error"]) for i in call(
        "item.get", {"output": ["key_", "lastvalue", "state", "error"], "hostids": [h["hostid"]]}, auth)}


def wait(fn, timeout):
    end = time.time() + timeout
    while time.time() < end:
        if fn():
            return True
        time.sleep(5)
    return False


def mail_count(subject_part):
    with urllib.request.urlopen(MAIL, timeout=10) as resp:
        data = json.load(resp)
    return sum(1 for m in data.get("messages", []) if subject_part in m.get("Subject", ""))


def main():
    cmd = sys.argv[1]
    auth = login()
    if cmd == "config":
        errors = check_config(auth)
        for e in errors:
            print(e)
        sys.exit(1 if errors else 0)
    if cmd == "snapshot":
        print(json.dumps(snapshot(auth), sort_keys=True))
        return
    if cmd == "trigger":
        hostname, description, want, timeout = sys.argv[2], sys.argv[3], sys.argv[4], int(sys.argv[5])
        ok = wait(lambda: trigger_value(auth, hostname, description) == want, timeout)
        if not ok:
            print(f"trigger {description} = {trigger_value(auth, hostname, description)}, want {want}")
            print(json.dumps(item_values(auth, hostname)))
        sys.exit(0 if ok else 1)
    if cmd == "healthy":
        hostname, timeout = sys.argv[2], int(sys.argv[3])
        want = {k: v for k, v in (a.split("=", 1) for a in sys.argv[4:])}
        def ok():
            vals = item_values(auth, hostname)
            return all(k in vals and vals[k][1] == "0" and vals[k][0] == v for k, v in want.items())
        good = wait(ok, timeout)
        if not good:
            print(json.dumps(item_values(auth, hostname)))
        sys.exit(0 if good else 1)
    if cmd == "items":
        print(json.dumps(item_values(auth, sys.argv[2])))
        return
    if cmd == "mail":
        part, timeout = sys.argv[2], int(sys.argv[3])
        ok = wait(lambda: mail_count(part) > 0, timeout)
        if not ok:
            print(f"no mail with subject containing {part!r}")
        sys.exit(0 if ok else 1)
    raise SystemExit(f"unknown command {cmd}")


if __name__ == "__main__":
    main()
