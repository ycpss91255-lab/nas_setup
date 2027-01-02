import json
import os
import re
import socket
import sys
import time
import urllib.error
import urllib.request

URL = os.environ.get("ZBX_URL", "http://web:8080/api_jsonrpc.php")


class ApiError(SystemExit):
    pass


def call(method, params, auth=None):
    headers = {"Content-Type": "application/json-rpc"}
    if auth:
        headers["Authorization"] = "Bearer " + auth
    body = json.dumps({"jsonrpc": "2.0", "method": method, "params": params, "id": 1}).encode()
    with urllib.request.urlopen(urllib.request.Request(URL, body, headers), timeout=60) as resp:
        data = json.load(resp)
    if "error" in data:
        raise ApiError(f"{method}: {data['error']}")
    return data["result"]


def login():
    with open("/run/zabbix/secrets/admin_password") as f:
        return call("user.login", {"username": "Admin", "password": f.read().strip()})


def check_ldaps(name, expected):
    for attempt in range(60):
        try:
            call("apiinfo.version", {})
            break
        except (urllib.error.URLError, ConnectionError):
            if attempt == 59:
                raise
            time.sleep(1)

    auth = login()
    if socket.gethostbyname(name) != socket.gethostbyname("ldap"):
        raise SystemExit(f"{name} does not resolve to the LDAP service")
    with socket.create_connection((name, 636), timeout=5):
        pass

    directory = {
        "name": "LDAPS test", "idp_type": "1", "host": "ldaps://" + name, "port": "636",
        "base_dn": "ou=people,dc=example,dc=com", "search_attribute": "uid",
        "bind_dn": "uid=reader,ou=people,dc=example,dc=com",
        "bind_password": "test-bind-password", "start_tls": "0"
    }
    directory_id = call("userdirectory.create", directory, auth)["userdirectoryids"][0]
    try:
        params = {"userdirectoryid": directory_id, "test_username": "member", "test_password": "member-pw"}
        try:
            result = call("userdirectory.test", params, auth)
        except ApiError as exc:
            ldap_error = re.search(r"\b(bind|connect|connection|certificate|TLS handshake)\b", str(exc), re.I)
            if expected == "reject" and ldap_error:
                return
            raise
        if expected != "accept" or result is False or result is None:
            raise SystemExit(f"unexpected userdirectory.test result for {name}: {result}")
    finally:
        call("userdirectory.delete", [directory_id], auth)


def host(auth, name):
    found = call("host.get", {"output": ["hostid"], "filter": {"host": name},
                              "selectParentTemplates": ["name"], "selectTags": ["tag", "value"],
                              "selectMacros": ["hostmacroid", "macro", "value"]}, auth)
    return found[0] if found else None


def triggers(auth, hostid):
    return call("trigger.get", {"output": ["triggerid", "description", "expression", "priority", "status",
                                           "recovery_mode", "recovery_expression"],
                                "selectDependencies": ["triggerid", "description"],
                                "expandExpression": True, "inherited": False, "hostids": [hostid]}, auth)


def deps(trigs):
    return {t["description"]: sorted(d["description"] for d in t["dependencies"]) for t in trigs}


MANAGED = {"tag": "managed-by", "value": "zabbix-alert"}
HOST_DOWN_TAG = {"tag": "lab-mail", "value": "host-down"}
LEGACY_ACTION = "Lab syslog: DNS, agent, uplink"
ACTION = LEGACY_ACTION + ", certificates"


