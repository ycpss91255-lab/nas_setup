#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"; export S
    export PATH="$S/bin:$PATH"
    mkdir "$S/bin"
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=nas -keyout "$S/key" -out "$S/crt" 2>/dev/null
    cat > "$S/server.py" <<'P'
import base64, http.server, os, ssl, urllib.parse
S = os.environ["S"]
class H(http.server.BaseHTTPRequestHandler):
    def reply(self, body):
        self.send_response(200); self.end_headers(); self.wfile.write(body.encode())
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"])).decode()
        form = urllib.parse.parse_qs(body, keep_blank_values=True)
        with open(S + "/form", "w") as f:
            f.write("%s|%s|%s" % (form["user"][0], form["pwd"][0], form["remme"][0]))
        try:
            ok = base64.b64decode(form["pwd"][0], validate=True).decode() == os.environ["PASSWORD"]
        except Exception:
            ok = False
        self.reply("<authPassed><![CDATA[%d]]></authPassed><authSid><![CDATA[sid1]]></authSid>" % ok)
    def do_GET(self):
        self.reply('{"datas":[]}')
    def log_message(self, *a): pass
srv = http.server.HTTPServer(("127.0.0.1", 443), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain(S + "/crt", S + "/key")
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
open(S + "/ready", "w").close()
srv.serve_forever()
P
    printf '#!/bin/bash\nprintf "%%s\\n" "$@" >> "$S/curl-args"\nexec /usr/bin/curl "$@"\n' > "$S/bin/curl"
    chmod +x "$S/bin/curl"
}

teardown() { kill "$SRV" 2>/dev/null || true; rm -rf "$S"; }

init_home() {
    export PASSWORD="$1"
    python3 "$S/server.py" >/dev/null 2>&1 3>&- & SRV=$!
    for _ in $(seq 50); do [ -e "$S/ready" ] && break; sleep 0.1; done
    printf '%s\n' "$PASSWORD" > "$S/in"
    run script -qec 'bash /repo/ldap/init-nas-home.sh --nas 127.0.0.1 --user alice' /dev/null < <(sleep 1; cat "$S/in"; sleep 5)
    echo "$output"; cat "$S/form"
}

@test "密碼的 base64 含「+」時,NAS 收到的內容要一字不差" {
    init_home 'abc>>>'
    [ "$status" -eq 0 ]
    [ "$(cat "$S/form")" = "alice|YWJjPj4+|0" ]
}

@test "一般密碼照常,而且密碼不出現在程序參數" {
    init_home 'plain-Passw0rd'
    [ "$status" -eq 0 ]
    if grep -qF -e 'plain-Passw0rd' -e "$(printf %s 'plain-Passw0rd' | base64)" "$S/curl-args"; then false; fi
}
