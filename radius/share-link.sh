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

program=$(cat <<'PY'
NAS
cat "$(dirname "$0")/share_link.py" || exit 1
cat <<'NAS'
PY
)
printf '%s\n%s' "$password" "$code" | LC_ALL=C PYTHONUTF8=1 "$python" -c "$program" "$user" "$action" "$target" "$days" "$path" "$db" "$creator" "$syslog_host" "$syslog_port"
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
