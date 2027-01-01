import base64
import configparser
import re
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit


def request(method, url, body):
    path = urlsplit(url)
    action = path.path.split("/")[-1]
    with open("calls", "a") as log:
        print(action, file=log)
    mode = Path("mode").read_text().strip()
    for proc in Path("/proc").glob("[0-9]*/cmdline"):
        try:
            args = proc.read_bytes() + proc.with_name("environ").read_bytes()
        except OSError:
            continue
        if any(secret in args for secret in (b"pw+xyz", b"sidSecret", base64.b64encode(b"pw+xyz"), b"dhcp_leaseTime", b"pwd=")):
            Path("leak").touch()
    if action == "authLogin.cgi":
        form = parse_qs(body)
        assert "security_code" not in form
        if mode in ("need_2sv", "need_2_step_verification"):
            return f"<r><authPassed>0</authPassed><{mode}>1</{mode}></r>"
        if mode == "deny" or form["user"] != ["owner"] or base64.b64decode(form["pwd"][0]) != b"pw+xyz":
            return "<r><authPassed>0</authPassed></r>"
        return "<r><authPassed>1</authPassed><authSid><![CDATA[sidSecret]]></authSid><isAdmin>1</isAdmin></r>"
    if action == "authLogout.cgi":
        assert parse_qs(body)["sid"] == ["sidSecret"]
        Path("logout").touch()
        return "OK"
    assert parse_qs(path.query)["sid"] == ["sidSecret"]
    if action == "combo":
        assert method == "POST"
        Path("put").write_text(body)
        payload = json.loads(body)
        with open("writes", "a") as output:
            print(body, file=output)
        if payload["interface_setting"]:
            row = payload["interface_setting"]
            assert row["dhcp_interface"] == row["interface"] == "eth0"
            config = configparser.ConfigParser()
            config.read("nm.conf")
            fields = dict(gw="default_gateway", mask="subnet_mask", dns1="domain_name_server4_1",
                          dns2="domain_name_server4_2", dns_type="domain_name_server4_type")
            for key in ("gw", "mask", "dns1", "dns2", "dns_type", "ip", "ip4_type", "mtu", "speed"):
                config["interface0"][fields.get(key, key)] = str(row[key])
            if row["speed"] == "auto":
                config["interface0"]["speed"] = "0"
            if mode == "drift":
                config["interface0"]["extra"] = "lost"
            with open("nm.conf", "w") as out:
                config.write(out)
            Path("gateway").write_text(row["gw"])
        lease = str(payload["dhcpd"]["dhcp_leaseTime"])
        router = payload["dhcpd"]["dhcp_gateway"]
        for name in ("nm_dhcpd.conf", "dhcpd_eth0.conf"):
            file = Path(name)
            data = file.read_text().replace("86400", lease)
            if name == "dhcpd_eth0.conf" and data == "broken":
                data = f"option routers {router};\ndefault-lease-time {lease};\nmax-lease-time {lease};\nhost node {{ }}\n"
            data = re.sub(r"((?:default|max)-lease-time )\d+", lambda m: m[1]+lease, data)
            for ip in ("192.0.2.1", "192.0.2.4"):
                for prefix in ("option_routers = ", "routers "):
                    data = data.replace(prefix + ip, prefix + router)
            if mode == "key":
                data = data.replace("keep", "lost")
            if mode == "reservation":
                data = data.replace("other", "lost")
            if mode == "host":
                data = data.replace("host node", "group node")
            if mode == "router":
                data = data.replace("routers 192.0.2.1;", "routers 192.0.2.4;")
            if mode == "lease":
                data = data.replace("default-lease-time " + lease, "default-lease-time 42")
            file.write_text(data)
        if mode == "down":
            Path("down").touch()
        return '{"issue_no":17}'
    assert action == "asd" and method == "GET" and parse_qs(path.query)["issue_no"] == ["17"]
    if mode == "error":
        return '[{"err_code":1}]'
    return '0' if Path("calls").read_text().count("asd") == 1 else '[{"err_code":0}]'


class NAS(BaseHTTPRequestHandler):
    def do_GET(self):
        if "combo" in self.path:
            assert self.headers["Content-Type"] == "application/json"
        data = request(self.command, self.path, self.rfile.read(int(self.headers.get("Content-Length", 0))).decode())
        broken = "/asd?" in self.path and Path("mode").read_text().strip() == "asd403"
        self.send_response(403 if broken else 200)
        self.end_headers()
        self.wfile.write(data.encode())

    do_POST = do_GET

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    server = HTTPServer(("127.0.0.1", 0), NAS)
    Path("port").write_text(str(server.server_port))
    server.serve_forever()
