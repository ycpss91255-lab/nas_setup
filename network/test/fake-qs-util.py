import json, os, re, sys
a = sys.argv[1:]
act = a[a.index("-A") + 1]
n = a[a.index("--device_name") + 1]
ip = a[a.index("--reserved_ip") + 1]
mac = a[a.index("--reserved_mac") + 1]
T = os.environ["T"]
net = os.environ.get("FAKE_NET", "192.0.2")
p = T + "/nas/nm_dhcpd.conf"
lines = open(p).read().split("\n")
sec = None
for i, l in enumerate(lines):
    if l.startswith("["):
        sec = l
    if sec == "[interface0]" and l.startswith("reserved_ip"):
        v = l.split("=", 1)[1].strip()
        r = json.loads(v) if v else []
        if act == "add_reserved_ip":
            r.append({"Device_name": n, "IP_address": ip, "MAC_address": mac, "ifname": "eth0"})
        else:
            r = [x for x in r if not (x["Device_name"] == n and x["MAC_address"] == mac and x["IP_address"] == ip)]
        lines[i] = "reserved_ip = " + json.dumps(r, separators=(",", ":"))
        out = ["subnet %s.0 netmask 255.255.255.0{" % net, 'interface "eth0";', "range %s.150 %s.249;" % (net, net)]
        for x in r:
            out += ["host %s {" % x["IP_address"], '#dev_name "%s";' % x["Device_name"], "hardware ethernet %s;" % x["MAC_address"], "fixed-address %s;" % x["IP_address"], "}"]
        out.append("}")
open(p, "w").write("\n".join(lines))
open(T + "/nas/dhcpd_eth0.conf", "w").write("\n".join(out) + "\n")
os.chmod(p, 0o666)
os.chmod(T + "/nas/dhcpd_eth0.conf", 0o666)
pp = T + "/nas/eth0.pid"
pid = int(open(pp).read()) if os.path.exists(pp) else 100
open(pp, "w").write("%d\n" % (pid + 1))
