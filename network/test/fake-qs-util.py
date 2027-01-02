import json, os, re, shlex, shutil, sys
a = shlex.split(" ".join(f"'{arg}'" for arg in sys.argv[1:]))
act = a[a.index("-A") + 1]
T = os.environ["T"]
net = os.environ.get("FAKE_NET", "192.0.2")
p = T + "/nas/nm_dhcpd.conf"
lines = open(p).read().split("\n")


def section():
    sec, kv = None, {}
    for l in lines:
        if l.startswith("["):
            sec = l
        elif sec == "[interface0]" and "=" in l:
            k, v = l.split("=", 1)
            kv[k.strip()] = v.strip()
    return kv


kv = section()
lo = int(kv.get("dhcp_ip_range_s", net + ".150").rsplit(".", 1)[1])
hi = int(kv.get("dhcp_ip_range_e", net + ".249").rsplit(".", 1)[1])
ops = []
if act in ("add_reserved_ip", "del_reserved_ip"):
    n = a[a.index("--device_name") + 1]
    ip = a[a.index("--reserved_ip") + 1]
    mac = a[a.index("--reserved_mac") + 1]
    if act == "add_reserved_ip" and not lo <= int(ip.rsplit(".", 1)[1]) <= hi:
        sys.exit(0)
    ops = [("POST" if act == "add_reserved_ip" else "DELETE", {"Device_name": n, "IP_address": ip, "MAC_address": mac, "ifname": "eth0"})]
elif act == "edit":
    lease = a[a.index("--max_lease_time") + 1]
    for key in ("dhcp_ip_range_s", "dhcp_ip_range_e", "dhcp_mask", "next_server", "file_name",
                "domain_name", "netbios_name_servers", "option_routers"):
        assert a[a.index("--" + key) + 1] == kv.get(key, "")
    dns = ",".join(filter(None, (kv.get("DNS_primary"), kv.get("DNS_secondary"))))
    assert a[a.index("--domain_name_servers") + 1] == dns
    lines[lines.index("max_lease_time = " + kv["max_lease_time"])] = "max_lease_time = " + lease
elif act == "set_reserved_ips":
    f = a[a.index("--file_path") + 1]
    if not re.match(r"\d+_dhcp_set_reserved_ips_temp\.json\Z", os.path.basename(f)) or os.path.islink(f):
        sys.exit(0)
    shutil.copy(f, T + "/log/setfile")
    body = json.load(open(f))
    for verb, items in body.items():
        for x in items:
            ops.append((verb, x))
else:
    sys.exit(2)
for i, l in enumerate(lines):
    if l.startswith("reserved_ip") and lines[i + 1:i + 2] and "eth0" in "".join(lines[i:i + 2]):
        v = l.split("=", 1)[1].strip()
        r = json.loads(v) if v else []
        for verb, x in ops:
            e = {"Device_name": x["Device_name"], "IP_address": x["IP_address"], "MAC_address": x["MAC_address"], "ifname": x.get("ifname", "eth0")}
            if verb == "POST":
                r.append(e)
            elif verb == "DELETE":
                r = [y for y in r if not (y["Device_name"] == e["Device_name"] and y["MAC_address"] == e["MAC_address"] and y["IP_address"] == e["IP_address"])]
        if os.path.exists(T + "/qs-clobber") and r:
            r = r[1:]
        lines[i] = "reserved_ip = " + json.dumps(r, separators=(",", ":"))
        out = ["subnet %s.0 netmask 255.255.255.0{" % net, 'interface "eth0";', "range %s.%d %s.%d;" % (net, lo, net, hi)]
        if act == "edit":
            out.append(f"option domain-name-servers {dns};")
            out += [f"default-lease-time {lease};", f"max-lease-time {lease};"]
        for x in r:
            out += ["host %s {" % x["IP_address"], '#dev_name "%s";' % x["Device_name"], "hardware ethernet %s;" % x["MAC_address"], "fixed-address %s;" % x["IP_address"], "}"]
        out.append("}")
open(p, "w").write("\n".join(lines))
open(T + "/nas/dhcpd_eth0.conf", "w").write("\n".join(out) + "\n")
mode = int(open(T + "/qs-mode").read().strip(), 8) if os.path.exists(T + "/qs-mode") else 0o640
os.chmod(p, mode)
os.chmod(T + "/nas/dhcpd_eth0.conf", mode)
pp = T + "/nas/eth0.pid"
pid = int(open(pp).read()) if os.path.exists(pp) else 100
open(pp, "w").write("%d\n" % (pid + 1))
if os.path.exists(T + "/qs-term"):
    import signal
    os.kill(os.getppid(), signal.SIGTERM)
