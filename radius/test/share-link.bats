#!/usr/bin/env bats

setup() {
    T=$(mktemp -d)
    export T PATH="$T/bin:$PATH" USER=YOUR_OPERATOR
    S="$BATS_TEST_DIRNAME/../share-link.sh"
    N="$T/nas"
    DB="$N/vault/share-links.tsv"
    REQ="$T/log/req"
    mkdir -p "$T/bin" "$T/log" "$T/pyhook" "$N/vault"
    printf '%s\n' 'YOUR_TEST_PASSWORD???~~~!' > "$T/password"
    chmod 600 "$T/password"
    python3 - "$T" 3>&- <<'PY' &
import socket
import sys
from pathlib import Path

root = Path(sys.argv[1])
with socket.socket() as server, (root / "syslog").open("ab") as log:
    server.bind(("127.0.0.1", 0))
    server.listen()
    (root / "port").write_text(str(server.getsockname()[1]))
    while True:
        conn, _ = server.accept()
        with conn, conn.makefile("rb") as stream:
            log.write(stream.read())
            log.flush()
PY
    listener_pid=$!
    for ((i=0; i<100; i++)); do
        [ ! -s "$T/port" ] || break
        sleep 0.05
    done
    [ -s "$T/port" ]
    cat > "$T/conf" <<EOF
NAS_SSH=YOUR_NAS
NAS_USER=admin
NAS_PW_FILE=$T/password
SHARE_PATH=/lab/共用資源/wifi
LINK_DB=$DB
SYSLOG_HOST=syslog.example.test
SYSLOG_PORT=$(cat "$T/port")
NAS_PYTHON=$T/bin/nas-python
EOF
    cat > "$T/bin/ssh" <<'SSH'
#!/usr/bin/env bash
set -euo pipefail
printf ' %s' "$@" >> "$T/log/ssh"
printf '\n' >> "$T/log/ssh"
last="${!#}"
if [ -e "$T/ssh-drop" ]; then
    bash -c "$last" >/dev/full 2>/dev/full || true
    exit 255
fi
exec bash -c "$last"
SSH
    cat > "$T/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -euo pipefail
printf ' %s' "$@" >> "$T/log/curl"
printf '\n' >> "$T/log/curl"
exec python3 "$T/curl.py" "$@"
CURL
    cat > "$T/bin/nas-python" <<'WRAPPER'
#!/usr/bin/env bash
printf ' %s' "${@//$'\n'/\\n}" >> "$T/log/python-argv"
printf '\n' >> "$T/log/python-argv"
export PYTHONPATH="$T/pyhook"
exec python3 "$@"
WRAPPER
    cat > "$T/pyhook/sitecustomize.py" <<'PY'
import socket
import sys

sys.modules["pyexpat"] = None

create_connection = socket.create_connection

def connect(address, *args, **kwargs):
    if address[0] == "syslog.example.test":
        address = ("127.0.0.1", address[1])
    return create_connection(address, *args, **kwargs)

socket.create_connection = connect
PY
    chmod +x "$T/bin/ssh" "$T/bin/curl" "$T/bin/nas-python"
    cat > "$T/curl.py" <<'PY'
import json
import os
import shlex
import sys
import time
import uuid
from pathlib import Path
from urllib.parse import parse_qsl, urlsplit

nas = Path(os.environ["T"]) / "nas"

def options(args):
    for arg in args:
        if arg in ("-K", "--config"):
            assert next(args) == "-"
            for line in sys.stdin:
                if line.strip():
                    key, sep, value = shlex.split(line)
                    assert sep == "="
                    yield "--" + key, value
        elif arg in ("--data", "-d", "--data-urlencode", "--url"):
            yield arg, next(args)
        elif "://" in arg:
            yield "--url", arg
        else:
            yield arg, None

params = {}
url = ""
body = ""
fail_http = False
for arg, value in options(iter(sys.argv[1:])):
    if arg == "--url":
        url = value
    elif arg == "--data-urlencode":
        if value.endswith("@-") and "=" not in value:
            params[value[:-2]] = sys.stdin.read()
        else:
            key, val = value.split("=", 1)
            params[key] = val
    elif arg in ("--data", "-d"):
        body = sys.stdin.read() if value == "@-" else value
        params.update(parse_qsl(body, keep_blank_values=True))
    elif arg == "--fail" or (arg.startswith("-") and not arg.startswith("--") and "f" in arg):
        fail_http = True

endpoint = urlsplit(url)
with (nas.parent / "log" / "req").open("a") as log:
    print(url, *(f"{k}=<R>" if k in ("access_code", "pwd") else f"{k}={v}"
                 for k, v in params.items()), file=log)
if endpoint.scheme != "https" or endpoint.netloc != "127.0.0.1":
    sys.exit(22)
if endpoint.path == "/cgi-bin/authLogin.cgi":
    with (nas / "logins").open("a") as f:
        print("login", file=f)
    (nas / "login-body").write_text(body)
    two = (nas / "need2sv").exists()
    ok = int(not two and not (nas / "badlogin").exists())
    extra = "<need_2sv><![CDATA[1]]></need_2sv>" if two else ""
    auth_sid = "bad/sid" if (nas / "bad-sid").exists() else "sid123"
    print(f"<QDocRoot><authPassed><![CDATA[{ok}]]></authPassed>"
          f"<authSid><![CDATA[{auth_sid}]]></authSid>{extra}</QDocRoot>")
    sys.exit()
if endpoint.path == "/cgi-bin/authLogout.cgi":
    (nas / "logout").write_text("&".join(f"{k}={v}" for k, v in params.items()))
    if (nas / "logout-fail").exists():
        if fail_http:
            sys.exit(22)
        print("<html>500 Internal Server Error</html>")
    sys.exit()

query = dict(parse_qsl(endpoint.query))
for key, val in query.items():
    params.setdefault(key, val)
if endpoint.path != "/cgi-bin/filemanager/utilRequest.cgi" or query.get("sid") != "sid123":
    sys.exit(22)
func = query.get("func")
db = nas / "links.json"
rows = json.loads(db.read_text()) if db.exists() else []

def respond(data):
    print(json.dumps(data, ensure_ascii=False).replace("/", "\\/"))
    sys.exit()

if func == "get_share_link":
    if (nas / "create-fail").exists():
        respond({"status": 0})
    code = params["access_code"]
    (nas / "created-code").write_text(code)
    sid = uuid.uuid4().hex
    option = int(params["option"])
    if (params.get("ht") == "11" and params.get("host_type") == "https:/"
            and not (nas / "no-smartshare").exists()):
        host = "https://share.example.net/smartshare/" + sid
    else:
        host = "https://share.example.net/share.cgi?ssid=" + sid
    name = params["link_name"]
    path = params["file_name"]
    if (nas / "created-elsewhere").exists():
        path = "/lab/其他/資料"
    expiry = int(time.time()) + int(params["day"]) * 86400
    if (nas / "return-existing").exists():
        sid, host = rows[0]["ssid"], rows[0]["download_link"]
    else:
        rows.append(dict(ssid=sid, link_name=name, filename=path, expire_time=expiry,
                         download_link=host, access_code=code, option=option))
    links = [dict(ssid=sid, filename=path, link_url=host)]
    if (nas / "two-new-links").exists():
        sid2 = uuid.uuid4().hex
        host2 = "https://share.example.net/smartshare/" + sid2
        rows.append(dict(ssid=sid2, link_name=name, filename=path, expire_time=expiry,
                         download_link=host2, access_code=code, option=option))
        links.append(dict(ssid=sid2, filename=path, link_url=host2))
        (nas / "second-ssid").write_text(sid2)
    db.write_text(json.dumps(rows, ensure_ascii=False))
    if (nas / "url-of-existing").exists():
        host = links[0]["link_url"] = rows[0]["download_link"]
    if (nas / "url-unlisted").exists():
        host = links[0]["link_url"] = "https://share.example.net/smartshare/unlisted"
    if (nas / "upload-option").exists():
        option = 3
    if (nas / "wrong-filename").exists():
        links[0]["filename"] = "/lab/其他/資料"
    if (nas / "link-ssid-mismatch").exists():
        links[0]["ssid"] = uuid.uuid4().hex
    if (nas / "link-url-mismatch").exists():
        links[0]["link_url"] = "https://other.example.net/smartshare/" + sid
    top = sid
    if (nas / "top-ssid-existing").exists():
        top = rows[0]["ssid"]
    if (nas / "two-links").exists():
        links.append(dict(ssid=sid, filename="/lab/其他/資料", link_url=host))
    if (nas / "expire-one").exists():
        expiry = 1
    if (nas / "expire-wrong-days").exists():
        expiry += 86400
    reply = dict(status=1, ssid=top, host=host, protocol="https", link_name=name,
                 port="", multiple=0, option=option, expire_time=expiry, total=1,
                 creator="admin", count=0, limit=0, misc="00000001",
                 links=links)
    if (nas / "top-ssid-missing").exists():
        del reply["ssid"]
    if (nas / "top-ssid-bad").exists():
        reply["ssid"] = "bad"
    respond(reply)
if func == "get_share_list":
    if ((nas / "list-fail-after-create").exists() and (nas / "created-code").exists()
            and not (nas / "deleted").exists()):
        respond(dict(status=0, total=1, datas=[]))
    if (nas / "list-fail-after-delete").exists() and (nas / "deleted").exists():
        respond({"status": 0})
    start = int(params["start"])
    limit = int(params["limit"])
    if not rows and (nas / "omit-empty-datas").exists():
        respond(dict(total=0))
    respond(dict(total=len(rows), datas=rows[start:start + limit]))
if func == "delete_share":
    (nas / "deleted").touch()
    if not (nas / "delete-ignored").exists() and not (
            (nas / "delete-ignored-second").exists()
            and params["ssids"] == (nas / "second-ssid").read_text()):
        db.write_text(json.dumps([r for r in rows if r["ssid"] != params["ssids"]]))
    respond({"status": 1})
sys.exit(22)
PY
    if [ ! -f "$S" ]; then
        echo "缺少腳本 $S" >&2
        return 1
    fi
}

