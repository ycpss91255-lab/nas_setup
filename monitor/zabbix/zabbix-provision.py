import json
import os
import sys
import time
import urllib.error
import urllib.request

URL = os.environ.get("ZBX_URL", "http://web:8080/api_jsonrpc.php")
TOKEN_FILE = os.environ.get("TOKEN_FILE", "/run/zabbix/provision/token")
INTERVAL = int(os.environ.get("PROVISION_INTERVAL", "3600"))
RETRY = 60
DIRECTORY_NAME = "LDAP"
LOGIN_TRIES = int(os.environ.get("LOGIN_TRIES", "10"))
DEFAULT_ADMIN_PASSWORD = "zabbix"
LOGIN_RETRY_DELAY = int(os.environ.get("LOGIN_RETRY_DELAY", "35"))


class ApiError(Exception):
    pass


def die(msg):
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(1)


def log(msg):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), msg, flush=True)


def call(method, params, token=None):
    headers = {"Content-Type": "application/json-rpc"}
    if token:
        headers["Authorization"] = "Bearer " + token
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


def provision_all(token):
    users = call("user.get", {"output": ["userid", "username", "userdirectoryid"]}, token)
    ldap_users = [u for u in users if u["userdirectoryid"] != "0"]
    ok = 0
    for u in ldap_users:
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
    return ok == len(ldap_users)


def wait_api():
    for _ in range(120):
        try:
            return call("apiinfo.version", {})
        except (urllib.error.URLError, ConnectionError, TimeoutError, ApiError, ValueError):
            time.sleep(5)
    die(f"{URL} not reachable")


def admin_login():
    directory = os.environ.get("SECRETS_DIR", "/run/zabbix/secrets")
    path = os.path.join(directory, "admin_password")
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


def remove():
    wait_api()
    auth = admin_login()
    directories = call("userdirectory.get", {"output": ["userdirectoryid"],
                                              "filter": {"name": DIRECTORY_NAME}}, auth)
    ids = []
    if directories:
        directory_id = directories[0]["userdirectoryid"]
        users = call("user.get", {"output": ["userid", "userdirectoryid"]}, auth)
        ids = [u["userid"] for u in users if u["userdirectoryid"] == directory_id]
    if ids:
        call("user.delete", ids, auth)
    log(f"removed {len(ids)} LDAP users")


def main():
    if sys.argv[1:] == ["remove"]:
        remove()
        return
    if sys.argv[1:]:
        print("usage: zabbix-provision.py [remove]", file=sys.stderr)
        sys.exit(1)
    log(f"start: every {INTERVAL}s, token file {TOKEN_FILE}")
    while True:
        token = read_token()
        if not token:
            log("token file missing or empty, waiting for zabbix-setup")
            time.sleep(RETRY)
            continue
        try:
            provision_all(token)
            time.sleep(INTERVAL)
        except (ApiError, urllib.error.URLError, ConnectionError, TimeoutError, ValueError) as e:
            log(f"error: {e}")
            time.sleep(RETRY)


if __name__ == "__main__":
    main()