def alert_snapshot(auth):
    out = {}
    for name in ("Lab DNS", "NAS", "Lab certificates"):
        h = host(auth, name)
        if not h:
            continue
        out[name + " items"] = sorted((i["itemid"], i["key_"]) for i in call(
            "item.get", {"output": ["itemid", "key_"], "hostids": [h["hostid"]]}, auth))
        trigs = triggers(auth, h["hostid"])
        out[name + " triggers"] = sorted((t["triggerid"], t["description"], t["expression"],
                                          sorted(d["triggerid"] for d in t["dependencies"])) for t in trigs)
        out[name + " tags"] = sorted((t["tag"], t["value"]) for t in h["tags"])
        out[name + " macros"] = sorted((m["hostmacroid"], m["macro"], m["value"]) for m in h["macros"])
    out["mediatypes"] = sorted(m["mediatypeid"] for m in call(
        "mediatype.get", {"output": ["mediatypeid"], "filter": {"name": "Lab syslog"}}, auth))
    out["actions"] = sorted((a["actionid"], len(a["operations"])) for a in call(
        "action.get", {"output": ["actionid"], "selectOperations": ["operationid"],
                       "filter": {"name": ACTION}}, auth))
    admin = call("user.get", {"output": ["userid"], "selectMedias": "extend",
                              "filter": {"username": "Admin"}}, auth)[0]
    out["admin medias"] = sorted((m["mediatypeid"], tuple(m["sendto"])) for m in admin["medias"])
    return out


def seed():
    for attempt in range(120):
        try:
            auth = call("user.login", {"username": "Admin", "password": "zabbix"})
            break
        except (urllib.error.URLError, ConnectionError, ApiError, ValueError):
            if attempt == 119:
                raise
            time.sleep(3)
    groups = [{"groupid": call("hostgroup.create", {"name": name}, auth)["groupids"][0]}
              for name in ("Nodes/lab", "Other", "Services")]
    hostid = call("host.create", {"host": "node-1", "groups": groups[:2]}, auth)["hostids"][0]
    call("item.create", {"hostid": hostid, "name": "Seed", "key_": "seed", "type": "2", "value_type": "3"}, auth)
    parent = call("trigger.create", {"description": "Seed dependency", "expression": "last(/node-1/seed)=1"},
                  auth)["triggerids"][0]
    call("trigger.create", {"description": "Seed host down", "expression": "last(/node-1/seed)=0",
                            "tags": [HOST_DOWN_TAG], "dependencies": [{"triggerid": parent}]}, auth)
    guest = call("user.get", {"output": ["userid"], "filter": {"username": "guest"}}, auth)[0]
    group = call("usergroup.get", {"output": ["usrgrpid"], "filter": {"name": "Guests"}}, auth)[0]
    call("dashboard.update", {"dashboardid": "1", "name": "Custom view", "private": "1",
                              "users": [dict(guest, permission="2")],
                              "userGroups": [dict(group, permission="2")]}, auth)
    return auth


