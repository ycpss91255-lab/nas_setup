import base64
import ipaddress
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
import time
from pathlib import Path
from urllib.parse import parse_qs, quote_plus, urlsplit

api = "/netmgr/api.fcgi/api/"
nm = Path("nas/etc/config/nm_dhcpd.conf")
runtime = Path("nas/etc/dhcp/dhcpd_eth0.conf")
pid = Path("nas/var/lib/dhcpd/eth0.pid")
leases = Path("nas/var/state/dhcp/dhcpd_eth0.leases")
other = '[interface0]\nifname = eth1\ndhcp_status = disable\nreserved_ip = []\n'
fields = {
    "ipRange_s": "dhcp_ip_range_s", "ipRange_e": "dhcp_ip_range_e",
    "mask": "dhcp_mask", "gateway": "option_routers", "DNSsuffix": "domain_name",
    "leaseTime": "max_lease_time", "WINSserver": "netbios_name_servers",
    "TFTPserver": "next_server", "bootFile": "file_name",
}


def scan(data):
    password = Path("pw").read_bytes().strip()
    encoded = base64.b64encode(password)
    for value in (password, encoded):
        if value in data or quote_plus(value).encode() in data:
            Path("leak").touch()


def update(payload, fault):
    row = payload["dhcpd"]
    switch = payload["enable_dhcpd"]
    if switch:
        assert switch["dhcp_interface"] == "eth0" and not row
        status = {"DELETE": "disable", "POST": "enable"}[switch["action"]]
        if status == "enable":
            assert {"dhcp_" + name for name in fields} | {"dhcp_DNS"} <= set(switch)
            assert switch["dhcp_ipRange_s"] and switch["dhcp_ipRange_e"] and switch["dhcp_leaseTime"]
        text = nm.read_text()
        for old in ("enable", "disable"):
            text = text.replace(f"ifname = eth0\ndhcp_status = {old}", f"ifname = eth0\ndhcp_status = {status}")
        nm.write_text(text)
        if status == "disable":
            pid.unlink(missing_ok=True)
        else:
            pid.write_text("4321\n")
        return
    text = nm.read_text().partition("ifname = eth0\n")[2]
    values = dict(line.split(" = ", 1) for line in text.splitlines())
    status = values.pop("dhcp_status", "enable")
    hosts = json.loads(values.pop("reserved_ip", "[]"))
    if row:
        assert row["dhcp_interface"] == "eth0"
    if row.get("action") == "DELETE":
        nm.write_text(other)
        runtime.unlink(missing_ok=True)
        pid.unlink(missing_ok=True)
        leases.unlink(missing_ok=True)
        return
    if row:
        assert row["action"] == ("PUT" if text else "POST")
        status = "enable"
        values = {key: row["dhcp_" + name] for name, key in fields.items()}
        dns = row["dhcp_DNS"].split(",")
        values.update(DNS_primary=dns[0], DNS_secondary=dns[1] if len(dns) > 1 else "")
    else:
        assert text
        dns = [values["DNS_primary"]]
        if values["DNS_secondary"]:
            dns.append(values["DNS_secondary"])
    failed = False
    for entry in payload["reserved_ip"]:
        host = dict(Device_name=entry["device_name"], MAC_address=entry["reserved_mac"].lower(),
                    IP_address=entry["reserved_ip"], ifname="eth0")
        if entry["action"] == "DELETE":
            if host not in hosts:
                failed = True
                break
            hosts.remove(host)
        elif any(h["MAC_address"].lower() == host["MAC_address"] or h["IP_address"] == host["IP_address"] for h in hosts):
            failed = True
            break
        else:
            hosts.append(host)
    values["reserved_ip"] = json.dumps(hosts, separators=(",", ":"))
    start, end = values["dhcp_ip_range_s"], values["dhcp_ip_range_e"]
    mask = values["dhcp_mask"]
    network = ipaddress.IPv4Network(f"{start}/{mask}", strict=False)
    lease = values["max_lease_time"]
    lines = [f"subnet {network.network_address} netmask {mask}{{",
             f"range {start} {end};", f"option routers {values['option_routers']};",
             f"option domain-name-servers {', '.join(dns)};",
             f'option domain-name "{values["domain_name"]}";',
             f"default-lease-time {lease};", f"max-lease-time {lease};"]
    for host in hosts:
        address = host["IP_address"]
        lines.extend([f"host {address} {{", f'#dev_name "{host["Device_name"]}";',
                      f"hardware ethernet {host['MAC_address']};", f"fixed-address {address};", "}"])
    if fault == "nm":
        values["DNS_secondary"] = "192.0.2.99"
    nm.write_text(other + f"\n[interface7]\nifname = eth0\ndhcp_status = {status}\n" +
                  "".join(f"{k} = {v}\n" for k, v in values.items()))
    text = "\n".join(lines + ["}", ""])
    if fault == "host":
        text = text.replace("fixed-address 192.0.2.11;", "fixed-address 192.0.2.19;")
    runtime.write_text(text)
    if fault == "down" or status == "disable":
        pid.unlink(missing_ok=True)
    else:
        pid.write_text("4321\n")
    return failed


