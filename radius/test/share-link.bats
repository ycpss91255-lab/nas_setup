#!/usr/bin/env bats

setup() {
    T=$(mktemp -d)
    export T PATH="$T/bin:$PATH" USER=YOUR_OPERATOR
    S="$BATS_TEST_DIRNAME/../share-link.sh"
    N="$T/nas"
    DB="$N/vault/share-links.tsv"
    C="$T/log/curl"
    mkdir -p "$T/bin" "$T/log" "$N/vault"
    printf '%s\n' 'YOUR_TEST_PASSWORD???~~~!' > "$T/password"
    chmod 600 "$T/password"
    cat > "$T/conf" <<EOF
NAS_SSH=fake-nas
NAS_USER=admin
NAS_PW_FILE=$T/password
SHARE_PATH=/lab/共用資源/wifi
LINK_DB=$DB
SYSLOG_HOST=192.0.2.2
NAS_PYTHON=python3
EOF
    cat > "$T/bin/ssh" <<'SSH'
#!/usr/bin/env bash
set -euo pipefail
printf ' %s' "$@" >> "$T/log/ssh"
printf '\n' >> "$T/log/ssh"
last="${!#}"
exec bash -c "$last"
SSH
    cat > "$T/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -euo pipefail
printf ' %s' "$@" >> "$T/log/curl"
printf '\n' >> "$T/log/curl"
exec python3 "$T/curl.py" "$@"
CURL
    cat > "$T/bin/timeout" <<'TIMEOUT'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$T/log/timeout"
cat >> "$T/syslog"
[ ! -e "$T/syslog-fail" ]
TIMEOUT
    chmod +x "$T/bin/ssh" "$T/bin/curl" "$T/bin/timeout"
    cat > "$T/curl.py" <<'PY'
import json
import os
import sys
import time
import uuid
from pathlib import Path
from urllib.parse import parse_qsl, urlsplit

nas = Path(os.environ["T"]) / "nas"
args = iter(sys.argv[1:])
params = {}
url = ""
body = ""
for arg in args:
    if arg in ("--data", "-d", "--data-urlencode"):
        value = next(args)
        if value == "@-" or (value.endswith("@-") and "=" not in value):
            body = sys.stdin.read()
            (nas / ("stdin-" + uuid.uuid4().hex)).write_text(body)
            if value != "@-":
                params[value[:-2]] = body
                continue
            value = body
        if arg == "--data-urlencode":
            key, _, val = value.partition("=")
            params[key] = val
        else:
            body = value
            params.update(parse_qsl(value, keep_blank_values=True))
    elif "://" in arg:
        url = arg

endpoint = urlsplit(url)
if endpoint.scheme != "https" or endpoint.netloc != "127.0.0.1":
    sys.exit(22)
if endpoint.path == "/cgi-bin/authLogin.cgi":
    with (nas / "logins").open("a") as f:
        print("login", file=f)
    (nas / "login-body").write_text(body)
    two = (nas / "need2sv").exists()
    ok = int(not two and not (nas / "badlogin").exists())
    extra = "<need_2sv><![CDATA[1]]></need_2sv>" if two else ""
    print(f"<QDocRoot><authPassed><![CDATA[{ok}]]></authPassed>"
          f"<authSid><![CDATA[sid123]]></authSid>{extra}</QDocRoot>")
    sys.exit()
if endpoint.path == "/cgi-bin/authLogout.cgi":
    (nas / "logout").write_text(body)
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
    host = "https://share.example.net/smartshare/" + sid
    name = params["link_name"]
    path = params["file_name"]
    expiry = int(time.time()) + int(params["day"]) * 86400
    rows.append(dict(ssid=sid, link_name=name, filename=path, expire_time=expiry,
                     download_link=host, access_code=code))
    db.write_text(json.dumps(rows, ensure_ascii=False))
    respond(dict(status=1, ssid=sid, host=host, protocol="https", link_name=name,
                 port="", multiple=0, option=1, expire_time=expiry, total=1,
                 creator="admin", count=0, limit=0, misc="00000001",
                 links=[dict(ssid=sid, filename=path, link_url=host)]))
if func == "get_share_list":
    start = int(params["start"])
    limit = int(params["limit"])
    if not rows and (nas / "omit-empty-datas").exists():
        respond(dict(total=0))
    respond(dict(total=len(rows), datas=rows[start:start + limit]))
if func == "delete_share":
    if not (nas / "delete-ignored").exists():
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
    rm -rf "$T"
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
    python3 - "$1" > "$N/links.json" <<'PY'
import json, sys
print(json.dumps([dict(ssid=f"{i:032x}", link_name="YOUR_LINK", expire_time=2100000000,
                       filename="/lab/共用資源/wifi", access_code=f"YOUR_CODE_{i}",
                       download_link="https://share.example.net/smartshare/example")
                  for i in range(1, int(sys.argv[1]) + 1)]))
PY
}

logged_out() {
    [ "$(cat "$N/logout")" = 'logout=1&del_client=1&user=admin&sid=sid123' ]
}

@test "建立一條七天的下載連結" {
    create_one
    [[ "$output" == *"已建立 王小明 的分享連結"* ]]
    [[ "$output" == *"網址:https://share.example.net/smartshare/$sid"* ]]
    [[ "$code" =~ ^[A-Za-z0-9]{16}$ ]]
    [[ "$output" == *"密碼:$code"* ]]
    [[ "$output" =~ 到期:[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]][0-9]{2}:[0-9]{2} ]]
    [[ "$output" == *"ssid:$sid"* ]]
    line=$(grep 'func=get_share_link' "$C")
    for field in option=1 ssl=true access_enabled=true access_code@- file_total=1 c=1 \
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