def snapshot(auth):
    queries = {
        "authentication": {"output": ["ldap_auth_enabled", "ldap_userdirectoryid", "ldap_jit_status",
                                      "jit_provision_interval", "disabled_usrgrpid", "authentication_type"]},
        "housekeeping": {"output": ["hk_history_global", "hk_history", "hk_trends_global", "hk_trends"]},
        "hostgroup": {}, "template": {"output": ["templateid", "host"], "selectMacros": "extend"},
        "host": {"output": ["hostid", "host", "description"], "selectHostGroups": ["groupid"],
                 "selectParentTemplates": ["templateid"], "selectMacros": "extend", "selectTags": "extend",
                 "selectInterfaces": ["type", "main", "useip", "ip", "dns", "port", "details"]},
        "dashboard": {"selectPages": "extend", "selectUsers": "extend", "selectUserGroups": "extend"},
        "userdirectory": {"selectProvisionGroups": "extend"},
        "user": {"output": ["userid", "username", "userdirectoryid", "roleid"],
                 "selectUsrgrps": ["usrgrpid"], "selectMedias": "extend"},
        "usergroup": {"selectHostGroupRights": "extend"},
        "role": {"selectRules": "extend"}, "token": {"output": ["name", "status", "userid"]},
        "action": {"selectFilter": "extend", "selectOperations": "extend",
                   "selectRecoveryOperations": "extend", "selectUpdateOperations": "extend"},
        "mediatype": {"selectMessageTemplates": "extend"},
    }

    def normalize(value, field=""):
        if isinstance(value, dict):
            return {k: normalize(v, k) for k, v in value.items() if k not in (
                "dashboard_pageid", "pageid", "widgetid", "widget_fieldid", "dashboard_userid",
                "dashboard_usrgrpid", "hostmacroid")}
        if isinstance(value, list):
            items = [normalize(v) for v in value]
            return items if field == "pages" else sorted(items, key=lambda v: json.dumps(v, sort_keys=True))
        return value

    refs = {"4": ("item", "itemids", "key_"), "5": ("itemprototype", "itemids", "key_"),
            "6": ("graph", "graphids", "name"), "7": ("graphprototype", "graphids", "name")}

    def reference(field):
        obj, ids, key = refs[field["type"]]
        rows = call(obj + ".get", {"output": [key], "selectHosts": ["host"], ids: [field["value"]]}, auth)
        return [[h["host"] for h in r["hosts"]] + [r[key]] for r in rows]

    data = {obj: call(obj + ".get", dict({"output": "extend"}, **query), auth) for obj, query in queries.items()}
    users = {u["userid"]: u["username"] for u in data["user"]}
    data["token"] = [{"name": t["name"], "status": t["status"], "userid": users[t["userid"]]}
                     for t in data["token"]]
    managed = {"GPU NVIDIA by Prom", "GPU Jetson by Prom", "Node extras by Prom",
               "Zabbix server health", "Linux by Zabbix agent"}
    owners = {h["hostid"]: h["host"] for h in data["host"]}
    owners.update({t["templateid"]: t["host"] for t in data["template"] if t["host"] in managed})
    for host in data["host"]:
        for interface in host["interfaces"]:
            interface.pop("interfaceid", None)
            interface.pop("hostid", None)
    items = call("item.get", {"hostids": list(owners), "output": ["hostid", "key_", "status"]}, auth)
    data["item"] = [{"host": owners[i["hostid"]], "key_": i["key_"], "status": i["status"]} for i in items]
    triggers = call("trigger.get", {"hostids": list(owners), "output": ["description", "status"],
                                    "selectHosts": ["host"],
                                    "selectDependencies": ["description"]}, auth)
    data["trigger"] = [{"hosts": [h["host"] for h in t["hosts"]], "description": t["description"],
                        "status": t["status"],
                        "dependencies": sorted(d["description"] for d in t["dependencies"])} for t in triggers]
    data["triggerprototype"] = call("triggerprototype.get", {
        "output": ["description", "status", "recovery_mode", "recovery_expression"], "selectTags": ["tag", "value"],
        "expandExpression": True, "inherited": False,
        "filter": {"description": "Linux: FS [{#FSNAME}]: Space is critically low"}}, auth)
    for prototype in data["triggerprototype"]:
        prototype.pop("triggerid", None)
    for dashboard in data["dashboard"]:
        for page in dashboard["pages"]:
            for widget in page["widgets"]:
                for field in widget.get("fields", []):
                    if field["type"] in refs:
                        field["value"] = reference(field)
    return {obj: normalize(rows) for obj, rows in data.items()}


