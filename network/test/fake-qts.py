import json
import os
import re
import sys

T = os.environ["T"]
LOG = os.path.join(T, "log", "qts")
CONF = os.path.join(T, "nas", "nm_dhcpd.conf")
DHCPD = os.path.join(T, "nas", "dhcpd_eth0.conf")


def log(line):
    with open(LOG, "a") as f:
        f.write(line + "\n")


def read_sections(path):
    sections, order, cur = {}, [], None
    for raw in open(path).read().splitlines():
        m = re.match(r"^\[(.+)\]$", raw)
        if m:
            cur = m.group(1)
            sections[cur] = []
            order.append(cur)
        elif cur is not None and raw.strip():
            k, _, v = raw.partition("=")
            sections[cur].append([k.strip(), v.strip()])
    return sections, order


def write_sections(path, sections, order):
    out = []
    for s in order:
        out.append("[%s]" % s)
        for k, v in sections[s]:
            out.append(("%s = %s" % (k, v)).rstrip())
        out.append("")
    open(path, "w").write("\n".join(out) + "\n")


def regen(sections):
    lines = ["subnet 192.0.2.0 netmask 255.255.255.0{", 'interface "eth0";', "range 192.0.2.150 192.0.2.249;"]
    for s in sections.values():
        kv = dict(s)
        if kv.get("ifname") != "eth0":
            continue
        res = json.loads(kv.get("reserved_ip") or "[]")
        for r in res:
            lines += ["host %s {" % r["IP_address"], '#dev_name "%s";' % r["Device_name"],
                      "hardware ethernet %s;" % r["MAC_address"], "fixed-address %s;" % r["IP_address"], "}"]
    lines.append("}")
    open(DHCPD, "w").write("\n".join(lines) + "\n")


def combo(body):
    data = json.loads(body)
    for k in ("interface_setting", "vswitch_dhcpd", "dhcpd", "enable_dhcpd", "clear_client"):
        if data.get(k):
            log("combo-unexpected %s" % k)
    sections, order = read_sections(CONF)
    for item in data.get("reserved_ip", []):
        log("combo %s %s %s %s %s" % (item["action"], item["dhcp_interface"], item["device_name"],
                                      item["reserved_mac"], item["reserved_ip"]))
        for s in order:
            kv = dict(sections[s])
            if kv.get("ifname") != item["dhcp_interface"]:
                continue
            res = json.loads(kv.get("reserved_ip") or "[]")
            if os.environ.get("FAKE_QTS_IGNORE") != "1":
                if item["action"] == "POST":
                    res.append({"Device_name": item["device_name"], "IP_address": item["reserved_ip"],
                                "MAC_address": item["reserved_mac"], "ifname": item["dhcp_interface"]})
                elif item["action"] == "DELETE":
                    res = [r for r in res if r["MAC_address"] != item["reserved_mac"]]
            for pair in sections[s]:
                if pair[0] == "reserved_ip":
                    pair[1] = json.dumps(res, separators=(",", ":")) if res else ""
                if pair[0] == "max_lease_time" and os.environ.get("FAKE_QTS_MISBEHAVE") == "1":
                    pair[1] = "60"
    write_sections(CONF, sections, order)
    regen(sections)
    print("4242")


def asd():
    pend = int(os.environ.get("FAKE_QTS_ASD_PENDING", "0"))
    cnt_file = os.path.join(T, "log", "asd-count")
    n = int(open(cnt_file).read()) if os.path.exists(cnt_file) else 0
    open(cnt_file, "w").write(str(n + 1))
    if n < pend:
        print("0")
        return
    print(os.environ.get("FAKE_QTS_ASD", '[{"err_code": "0", "data": ""}]'))


def main():
    args = sys.argv[1:]
    url, data, method, headers = "", "", "GET", []
    i = 0
    while i < len(args):
        a = args[i]
        if a in ("--data", "--data-binary", "-d"):
            data = args[i + 1]
            method = "POST" if method == "GET" else method
            i += 2
            continue
        if a == "-X":
            method = args[i + 1]
            i += 2
            continue
        if a in ("-K", "--config"):
            cfg = sys.stdin.read() if args[i + 1] == "-" else open(args[i + 1]).read()
            for line in cfg.splitlines():
                m = re.match(r'^\s*([a-z-]+)\s*=\s*"(.*)"\s*$', line)
                if not m:
                    continue
                if m.group(1) == "url":
                    url = m.group(2)
                elif m.group(1) == "header":
                    headers.append(m.group(2).lower())
                elif m.group(1) in ("data-binary", "data"):
                    data = json.loads(m.group(0).split("=", 1)[1])
                    method = "POST" if method == "GET" else method
            i += 2
            continue
        if a == "-H":
            headers.append(args[i + 1].lower())
            i += 2
            continue
        if a in ("--max-time", "-o", "-w", "--cacert", "--pinnedpubkey"):
            i += 2
            continue
        if a.startswith("http"):
            url = a
        i += 1
    assert url.startswith("https://127.0.0.1:443/")
    assert not data.startswith("@")
    assert not any(value in os.environ.values() for value in ("secret", "sid0001", "c2VjcmV0"))
    path = url[len("https://127.0.0.1:443"):]
    if path.startswith("/cgi-bin/authLogin.cgi"):
        pw_ok = os.environ.get("FAKE_QTS_PW", "secret")
        m = re.search(r"pwd=([^&]*)", data)
        import base64
        import urllib.parse
        got = base64.b64decode(urllib.parse.unquote(m.group(1))).decode() if m else ""
        u = re.search(r"user=([^&]*)", data)
        log("login user=%s %s" % (u.group(1) if u else "", "ok" if got == pw_ok else "bad"))
        assert "security_code" not in data
        tag = os.environ.get("FAKE_QTS_2SV")
        if got == pw_ok and tag:
            print(f"<QDocRoot><authPassed><![CDATA[0]]></authPassed><{tag}><![CDATA[1]]></{tag}></QDocRoot>")
            return
        if got == pw_ok:
            print("<QDocRoot><authPassed><![CDATA[1]]></authPassed><authSid><![CDATA[sid0001]]></authSid>"
                  "<isAdmin><![CDATA[1]]></isAdmin></QDocRoot>")
        else:
            print("<QDocRoot><authPassed><![CDATA[0]]></authPassed></QDocRoot>")
        return
    if path.startswith("/cgi-bin/authLogout.cgi"):
        log("logout")
        return
    if path.startswith("/netmgr/api.fcgi/api/dhcpd/combo"):
        if "sid=sid0001" not in path:
            print("auth error")
            return
        if "content-type: application/json" not in headers:
            log("combo-bad-content-type")
            print("<h1>Bad Request (400)</h1>")
            return
        if os.environ.get("FAKE_QTS_COMBO"):
            log("combo-error")
            print(os.environ["FAKE_QTS_COMBO"])
            return
        combo(data)
        if os.environ.get("FAKE_QTS_COMBO_LOST"):
            print("ssh: connection lost", file=sys.stderr)
            sys.exit(255)
        return
    if path.startswith("/netmgr/api.fcgi/api/asd"):
        assert method == "GET" and path.endswith("?sid=sid0001&issue_no=4242")
        log("asd")
        lost = os.path.join(T, "asd-lost")
        if os.path.exists(lost):
            os.remove(lost)
            print('[{"err_code": "1"')
            print("ssh: connection lost", file=sys.stderr)
            sys.exit(255)
        asd()
        return
    log("unknown")
    sys.exit(22)


main()