teardown() {
    if [ -n "${listener_pid:-}" ]; then
        kill "$listener_pid" 2>/dev/null || true
        wait "$listener_pid" || true
    fi
    rm -rf "$T"
}

wait_syslog() {
    local i
    for ((i=0; i<100; i++)); do
        if [ "$(wc -l < "$T/syslog")" -ge "$1" ]; then
            return 0
        fi
        sleep 0.05
    done
    return 1
}

share() {
    bash "$S" --config "$T/conf" "$@"
}

create_one() {
    run share create 王小明
    [ "$status" -eq 0 ]
    sid=$(python3 -c 'import json,sys; print(json.load(sys.stdin)[-1]["ssid"])' < "$N/links.json")
    code=$(cat "$N/created-code")
}

seed() {
    python3 - "$N/links.json" "$1" "${2:-/lab/共用資源/wifi}" <<'PY'
import json, sys
from pathlib import Path

db = Path(sys.argv[1])
rows = json.loads(db.read_text()) if db.exists() else []
start = len(rows) + 1
rows.extend(dict(ssid=f"{i:032x}", link_name="YOUR_LINK", expire_time=2100000000,
                 filename=sys.argv[3], access_code=f"YOUR_CODE_{i}",
                 download_link="https://share.example.net/smartshare/example")
            for i in range(start, start + int(sys.argv[2])))
db.write_text(json.dumps(rows, ensure_ascii=False))
PY
}