def check_config(auth):
    errors = []
    dns = host(auth, "Lab DNS")
    if not dns:
        return ["host Lab DNS missing"]
    if MANAGED not in dns["tags"]:
        errors.append("host Lab DNS has no managed-by=zabbix-alert tag")
    keys = {i["key_"]: i for i in call("item.get", {"output": ["key_", "type", "status", "delay", "timeout"],
                                                     "hostids": [dns["hostid"]]}, auth)}
    for k in ("net.dns[{$LAB_DNS_SERVER},{$LAB_DNS_NAME},A,2,2,udp]",
              "net.dns[{$LAB_DNS_SERVER},{$LAB_DNS_NAME},A,2,2,tcp]",
              "net.dns.record[{$LAB_DNS_SERVER},{$LAB_DNS_NAME},A,2,2,udp]"):
        if k not in keys or keys[k]["type"] != "0":
            errors.append(f"agent check {k} missing")
    if keys.get("zabbix[host,agent,available]", {}).get("type") != "5":
        errors.append("internal item zabbix[host,agent,available] missing")
    elif keys["zabbix[host,agent,available]"]["delay"] != "10s":
        errors.append(f"availability item delay is {keys['zabbix[host,agent,available]']['delay']}, want fixed 10s")
    for k, i in keys.items():
        if i["type"] == "0" and i["timeout"] != "6s":
            errors.append(f"agent item {k} timeout is {i['timeout']!r}, want 6s (net.dns 2 tries x 2s)")
    conf_delay = next(i["delay"] for k, i in keys.items() if k.endswith(",udp]") and k.startswith("net.dns["))
    dtrig = triggers(auth, dns["hostid"])
    trig = {t["description"]: t for t in dtrig}
    agent_down = "Lab DNS: checker agent unavailable"
    no_answer = "Lab DNS: no answer"
    for d in (no_answer, "Lab DNS: wrong answer", agent_down):
        if d not in trig or int(trig[d]["priority"]) < 3:
            errors.append(f"trigger {d} missing or below Average")
    for d in ("Lab DNS: no answer over UDP", "Lab DNS: no answer over TCP"):
        if d in trig and trig[d]["status"] == "0":
            errors.append(f"trigger {d} still enabled, UDP and TCP must share {no_answer}")
    if no_answer in trig:
        part = r"max\(/Lab DNS/net\.dns\[[^\]]*,{0}\],#3\)=0 or \(nodata\(/Lab DNS/net\.dns\[[^\]]*,{0}\],3m\)=1 and min\(/Lab DNS/zabbix\[host,agent,available\],3m\)>0\)"
        want = part.format("udp") + " or " + part.format("tcp")
        if not re.fullmatch(want, trig[no_answer]["expression"]):
            errors.append(f"trigger {no_answer} expression is {trig[no_answer]['expression']}, want UDP or TCP")
        part = r"nodata\(/Lab DNS/net\.dns\[[^\]]*,{0}\],(?:3m|\{{\$LAB_DNS_NODATA\}})\)=0"
        recovery = trig[no_answer]["recovery_expression"]
        if trig[no_answer]["recovery_mode"] != "1" or not re.fullmatch(
                part.format("udp") + " and " + part.format("tcp"), recovery):
            errors.append(f"trigger {no_answer} recovery is {recovery!r}, want new UDP and TCP data")
    if deps(dtrig).get(no_answer) != [agent_down]:
        errors.append(f"trigger {no_answer} does not depend on {agent_down}: {deps(dtrig).get(no_answer)}")
    unstable = "Lab DNS: recent query failure"
    part = r"min\(/Lab DNS/net\.dns\[[^\]]*,udp\],(?:240s|4m)\)=0 and nodata\(/Lab DNS/net\.dns\[[^\]]*,udp\],(?:240s|4m)\)=0"
    if unstable not in trig:
        errors.append(f"trigger {unstable} missing")
    elif trig[unstable]["priority"] != "0" or (
            conf_delay == "1m" and not re.fullmatch(part, trig[unstable]["expression"])):
        errors.append(f"trigger {unstable}: {trig[unstable]}")
    down = call("trigger.get", {"output": ["triggerid", "description"], "tags": [HOST_DOWN_TAG],
                                "selectDependencies": ["description"]}, auth)
    if len(down) < 2:
        errors.append(f"host down triggers: {down}, want template and host")
    for t in down:
        seeded = ["Seed dependency"] if t["description"] == "Seed host down" else []
        if sorted(d["description"] for d in t["dependencies"]) != sorted([unstable] + seeded):
            errors.append(f"host down trigger does not depend on {unstable}: {t}")
    nas = host(auth, "NAS")
    if not nas:
        errors.append("host NAS missing")
    else:
        nkeys = {i["key_"] for i in call("item.get", {"output": ["key_"], "hostids": [nas["hostid"]]}, auth)}
        if "icmpping[{$NAS_ADDRESS},3]" not in nkeys:
            errors.append("NAS icmpping missing")
        if "net.tcp.service[tcp,{$NAS_ADDRESS},514]" not in nkeys:
            errors.append("NAS tcp check missing")
        if MANAGED not in nas["tags"]:
            errors.append("host NAS has no managed-by=zabbix-alert tag")
        ndeps = deps(triggers(auth, nas["hostid"]))
        if ndeps.get("NAS: TCP 514 not answering") != ["NAS: no ICMP reply"]:
            errors.append(f"NAS TCP trigger does not depend on ICMP: {ndeps.get('NAS: TCP 514 not answering')}")
    cert = host(auth, "Lab certificates")
    if not cert or MANAGED not in cert["tags"]:
        return errors + ["managed Lab certificates missing"]
    items = call("item.get", {"output": ["type", "key_", "master_itemid", "itemid", "value_type"],
                              "hostids": [cert["hostid"]]}, auth)
    masters = [i for i in items if i["type"] == "0" and i["value_type"] == "4"
               and i["key_"].startswith("web.certificate.get[")]
    if len(items) != 3 or len(masters) != 1 or sum(
            i["type"] == "18" and i["master_itemid"] == masters[0]["itemid"] for i in items) != 2:
        errors.append(f"bad certificate items: {items}")
    ct = triggers(auth, cert["hostid"])
    prefix = "Lab certificates: nas.example.test:636"
    missing = prefix + " has no data"
    warn = prefix + " expires in less than {$CERT_WARN_DAYS} days"
    crit = prefix + " expires in less than {$CERT_CRIT_DAYS} days"
    invalid = prefix + " not valid for the lab CA"
    ca = "Lab certificates: CA expires in less than {$CA_WARN_DAYS} days"
    expr = {t["description"]: t["expression"] for t in ct}
    if (len(ct) != 5 or any(t["priority"] != "4" for t in ct)
            or "nodata(/Lab certificates/cert.not_after[636]," not in expr.get(missing, "")
            or "last(/Lab certificates/cert.not_after[636])" not in expr.get(ca, "")):
        errors.append(f"bad certificate triggers: {ct}")
    for name, parent in ((warn, crit), (crit, missing), (invalid, missing)):
        if deps(ct).get(name) != [parent]:
            errors.append(f"bad dependency: {name}")
    srv = host(auth, "Zabbix server")
    names = {t["name"] for t in srv["parentTemplates"]}
    if "Zabbix server health" not in names:
        errors.append("Zabbix server health not linked")
    if "Linux by Zabbix agent" in names:
        errors.append("Linux by Zabbix agent still linked")
    mt = call("mediatype.get", {"output": "extend", "selectMessageTemplates": "extend",
                                "filter": {"name": "Lab syslog"}}, auth)
    if not mt or mt[0]["status"] != "0":
        errors.append("media type Lab syslog missing or disabled")
    else:
        m = mt[0]
        if m["type"] != "1" or m["exec_path"] != "zabbix-syslog.sh":
            errors.append(f"media type Lab syslog is not the zabbix-syslog.sh script: {m['type']} {m['exec_path']}")
        if m.get("username") or m.get("passwd") or m.get("smtp_authentication", "0") != "0":
            errors.append("media type Lab syslog has credentials")
        if {(t["recovery"], t["subject"]) for t in m["message_templates"] if t["eventsource"] == "0"} != {
                ("0", "PROBLEM"), ("1", "RECOVERY")}:
            errors.append(f"media type Lab syslog message templates: {m['message_templates']}")
        if len(m["parameters"]) != 5:
            errors.append(f"media type Lab syslog must have 5 parameters without a rate limit: {m['parameters']}")
    if call("mediatype.get", {"output": ["mediatypeid"], "filter": {"name": "Lab mail", "status": "0"}}, auth):
        errors.append("old media type Lab mail is still enabled")
    act = call("action.get", {"output": ["status", "pause_symptoms", "pause_suppressed"], "selectFilter": "extend",
                              "selectOperations": "extend", "selectRecoveryOperations": "extend",
                              "filter": {"name": ACTION}}, auth)
    if not act or act[0]["status"] != "0":
        errors.append("action missing or disabled")
    else:
        conds = {(c["conditiontype"], c["operator"], c["value"]) for c in act[0]["filter"]["conditions"]}
        tagged = {(c["conditiontype"], c["operator"], c["value"], c.get("value2", ""))
                  for c in act[0]["filter"]["conditions"]}
        if ("4", "5", "3") not in conds:
            errors.append("action has no severity >= Average condition")
        if ("1", "0", dns["hostid"]) not in conds:
            errors.append("action does not cover host Lab DNS")
        if ("1", "0", cert["hostid"]) not in conds:
            errors.append("action does not cover Lab certificates")
        if any(c[0] == "3" for c in conds):
            errors.append(f"action still matches trigger names (uplink down is mailed by lab-uplink): {conds}")
        if ("26", "0", "host-down", "lab-mail") not in tagged:
            errors.append("action does not cover the host down event tag")
        if ("26", "0", "disk-full", "lab-mail") not in tagged:
            errors.append("action does not cover the disk full event tag")
        if ("16", "11", "") not in conds:
            errors.append("action does not skip suppressed problems")
        if not act[0]["recovery_operations"]:
            errors.append("action has no recovery operation")
        if (act[0].get("pause_symptoms"), act[0].get("pause_suppressed")) != ("1", "1"):
            errors.append("action must pause symptom and suppressed problems")
        ops = act[0]["operations"]
        if len(ops) != 1 or (ops[0]["esc_step_from"], ops[0]["esc_step_to"]) != ("1", "1"):
            errors.append(f"action must have exactly one escalation step: {ops}")
    disk = call("triggerprototype.get", {"output": ["recovery_mode", "recovery_expression"],
                                         "selectTags": ["tag", "value"], "expandExpression": True, "inherited": False,
                                         "filter": {"description": "Linux: FS [{#FSNAME}]: Space is critically low"}},
                auth)
    if not any({"tag": "lab-mail", "value": "disk-full"} in d["tags"] and d["recovery_mode"] == "1"
               and "15m)<" in d["recovery_expression"] for d in disk):
        errors.append(f"disk full trigger has no mail tag or recovery expression: {disk}")
    tpl = call("template.get", {"output": ["templateid"], "selectMacros": ["macro", "value"],
                                "filter": {"host": "Linux by Prom"}}, auth)
    threshold = [m["value"] for t in tpl for m in t["macros"] if m["macro"] == "{$VFS.FS.PUSED.MAX.CRIT}"]
    if threshold != ["80"]:
        errors.append(f"disk full threshold is not 80: {threshold}")
    admin = call("user.get", {"output": ["userid"], "selectMedias": "extend",
                              "filter": {"username": "Admin"}}, auth)[0]
    if not mt or not any(m["mediatypeid"] == mt[0]["mediatypeid"] and m["active"] == "0"
                         for m in admin["medias"]):
        errors.append("Admin has no active Lab syslog media")
    return errors


