#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
安裝、移除、檢查 NAS 上的 DHCP 小幫手。裝好之後 add-host.sh 新增或移除 DHCP 保留
不用登入 NAS 網頁，也不用密碼和兩步驟驗證碼。

用法:
  bash nas-dhcp-helper.sh [選項] install     安裝或更新(要 NAS 管理帳號的 sudo 密碼，只有這一步要)
  bash nas-dhcp-helper.sh [選項] uninstall   移除排程和小幫手資料夾(也要 sudo 密碼)
  bash nas-dhcp-helper.sh [選項] status      唯讀檢查:權限、腳本與 repo 相同、排程一行、最近有執行

選項:
  --config FILE              站點設定檔，和 add-host.sh 用同一份(預設 ADD_HOST_CONF,
                             沒有的話是 repo 上一層的 conf/add-host.conf)
  --sudo-password-file FILE  sudo 密碼檔(權限 600);沒給就在終端機輸入
  -h, --help                 顯示這份說明

設定檔要有 NAS_SSH、HELPER_DIR(小幫手資料夾，上層要只有 root 可寫)、HELPER_NET(像 192.0.2)、
HELPER_RANGE(可以保留的號碼範圍，像 4-149);EXCLUDE 的號碼不能保留。
install 會先把 crontab 與 DHCP 設定備份到 NAS 的 /share/nas-backup/root-cron-backup/。
同一份設定再跑一次 install 不會改排程與腳本(每次仍會留一份備份)。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="${ADD_HOST_CONF:-}"
PW_FILE=""
CMD=""
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage 0 ;;
        --config) CONFIG="${2:?--config 要給值}"; shift 2 ;;
        --sudo-password-file) PW_FILE="${2:?--sudo-password-file 要給值}"; shift 2 ;;
        install|uninstall|status) [ -z "$CMD" ] || usage 1; CMD="$1"; shift ;;
        *) die "不認得的參數:$1(請看 --help)" ;;
    esac
done
[ -n "$CMD" ] || usage 1

[ -n "$CONFIG" ] || CONFIG="$(cd "$HERE/../.." && pwd)/conf/add-host.conf"
[ -r "$CONFIG" ] || die "讀不到設定檔:$CONFIG"
declare -A C=()
n=0
while IFS= read -r line || [ -n "$line" ]; do
    n=$((n+1))
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=([A-Za-z0-9._@:/,~\ *?=+%-]*)$ ]] || die "設定檔第 ${n} 行格式不對:$line"
    v="${BASH_REMATCH[2]}"
    while [[ "$v" == *" " ]]; do v="${v% }"; done
    C["${BASH_REMATCH[1]}"]="$v"
done < "$CONFIG"
for k in NAS_SSH HELPER_DIR HELPER_NET HELPER_RANGE; do
    [ -n "${C[$k]:-}" ] || die "設定檔缺少 $k"
