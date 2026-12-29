#!/bin/bash
set -u
PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

TAG=fix-homes
HOMES=/share/homes
GID=""
SKIP=" admin "
SYSLOG_HOST=""
SYSLOG_PORT=514

usage() {
    cat <<'EOF'
用法:fix-homes.sh --gid GID [--homes DIR] [--skip NAME]... [--syslog-host HOST] [--syslog-port PORT]

把 DIR(預設 /share/homes)第一層、群組是 GID 的家目錄,ACL 的 group:: 與 default:group:: 改成 ---。
已經是 --- 的不動,可以重複執行。不遞迴。
DIR 先換成實際路徑(readlink -f),符號連結不直接交給 getfacl/setfacl。
DIR 本身有 group:GID 而且不是 --x 時改回 --x(只能穿越,列不出別人的家目錄);
QTS 存共用資料夾的 NFS 或權限設定時會把它改回網頁上的唯讀(r-x)。
跳過:admin、--skip 指定的帳號(可重複)、@ 或 . 開頭、符號連結、一般檔案、群組不是 GID 的。
有修改或失敗才寫 syslog(tag fix-homes):給 --syslog-host 就用 TCP 直接送到該主機(預設埠 514),
沒給就用 logger。syslog 送不出去只在 stderr 警告,照樣修改。
最後印出「N changed」。有家目錄修改失敗時結束碼 1,參數錯誤時 2。
EOF
}

die() { echo "fix-homes: $*" >&2; exit 2; }

log() {
    local pri="$1" msg="$2" code=13 ts host
    [ "$pri" = err ] && code=11
    if [ -z "$SYSLOG_HOST" ]; then
        logger -t "$TAG" -p "user.$pri" "$msg" || echo "fix-homes: logger 失敗" >&2
        return 0
    fi
    ts="$(LC_ALL=C date '+%b %e %H:%M:%S')"
    host="$(hostname 2>/dev/null || uname -n)"
    if ! { printf '<%s>%s %s %s: %s\n' "$code" "$ts" "$host" "$TAG" "$msg" > "/dev/tcp/$SYSLOG_HOST/$SYSLOG_PORT"; } 2>/dev/null; then
        echo "fix-homes: syslog 送不出去($SYSLOG_HOST:$SYSLOG_PORT)" >&2
    fi
    return 0
}

perm() { printf '%s\n' "$1" | sed -n "s/^$2::\([-rwx]\{3\}\).*/\1/p"; }

rootacl() { getfacl -pnE -- "$HOMES" 2>/dev/null | awk '/^$/ {exit} NR > 1 && /^# file:/ {exit} {print}'; }

while [ $# -gt 0 ]; do
    case "$1" in
        --gid)         GID="${2:-}"; shift 2 || die "--gid 要給值" ;;
        --homes)       HOMES="${2:-}"; shift 2 || die "--homes 要給值" ;;
        --skip)        [ -n "${2:-}" ] || die "--skip 要給值"; SKIP="$SKIP$2 "; shift 2 ;;
        --syslog-host) SYSLOG_HOST="${2:-}"; shift 2 || die "--syslog-host 要給值" ;;
        --syslog-port) SYSLOG_PORT="${2:-}"; shift 2 || die "--syslog-port 要給值" ;;
        -h|--help)     usage; exit 0 ;;
        *)             die "不認得的參數:$1(看 --help)" ;;
    esac
done

case "$GID" in ''|*[!0-9]*) die "--gid 要給數字 gid" ;; esac
case "$SYSLOG_PORT" in ''|*[!0-9]*) die "--syslog-port 要是數字" ;; esac
[ -d "$HOMES" ] || die "找不到家目錄資料夾 $HOMES"
HOMES="$(readlink -f "$HOMES")" && [ -d "$HOMES" ] && [ ! -L "$HOMES" ] || die "找不到家目錄資料夾的實際路徑"

changed=0
failed=0
ra="$(rootacl)"
rg="$(printf '%s\n' "$ra" | sed -n "s/^group:$GID:\([-rwx]\{3\}\).*/\1/p")"
if [ -n "$rg" ] && [ "$rg" != --x ]; then
    if setfacl -m "g:$GID:--x" -- "$HOMES" 2>/dev/null && rootacl | grep -qx "group:$GID:--x"; then
        changed=$((changed + 1))
        echo "fixed root: group:$GID:$rg -> --x"
        log notice "fixed root $HOMES: group:$GID:$rg -> --x"
    else
        echo "fix-homes: $HOMES 本身修改失敗(group:$GID:$rg)" >&2
        log err "failed root $HOMES: group:$GID:$rg"
        failed=$((failed + 1))
    fi
fi
for p in "$HOMES"/*; do
    name="${p##*/}"
    case "$name" in @*|.*) continue ;; esac
    [ -L "$p" ] && continue
    [ -d "$p" ] || continue
    case "$SKIP" in *" $name "*) continue ;; esac
    [ "$(stat -c %g "$p")" = "$GID" ] || continue
    if ! a="$(getfacl -cpnE -- "$p" 2>/dev/null)"; then
        echo "fix-homes: 讀不到 $name 的 ACL" >&2
        log err "failed $name: getfacl"
        failed=$((failed + 1))
        continue
    fi
    g="$(perm "$a" group)"
    dg="$(perm "$a" default:group)"
    [ "$g" = --- ] && [ "$dg" = --- ] && continue
    old="group::${g:-none} default:group::${dg:-none}"
    if setfacl -m g::---,d:g::--- -- "$p" 2>/dev/null; then
        a="$(getfacl -cpnE -- "$p" 2>/dev/null)"
        if [ "$(perm "$a" group)" = --- ] && [ "$(perm "$a" default:group)" = --- ]; then
            changed=$((changed + 1))
            echo "fixed $name: $old -> ---"
            log notice "fixed $name: $old -> ---"
            continue
        fi
    fi
    echo "fix-homes: $name 修改失敗($old)" >&2
    log err "failed $name: $old"
    failed=$((failed + 1))
done

echo "fix-homes: $changed changed, $failed failed"
[ "$failed" -eq 0 ]