def untag(auth, name):
    h = host(auth, name)
    call("host.update", {"hostid": h["hostid"], "tags": [t for t in h["tags"] if t != MANAGED]}, auth)


def retag(auth, name):
    h = host(auth, name)
    call("host.update", {"hostid": h["hostid"], "tags": [t for t in h["tags"] if t != MANAGED] + [MANAGED]}, auth)


def foreign_add(auth, name):
    h = host(auth, name)
    tpl = call("template.get", {"output": ["templateid"], "filter": {"host": "ICMP Ping"}}, auth)[0]
    call("host.massadd", {"hosts": [{"hostid": h["hostid"]}], "templates": [tpl]}, auth)
    call("usermacro.create", {"hostid": h["hostid"], "macro": "{$KEEP_ME}", "value": "kept"}, auth)
    call("usermacro.create", {"hostid": h["hostid"], "macro": "{$KEEP_SECRET}", "value": "s3cret", "type": "1"}, auth)


def foreign_kept(auth, name):
    h = host(auth, name)
    errors = []
    inherited = call("item.get", {"output": ["key_"], "hostids": [h["hostid"]], "inherited": True}, auth)
    if not any(i["key_"] == "icmpping" for i in inherited):
        errors.append(f"template items removed: {inherited}")
    macros = {m["macro"]: m for m in call("usermacro.get", {"output": ["macro", "value", "type"],
                                                            "hostids": [h["hostid"]]}, auth)}
    if macros.get("{$KEEP_ME}", {}).get("value") != "kept":
        errors.append("macro {$KEEP_ME} lost")
    if "{$KEEP_SECRET}" not in macros:
        errors.append("secret macro {$KEEP_SECRET} lost")
    if "ICMP Ping" not in {t["name"] for t in h["parentTemplates"]}:
        errors.append("template ICMP Ping unlinked")
    return errors


