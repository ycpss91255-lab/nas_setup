import ipaddress
import json
import os
import re
import ssl
import sys
import time
import urllib.error
import urllib.request

URL = os.environ.get("ZBX_URL", "http://web:8080/api_jsonrpc.php")
SECRETS = os.environ.get("SECRETS_DIR", "/run/zabbix/secrets")
CONFIG = os.environ.get("ALERT_CONFIG", "/run/zabbix/alert.env")
GROUP = "Services"
DNS_HOST = "Lab DNS"
NAS_HOST = "NAS"
CERT_HOST = "Lab certificates"
SELF_HOST = "Zabbix server"
SELF_TEMPLATE = "Zabbix server health"
SELF_UNLINK = "Linux by Zabbix agent"
MEDIA_NAME = "Lab syslog"
LEGACY_ACTION_NAME = "Lab syslog: DNS, agent, uplink"
ACTION_NAME = LEGACY_ACTION_NAME + ", certificates"
OLD_MEDIA_NAME = "Lab mail"
OLD_ACTION_NAME = "Lab mail: Average and above"
SYSLOG_SCRIPT = "zabbix-syslog.sh"
HOST_DOWN_TAG = {"tag": "lab-mail", "value": "host-down"}
DISK_FULL_TAG = {"tag": "lab-mail", "value": "disk-full"}
SYSLOG_MESSAGE = ("host={HOST.NAME}\ntrigger={EVENT.NAME}\nseverity={EVENT.SEVERITY}\n"
                  "event={EVENT.ID}\ntrigger_id={TRIGGER.ID}\n"
                  "since={EVENT.TIMESTAMP}\nrecovered={EVENT.RECOVERY.TIMESTAMP}")
SEVERITY = {"information": "1", "warning": "2", "average": "3", "high": "4", "disaster": "5"}
SECTIONS = ("dns", "nas", "cert", "self", "syslog")
DEFAULT_ADMIN_PASSWORD = "zabbix"
LOGIN_TRIES = int(os.environ.get("LOGIN_TRIES", "30"))
LOGIN_RETRY_DELAY = int(os.environ.get("LOGIN_RETRY_DELAY", "40"))
AVAILABILITY_DELAY = 10
AGENT_UNAVAILABLE_AFTER = 60
NODATA_MARGIN = 50
HOST_DOWN_HOLD = 180
AGENT_ITEM_TIMEOUT = "6s"
MANAGED = {"tag": "managed-by", "value": "zabbix-alert"}


class ApiError(Exception):
    pass


class Skip(Exception):
    pass


def die(msg):
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(1)


def log(msg):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), msg, flush=True)


def call(method, params, auth=None):
    headers = {"Content-Type": "application/json-rpc"}
    if auth:
        headers["Authorization"] = "Bearer " + auth
    body = json.dumps({"jsonrpc": "2.0", "method": method, "params": params, "id": 1}).encode()
    req = urllib.request.Request(URL, body, headers)
    with urllib.request.urlopen(req, timeout=60) as resp:
        data = json.load(resp)
    if "error" in data:
        err = data["error"]
        raise ApiError(f"{method}: {err.get('message')} {err.get('data')}")
    return data["result"]