logged_out() {
    [ ! -e "$N/logout" ]
    ! grep -q authLogout "$REQ"
}

@test "建立一條七天的下載連結" {
    create_one
    [[ "$output" == *"已建立 王小明 的分享連結"* ]]
    [[ "$output" == *"網址:https://share.example.net/smartshare/$sid"* ]]
    [[ "$code" =~ ^[A-Za-z0-9]{16}$ ]]
    [[ "$output" == *"密碼:$code"* ]]
    [[ "$output" =~ 到期:[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]][0-9]{2}:[0-9]{2} ]]
    [[ "$output" == *"ssid:$sid"* ]]
    line=$(grep 'func=get_share_link' "$REQ")
    for field in option=1 ssl=true access_enabled=true 'access_code=<R>' file_total=1 c=1 \
        file_name=/lab/共用資源/wifi valid_duration=period_of_time day=7 hour=0 \
        host_type=https:/ port=443 ht=11; do
        [[ " $line " == *" $field "* ]]
    done
    [ "$(wc -l < "$T/log/ssh")" -eq 1 ]
    [ "$(wc -l < "$N/logins")" -eq 1 ]
    enc=$(head -n 1 "$T/password" | tr -d '\n' | base64 | sed 's/+/%2B/g;s|/|%2F|g;s/=/%3D/g')
    [ "$(cat "$N/login-body")" = "user=admin&pwd=$enc&remme=0&serviceKey=1" ]
    logged_out
}

@test "天數只接受正整數，沒有上限" {
    for days in 0 abc; do
        run share create 王小明 --days "$days"
        [ "$status" -ne 0 ]
        [ ! -e "$T/log/ssh" ]
    done
    run bash "$S" create 王小明 --days 3 --config "$T/conf"
    [ "$status" -eq 0 ]
    grep -w 'day=3' "$REQ"
    run share create 王小明 --days 366
    [ "$status" -eq 0 ]
    grep -w 'day=366' "$REQ"
}

@test "對應表只記錄五個欄位並限制權限" {
    create_one
    [ "$(stat -c %a "$DB")" = 600 ]
    [ "$(wc -l < "$DB")" -eq 1 ]
    awk -F '\t' -v id="$sid" 'NF==5 && $1==id && $2=="王小明" && $3~/^[0-9]+$/ && $4>$3 && $5==ENVIRON["USER"] {ok=1} END {exit !ok}' "$DB"
    [[ "$(cat "$DB")" != *"$code"* ]]
}