def lock_admin():
    for _ in range(6):
        try:
            call("user.login", {"username": "Admin", "password": "wrong-password-for-lockout"})
        except SystemExit:
            pass


def problem_event(auth, hostname, description):
    h = host(auth, hostname)
    t = call("trigger.get", {"output": ["triggerid"], "hostids": [h["hostid"]],
                             "filter": {"description": description}}, auth)[0]
    p = call("problem.get", {"output": ["eventid"], "objectids": [t["triggerid"]],
                             "recent": True, "sortfield": ["eventid"], "sortorder": "DESC"}, auth)
    return p[0]["eventid"] if p else ""


def trigger_value(auth, hostname, description):
    h = host(auth, hostname)
    t = call("trigger.get", {"output": ["value", "state", "error"], "hostids": [h["hostid"]],
                             "filter": {"description": description}}, auth)
    return t[0]["value"] if t and t[0]["state"] == "0" else None


def item_values(auth, hostname):
    h = host(auth, hostname)
    return {i["key_"]: (i["lastvalue"], i["state"], i["error"], int(i["lastclock"])) for i in call(
        "item.get", {"output": ["key_", "lastvalue", "state", "error", "lastclock"],
                     "hostids": [h["hostid"]]}, auth)}


def interfaces(auth, name):
    return call("host.get", {"output": ["hostid"], "filter": {"host": name},
                             "selectInterfaces": "extend"}, auth)[0]


