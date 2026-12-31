#!/usr/bin/env bash
set -euo pipefail

die() {
    printf '錯誤:%s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'HELP'
用法:
  bash radius/share-link.sh [選項] create <新人名稱> [--days N]
  bash radius/share-link.sh [選項] list
  bash radius/share-link.sh [選項] revoke <新人名稱或ssid>
  bash radius/share-link.sh -h|--help

create 建立下載連結，list 列出連結，revoke 撤銷連結。
--config FILE 指定設定檔，預設為 ${XDG_CONFIG_HOME:-$HOME/.config}/nas_setup/share-link.conf
--days N 指定有效天數，須為正整數，預設 7
-h, --help 顯示說明

設定檔每行 KEY=VALUE
必填 NAS_SSH、NAS_USER、NAS_PW_FILE、SHARE_PATH、LINK_DB、SYSLOG_HOST
選填 SYSLOG_PORT(預設 514)、NAS_PYTHON(預設 /usr/local/Python3/bin/python3)
HELP
}

CONFIG=${XDG_CONFIG_HOME:-$HOME/.config}/nas_setup/share-link.conf
days=
args=()
while (($#)); do
    case $1 in
        -h|--help) usage; exit 0 ;;
        --config|--days)
            [[ -n ${2:-} ]] || die "$1 缺少值"
            case $1 in
                --config) CONFIG=$2 ;;
                --days) days=$2 ;;
            esac
            shift ;;
        --) shift; args+=("$@"); break ;;
        -*) die "未知選項 $1" ;;
        *) args+=("$1") ;;
    esac
    shift
done

