import json
import os
import socket
import ssl
import sys
import time
import urllib.error
import urllib.request

URL = os.environ.get("ZBX_URL", "http://web:8080/api_jsonrpc.php")
TOKEN_FILE = os.environ.get("TOKEN_FILE", "/run/zabbix/provision/token")
INTERVAL = int(os.environ.get("PROVISION_INTERVAL", "3600"))
RETRY = int(os.environ.get("PROVISION_RETRY", "60"))
LDAP_HOST = os.environ.get("LDAP_HOST", "")
LDAP_PORT = os.environ.get("LDAP_PORT", "636")
LDAP_CA_FILE = os.environ.get("LDAP_CA_FILE", "/run/zabbix/ldap-ca.pem")


class ApiError(Exception):
    pass


def log(msg):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), msg, flush=True)


def call(method, params, token):
    headers = {"Content-Type": "application/json-rpc", "Authorization": "Bearer " + token}
    body = json.dumps({"jsonrpc": "2.0", "method": method, "params": params, "id": 1}).encode()
    req = urllib.request.Request(URL, body, headers)
    with urllib.request.urlopen(req, timeout=60) as resp:
        data = json.load(resp)
    if "error" in data:
        err = data["error"]
        raise ApiError(f"{err.get('message')} {err.get('data')}")
    return data["result"]


def read_token():
    try:
        with open(TOKEN_FILE) as f:
            return f.read().strip()
    except (FileNotFoundError, IsADirectoryError):
        return ""


def check_ldap():
    context = ssl.create_default_context(cafile=LDAP_CA_FILE)
    context.verify_flags &= ~(ssl.VERIFY_X509_STRICT | ssl.VERIFY_X509_PARTIAL_CHAIN)
    with socket.create_connection((LDAP_HOST, LDAP_PORT), timeout=10) as sock:
        with context.wrap_socket(sock, server_hostname=LDAP_HOST):
            pass


def provision_all(token):
    users = call("user.get", {"output": ["userid", "username", "userdirectoryid"]}, token)
    ldap_users = [u for u in users if u["userdirectoryid"] != "0"]
    ok = 0
    for u in ldap_users:
        if LDAP_HOST:
            try:
                check_ldap()
            except (OSError, ValueError) as e:
                log(f"LDAP not reachable, provisioning skipped: {e}")
                return RETRY
        try:
            call("user.provision", [u["userid"]], token)
            ok += 1
        except ApiError as e:
            log(f"provision failed: {u['username']}: {e}")
    after = call("user.get", {"output": ["userid", "username", "userdirectoryid"],
                              "selectUsrgrps": ["name"], "selectRole": ["name"]}, token)
    summary = ", ".join(
        f"{u['username']}={u['role'].get('name', '-') if u['role'] else '-'}"
        f"[{'|'.join(g['name'] for g in u['usrgrps'])}]"
        for u in after if u["userdirectoryid"] != "0")
    log(f"provisioned {ok}/{len(ldap_users)} LDAP users: {summary}")
    return INTERVAL


def main():
    if sys.argv[1:] == ["remove"]:
        log("Provision has a read-only mount and its role only allows user.get and user.provision. "
            "setup remove resynchronizes LDAP roles and groups using the restored directory mappings.")
        return
    log(f"start: every {INTERVAL}s, token file {TOKEN_FILE}")
    if not LDAP_HOST:
        log("warning: LDAP_HOST is not set, provisioning without LDAP reachability checks")
    while True:
        token = read_token()
        if not token:
            log("token file missing or empty, waiting for zabbix-setup")
            time.sleep(RETRY)
            continue
        try:
            delay = provision_all(token)
        except (ApiError, urllib.error.URLError, ConnectionError, TimeoutError, ValueError) as e:
            log(f"error: {e}")
            delay = RETRY
        time.sleep(delay)


if __name__ == "__main__":
    main()