class NAS(BaseHTTPRequestHandler):
    def request_api(self):
        url = urlsplit(self.path)
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        with open("calls", "a") as log:
            print(url.path, file=log)
        for proc in Path("/proc").glob("[0-9]*/cmdline"):
            try:
                scan(proc.read_bytes())
                scan(proc.with_name("environ").read_bytes())
            except OSError:
                continue
        mode = Path("mode").read_text().strip()
        if url.path == "/cgi-bin/authLogin.cgi":
            form = parse_qs(body)
            assert self.command == "POST" and "security_code" not in form
            assert form["user"] == ["owner"]
            assert base64.b64decode(form["pwd"][0], validate=True) == Path("pw").read_bytes().strip()
            passed = int(mode not in ("deny", "need_2sv"))
            tags = dict(authPassed=passed, isAdmin=int(mode != "nonadmin"))
            if passed:
                tags["authSid"] = "session17"
            if mode in ("need_2sv", "need_2_step_verification"):
                tags[mode] = 1
            self.server.logged_in = mode not in ("deny", "nonadmin", "need_2sv", "need_2_step_verification")
            return "<QDocRoot>" + "".join(f"<{k}><![CDATA[{v}]]></{k}>" for k, v in tags.items()) + "</QDocRoot>"
        if url.path == "/cgi-bin/authLogout.cgi":
            self.server.logged_in = False
            return "<QDocRoot/>"
        query = parse_qs(url.query)
        assert self.server.logged_in and query["sid"] == ["session17"]
        if url.path == api + "dhcpd/combo":
            assert self.command == "POST" and self.headers.get_content_type() == "application/json"
            payload = json.loads(body)
            with open("writes", "a") as log:
                print(json.dumps(payload), file=log)
            mode, _, remaining = mode.partition(",")
            Path("mode").write_text(remaining)
            for entry in payload["reserved_ip"]:
                if (entry.get("action") not in ("POST", "DELETE") or entry.get("dhcp_interface") != "eth0"
                        or not {"device_name", "reserved_mac", "reserved_ip"} <= entry.keys()):
                    return '[{"err_code":"-2"}]'
            if mode == "reject":
                return '[{"err_code":"-2"}]'
            if "ifname = eth0" in nm.read_text():
                for file in Path(".").rglob("*"):
                    if file.is_file() and not file.is_symlink() and file != nm and file.read_bytes() == nm.read_bytes():
                        with open("backups", "a") as log:
                            print(oct(file.stat().st_mode & 0o777), file, file=log)
            failed = update(payload, mode)
            if mode == "clear-slow":
                time.sleep(3)
            if mode in ("clear", "clear-slow"):
                leases.write_text("")
            elif mode == "reissue":
                leases.write_text(leases.read_text().replace("ab:cd", "ab:ce"))
            elif pid.exists():
                leases.touch(exist_ok=True)
            self.server.result = [{"err_code": 0}, {"err_code": 17 if failed or mode == "error" else 0}]
            return '{"issue_no":17}'
        assert url.path == api + "asd" and self.command == "GET" and query["issue_no"] == ["17"]
        return json.dumps(self.server.result)

    def do_GET(self):
        try:
            reply = self.request_api()
        except Exception:
            Path("bad-request").touch()
            self.send_error(400)
            return
        self.send_response(200)
        self.end_headers()
        self.wfile.write(reply.encode())

    do_POST = do_GET
    do_DELETE = do_GET
    do_PUT = do_GET

    def log_message(self, *args):
        pass


nm.write_text(other)
server = HTTPServer(("127.0.0.1", 0), NAS)
server.logged_in = False
Path("port").write_text(str(server.server_port))
server.serve_forever()
