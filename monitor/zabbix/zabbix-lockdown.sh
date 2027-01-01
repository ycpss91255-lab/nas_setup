#!/bin/sh
set -efu
export LC_ALL=C
yes=no
if [ "${1-}" = --yes ]; then yes=yes; shift; fi
target=${1-}
if [ "${2-}" = --yes ]; then yes=yes; shift; fi
case "$target" in
    ''|[.-]*|*[!a-zA-Z0-9_.-]*) echo "帳號格式錯誤" >&2; exit 2 ;;
esac
[ "$#" = 1 ] && [ "${#target}" -le 64 ] || exit 2
case "$(printf %s "$target" | tr A-Z a-z)" in
    admin|guest|zbx-provision) echo "拒絕處理保留帳號" >&2; exit 1 ;;
esac

DOCKER=${DOCKER:-$(getcfg container-station Install_Path -f /etc/config/qpkg.conf)/bin/docker}
ZABBIX_DIR=${ZABBIX_DIR:-$(cd "$(dirname "$0")" && pwd)}
ENTRY=${ENTRY:-zabbix-https zabbix-https-frontend}
SETUP=${SETUP:-zabbix-setup}
DB=${DB:-zabbix-db}
NETWORK=${NETWORK:-zabbix_default}
ENTRY_TIMEOUT=${ENTRY_TIMEOUT:-120}
lock=$ZABBIX_DIR/.zabbix-lockdown.lock
password=$ZABBIX_DIR/secrets/admin_password
cli=$ZABBIX_DIR/zabbix-revoke.py
reverse=
for entry in $ENTRY; do reverse="$entry $reverse"; done
step=預查
owned=no
closing=no
done_ok=no
rc=0

finish() {
    trap - EXIT
    trap '' INT TERM HUP
    set +e
    if [ "$done_ok" != yes ]; then
        rc=1
        if [ "$closing" = yes ]; then
            "$DOCKER" stop $ENTRY || echo "請立即確認入口已關閉" >&2
        fi
        echo "停在 $step，排除問題後重跑 sh '$0' '$target'" >&2
        echo "確認無虞後手動開啟入口：'$DOCKER' start $reverse" >&2
    fi
    if [ "$owned" = yes ]; then rm -f "$lock/pid"; rmdir "$lock"; fi
    exit "$rc"
}
trap finish EXIT
trap 'exit 1' INT TERM HUP

[ -n "$reverse" ] && [ -f "$cli" ] && [ -r "$cli" ] && [ -f "$password" ] && [ -r "$password" ] && [ -s "$password" ] || exit 1
case "$ENTRY_TIMEOUT" in ''|*[!0-9]*) exit 1 ;; esac
if [ -z "${SYSLOG_HOST:-}" ]; then
    SYSLOG_HOST=$(sed -n 's/^SYSLOG_HOST=//p' "$ZABBIX_DIR/alert.env")
fi
[ -n "$SYSLOG_HOST" ] || { echo "請設定 SYSLOG_HOST" >&2; exit 1; }
export SYSLOG_HOST
image=$("$DOCKER" inspect -f '{{.Image}}' "$SETUP")
[ -n "$image" ] || exit 1
[ "$("$DOCKER" inspect -f '{{.State.Running}}' "$DB")" = true ] || exit 1
for entry in $ENTRY; do "$DOCKER" inspect "$entry" >/dev/null; done
echo "將暫時關閉 Zabbix 網頁，撤銷全部 token 並停用其他本機帳號。所有人都會被登出，要重新登入。"
if [ "$yes" != yes ]; then
    printf '請輸入帳號 %s 確認：' "$target"
    IFS= read -r answer
    [ "$answer" = "$target" ] || exit 1
fi

step=取得執行鎖
if ! mkdir "$lock" 2>/dev/null; then
    pid=$(cat "$lock/pid" 2>/dev/null || true)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        echo "已有程序 $pid 執行中。確認不是本工具時，執行 rm -r '$lock' 後重跑" >&2
        exit 1
    fi
    rm -f "$lock/pid"
    rmdir "$lock"
    mkdir "$lock"
fi
owned=yes
echo "$$" > "$lock/pid"

phase() {
    step="lockdown $1"
    "$DOCKER" run --rm --network "$NETWORK" -e SYSLOG_HOST -e ZBX_ENTRY_CLOSED=1 \
        -v "$cli:/revoke.py:ro" -v "$password:/admin_password:ro" \
        "$image" python3 -u /revoke.py --password-file /admin_password lockdown "$1" "$target" || {
        result=$?
        [ "$result" = 4 ] || exit 1
        rc=4
    }
}

setup() {
    step="setup $1"
    "$DOCKER" start -a "$SETUP"
    code=$("$DOCKER" inspect -f '{{.State.ExitCode}}' "$SETUP")
    [ "$code" = 0 ] || exit 1
}

psql() {
    "$DOCKER" exec "$DB" psql -U zabbix -d zabbix -X -v ON_ERROR_STOP=1 "$@"
}

step=關閉入口
start=$(date +%s)
closing=yes
"$DOCKER" stop $ENTRY
for entry in $ENTRY; do
    running=$("$DOCKER" inspect -f '{{.State.Running}}' "$entry")
    [ "$running" = false ] || exit 1
done
phase prepare
setup 1
phase clean
step=清除工作階段
psql -c 'DELETE FROM sessions'
setup 2
phase verify
step=確認工作階段
count=$(psql -Atc "SELECT count(*) FROM sessions s
    LEFT JOIN users u ON u.userid = s.userid
    WHERE u.username IS DISTINCT FROM 'Admin'")
[ "$count" = 0 ] || exit 1
for entry in $reverse; do
    step="啟動 $entry"
    "$DOCKER" start "$entry"
    deadline=$(( $(date +%s) + ENTRY_TIMEOUT ))
    while :; do
        state=$("$DOCKER" inspect -f '{{if .State.Running}}{{if .State.Health}}{{.State.Health.Status}}{{else}}running{{end}}{{else}}stopped{{end}}' "$entry")
        case "$state" in
            healthy|running) break ;;
            starting|unhealthy) [ "$(date +%s)" -lt "$deadline" ] || exit 1; sleep 1 ;;
            *) exit 1 ;;
        esac
    done
done
echo "入口已開啟，關閉 $(( $(date +%s) - start )) 秒"
if [ "$rc" = 4 ]; then echo "警告：部分 syslog 未送達，請保存紀錄"; fi
done_ok=yes