@test "天數只接受範圍內的整數" {
    for days in 0 366 abc; do
        run share create 王小明 --days "$days"
        [ "$status" -ne 0 ]
        [ ! -e "$T/log/ssh" ]
    done
    run bash "$S" create 王小明 --days 3 --config "$T/conf"
    [ "$status" -eq 0 ]
    grep -w 'day=3' "$C"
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
    for file in "$T/log/ssh" "$C" "$T/syslog" "$DB"; do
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
        [[ "$line" == *" https://127.0.0.1/cgi-bin/"* ]]
        [[ "$line" != *8080* && "$line" != *http://* && "$line" != *" -L"* ]]
    done < "$C"
}

@test "登入失敗只試一次" {
    touch "$N/badlogin"
    run share create 王小明
    [ "$status" -ne 0 ]
    [[ "$output" == *"登入 NAS 失敗"* ]]
    [ "$(wc -l < "$N/logins")" -eq 1 ]
    [[ "$(cat "$C")" != *get_share_link* ]]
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
    [ ! -s "$T/syslog" ]
}

@test "對應表目錄不存在時不登入" {
    rmdir "$N/vault"
    run share create 王小明
    [ "$status" -ne 0 ]
    [ ! -e "$N/logins" ]
}

@test "寫入對應表失敗會撤回剛建立的連結" {
    cat > "$T/bin/chmod" <<'EOF'
#!/usr/bin/env bash
[[ "$*" != *share-links* ]] || exit 1
exec /bin/chmod "$@"
EOF
    /bin/chmod +x "$T/bin/chmod"
    run share create 王小明
    [ "$status" -ne 0 ]
    grep -q delete_share "$C"
    [ "$(cat "$N/links.json")" = '[]' ]
    logged_out
    [ ! -s "$T/syslog" ]
}

@test "建立後送一筆 notice" {
    create_one
    [ "$(wc -l < "$T/syslog")" -eq 1 ]
    line=$(cat "$T/syslog")
    [[ "$line" == '<13>'*" share-link: create to=王小明 ssid=$sid expire="*" by=$USER" ]]
    [[ "$line" != *https://* && "$line" != *"$code"* ]]
    grep -F '/dev/tcp/' "$T/log/timeout"
    grep -Fw 192.0.2.2 "$T/log/timeout"
    grep -Fw 514 "$T/log/timeout"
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
    [ "$(grep -c get_share_list "$C")" -eq 2 ]
    grep -w start=0 "$C"
    grep -w start=100 "$C"
    [ "$(grep -cw limit=100 "$C")" -eq 2 ]
    [ "$(wc -l < "$N/logins")" -eq 1 ]
    [ "$(wc -l < "$T/log/ssh")" -eq 1 ]
    logged_out
}

@test "依名稱撤銷並更新對應表與紀錄" {
    create_one
    rm "$N/logout"
    run share revoke 王小明
    [ "$status" -eq 0 ]
    [[ "$output" == *"已撤銷 王小明 的分享連結(ssid $sid)"* ]]
    [ "$(grep -c delete_share "$C")" -eq 1 ]
    [ "$(cat "$N/links.json")" = '[]' ]
    [ "$(stat -c %a "$DB")" = 600 ]
    [ ! -s "$DB" ]
    grep -E "revoke to=王小明 ssid=$sid expire=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}[+-][0-9]{4} by=$USER\$" "$T/syslog"
    [ "$(wc -l < "$N/logins")" -eq 2 ]
    [ "$(wc -l < "$T/log/ssh")" -eq 2 ]
    logged_out
}

@test "依 ssid 撤銷指定連結" {
    create_one
    other=$sid
    create_one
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
    [[ "$(cat "$C")" != *delete_share* ]]
}

@test "找不到名稱或 ssid 時不刪除" {
    seed 1
    run share revoke 王小明
    [ "$status" -ne 0 ]
    [[ "$output" == *"找不到 王小明 的連結"* ]]
    run share revoke "$(printf '%032x' 2)"
    [ "$status" -ne 0 ]
    [[ "$output" == *找不到這條連結* ]]
    [[ "$(cat "$C")" != *delete_share* ]]
}

@test "刪除後仍存在時保留對應表" {
    create_one
    touch "$N/delete-ignored"
    run share revoke 王小明
    [ "$status" -ne 0 ]
    [[ "$output" == *還在* ]]
    grep -F "$sid" "$DB"
    [[ "$(cat "$T/syslog")" != *revoke* ]]
}

@test "拒絕控制字元與形似 ssid 的名稱" {
    for name in $'王\t小明' $'王\n小明' $'王\r小明' '0123456789abcdef0123456789abcdef'; do
        run share create "$name"
        [ "$status" -ne 0 ]
        [ ! -e "$T/log/ssh" ]
    done
}

@test "密碼檔權限 644 時不連線" {
    chmod 644 "$T/password"
    run share create 王小明
    [ "$status" -ne 0 ]
    [ ! -e "$T/log/ssh" ]
}

@test "紀錄送出失敗仍顯示已建立的網址和密碼" {
    touch "$T/syslog-fail"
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
    grep -F "revoke to=王小明 ssid=$sid" "$T/syslog"
}