def read_config():
    conf = {}
    try:
        with open(CONFIG) as f:
            lines = f.read().splitlines()
    except FileNotFoundError:
        return conf
    except IsADirectoryError:
        print(f"warning: {CONFIG} is a directory, not a file (docker creates one when the file is "
              f"missing at container start); remove it and create the file. Using an empty config",
              file=sys.stderr, flush=True)
        return conf
    for n, line in enumerate(lines, 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        key, sep, value = line.partition("=")
        key = key.strip()
        if not sep or not re.fullmatch(r"[A-Z0-9_]+", key):
            die(f"{CONFIG}:{n}: expected KEY=VALUE")
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
            value = value[1:-1]
        conf[key] = value
    return conf


def need(conf, *keys):
    missing = [k for k in keys if not conf.get(k)]
    if missing:
        raise Skip(f"{', '.join(missing)} not set in {CONFIG}")
    return [conf[k] for k in keys]


def wait_api():
    for _ in range(120):
        try:
            return call("apiinfo.version", {})
        except (urllib.error.URLError, ConnectionError, TimeoutError, ApiError, ValueError):
            time.sleep(5)
    die(f"{URL} not reachable")


def admin_login():
    path = os.path.join(SECRETS, "admin_password")
    try:
        with open(path) as f:
            password = f.read().strip()
    except FileNotFoundError:
        password = ""
    except IsADirectoryError:
        die(f"{path} is a directory, not a file (docker creates one when the file is missing at "
            f"container start); remove it and put the Admin password file there")
    if not password:
        die(f"{path} is missing or empty")
    for _ in range(LOGIN_TRIES):
        try:
            return call("user.login", {"username": "Admin", "password": password})
        except ApiError:
            time.sleep(LOGIN_RETRY_DELAY)
    die("Admin login failed with admin_password (zabbix-setup has not run yet?)")


def ensure_group(auth):
    found = call("hostgroup.get", {"output": ["groupid"], "filter": {"name": GROUP}}, auth)
    if found:
        return found[0]["groupid"]
    log(f"host group created: {GROUP}")
    return state.write("hostgroup.create", {"name": GROUP}, auth)["groupids"][0]


def refuse_unmanaged(name, found):
    if found and MANAGED not in [{"tag": t["tag"], "value": t["value"]} for t in found[0]["tags"]]:
        die(f"host {name} exists but has no tag managed-by=zabbix-alert; "
            f"rename or delete it, or add that tag to let zabbix-alert manage it")


def check_takeover(auth, names):
    for name in names:
        refuse_unmanaged(name, call("host.get", {"output": ["hostid"], "selectTags": ["tag", "value"],
                                                 "filter": {"host": name}}, auth))


def ensure_host(auth, name, macros, description):
    found = call("host.get", {"output": ["hostid"], "selectHostGroups": ["groupid"],
                              "selectTags": ["tag", "value"],
                              "selectMacros": ["hostmacroid", "macro"],
                              "filter": {"host": name}}, auth)
    refuse_unmanaged(name, found)
    groupid = ensure_group(auth)
    if not found:
        log(f"host created: {name}")
        return state.write("host.create", {
            "host": name, "description": description, "groups": [{"groupid": groupid}],
            "tags": [MANAGED], "macros": [{"macro": k, "value": v} for k, v in macros.items()],
        }, auth)["hostids"][0]
    host = found[0]
    hostid = host["hostid"]
    groups = {g["groupid"] for g in host["hostgroups"]} | {groupid}
    state.write("host.update", {"hostid": hostid, "description": description,
                         "groups": [{"groupid": g} for g in sorted(groups)]}, auth)
    current = {m["macro"]: m["hostmacroid"] for m in host["macros"]}
    for macro, value in macros.items():
        if macro in current:
            state.write("usermacro.update", {"hostmacroid": current[macro], "value": value}, auth)
        else:
            state.write("usermacro.create", {"hostid": hostid, "macro": macro, "value": value}, auth)
    return hostid


def own(objects):
    return [o for o in objects if o.get("templateid", "0") == "0" and o.get("flags", "0") == "0"]


def sync_checks(auth, hostid, items, triggers):
    current = {i["key_"]: i["itemid"] for i in own(call("item.get", {
        "output": ["itemid", "key_", "templateid", "flags"], "hostids": [hostid],
        "inherited": False}, auth))}
    keys = {i["key_"] for i in items}
    for params in items:
        if "master_key" in params:
            params = params.copy()
            params["master_itemid"] = current[params.pop("master_key")]
        if params["key_"] in current:
            state.write("item.update", dict(params, itemid=current[params["key_"]]), auth)
        else:
            current[params["key_"]] = state.write("item.create", dict(params, hostid=hostid), auth)["itemids"][0]
    sync_triggers(auth, hostid, triggers)
    stale = [i for k, i in current.items() if k not in keys]
    if stale:
        state.write("item.delete", stale, auth)


def sync_triggers(auth, hostid, triggers):
    current = {t["description"]: t["triggerid"] for t in own(call("trigger.get", {
        "output": ["triggerid", "description", "templateid", "flags"], "hostids": [hostid],
        "inherited": False}, auth))}
    names = {t["description"] for t in triggers}
    for params in triggers:
        if params["description"] in current:
            state.write("trigger.update", dict(params, triggerid=current[params["description"]]), auth)
        else:
            state.write("trigger.create", params, auth)
    stale = [i for d, i in current.items() if d not in names]
    if stale:
        state.write("trigger.delete", stale, auth)


def set_dependencies(auth, hostid, mapping):
    if not mapping:
        return
    ids = {t["description"]: t["triggerid"] for t in own(call("trigger.get", {
        "output": ["triggerid", "description", "templateid", "flags"], "hostids": [hostid],
        "inherited": False}, auth))}
    for dependent, parent in mapping.items():
        state.write("trigger.update", {"triggerid": ids[dependent],
                                "dependencies": [{"triggerid": ids[parent]}]}, auth)


def depend_host_down(auth, triggerid):
    found = own(call("trigger.get", {"output": ["triggerid", "templateid", "flags"],
                                     "tags": [dict(HOST_DOWN_TAG, operator="1")], "inherited": False,
                                     "selectDependencies": ["triggerid"]}, auth))
    if not found:
        print("warning: dns: no host down trigger, run zabbix-setup first", file=sys.stderr)
    for t in found:
        keep = {d["triggerid"] for d in t["dependencies"]} | {triggerid}
        state.write("trigger.update", {"triggerid": t["triggerid"],
                                       "dependencies": [{"triggerid": i} for i in sorted(keep)]}, auth)


def simple(name, key, value_type, delay, units=""):
    return {"name": name, "key_": key, "type": "3", "value_type": value_type, "delay": delay,
            "units": units, "history": "7d", "trends": "0" if value_type == "4" else "365d"}


def ensure_agent_interface(auth, hostid, dns, port):
    params = {"type": "1", "main": "1", "useip": "0", "ip": "", "dns": dns, "port": port}
    fields = ("interfaceid", "type", "main", "useip", "ip", "dns", "port")
    current = call("host.get", {"output": ["hostid"], "hostids": [hostid],
                                "selectInterfaces": "extend"}, auth)[0]["interfaces"]
    ours = [i for i in current if i["type"] == "1" and i["main"] == "1"]
    if ours:
        params["interfaceid"] = ours[0]["interfaceid"]
    others = [{k: i[k] for k in fields} | ({"details": i["details"]} if i["type"] == "2" else {})
              for i in current if i not in ours]
    state.write("host.update", {"hostid": hostid, "interfaces": others + [params]}, auth)
    current = call("host.get", {"output": ["hostid"], "hostids": [hostid],
                                "selectInterfaces": ["interfaceid", "type", "main"]}, auth)[0]["interfaces"]
    return [i["interfaceid"] for i in current if i["type"] == "1" and i["main"] == "1"][0]


def seconds(value, name):
    m = re.fullmatch(r"([0-9]+)([smhd]?)", value)
    if not m:
        die(f"{name} must be a number with an optional s, m, h or d suffix")
    return int(m.group(1)) * {"": 1, "s": 1, "m": 60, "h": 3600, "d": 86400}[m.group(2)]


def section_dns(auth, conf):
    server, name, expect = need(conf, "LAB_DNS_SERVER", "LAB_DNS_NAME", "LAB_DNS_EXPECT")
    delay = conf.get("LAB_DNS_INTERVAL", "1m")
    nodata = conf.get("LAB_DNS_NODATA", "3m")
    worst = seconds(delay, "LAB_DNS_INTERVAL") + AGENT_UNAVAILABLE_AFTER + AVAILABILITY_DELAY
    if seconds(nodata, "LAB_DNS_NODATA") < worst + NODATA_MARGIN:
        die(f"LAB_DNS_NODATA ({nodata}) must be at least LAB_DNS_INTERVAL ({delay}) + "
            f"{AGENT_UNAVAILABLE_AFTER + AVAILABILITY_DELAY + NODATA_MARGIN}s: checker agent unavailable "
            f"fires up to {worst}s after the last DNS value and must come before nodata")
    try:
        expect = str(ipaddress.IPv4Address(expect))
    except ValueError:
        die("LAB_DNS_EXPECT must be an IPv4 address (the check queries an A record)")
    expect_re = "(^|[[:space:]])" + expect.replace(".", "[.]") + "([[:space:]]|$)"
    hostid = ensure_host(auth, DNS_HOST, {
        "{$LAB_DNS_SERVER}": server, "{$LAB_DNS_NAME}": name,
        "{$LAB_DNS_EXPECT_RE}": expect_re, "{$LAB_DNS_NODATA}": nodata,
    }, "Lab DNS checked by the zabbix-agent container next to the Zabbix server, managed by zabbix-alert.")
    ifid = ensure_agent_interface(auth, hostid, conf.get("DNS_AGENT", "agent"), conf.get("DNS_AGENT_PORT", "10050"))
    keys = {p: f"net.dns[{{$LAB_DNS_SERVER}},{{$LAB_DNS_NAME}},A,2,2,{p}]" for p in ("udp", "tcp")}
    record = "net.dns.record[{$LAB_DNS_SERVER},{$LAB_DNS_NAME},A,2,2,udp]"
    available = "zabbix[host,agent,available]"
    items = [dict(i, type="0", interfaceid=ifid, timeout=AGENT_ITEM_TIMEOUT) for i in (
        simple("DNS UDP answer", keys["udp"], "3", delay),
        simple("DNS TCP answer", keys["tcp"], "3", delay),
        simple("DNS A record", record, "4", delay),
    )] + [dict(simple("Checker agent availability", available, "3", f"{AVAILABILITY_DELAY}s"), type="5")]
    h = f"/{DNS_HOST}/"
    agent_down = "Lab DNS: checker agent unavailable"
    no_answer = "Lab DNS: no answer"
    triggers = [{
        "description": no_answer,
        "expression": " or ".join(
            f"max({h}{keys[p]},#3)=0 or (nodata({h}{keys[p]},{{$LAB_DNS_NODATA}})=1"
            f" and min({h}{available},{{$LAB_DNS_NODATA}})>0)" for p in ("udp", "tcp")),
        "recovery_mode": "1",
        "recovery_expression": " and ".join(
            f"nodata({h}{keys[p]},{{$LAB_DNS_NODATA}})=0" for p in ("udp", "tcp")),
        "priority": "4",
    }]
    triggers.append({
        "description": agent_down,
        "expression": f"last({h}{available})=0",
        "priority": "4",
    })
    triggers.append({
        "description": "Lab DNS: wrong answer",
        "expression": f"find({h}{record},,\"regexp\",\"{{$LAB_DNS_EXPECT_RE}}\")=0",
        "priority": "4",
    })
    unstable = "Lab DNS: recent query failure"
    window = f"{seconds(delay, 'LAB_DNS_INTERVAL') + HOST_DOWN_HOLD}s"
    triggers.append({
        "description": unstable,
        "expression": f"min({h}{keys['udp']},{window})=0 and nodata({h}{keys['udp']},{window})=0",
        "priority": "0",
    })
    sync_checks(auth, hostid, items, triggers)
    set_dependencies(auth, hostid, {no_answer: agent_down})
    depend_host_down(auth, call("trigger.get", {"output": ["triggerid"], "hostids": [hostid],
                                                "filter": {"description": unstable}}, auth)[0]["triggerid"])
    log(f"dns: {DNS_HOST} with {len(triggers)} triggers")


def section_nas(auth, conf):
    (addr,) = need(conf, "NAS_ADDRESS")
    ports = [p for p in re.split(r"[,\s]+", conf.get("NAS_TCP_PORTS", "")) if p]
    for p in ports:
        if not p.isdigit():
            die(f"NAS_TCP_PORTS: bad port {p}")
    delay = conf.get("NAS_INTERVAL", "1m")
    hostid = ensure_host(auth, NAS_HOST, {"{$NAS_ADDRESS}": addr},
                         "NAS checked by the Zabbix server, managed by zabbix-alert.")
    ping = "icmpping[{$NAS_ADDRESS},3]"
    items = [simple("ICMP ping", ping, "3", delay)]
    h = f"/{NAS_HOST}/"
    triggers = [{"description": "NAS: no ICMP reply",
                 "expression": f"max({h}{ping},#3)=0", "priority": "4"}]
    for p in ports:
        key = f"net.tcp.service[tcp,{{$NAS_ADDRESS}},{p}]"
        items.append(simple(f"TCP {p}", key, "3", delay))
        triggers.append({"description": f"NAS: TCP {p} not answering",
                         "expression": f"max({h}{key},#3)=0", "priority": "3"})
    sync_checks(auth, hostid, items, triggers)
    set_dependencies(auth, hostid, {f"NAS: TCP {p} not answering": "NAS: no ICMP reply" for p in ports})
    log(f"nas: {NAS_HOST} with ping and {len(ports)} tcp port(s)")


def dns_name(name):
    label = r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?"
    return (len(name) <= 253 and not re.fullmatch(r"[0-9.]+", name)
            and all(re.fullmatch(label, part) for part in name.split(".")))


def cert_config(conf):
    (host,) = need(conf, "CERT_HOST")
    address = conf.get("CERT_ADDRESS", "")
    try:
        ipaddress.IPv4Address(host)
    except ValueError:
        if not dns_name(host):
            die("CERT_HOST must be a DNS name or IPv4 address")
    if address:
        try:
            ipaddress.IPv4Address(address)
        except ValueError:
            die("CERT_ADDRESS must be an IPv4 address")
    ports = []
    for value in conf.get("CERT_PORTS", "636").split(","):
        value = value.strip()
        if not re.fullmatch(r"[0-9]{1,5}", value) or not 1 <= int(value) <= 65535 or int(value) in ports:
            die("CERT_PORTS must list distinct ports from 1 to 65535")
        ports.append(int(value))
    sites = [v.strip() for v in conf.get("CERT_SITES", "").split(",") if v.strip()]
    if len(set(sites)) != len(sites) or not all(dns_name(site) for site in sites):
        die("CERT_SITES must list distinct DNS names")
    if 443 in ports and host in sites:
        die("CERT_SITES must not repeat CERT_HOST when CERT_PORTS has 443")

    def days(key, default):
        value = conf.get(key, default)
        if not re.fullmatch(r"[0-9]+", value) or int(value) < 1:
            die(f"{key} must be a positive integer")
        return int(value)

    warn = days("CERT_WARN_DAYS", "60")
    crit = days("CERT_CRIT_DAYS", "14")
    if crit >= warn:
        die("CERT_CRIT_DAYS must be less than CERT_WARN_DAYS")
    delay = conf.get("CERT_INTERVAL", "1h")
    if seconds(delay, "CERT_INTERVAL") < 10:
        die("CERT_INTERVAL must be at least 10s for nodata over three intervals")
    return host, address, ports, sites, warn, crit, days("CA_WARN_DAYS", "180"), delay


def ca_expiry(path):
    try:
        with open(path, "rb") as f:
            if b"PRIVATE KEY" in f.read():
                die(f"CERT_CA_FILE {path} contains a private key")
        cert = ssl._ssl._test_decode_cert(path)
        return ssl.cert_time_to_seconds(cert["notAfter"])
    except (OSError, ValueError, KeyError) as exc:
        die(f"cannot read notAfter from CERT_CA_FILE {path}: {exc}")


def section_cert(auth, conf):
    host, address, ports, sites, warn, crit, ca_warn, delay = cert_config(conf)
    ca_end = ca_expiry(conf.get("CERT_CA_FILE", "/run/zabbix/ldap-ca.pem"))
    nodata = 3 * seconds(delay, "CERT_INTERVAL")
    priority = max("4", SEVERITY.get(conf.get("ALERT_MIN_SEVERITY", "average").lower(), "4"))
    macros = {"{$CERT_WARN_DAYS}": str(warn), "{$CERT_CRIT_DAYS}": str(crit),
              "{$CA_WARN_DAYS}": str(ca_warn), "{$CA_NOT_AFTER}": str(ca_end)}
    hostid = ensure_host(auth, CERT_HOST, macros,
                         "TLS certificates checked by the zabbix-agent container, managed by zabbix-alert.")
    ifid = ensure_agent_interface(auth, hostid, conf.get("DNS_AGENT", "agent"), conf.get("DNS_AGENT_PORT", "10050"))
    items, triggers, dependencies = [], [], {}
    h = f"/{CERT_HOST}/"
    targets = [(str(port), f"{host}:{port}", f"{host},{port}" + (f",{address}" if address else "")) for port in ports]
    targets += [(f"{site},443", f"{site}:443", f"{site},443") for site in sites]
    for port, endpoint, target in targets:
        master = f"web.certificate.get[{target}]"
        expiry = f"cert.not_after[{port}]"
        result = f"cert.result[{port}]"
        items.append(dict(simple(f"Certificate on {port}", master, "4", delay),
                          type="0", interfaceid=ifid, timeout=AGENT_ITEM_TIMEOUT))
        for key, label, kind, units, path in (
                (expiry, "expiry", "3", "unixtime", "$.x509.not_after.timestamp"),
                (result, "validation", "4", "", "$.result.value")):
            items.append(dict(simple(f"Certificate {label} on {port}", key, kind, "0", units),
                              type="18", master_key=master, preprocessing=[
                                  {"type": "12", "params": path, "error_handler": "0", "error_handler_params": ""}]))
        prefix = f"{CERT_HOST}: {endpoint}"
        missing = f"{prefix} has no data"
        expires = f"{prefix} expires in less than {{$CERT_WARN_DAYS}} days"
        critical = f"{prefix} expires in less than {{$CERT_CRIT_DAYS}} days"
        invalid = f"{prefix} not valid for the lab CA"
        triggers.extend([
            {"description": missing, "priority": priority, "expression": f"nodata({h}{expiry},{nodata}s)=1"},
            {"description": critical, "priority": priority,
             "expression": f"last({h}{expiry})-now()<{{$CERT_CRIT_DAYS}}*86400"},
            {"description": expires, "priority": priority,
             "expression": f"last({h}{expiry})-now()<{{$CERT_WARN_DAYS}}*86400"},
            {"description": invalid, "priority": priority, "expression": f'last({h}{result})<>"valid"'},
        ])
        dependencies.update({expires: critical, critical: missing, invalid: missing})
    triggers.append({
        "description": "Lab certificates: CA expires in less than {$CA_WARN_DAYS} days",
        "priority": priority,
        "expression": f"{{$CA_NOT_AFTER}}-now()<{{$CA_WARN_DAYS}}*86400 and last({h}cert.not_after[{ports[0]}])>0",
    })
    sync_checks(auth, hostid, items, triggers)
    set_dependencies(auth, hostid, dependencies)
    log(f"cert: {CERT_HOST} with {len(targets)} TLS endpoint(s)")


def template_id(auth, name):
    found = call("template.get", {"output": ["templateid"], "filter": {"host": name}}, auth)
    return found[0]["templateid"] if found else None


def section_self(auth, conf):
    host = call("host.get", {"output": ["hostid"], "selectParentTemplates": ["templateid"],
                             "filter": {"host": SELF_HOST}}, auth)
    if not host:
        die(f"host {SELF_HOST} not found")
    hostid = host[0]["hostid"]
    linked = {t["templateid"] for t in host[0]["parentTemplates"]}
    health = template_id(auth, SELF_TEMPLATE)
    if not health:
        die(f"template {SELF_TEMPLATE} not found")
    if health not in linked:
        state.write("host.massadd", {"hosts": [{"hostid": hostid}], "templates": [{"templateid": health}]}, auth)
        log(f"self: linked {SELF_TEMPLATE}")
    unlink = conf.get("SELF_UNLINK", SELF_UNLINK)
    agent = template_id(auth, unlink) if unlink else None
    if agent and agent in linked:
        state.write("host.massremove", {"hostids": [hostid], "templateids_clear": [agent]}, auth)
        log(f"self: unlinked and cleared {unlink}")
    log(f"self: {SELF_HOST} has {SELF_TEMPLATE}")


def syslog_host(conf):
    (host,) = need(conf, "SYSLOG_HOST")
    if not re.fullmatch(r"[0-9A-Za-z.:-]+", host):
        die("SYSLOG_HOST may only contain letters, digits, '.', ':' and '-'")
    low = host.lower()
    loopback = low in ("localhost", "::", "0.0.0.0") or low.startswith("localhost.")
    try:
        addr = ipaddress.ip_address(low)
        loopback = loopback or addr.is_loopback or addr.is_unspecified or (
            isinstance(addr, ipaddress.IPv6Address) and addr.ipv4_mapped is not None
            and addr.ipv4_mapped.is_loopback)
    except ValueError:
        pass
    if loopback:
        die(f"SYSLOG_HOST must be the NAS LAN address, not a loopback address ({host}): "
            f"the QNAP syslog server drops entries sent from 127.0.0.1")
    port = conf.get("SYSLOG_PORT", "514")
    if not port.isdigit() or not 1 <= int(port) <= 65535:
        die("SYSLOG_PORT must be 1-65535")
    return host, port


def remove_old_mail(auth):
    for a in call("action.get", {"output": ["actionid"], "filter": {"name": OLD_ACTION_NAME}}, auth):
        state.write("action.delete", [a["actionid"]], auth)
        log(f"syslog: disabled old action {OLD_ACTION_NAME}")
    for m in call("mediatype.get", {"output": ["mediatypeid"], "filter": {"name": OLD_MEDIA_NAME}}, auth):
        state.write("mediatype.delete", [m["mediatypeid"]], auth)
        log(f"syslog: disabled old media type {OLD_MEDIA_NAME}")


def section_syslog(auth, conf):
    host, port = syslog_host(conf)
    tz = conf.get("SYSLOG_TZ", "+00:00")
    if not re.fullmatch(r"[+-][0-9]{2}:[0-9]{2}", tz):
        die("SYSLOG_TZ must look like +08:00 (the NAS time zone; RFC 3164 has no offset)")
    severity = conf.get("ALERT_MIN_SEVERITY", "average").lower()
    if severity not in SEVERITY:
        die(f"ALERT_MIN_SEVERITY must be one of {', '.join(SEVERITY)}")
    remove_old_mail(auth)
    params = {
        "type": "1", "status": "0", "exec_path": SYSLOG_SCRIPT, "maxattempts": "3",
        "attempt_interval": "10s",
        "parameters": [{"sortorder": str(n), "value": v} for n, v in enumerate(
            (host, port, tz, "{ALERT.SUBJECT}", "{ALERT.MESSAGE}"))],
        "message_templates": [
            {"eventsource": "0", "recovery": r, "subject": subject, "message": SYSLOG_MESSAGE}
            for r, subject in (("0", "PROBLEM"), ("1", "RECOVERY"))],
    }
    found = call("mediatype.get", {"output": ["mediatypeid"], "filter": {"name": MEDIA_NAME}}, auth)
    if found:
        mtid = found[0]["mediatypeid"]
        state.write("mediatype.update", dict(params, mediatypeid=mtid), auth)
    else:
        mtid = state.write("mediatype.create", dict(params, name=MEDIA_NAME), auth)["mediatypeids"][0]
        log(f"syslog: media type created: {MEDIA_NAME}")
    admin = call("user.get", {"output": ["userid"], "selectMedias": "extend",
                              "filter": {"username": "Admin"}}, auth)[0]
    keep = [{k: m[k] for k in ("mediatypeid", "sendto", "active", "severity", "period")}
            for m in admin["medias"] if m["mediatypeid"] != mtid]
    state.write("user.update", {"userid": admin["userid"], "medias": keep + [{
        "mediatypeid": mtid, "sendto": "syslog", "active": "0", "severity": "63",
        "period": "1-7,00:00-24:00",
    }]}, auth)
    scope = [{"conditiontype": "26", "operator": "0", "value": tag["value"],
              "value2": tag["tag"], "formulaid": letter}
             for letter, tag in (("F", HOST_DOWN_TAG), ("G", DISK_FULL_TAG))]
    names = ["host down", "disk full"]
    for letter, name in (("A", DNS_HOST), ("E", CERT_HOST)):
        found = call("host.get", {"output": ["hostid"], "selectTags": ["tag", "value"],
                                  "filter": {"host": name}}, auth)
        if found and MANAGED in found[0]["tags"]:
            scope.append({"conditiontype": "1", "operator": "0", "value": found[0]["hostid"], "formulaid": letter})
            names.append(name)
        elif found:
            print(f"warning: syslog: {name} excluded, missing tag managed-by=zabbix-alert", file=sys.stderr)
    formula = " or ".join(c["formulaid"] for c in scope)
    action = {
        "eventsource": "0", "status": "0", "esc_period": "1h",
        "pause_symptoms": "1", "pause_suppressed": "1",
        "filter": {"evaltype": "3",
                   "formula": f"({formula}) and C and D",
                   "conditions": scope + [
                       {"conditiontype": "4", "operator": "5", "value": SEVERITY[severity], "formulaid": "C"},
                       {"conditiontype": "16", "operator": "11", "formulaid": "D"},
                   ]},
        "operations": [{"operationtype": "0", "esc_step_from": "1", "esc_step_to": "1",
                        "opmessage": {"default_msg": "1", "mediatypeid": mtid},
                        "opmessage_usr": [{"userid": admin["userid"]}]}],
        "recovery_operations": [{"operationtype": "11", "opmessage": {"default_msg": "1"}}],
    }
    found = call("action.get", {"output": ["actionid"], "filter": {"name": ACTION_NAME}}, auth)
    legacy = call("action.get", {"output": ["actionid"], "filter": {"name": LEGACY_ACTION_NAME}}, auth)
    if found and legacy:
        state.write("action.delete", [legacy[0]["actionid"]], auth)
    found = found or legacy
    if found:
        state.write("action.update", dict(action, name=ACTION_NAME, actionid=found[0]["actionid"]), auth)
    else:
        state.write("action.create", dict(action, name=ACTION_NAME), auth)
        log(f"syslog: action created: {ACTION_NAME}")
    log(f"syslog: {host}:{port} tcp, severity >= {severity}, "
        f"{', '.join(names)}")


def remove_login():
    path = os.path.join(SECRETS, "admin_password")
    try:
        with open(path) as f:
            password = f.read().strip()
    except FileNotFoundError:
        password = ""
    except IsADirectoryError:
        die(f"{path} is a directory, not a file (docker creates one when the file is missing at "
            f"container start); remove it and put the Admin password file there")
    if not password:
        die(f"{path} is missing or empty")
    for attempt in range(LOGIN_TRIES):
        if attempt:
            time.sleep(LOGIN_RETRY_DELAY)
        candidate = DEFAULT_ADMIN_PASSWORD if attempt % 2 else password
        try:
            return call("user.login", {"username": "Admin", "password": candidate})
        except ApiError:
            continue
    die("Admin login failed with admin_password and with the default password")


def previously_applied(auth):
    actions = call("action.get", {"output": ["actionid"], "filter": {"name": [ACTION_NAME, LEGACY_ACTION_NAME]},
                                  "selectFilter": "extend"}, auth)
    if any(c.get("value") in ("Lab uplink down", HOST_DOWN_TAG["value"]) for a in actions for c in a.get("filter", {}).get("conditions", [])):
        return True
    hosts = call("host.get", {"output": ["hostid"], "filter": {"host": [DNS_HOST, NAS_HOST, CERT_HOST]},
                              "selectTags": ["tag", "value"]}, auth)
    return any(MANAGED in h["tags"] for h in hosts)


def main():
    from zabbix_state import StateError

    try:
        run()
    except StateError as e:
        die(str(e))


def run():
    from zabbix_state import State, read, restore

    global state
    path = os.environ.get("ALERT_STATE", "/run/zabbix/state/alert.json")
    if sys.argv[1:] == ["remove"]:
        data = read(path)
        if data is None:
            log(f"No alert state at {path}, nothing to remove")
            return
        log(f"Zabbix API {wait_api()}")
        problems = restore(call, remove_login(), data, ("action", "user", "mediatype", "trigger", "item",
                                                        "usermacro", "host", "hostgroup"))
        if problems:
            die("\n".join(problems))
        os.unlink(path)
        log("alert remove done")
        return
    args = sys.argv[1:] or ["all"]
    wanted = SECTIONS if args == ["all"] else args
    for a in wanted:
        if a not in SECTIONS:
            die(f"usage: zabbix-alert.py [all | {' | '.join(SECTIONS)} ...]")
    conf = read_config()
    log(f"Zabbix API {wait_api()}")
    auth = admin_login()
    state = State(path, call, log, lambda: previously_applied(auth))
    check_takeover(auth, [h for n, h in (("dns", DNS_HOST), ("nas", NAS_HOST), ("cert", CERT_HOST))
                          if n in wanted and (n != "cert" or args != ["all"] or conf.get("CERT_HOST"))])
    handlers = {"dns": section_dns, "nas": section_nas, "cert": section_cert,
                "self": section_self, "syslog": section_syslog}
    skipped = []
    for name in wanted:
        try:
            handlers[name](auth, conf)
        except Skip as e:
            if args != ["all"]:
                die(f"{name}: {e}")
            log(f"skipped {name}: {e}")
            skipped.append(name)
    done = [n for n in wanted if n not in skipped]
    log(f"alert done: {', '.join(done) or 'nothing'}" + (f" (skipped {', '.join(skipped)})" if skipped else ""))


if __name__ == "__main__":
    try:
        main()
    except ApiError as e:
        die(str(e))
