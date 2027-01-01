#!/usr/bin/env bats

setup_file() {
    export FTMP="$(mktemp -d)"
    for name in localhost wrong.example.invalid other; do
        openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$name" \
            -addext "subjectAltName=DNS:$name" -keyout "$FTMP/$name.key" \
            -out "$FTMP/$name.pem" 2>/dev/null
    done
    (
        cd "$FTMP"
        openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=plain-ca \
            -addext 'basicConstraints=critical,CA:TRUE' -keyout plain-ca.key -out plain-ca.pem
        openssl req -new -newkey rsa:2048 -nodes -subj /CN=localhost -keyout signed.key -out signed.csr
        printf 'subjectAltName=DNS:localhost\n' > signed.ext
        openssl x509 -req -in signed.csr -CA plain-ca.pem -CAkey plain-ca.key -CAcreateserial \
            -days 1 -extfile signed.ext -out signed.pem
    ) 2>/dev/null
}

teardown_file() {
    rm -rf "$FTMP"
}

check_provision() {
    python3 - "$1" "$FTMP" <<'PY'
import importlib.util
import os
import re
import socket
import socketserver
import ssl
import sys
import threading
from unittest.mock import patch

scenario, directory = sys.argv[1:]
name = "wrong.example.invalid" if scenario == "mismatch" else "localhost"
ca = {"untrusted": "other", "plain-ca": "plain-ca", "leaf-ca": "signed"}.get(scenario, name)
if scenario in ("plain-ca", "leaf-ca"):
    name = "signed"
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(f"{directory}/{name}.pem", f"{directory}/{name}.key")


class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        try:
            with context.wrap_socket(self.request, server_side=True):
                pass
        except ssl.SSLError:
            pass


server = socketserver.TCPServer(("localhost", 0), Handler, bind_and_activate=False)
server.server_bind()


def start():
    server.server_activate()
    threading.Thread(target=server.serve_forever, args=(0.01,), daemon=True).start()


if scenario == "hang":
    server.server_activate()
elif scenario not in ("down", "recover", "unset", "empty"):
    start()

os.environ.update(LDAP_HOST="localhost", LDAP_PORT=str(server.server_address[1]),
                  LDAP_CA_FILE=f"{directory}/{ca}.pem", PROVISION_INTERVAL="3600",
                  PROVISION_RETRY="7")
if scenario == "down":
    del os.environ["PROVISION_RETRY"]
if scenario == "unset":
    del os.environ["LDAP_HOST"]
if scenario == "empty":
    os.environ["LDAP_HOST"] = ""

spec = importlib.util.spec_from_file_location("provision", "/repo/monitor/zabbix/zabbix-provision.py")
app = importlib.util.module_from_spec(spec)
spec.loader.exec_module(app)
users = [{"userid": uid, "username": "test-" + uid, "userdirectoryid": "1",
          "role": {}, "usrgrps": []} for uid in ("11", "12")]
calls = []
logs = []
rounds = []
startup_logs = []


def fake_call(method, params, token):
    if not rounds and not startup_logs:
        startup_logs.append(logs.copy())
    if method == "user.get":
        return users
    assert method == "user.provision", method
    calls.append(params)
    if scenario == "user-error" and len(calls) == 1:
        raise app.ApiError("test failure")
    if scenario == "drop" and len(calls) == 1:
        server.shutdown()
        server.server_close()
    return {"userids": params}


def sleep(seconds):
    rounds.append((calls.copy(), seconds))
    calls.clear()
    if len(rounds) == 1:
        if scenario == "recover":
            start()
            return
        if scenario in ("unset", "empty"):
            return
    raise SystemExit(0)


default_context = ssl.create_default_context


def strict_context(*args, **kwargs):
    strict = default_context(*args, **kwargs)
    strict.verify_flags |= ssl.VERIFY_X509_STRICT | ssl.VERIFY_X509_PARTIAL_CHAIN
    return strict


if scenario in ("plain-ca", "leaf-ca"):
    ssl.create_default_context = strict_context
connect = socket.create_connection


def short_connect(address, timeout=None):
    assert timeout == 10, timeout
    return connect(address, timeout=0.3)


if scenario == "hang":
    socket.create_connection = short_connect
app.call = fake_call
app.read_token = lambda: "test-token"
app.log = logs.append
with patch("time.sleep", sleep):
    try:
        app.main()
    except SystemExit as exc:
        assert exc.code == 0

success = ([["11"], ["12"]], 3600)
skipped = [line for line in logs if re.search(r"LDAP not reachable, provisioning skipped: \S", line)]
if scenario in ("unset", "empty"):
    assert rounds == [success, success], (rounds, logs)
    warnings = [line for line in logs if "warning" in line.lower() and "LDAP_HOST" in line]
    assert len(warnings) == 1 and warnings[0] in startup_logs[0], logs
    assert not skipped, logs
elif scenario in ("healthy", "plain-ca", "user-error"):
    assert rounds == [success], (rounds, logs)
    failed = [line for line in logs if line.startswith("provision failed: test-11")]
    assert len(failed) == (scenario == "user-error"), logs
    assert not skipped, logs
else:
    expected = [([["11"]] if scenario == "drop" else [], 60 if scenario == "down" else 7)]
    if scenario == "recover":
        expected.append(success)
    assert rounds == expected, (rounds, logs)
    assert len(skipped) == 1, logs
PY
}

@test "LDAP 正常時同步所有 LDAP 使用者" {
    check_provision healthy
}

@test "CA 沒有 key usage 欄位時和 Zabbix 一樣接受，照常同步" {
    check_provision plain-ca
}

@test "CA 檔誤放成伺服器憑證時和 Zabbix 一樣拒絕，不呼叫 user.provision" {
    check_provision leaf-ca
}

@test "一位使用者同步失敗時記錄原因，繼續同步下一位" {
    check_provision user-error
}

@test "LDAP 連不上時不呼叫 user.provision，預設 60 秒後重試" {
    check_provision down
}

@test "LDAP 接受連線但不回應交握時逾時跳過" {
    check_provision hang
}

@test "LDAP 憑證不受信任時不呼叫 user.provision" {
    check_provision untrusted
}

@test "LDAP 憑證主機名不符時不呼叫 user.provision" {
    check_provision mismatch
}

@test "第一位使用者同步後 LDAP 斷線，第二位就停止同步" {
    check_provision drop
}

@test "LDAP 恢復後依 PROVISION_RETRY 重試，成功後才等 PROVISION_INTERVAL" {
    check_provision recover
}

@test "未設定 LDAP_HOST 時照舊同步，啟動警告只記一次" {
    check_provision unset
}

@test "LDAP_HOST 留空時照舊同步，啟動警告只記一次" {
    check_provision empty
}