def add_iface(auth, name):
    h = interfaces(auth, name)
    keep = [{k: i[k] for k in ("interfaceid", "type", "main", "useip", "ip", "dns", "port")
             if k in i} | ({"details": i["details"]} if i["type"] == "2" else {}) for i in h["interfaces"]]
    call("host.update", {"hostid": h["hostid"], "interfaces": keep + [{
        "type": "2", "main": "1", "useip": "1", "ip": "192.0.2.50", "dns": "", "port": "161",
        "details": {"version": "2", "community": "public"}}]}, auth)


def iface_kept(auth, name):
    return any(i["type"] == "2" and i["ip"] == "192.0.2.50" for i in interfaces(auth, name)["interfaces"])


def wait(fn, timeout):
    end = time.time() + timeout
    while time.time() < end:
        if fn():
            return True
        time.sleep(5)
    return False


def reset_admin_default(auth):
    policy = call("authentication.get", {"output": ["passwd_min_length", "passwd_check_rules"]}, auth)
    call("authentication.update", {"passwd_min_length": "6", "passwd_check_rules": "0"}, auth)
    with open("/run/zabbix/secrets/admin_password") as f:
        current = f.read().strip()
    admin = call("user.get", {"output": ["userid"], "filter": {"username": "Admin"}}, auth)[0]
    call("user.update", {"userid": admin["userid"], "current_passwd": current, "passwd": "zabbix"}, auth)
    return policy


def group_exists(auth, name):
    return bool(call("hostgroup.get", {"output": ["groupid"], "filter": {"name": name}}, auth))


def rename_group(auth, old, new):
    g = call("hostgroup.get", {"output": ["groupid"], "filter": {"name": old}}, auth)[0]
    call("hostgroup.update", {"groupid": g["groupid"], "name": new}, auth)