action=${args[0]:-}
target=${args[1]:-}
case $action in
    create|revoke)
        [[ ${#args[@]} == 2 && -n $target && ! $target =~ [[:cntrl:]] ]] ||
            die "名稱不可為空或含控制字元"
        if [[ $action == create && $target =~ ^[0-9a-f]{32}$ ]]; then
            die "名稱不可與 ssid 格式相同"
        fi ;;
    list) [[ ${#args[@]} == 1 ]] || die "list 不接受名稱" ;;
    *) die "請指定 create、list 或 revoke，使用 --help 查看用法" ;;
esac

if [[ $action == create ]]; then
    days=${days:-7}
    [[ $days =~ ^[1-9][0-9]*$ ]] || die "天數須為正整數"
else
    [[ -z ${days:-} ]] || die "只有 create 能指定 --days"
    days=
fi

[[ -f $CONFIG && -r $CONFIG ]] || die "讀不到設定檔 $CONFIG"
conf_get() { sed -n "s/^$1=//p" < "$CONFIG" | tail -n1 | tr -d '\r'; }

NAS_SSH=$(conf_get NAS_SSH)
NAS_USER=$(conf_get NAS_USER)
password_file=$(conf_get NAS_PW_FILE)
SHARE_PATH=$(conf_get SHARE_PATH)
LINK_DB=$(conf_get LINK_DB)
SYSLOG_HOST=$(conf_get SYSLOG_HOST)
SYSLOG_PORT=$(conf_get SYSLOG_PORT)
SYSLOG_PORT=${SYSLOG_PORT:-514}
NAS_PYTHON=$(conf_get NAS_PYTHON)
NAS_PYTHON=${NAS_PYTHON:-/usr/local/Python3/bin/python3}

[[ $NAS_SSH =~ ^[A-Za-z0-9._@-]+$ && $NAS_SSH != -* ]] || die "NAS_SSH 格式錯誤"
[[ $NAS_USER =~ ^[A-Za-z0-9._-]+$ ]] || die "NAS_USER 格式錯誤"
[[ $SHARE_PATH == /* && ! $SHARE_PATH =~ [[:cntrl:]] ]] || die "SHARE_PATH 格式錯誤"
[[ $LINK_DB == /* && $LINK_DB != *..* && ! $LINK_DB =~ [[:cntrl:]] ]] || die "LINK_DB 格式錯誤"
[[ $SYSLOG_HOST =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || die "SYSLOG_HOST 格式錯誤"
if [[ ${SYSLOG_HOST,,} =~ ^(127(\.[0-9]{1,3}){3}|localhost(\.localdomain)?|0(\.0){3})$ ]]; then
    die "SYSLOG_HOST 不可是本機位址，請填 NAS 的區網 IP"
fi
[[ $SYSLOG_PORT =~ ^[1-9][0-9]{0,4}$ && $SYSLOG_PORT -le 65535 ]] || die "SYSLOG_PORT 格式錯誤"
[[ ! $NAS_PYTHON =~ [[:cntrl:]] && $NAS_PYTHON != -* ]] || die "NAS_PYTHON 格式錯誤"
[[ -n ${USER:-} && ! $USER =~ [[:cntrl:]] ]] || die "USER 格式錯誤"
[[ -f $password_file && -r $password_file ]] || die "讀不到管理員密碼檔"
mode=$(stat -L -c %a -- "$password_file") || die "密碼檔權限必須是 600"
[[ $mode == 600 ]] || die "密碼檔權限必須是 600"
admin_pw=
IFS= read -r admin_pw < "$password_file" || [[ -n $admin_pw ]] || die "密碼檔為空"
[[ -n $admin_pw ]] || die "密碼檔第一行為空"

share_pw=
if [[ $action == create ]]; then
    random=$(head -c 512 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')
    share_pw=${random:0:16}
    [[ ${#share_pw} == 16 ]] || die "產生分享密碼失敗"
fi

REMOTE=$(cat <<'NAS'
set -euo pipefail
umask 077
die() { printf '錯誤:%s\n' "$*" >&2; exit 1; }
for field in action user password code target days path db python creator syslog_host syslog_port; do
    IFS= read -r "$field" || die "讀取參數失敗"
done
if [[ $action == create ]]; then
    dir=$(dirname "$db")
    [[ -d $dir && -w $dir && -x $dir ]] || die "對應表目錄不存在或無法寫入"
    [[ ! -L $db && ( ! -e $db || ( -f $db && -w $db ) ) ]] || die "對應表不是可寫入的一般檔案"
fi

xml_field() {
    local v
    v=$(sed -n "s:.*<$1>\(.*\)</$1>.*:\1:p" <<< "$xml" | head -n1)
    v="${v#<![CDATA[}"
    printf '%s' "${v%]]>}"
}

base=https://127.0.0.1/cgi-bin
encoded=$(printf %s "$password" | base64 | tr -d '\n' | sed 's/+/%2B/g;s|/|%2F|g;s/=/%3D/g')
xml=$(printf 'user=%s&pwd=%s&remme=0&serviceKey=1' "$user" "$encoded" |
    curl -q -sk --max-time 30 --data @- "$base/authLogin.cgi") || die "登入 NAS 失敗($user),不重試"
unset password encoded
if [[ $(xml_field authPassed) != 1 ]]; then
    if [[ $(xml_field need_2sv) == 1 || $(xml_field need_2_step_verification) == 1 ]]; then
        die "帳號開了兩步驟驗證，這個腳本不支援"
    fi
    die "登入 NAS 失敗($user),不重試"
fi
sid=$(xml_field authSid)
[[ $sid =~ ^[A-Za-z0-9]+$ ]] || die "登入 NAS 回傳的 SID 無效"

program=$(cat <<'PY'
import datetime
import fcntl
import json
import os
import re
import socket
import subprocess
import sys
import time

action, target, days, path, db, creator, syslog_host, syslog_port = sys.argv[1:]
sid = sys.stdin.buffer.readline().decode().rstrip("\n")
ssid_pattern = re.compile("[0-9a-f]{32}")

def fail(message):
    sys.exit("錯誤:" + message)

def request(func, data):
    url = "https://127.0.0.1/cgi-bin/filemanager/utilRequest.cgi?func={}&sid={}".format(func, sid)
    lines = []
    for option, value in [("url", url), *data]:
        if "\n" in value or "\r" in value:
            fail("請求參數不可含換行")
        value = value.replace("\\", "\\\\").replace('"', '\\"')
        lines.append('{} = "{}"\n'.format(option, value))
    return subprocess.check_output(["curl", "-q", "-sk", "--max-time", "30", "-K", "-"],
                                   input="".join(lines).encode())

def current_links(urls=None):
    links = {}
    start = 0
    while True:
        body = "start={}&limit=100&sort=filename&dir=ASC".format(start)
        page = json.loads(request("get_share_list", [("data", body)]))
        total, rows = int(page["total"]), page.get("datas")
        if rows is None and total == 0:
            rows = []
        if total < 0 or not isinstance(rows, list) or page.get("status", 1) != 1:
            fail("讀取分享清單失敗")
        for row in rows:
            key = row["ssid"]
            if not ssid_pattern.fullmatch(key):
                fail("分享清單含無效 ssid")
            if urls is not None:
                urls[key] = row.get("download_link")
            expiry = row.get("expire_time")
            links[key] = (None if expiry in (None, "") else int(expiry), row.get("filename"))
        if len(links) == total:
            return links
        if not rows or start + 100 >= total:
            fail("分享清單不完整")
        start += 100

def delete(key):
    try:
        request("delete_share", [("data", "file_total=1&ssids=" + key)])
    except subprocess.CalledProcessError:
        pass
    try:
        remaining = current_links()
    except (SystemExit, Exception):
        if action == "create":
            raise
        return False
    if key in remaining:
        fail("刪除後連結還在 " + key)
    return True

def read_rows():
    try:
        with open(db, encoding="utf-8") as source:
            return source.readlines()
    except FileNotFoundError:
        return []

def save(key, new_row=None):
    directory = os.open(os.path.dirname(db), os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(directory, fcntl.LOCK_EX)
        rows = read_rows()
        tmp = subprocess.check_output(["mktemp", db + ".XXXXXX"]).decode().rstrip("\n")
        try:
            with open(tmp, "w", encoding="utf-8") as out:
                for row in rows:
                    if new_row or not row.startswith(key + "\t"):
                        print(row.rstrip("\n"), file=out)
                if new_row:
                    print(new_row, file=out)
            subprocess.check_call(["chmod", "600", tmp])
            subprocess.check_call(["mv", "-f", tmp, db])
            if subprocess.check_output(["stat", "-c", "%a", db]).strip() != b"600":
                raise OSError()
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)
    finally:
        os.close(directory)

def notify(name, key, expiry, unconfirmed=False, status=None):
    try:
        expires = "-"
        if type(expiry) is int:
            try:
                expires = datetime.datetime.fromtimestamp(expiry).astimezone().strftime("%Y-%m-%dT%H:%M:%S%z")
            except (OverflowError, OSError, ValueError):
                pass
        stamp = time.strftime("%b %e %H:%M:%S")
        host = socket.gethostname().split(".")[0]
        msg = "{} to={} ssid={} expire={}".format(action, name or "-", key, expires)
        if unconfirmed:
            status = "unconfirmed"
        if status:
            msg += " status=" + status
        line = "<13>{} {} share-link: {} by={}\n".format(stamp, host, msg, creator)
        with socket.create_connection((syslog_host, int(syslog_port)), timeout=5) as conn:
            conn.sendall(line.encode())
        return "ok"
    except Exception:
        return "fail"

def create():
    code = sys.stdin.buffer.read().decode()
    fields = ["link_name=" + target, "option=1", "ssl=true", "access_enabled=true",
              "access_code=" + code, "file_total=1", "c=1", "file_name=" + path,
              "valid_duration=period_of_time", "day=" + days, "hour=0",
              "host_type=https:/", "port=443", "ht=11"]
    before = current_links()
    result = json.loads(request("get_share_link", [("data-urlencode", field) for field in fields]))
    key = result.get("ssid")
    links = result.get("links")
    candidates = [key]
    if isinstance(links, list):
        candidates.extend(link.get("ssid") for link in links if isinstance(link, dict))
    valid = dict.fromkeys(s for s in candidates if isinstance(s, str) and ssid_pattern.fullmatch(s))
    new_ssids = [s for s in valid if s not in before]
    reason = "建立分享連結失敗"
    expiry = result.get("expire_time")
    try:
        if key not in new_ssids or not isinstance(links, list) or len(links) != 1:
            raise ValueError()
        link = links[0]
        url = result.get("host") or link["link_url"]
        if (link["ssid"] != key or link["filename"] != path or link["link_url"] != url or
                not url.startswith("https://") or "/smartshare/" not in url or
                not url.isprintable() or
                result["status"] != 1 or str(result["option"]) != "1" or
                type(expiry) is not int or abs(expiry - (time.time() + int(days) * 86400)) > 3600):
            raise ValueError()
        after_urls = {}
        current_links(after_urls)
        if after_urls.get(key) != url:
            raise ValueError()
        reason = "寫入對應表或檢查權限失敗"
        save(key, "{}\t{}\t{}\t{}\t{}".format(key, target, int(time.time()), expiry, creator))
    except (Exception, SystemExit):
        if not new_ssids:
            if result.get("status") == 0 and not valid:
                fail(reason)
            notify(target, "-", expiry, unconfirmed=True)
            fail("{}，找不到本次新建的連結，無法確認是否已撤回".format(reason))
        unconfirmed = []
        for ssid in new_ssids:
            try:
                delete(ssid)
            except (Exception, SystemExit):
                unconfirmed.append(ssid)
        if not (isinstance(key, str) and ssid_pattern.fullmatch(key)):
            for ssid in new_ssids:
                if ssid not in unconfirmed:
                    notify(target, ssid, expiry, status="rolledback")
        if unconfirmed:
            for ssid in unconfirmed:
                notify(target, ssid, expiry, unconfirmed=True)
            fail("{}，無法確認是否已撤回連結 {}".format(reason, ", ".join(unconfirmed)))
        fail("{}，撤回連結 {}".format(reason, ", ".join(new_ssids)))
    logged = notify(target, key, expiry)
    print(logged, key, expiry, url, sep="\t")

def list_or_revoke():
    links = {key: expiry for key, (expiry, filename) in current_links().items() if filename == path}
    names = {}
    for row in read_rows():
        key, name, _, _, _ = row.rstrip("\n").split("\t")
        names[key] = name
    if action == "list":
        for key, expiry in links.items():
            print(key, expiry, names.get(key, ""), sep="\t")
        return
    if ssid_pattern.fullmatch(target):
        key = target
        if key not in links:
            fail("找不到這條連結")
    else:
        matches = [k for k in links if names.get(k) == target]
        if not matches:
            fail("找不到 {} 的連結".format(target))
        if len(matches) > 1:
            for k in matches:
                print(k, "到期", "無期限" if links[k] is None else datetime.datetime.fromtimestamp(links[k]), file=sys.stderr)
            fail("有多條同名連結，請改用 ssid 撤銷")
        key = matches[0]
    if delete(key):
        try:
            save(key)
            status = "ok"
        except Exception:
            status = "dbfail"
    else:
        status = "unconfirmed"
    name = names.get(key, "")
    logged = notify(name, key, links[key], status == "unconfirmed")
    print(logged, key, links[key], name, status, sep="\t")

try:
    if action == "create":
        create()
    else:
        list_or_revoke()
except Exception:
    fail("建立分享連結失敗" if action == "create" else "讀取清單或操作分享連結失敗")
PY
)
printf '%s\n%s' "$sid" "$code" | LC_ALL=C PYTHONUTF8=1 "$python" -c "$program" "$action" "$target" "$days" "$path" "$db" "$creator" "$syslog_host" "$syslog_port"
NAS
)

B64=$(printf %s "$REMOTE" | base64 | tr -d '\n')
result=$(printf '%s\n' "$action" "$NAS_USER" "$admin_pw" "$share_pw" "$target" "$days" \
    "$SHARE_PATH" "$LINK_DB" "$NAS_PYTHON" "$USER" "$SYSLOG_HOST" "$SYSLOG_PORT" |
    ssh -T "$NAS_SSH" "bash -c \"\$(printf %s $B64 | base64 -d)\"") || die "NAS 操作失敗"
unset admin_pw

notify_status=0
if [[ $action != list ]]; then
    logged=${result%%$'\t'*}
    result=${result#*$'\t'}
    if [[ $logged == fail ]]; then
        printf '警告:syslog 送不出去(%s:%s)\n' "$SYSLOG_HOST" "$SYSLOG_PORT" >&2
        notify_status=1
    fi
fi

case $action in
    create)
        ssid=${result%%$'\t'*}
        result=${result#*$'\t'}
        expiry=${result%%$'\t'*}
        url=${result#*$'\t'}
        printf '已建立 %s 的分享連結\n網址:%s\n密碼:%s\n到期:%s\nssid:%s\n' \
            "$target" "$url" "$share_pw" "$(date -d "@$expiry" '+%Y-%m-%d %H:%M')" "$ssid" ;;
    list)
        if [[ -z $result ]]; then
            echo '目前沒有分享連結'
            exit 0
        fi
        printf '到期\t發給誰\tssid\n'
        while IFS=$'\t' read -r ssid expiry name; do
            if [[ $expiry == None ]]; then
                expiry=無期限
            else
                expiry=$(date -d "@$expiry" '+%Y-%m-%d %H:%M')
            fi
            printf '%s\t%s\t%s\n' "$expiry" "${name:-(未記錄)}" "$ssid"
        done <<< "$result" ;;
    revoke)
        ssid=${result%%$'\t'*}
        status=${result##*$'\t'}
        name=${result#*$'\t'*$'\t'}
        name=${name%$'\t'*}
        if [[ $status != unconfirmed ]]; then
            printf '已撤銷 %s 的分享連結(ssid %s)\n' "${name:-(未記錄)}" "$ssid"
        fi
        case $status in
            dbfail) die "已撤銷 $ssid，但更新對應表失敗" ;;
            unconfirmed) die "已送出撤銷 $ssid，但無法確認是否已刪除" ;;
        esac ;;
esac
exit "$notify_status"