done
: "${C[DHCP_IF]:=eth0}"
: "${C[DHCP_CONF]:=/etc/config/nm_dhcpd.conf}"
: "${C[DHCPD_CONF]:=/etc/dhcp/dhcpd_${C[DHCP_IF]}.conf}"
: "${C[DHCPD_BIN]:=/usr/local/sbin/dhcpd}"
: "${C[DHCPD_PID]:=/var/lib/dhcpd/${C[DHCP_IF]}.pid}"
: "${C[SYSLOG_HOST]:=}"
: "${C[SYSLOG_PORT]:=514}"
: "${C[EXCLUDE]:=}"
[[ "${C[NAS_SSH]}" =~ ^[A-Za-z0-9_][A-Za-z0-9._@-]*$ ]] || die "設定檔的 NAS_SSH 不正確"
for k in HELPER_DIR DHCP_CONF DHCPD_CONF DHCPD_BIN DHCPD_PID; do
    [[ "${C[$k]}" =~ ^/[A-Za-z0-9._/-]+$ ]] && [[ "/${C[$k]}/" != */../* ]] || die "設定檔的 $k 要是絕對路徑，只能有英數字和 ._/-:${C[$k]}"
done
[[ "${C[HELPER_NET]}" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || die "設定檔的 HELPER_NET 要像 192.0.2"
for o in "${BASH_REMATCH[@]:1}"; do [ "$((10#$o))" -le 255 ] || die "設定檔的 HELPER_NET 不正確"; done
[[ "${C[HELPER_RANGE]}" =~ ^([0-9]{1,3})-([0-9]{1,3})$ ]] || die "設定檔的 HELPER_RANGE 要像 4-149"
MIN=$((10#${BASH_REMATCH[1]})); MAX=$((10#${BASH_REMATCH[2]}))
[ "$MIN" -ge 1 ] && [ "$MAX" -le 254 ] && [ "$MIN" -le "$MAX" ] || die "設定檔的 HELPER_RANGE 要在 1~254,起點不大於終點"
[[ "${C[DHCP_IF]}" =~ ^[A-Za-z0-9._-]+$ ]] || die "設定檔的 DHCP_IF 不正確"
[[ "${C[EXCLUDE]}" =~ ^[0-9,\ ]*$ ]] || die "設定檔的 EXCLUDE 只能是數字和逗號"
[ -z "${C[SYSLOG_HOST]}" ] || [[ "${C[SYSLOG_HOST]}" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || die "設定檔的 SYSLOG_HOST 不正確"
[[ "${C[SYSLOG_PORT]}" =~ ^[0-9]{1,5}$ ]] || die "設定檔的 SYSLOG_PORT 要是數字"
if [ -n "$PW_FILE" ]; then
    [ -r "$PW_FILE" ] || die "讀不到密碼檔:$PW_FILE"
    case "$(stat -c %a "$PW_FILE")" in 600|400) ;; *) die "密碼檔的權限要是 600(chmod 600 $PW_FILE)" ;; esac
fi

D="${C[HELPER_DIR]}"
ROOT="$HERE/nas-dhcp-helper-root.sh"
INNER="$HERE/nas-dhcp-helper-install.sh"
rssh() { ssh -o BatchMode=yes -o ConnectTimeout=10 "${C[NAS_SSH]}" "$@"; }
sha() { sha256sum < "$1" | cut -d' ' -f1; }

REQ_UID="$(rssh 'id -u' | tr -dc '0-9')" || die "連不到 NAS(ssh ${C[NAS_SSH]})"
[ -n "$REQ_UID" ] || die "讀不到 NAS 帳號的 uid"

WORK="$(mktemp -d)"; chmod 700 "$WORK"
STAGE=""
STAGE_RE='^/tmp/nas-dhcp-helper\.[A-Za-z0-9]+$'
cleanup() {
    if [[ "$STAGE" =~ $STAGE_RE ]]; then rssh "rm -rf $STAGE" 2>/dev/null || true; fi
    rm -rf "$WORK"
}
trap cleanup EXIT

PROTECT=""
IFS=', ' read -ra ex <<< "${C[EXCLUDE]}"
for o in "${ex[@]+"${ex[@]}"}"; do
    [ -n "$o" ] || continue
    [[ "$o" =~ ^[0-9]{1,3}$ ]] && [ "$((10#$o))" -ge 1 ] && [ "$((10#$o))" -le 254 ] || die "設定檔的 EXCLUDE 每一項要是 1~254 的數字:$o"
    PROTECT="${PROTECT:+$PROTECT,}$((10#$o))"
done

{
    echo "DIR=$D"
    echo "IFACE=${C[DHCP_IF]}"
    echo "NET=${C[HELPER_NET]}"
    echo "MIN=$MIN"
    echo "MAX=$MAX"
    echo "PROTECT=$PROTECT"
    echo "REQ_UID=$REQ_UID"
    echo "SYSLOG_HOST=${C[SYSLOG_HOST]}"
    echo "SYSLOG_PORT=${C[SYSLOG_PORT]}"
    echo "NM_CONF=${C[DHCP_CONF]}"
    echo "DHCPD_CONF=${C[DHCPD_CONF]}"
    echo "DHCPD_BIN=${C[DHCPD_BIN]}"
    echo "DHCPD_PID=${C[DHCPD_PID]}"
} > "$WORK/helper.conf"

if [ "$CMD" = status ]; then
    rc=0
    rssh "bash -s -- status $D $(sha "$ROOT") $REQ_UID $(sha "$WORK/helper.conf")" < "$INNER" || rc=$?
    exit "$rc"
fi

st_out="$(rssh 'mktemp -d /tmp/nas-dhcp-helper.XXXXXX')" || die "沒辦法在 NAS 上建立暫存資料夾"
[[ "$st_out" =~ $STAGE_RE ]] || die "NAS 回傳的暫存資料夾格式不正確(登入訊息或其他輸出混在一起?),沒有安裝"
STAGE="$st_out"
rssh "cat > $STAGE/nas-dhcp-helper-root.sh" < "$ROOT"
rssh "cat > $STAGE/helper.conf" < "$WORK/helper.conf"
rssh "cat > $STAGE/nas-dhcp-helper-install.sh" < "$INNER"

if [ "$CMD" = install ]; then
    args="install $STAGE $(sha "$ROOT") $(sha "$WORK/helper.conf")"
else
    args="uninstall $D"
fi
BOOT='f=$1; h=$2; shift 2; s=$(cat -- "$f" && echo x) || exit 1; s=${s%x}; [ "$(printf %s "$s" | sha256sum | cut -d" " -f1)" = "$h" ] || { echo "nas-dhcp-helper: 暫存的安裝腳本和送出前的 sha256 不同，不執行" >&2; exit 1; }; exec /bin/bash -c "$s" nas-dhcp-helper-install.sh "$@"'
run="/bin/bash -c '$BOOT' nas-dhcp-helper-boot $STAGE/nas-dhcp-helper-install.sh $(sha "$INNER") $args"
rc=0
if [ -n "$PW_FILE" ]; then
    rssh "sudo -S -p '' $run" < "$PW_FILE" || rc=$?
else
    echo "接下來會在 NAS 上用 sudo 執行，請輸入 NAS 管理帳號的密碼"
    ssh -t -o ConnectTimeout=10 "${C[NAS_SSH]}" "sudo $run" || rc=$?
fi
[ "$rc" = 0 ] || die "$CMD 沒有完成(結束碼 $rc);sudo 密碼錯會失敗，不要一直重試，NAS 會記錄登入失敗"
if [ "$CMD" = install ]; then
    echo "安裝好了。小幫手每分鐘由 root 排程執行，第一次執行後可以用 status 檢查"
fi