def main():
    cmd = sys.argv[1]
    if cmd in ("seed", "snapshot"):
        print(json.dumps(snapshot(seed() if cmd == "seed" else login()), sort_keys=True, indent=2))
        return
    if cmd == "ldaps":
        return check_ldaps(*sys.argv[2:])
    if cmd == "lock":
        lock_admin()
        return
    if cmd == "ldap-login":
        for account in sys.argv[2:]:
            username, password = account.split(":")
            call("user.login", {"username": username, "password": password})
        return
    auth = login()
    if cmd == "provision-all":
        users = call("user.get", {"output": ["userid", "userdirectoryid"]}, auth)
        call("user.provision", [u["userid"] for u in users if u["userdirectoryid"] != "0"], auth)
        return
    if cmd in ("untag", "retag", "foreign-add"):
        {"untag": untag, "retag": retag, "foreign-add": foreign_add}[cmd](auth, sys.argv[2])
        return
    if cmd == "foreign-kept":
        errors = foreign_kept(auth, sys.argv[2])
        for e in errors:
            print(e)
        sys.exit(1 if errors else 0)
    if cmd == "problem-event":
        print(problem_event(auth, sys.argv[2], sys.argv[3]))
        return
    if cmd == "reset-admin-default":
        print(json.dumps(reset_admin_default(auth)))
        return
    if cmd == "restore-policy":
        call("authentication.update", json.loads(sys.argv[2]), auth)
        return
    if cmd == "rename-group":
        rename_group(auth, sys.argv[2], sys.argv[3])
        return
    if cmd == "group-absent":
        sys.exit(1 if group_exists(auth, sys.argv[2]) else 0)
    if cmd == "config":
        errors = check_config(auth)
        for e in errors:
            print(e)
        sys.exit(1 if errors else 0)
    if cmd == "ca-expiry":
        macros = {m["macro"]: m["value"] for m in host(auth, "Lab certificates")["macros"]}
        sys.exit(0 if macros.get("{$CA_NOT_AFTER}") == sys.argv[2] else 1)
    if cmd == "action-scope":
        act = call("action.get", {"output": ["actionid"], "selectFilter": "extend", "filter": {"name": ACTION}}, auth)
        if not act:
            sys.exit(f"action {ACTION} missing")
        conds = act[0]["filter"]["conditions"]
        if any(c["conditiontype"] == "3" for c in conds) or not any(
                (c["conditiontype"], c["value"], c.get("value2")) == ("26", "host-down", "lab-mail") for c in conds):
            sys.exit(f"action {ACTION} conditions: {conds}")
        return
    if cmd == "legacy-action":
        action = call("action.get", {"output": ["actionid"], "filter": {"name": ACTION}}, auth)[0]
        call("action.update", {"actionid": action["actionid"], "name": LEGACY_ACTION}, auth)
        return
    if cmd == "alert-snapshot":
        print(json.dumps(alert_snapshot(auth), sort_keys=True))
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
        args = sys.argv[4:]
        since = 0
        if args and args[0].startswith("--since="):
            since = int(args.pop(0).split("=", 1)[1])
        want = {k: v for k, v in (a.split("=", 1) for a in args)}
        def ok():
            vals = item_values(auth, hostname)
            return all(k in vals and vals[k][1] == "0" and vals[k][0] == v and vals[k][3] > since
                       for k, v in want.items())
        good = wait(ok, timeout)
        if not good:
            print(json.dumps(item_values(auth, hostname)))
        sys.exit(0 if good else 1)
    if cmd == "wait-poll":
        hostname, key, timeout = sys.argv[2], sys.argv[3], int(sys.argv[4])
        first = item_values(auth, hostname)[key][3]
        end = time.time() + timeout
        while time.time() < end:
            if item_values(auth, hostname)[key][3] != first:
                return
            time.sleep(1)
        sys.exit(1)
    if cmd == "add-iface":
        add_iface(auth, sys.argv[2])
        return
    if cmd == "iface-kept":
        sys.exit(0 if iface_kept(auth, sys.argv[2]) else 1)
    if cmd == "items":
        print(json.dumps(item_values(auth, sys.argv[2])))
        return
    raise SystemExit(f"unknown command {cmd}")


if __name__ == "__main__":
    main()