@test "指令列與紀錄不含密碼" {
    create_one
    wait_syslog 1
    for file in "$T/log/ssh" "$T/log/curl" "$T/log/python-argv" "$REQ" "$T/syslog" "$DB"; do
        [ -s "$file" ]
        contents=$(cat "$file")
        [[ "$contents" != *"$(cat "$T/password")"* && "$contents" != *"$code"* ]]
    done
}

@test "所有請求只使用 NAS 本機 HTTPS" {
    create_one
    run share revoke "$sid"
    [ "$status" -eq 0 ]
    while IFS= read -r line; do
        [[ "$line" == https://127.0.0.1/cgi-bin/* ]]
        [[ "$line" != *http://* ]]
    done < "$REQ"
    [[ "$(cat "$T/log/curl")" != *" -L"* ]]
}

@test "登入失敗只試一次" {
    touch "$N/badlogin"
    run share create 王小明
    [ "$status" -ne 0 ]
    [[ "$output" == *"登入 NAS 失敗"* ]]
    [ "$(wc -l < "$N/logins")" -eq 1 ]
    [[ "$(cat "$REQ")" != *get_share_link* ]]
}

@test "兩步驟驗證只試一次" {
    touch "$N/need2sv"
    run share create 王小明
    [ "$status" -ne 0 ]
    [[ "$output" == *兩步驟驗證* ]]
    [ "$(wc -l < "$N/logins")" -eq 1 ]
}

@test "建立失敗仍登出且不記錄" {
    touch "$N/create-fail"
    run share create 王小明
    [ "$status" -ne 0 ]
    logged_out
    [ ! -s "$DB" ]
    sleep 0.5
    [ ! -s "$T/syslog" ]
}

@test "對應表目錄不存在時不登入" {
    rmdir "$N/vault"
    run share create 王小明
    [ "$status" -ne 0 ]
    [ ! -e "$N/logins" ]
}

fail_db_chmod() {
    cat > "$T/bin/chmod" <<'EOF'
#!/usr/bin/env bash
[[ "$*" != *share-links* ]] || exit 1
exec /bin/chmod "$@"
EOF
    /bin/chmod +x "$T/bin/chmod"
}

@test "寫入對應表失敗會撤回剛建立的連結" {
    fail_db_chmod
    run share create 王小明
    [ "$status" -ne 0 ]
    grep -q delete_share "$REQ"
    [ "$(cat "$N/links.json")" = '[]' ]
    logged_out
    sleep 0.5
    [ ! -s "$T/syslog" ]
}

@test "建立後送一筆 notice" {
    create_one
    wait_syslog 1
    [ "$(wc -l < "$T/syslog")" -eq 1 ]
    line=$(cat "$T/syslog")
    [[ "$line" == '<13>'*" share-link: create to=王小明 ssid=$sid expire="*" by=$USER" ]]
    [[ "$line" != *https://* && "$line" != *"$code"* ]]
}

@test "ssh 在回傳前斷線，建立仍有紀錄" {
    touch "$T/ssh-drop"
    run share create 王小明
    [ "$status" -ne 0 ]
    sid=$(python3 -c 'import json,sys; row, = json.load(sys.stdin); print(row["ssid"])' < "$N/links.json")
    wait_syslog 1
    grep -F "create to=王小明 ssid=$sid expire=" "$T/syslog"
    logged_out
}

@test "ssh 在回傳前斷線，撤銷仍有紀錄" {
    create_one
    touch "$T/ssh-drop"
    run share revoke 王小明
    [ "$status" -ne 0 ]
    [ "$(cat "$N/links.json")" = '[]' ]
    wait_syslog 2
    grep -F "revoke to=王小明 ssid=$sid" "$T/syslog"
}

@test "ssh 斷線時回應不符仍會撤回連結" {
    touch "$T/ssh-drop" "$N/upload-option"
    run share create 王小明
    [ "$status" -ne 0 ]
    [ "$(cat "$N/links.json")" = '[]' ]
    grep -q 'func=delete_share' "$REQ"
}

@test "本機輸出失敗仍有紀錄" {
    run bash -c 'bash "$1" --config "$2" create 王小明 >/dev/full' _ "$S" "$T/conf"
    wait_syslog 1
    grep -F 'create to=王小明 ssid=' "$T/syslog"
}

@test "清單以對應表顯示收件人" {
    seed 2
    first=$(printf '%032x' 1)
    second=$(printf '%032x' 2)
    printf '%s\t王小明\t1700000000\t2100000000\t%s\n' "$first" "$USER" > "$DB"
    chmod 600 "$DB"
    run share list
    [ "$status" -eq 0 ]
    [[ "$output" == *王小明* && "$output" == *"(未記錄)"* ]]
    [[ "$output" == *"$first"* && "$output" == *"$second"* ]]
    [[ "$output" != *YOUR_CODE_* && "$output" != *YOUR_LINK* ]]
    logged_out
}

@test "清單分兩頁讀完 101 筆" {
    seed 101
    run share list
    [ "$status" -eq 0 ]
    [ "$(grep -Eo '[0-9a-f]{32}' <<< "$output" | sort -u | wc -l)" -eq 101 ]
    [ "$(grep -c get_share_list "$REQ")" -eq 2 ]
    grep -w start=0 "$REQ"
    grep -w start=100 "$REQ"
    [ "$(grep -cw limit=100 "$REQ")" -eq 2 ]
    [ "$(wc -l < "$N/logins")" -eq 1 ]
    [ "$(wc -l < "$T/log/ssh")" -eq 1 ]
    logged_out
}

@test "依名稱撤銷並更新對應表與紀錄" {
    create_one
    run share revoke 王小明
    [ "$status" -eq 0 ]
    [[ "$output" == *"已撤銷 王小明 的分享連結(ssid $sid)"* ]]
    [ "$(grep -c delete_share "$REQ")" -eq 1 ]
    [ "$(cat "$N/links.json")" = '[]' ]
    [ "$(stat -c %a "$DB")" = 600 ]
    [ ! -s "$DB" ]
    wait_syslog 2
    grep -E "revoke to=王小明 ssid=$sid expire=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}[+-][0-9]{4} by=$USER\$" "$T/syslog"
    [ "$(wc -l < "$N/logins")" -eq 2 ]
    [ "$(wc -l < "$T/log/ssh")" -eq 2 ]
    logged_out
}

@test "依 ssid 撤銷指定連結" {
    create_one
    other=$sid
    first_code=$code
    create_one
    [[ "$first_code" =~ ^[A-Za-z0-9]{16}$ && "$code" =~ ^[A-Za-z0-9]{16}$ ]]
    [ "$first_code" != "$code" ]
    run share revoke "$sid"
    [ "$status" -eq 0 ]
    [[ "$(cat "$N/links.json")" != *"$sid"* ]]
    grep -F "$other" "$N/links.json"
    [ "$(cut -f1 "$DB")" = "$other" ]
}

@test "重名時列出兩個 ssid 並停止" {
    create_one
    first=$sid
    create_one
    run share revoke 王小明
    [ "$status" -ne 0 ]
    [[ "$output" == *"$first"* && "$output" == *"$sid"* ]]
    [[ "$(cat "$REQ")" != *delete_share* ]]
}

@test "找不到名稱或 ssid 時不刪除" {
    seed 1
    run share revoke 王小明
    [ "$status" -ne 0 ]
    [[ "$output" == *"找不到 王小明 的連結"* ]]
    run share revoke "$(printf '%032x' 2)"
    [ "$status" -ne 0 ]
    [[ "$output" == *找不到這條連結* ]]
    [[ "$(cat "$REQ")" != *delete_share* ]]
}

@test "刪除後仍存在時保留對應表" {
    create_one
    touch "$N/delete-ignored"
    run share revoke 王小明
    [ "$status" -ne 0 ]
    [[ "$output" == *還在* ]]
    grep -F "$sid" "$DB"
    wait_syslog 1
    sleep 0.5
    [[ "$(cat "$T/syslog")" != *revoke* ]]
}

@test "拒絕控制字元與形似 ssid 的名稱" {
    for name in $'王\t小明' $'王\n小明' $'王\r小明' '0123456789abcdef0123456789abcdef'; do
        run share create "$name"
        [ "$status" -ne 0 ]
        [ ! -e "$T/log/ssh" ]
    done
}

@test "新人名稱有 100 個字元也能建立" {
    name=$(printf 'a%.0s' {1..100})
    run share create "$name"
    [ "$status" -eq 0 ]
    [ "$(cut -f2 "$DB")" = "$name" ]
}

@test "不接受 --password-file 參數" {
    run share --password-file "$T/password" list
    [ "$status" -ne 0 ]
    [[ "$output" == *"未知選項 --password-file"* ]]
    [ ! -e "$T/log/ssh" ]
    run share --help
    [[ "$output" != *password-file* ]]
}

@test "密碼檔權限不是 600 時不連線" {
    for mode in 644 640 604 700 400; do
        chmod "$mode" "$T/password"
        run share create 王小明
        [ "$status" -ne 0 ]
        [[ "$output" == *"密碼檔權限必須是 600"* ]]
        [ ! -e "$T/log/ssh" ]
    done
    chmod 600 "$T/password"
    create_one
}

@test "SYSLOG_HOST 是本機位址時不連線並提示填寫 NAS 的區網 IP" {
    for host in 127.0.0.1 127.1.2.3 localhost LOCALHOST localhost.localdomain 0.0.0.0; do
        sed -i "s/^SYSLOG_HOST=.*/SYSLOG_HOST=$host/" "$T/conf"
        run share create 王小明
        [ "$status" -ne 0 ]
        [ ! -e "$T/log/ssh" ]
        [ ! -e "$N/logins" ]
        [[ "$output" == *NAS*區網*IP* ]]
    done
}

@test "紀錄送出失敗仍顯示已建立的網址和密碼" {
    port=$(python3 - <<'PY'
import socket
with socket.socket() as sock:
    sock.bind(("127.0.0.1", 0))
    print(sock.getsockname()[1])
PY
)
    sed -i "s/^SYSLOG_PORT=.*/SYSLOG_PORT=$port/" "$T/conf"
    run bash -c 'bash "$1" --config "$2" create 王小明 2>"$T/stderr"' _ "$S" "$T/conf"
    [ "$status" -eq 1 ]
    [[ "$output" == *"網址:https://share.example.net/smartshare/"* ]]
    [[ "$output" == *"密碼:$(cat "$N/created-code")"* ]]
    grep -q 警告 "$T/stderr"
}

@test "撤銷最後一條連結時清單沒有 datas 也算成功" {
    create_one
    touch "$N/omit-empty-datas"
    run share revoke 王小明
    [ "$status" -eq 0 ]
    [ ! -s "$DB" ]
    wait_syslog 2
    grep -F "revoke to=王小明 ssid=$sid" "$T/syslog"
}

@test "指令列不含 SID" {
    create_one
    run share list
    [ "$status" -eq 0 ]
    run share revoke "$sid"
    [ "$status" -eq 0 ]
    for file in "$T/log/python-argv" "$T/log/curl" "$T/log/ssh"; do
        [ -s "$file" ]
        [[ "$(cat "$file")" != *sid123* ]]
    done
}

@test "建立請求送出 option=1" {
    create_one
    grep -E 'func=get_share_link.* option=1( |$)' "$REQ"
}

check_create_rollback() {
    touch "$N/$1"
    run share create 王小明
    [ "$status" -ne 0 ]
    grep -q 'func=delete_share' "$REQ"
    [ "$(cat "$N/links.json")" = '[]' ]
    [ ! -s "$DB" ]
    sleep 0.5
    if grep -F 'create to=王小明 ssid=' "$T/syslog" | grep -v 'status='; then
        return 1
    fi
    logged_out
}

@test "建立回應 option=3 會撤回連結" {
    check_create_rollback upload-option
}

@test "建立回應的資料夾路徑不符會撤回連結" {
    check_create_rollback wrong-filename
}

@test "連結建在其他資料夾時仍會撤回" {
    check_create_rollback created-elsewhere
}

@test "建立回應的 links[0].ssid 與頂層 ssid 不符會撤回連結" {
    check_create_rollback link-ssid-mismatch
}

@test "建立回應的 links[0].link_url 與頂層 host 不符會撤回連結" {
    check_create_rollback link-url-mismatch
}

@test "建立回應的頂層 ssid 指向既有連結時只撤回新建的連結" {
    seed 1
    existing=$(printf '%032x' 1)
    touch "$N/top-ssid-existing"
    run share create 王小明
    [ "$status" -ne 0 ]
    if grep -E "func=delete_share.* ssids=$existing( |$)" "$REQ"; then
        return 1
    fi
    grep -q func=delete_share "$REQ"
    python3 - "$N/links.json" "$existing" <<'PY'
import json, sys
rows = json.load(open(sys.argv[1]))
assert [row["ssid"] for row in rows] == [sys.argv[2]]
PY
    [ ! -s "$DB" ]
    logged_out
}

@test "建立回應有兩筆 links 會撤回連結" {
    check_create_rollback two-links
}

@test "建立回應 expire_time=1 會撤回連結" {
    check_create_rollback expire-one
}

@test "建立回應的到期時間多一天會撤回連結" {
    check_create_rollback expire-wrong-days
}

@test "建立回應不符且無法確認撤回時送出 unconfirmed 紀錄" {
    touch "$N/list-fail-after-delete"
    check_create_rollback upload-option
    wait_syslog 1
    [ "$(wc -l < "$T/syslog")" -eq 1 ]
    grep -E "create to=王小明 ssid=[0-9a-f]{32} expire=[^ ]+ status=unconfirmed by=$USER\$" "$T/syslog"
}

@test "建立的網址使用 SmartShare" {
    create_one
    [[ "$output" == *"網址:https://share.example.net/smartshare/$sid"* ]]
}

@test "建立時收到非 SmartShare 網址會撤回且不記錄" {
    touch "$N/no-smartshare"
    run share create 王小明
    [ "$status" -ne 0 ]
    grep -q 'func=delete_share' "$REQ"
    [ "$(cat "$N/links.json")" = '[]' ]
    sleep 0.5
    [ ! -s "$T/syslog" ]
}

@test "清單只列 Wi-Fi 資料夾並顯示到期時間" {
    seed 1
    seed 1 /lab/其他/資料
    seed 1 /lab/共用資源/wifi/子目錄
    run share list
    [ "$status" -eq 0 ]
    [[ "$output" == *"$(printf '%032x' 1)"* ]]
    [[ "$output" != *"$(printf '%032x' 2)"* ]]
    [[ "$output" != *"$(printf '%032x' 3)"* ]]
    [[ "$output" == *"$(date -d @2100000000 '+%Y-%m-%d %H:%M')"* ]]
}

set_last_expiry() {
    python3 - "$N/links.json" "$1" <<'PY'
import json, sys
from pathlib import Path

db = Path(sys.argv[1])
rows = json.loads(db.read_text())
if sys.argv[2] == "missing":
    del rows[-1]["expire_time"]
else:
    rows[-1]["expire_time"] = json.loads(sys.argv[2])
db.write_text(json.dumps(rows, ensure_ascii=False))
PY
}

check_other_expiry() {
    create_one
    seed 1 /lab/其他/資料
    other=$(printf '%032x' 2)
    set_last_expiry "$1"
    run share list
    [ "$status" -eq 0 ]
    [[ "$output" == *"$sid"* && "$output" != *"$other"* ]]
    run share revoke 王小明
    [ "$status" -eq 0 ]
    [[ "$(cat "$N/links.json")" != *"$sid"* ]]
    grep -F "$other" "$N/links.json"
    create_one
    run share revoke "$sid"
    [ "$status" -eq 0 ]
    [[ "$(cat "$N/links.json")" != *"$sid"* ]]
    grep -F "$other" "$N/links.json"
}

@test "其他資料夾缺少 expire_time 仍能列出與撤銷 Wi-Fi 連結" {
    check_other_expiry missing
}

@test "其他資料夾的 expire_time 是空字串仍能列出與撤銷 Wi-Fi 連結" {
    check_other_expiry '""'
}

@test "其他資料夾的 expire_time 是 null 仍能列出與撤銷 Wi-Fi 連結" {
    check_other_expiry null
}

@test "Wi-Fi 連結的 expire_time 是 null 時顯示無期限且能撤銷" {
    create_one
    set_last_expiry null
    run share list
    [ "$status" -eq 0 ]
    grep -F $'無期限\t王小明\t'"$sid" <<< "$output"
    run share revoke "$sid"
    [ "$status" -eq 0 ]
    [ "$(cat "$N/links.json")" = '[]' ]
    [ ! -s "$DB" ]
}

@test "不能撤銷其他資料夾的連結" {
    seed 1 /lab/其他/資料
    sid=$(printf '%032x' 1)
    run share revoke "$sid"
    [ "$status" -ne 0 ]
    [[ "$output" == *找不到這條連結* ]]
    [[ "$(cat "$REQ")" != *delete_share* ]]
    grep -F "$sid" "$N/links.json"
}

@test "刪除成功但對應表更新失敗仍送紀錄" {
    create_one
    fail_db_chmod
    run bash -c 'bash "$1" --config "$2" revoke "$3" 2>"$T/stderr"' _ "$S" "$T/conf" "$sid"
    [ "$status" -ne 0 ]
    grep -q 更新對應表失敗 "$T/stderr"
    [ "$(cat "$N/links.json")" = '[]' ]
    wait_syslog 2
    grep -F "revoke to=王小明 ssid=$sid" "$T/syslog"
}

@test "刪除後無法確認仍送紀錄" {
    create_one
    touch "$N/list-fail-after-delete"
    run share revoke "$sid"
    [ "$status" -ne 0 ]
    grep -q 'func=delete_share' "$REQ"
    [ "$(grep -c 'func=get_share_list' "$REQ")" -ge 2 ]
    [[ "$output" != *已撤銷* ]]
    [[ "$output" == *無法確認* ]]
    wait_syslog 2
    grep -E "revoke to=王小明 ssid=$sid expire=[^ ]+ status=unconfirmed by=$USER\$" "$T/syslog"
    grep -F "$sid" "$DB"
}

@test "SID 格式錯誤時不建立也不登出" {
    touch "$N/bad-sid"
    run share create 王小明
    [ "$status" -ne 0 ]
    [[ "$(cat "$REQ")" != *get_share_link* ]]
    logged_out
}

@test "建立回應缺少頂層 ssid 時仍撤回 links 裡新建的連結" {
    check_create_rollback top-ssid-missing
    sid=$(grep -oE 'ssids=[0-9a-f]{32}' "$REQ" | head -n1 | cut -d= -f2)
    wait_syslog 1
    grep -E "create to=王小明 ssid=$sid expire=[^ ]+ status=rolledback by=$USER\$" "$T/syslog"
}

@test "建立回應的頂層 ssid 格式錯誤時仍撤回 links 裡新建的連結" {
    check_create_rollback top-ssid-bad
    sid=$(grep -oE 'ssids=[0-9a-f]{32}' "$REQ" | head -n1 | cut -d= -f2)
    wait_syslog 1
    grep -E "create to=王小明 ssid=$sid expire=[^ ]+ status=rolledback by=$USER\$" "$T/syslog"
}

@test "建立回應有兩條不同的新連結時全部撤回" {
    check_create_rollback two-new-links
    [ "$(grep -c 'func=delete_share' "$REQ")" -ge 2 ]
}

@test "建立回應回傳既有連結時不算建立成功也不刪除它" {
    seed 1
    existing=$(printf '%032x' 1)
    touch "$N/return-existing"
    run share create 王小明
    [ "$status" -ne 0 ]
    [[ "$output" != *"已建立"* ]]
    [[ "$output" != *"$(cat "$N/created-code")"* ]]
    if grep -E "func=delete_share.* ssids=$existing( |$)" "$REQ"; then
        return 1
    fi
    python3 - "$N/links.json" "$existing" <<'PY'
import json, sys
rows = json.load(open(sys.argv[1]))
assert [row["ssid"] for row in rows] == [sys.argv[2]]
PY
    [ ! -s "$DB" ]
    sleep 0.5
    if grep -F 'create to=王小明 ssid=' "$T/syslog" | grep -v 'status='; then
        return 1
    fi
}

@test "建立回應的網址指向既有連結時撤回新連結且不交出網址" {
    seed 1
    existing=$(printf '%032x' 1)
    touch "$N/url-of-existing"
    run share create 王小明
    [ "$status" -ne 0 ]
    [[ "$output" != *"網址:"* ]]
    grep -q 'func=delete_share' "$REQ"
    if grep -E "func=delete_share.* ssids=$existing( |$)" "$REQ"; then
        return 1
    fi
    python3 - "$N/links.json" "$existing" <<'PY'
import json, sys
rows = json.load(open(sys.argv[1]))
assert [row["ssid"] for row in rows] == [sys.argv[2]]
PY
    [ ! -s "$DB" ]
}

@test "建立回應的網址不是 NAS 清單裡這條連結的網址時撤回" {
    check_create_rollback url-unlisted
    [[ "$output" != *"網址:"* ]]
}

@test "建立後讀不到清單時撤回且不交出網址與密碼" {
    check_create_rollback list-fail-after-create
    [[ "$output" != *"網址:"* ]]
    [[ "$output" != *"$(cat "$N/created-code")"* ]]
}

@test "密碼檔是指向 600 檔案的連結時可以建立" {
    ln -s "$T/password" "$T/password-link"
    sed -i "s|^NAS_PW_FILE=.*|NAS_PW_FILE=$T/password-link|" "$T/conf"
    create_one
}

@test "頂層 ssid 缺少且只撤回部分連結時，撤回成功的送 rolledback、其餘送 unconfirmed" {
    touch "$N/top-ssid-missing" "$N/two-new-links" "$N/delete-ignored-second"
    run share create 王小明
    [ "$status" -ne 0 ]
    second=$(cat "$N/second-ssid")
    first=$(grep -oE 'ssids=[0-9a-f]{32}' "$REQ" | cut -d= -f2 | grep -vx "$second" | head -n1)
    [ -n "$first" ]
    wait_syslog 2
    grep -E "create to=王小明 ssid=$first expire=[^ ]+ status=rolledback by=$USER\$" "$T/syslog"
    grep -E "create to=王小明 ssid=$second expire=[^ ]+ status=unconfirmed by=$USER\$" "$T/syslog"
    [ ! -s "$DB" ]
}
