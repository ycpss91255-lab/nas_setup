#!/bin/sh
set -eu
set -f

usage() {
    cat <<'TXT'
更換 CoreDNS 的上游 DNS(Corefile 最後 `. { }` 區塊的 forward),改完重新啟動 dns 容器。
實驗室名稱、公司網域的區塊不動。

用法(在 NAS 上，用管理員執行):
  sh set-upstream.sh --upstream "<IP> [<IP>...]" [--corefile <檔案>] [--container <名稱>] [--no-restart] [--dry-run]
  sh set-upstream.sh restore [--corefile <檔案>] [--container <名稱>] [--no-restart] [--dry-run]

  restore        還原檔名排序最後一份備份，成功後刪除該份備份
  --upstream     新的上游 DNS,可以多個(用空白隔開)
  --corefile     預設 /share/Container/dns/Corefile
  --container    預設 dns
  --no-restart   只改檔案，不重新啟動容器
  --dry-run      只顯示差異，不改檔案
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }

COREFILE=/share/Container/dns/Corefile
CONTAINER=dns
UPSTREAM=""
RESTART=1
DRY=0
HAVE_UP=0
RESTORE=0
[ "${1:-}" != restore ] || { RESTORE=1; shift; }
while [ $# -gt 0 ]; do
    case "$1" in
        --upstream) [ $# -ge 2 ] || die "--upstream 要給值"; UPSTREAM="$2"; HAVE_UP=1; shift 2 ;;
        --corefile) [ $# -ge 2 ] || die "--corefile 要給值"; COREFILE="$2"; shift 2 ;;
        --container) [ $# -ge 2 ] || die "--container 要給值"; CONTAINER="$2"; shift 2 ;;
        --no-restart) RESTART=0; shift ;;
        --dry-run) DRY=1; shift ;;
        -h|--help) usage 0 ;;
        *) die "不認得的參數:$1(請看 --help)" ;;
    esac
done
[ "$RESTORE" -ne "$HAVE_UP" ] || usage
case "$CONTAINER" in *[!A-Za-z0-9_.-]*|"") die "容器名稱不合法:$CONTAINER" ;; esac
[ -f "$COREFILE" ] || die "找不到 $COREFILE"

replace_corefile() {
    cp -p "$COREFILE" "$2"
    cat "$1" > "$2"
    mv -f "$2" "$COREFILE"
}

restart_failed() {
    if [ "$RESTORE" -eq 1 ]; then
        die "$1，檔案已還原，備份保留於 $bak，請排除問題後重跑 restore"
    fi
    die "$1，請查看容器紀錄，要還原就把 $bak 複製回 $COREFILE 再重新啟動"
}

restart() {
    [ "$RESTART" -eq 1 ] || { echo "沒有重新啟動;要生效請重新啟動 $CONTAINER 容器"; return 0; }
    DOCKER="$(command -v docker || true)"
    if [ -z "$DOCKER" ]; then
        d="$(getcfg container-station Install_Path -f /etc/config/qpkg.conf 2>/dev/null || true)/bin/docker"
        [ ! -x "$d" ] || DOCKER="$d"
    fi
    [ -n "$DOCKER" ] || restart_failed "找不到 docker;檔案已經改好，請在 Container Station 重新啟動 $CONTAINER"
    state() { "$DOCKER" inspect -f '{{.State.Status}} {{.State.Restarting}} {{.RestartCount}}' "$CONTAINER"; }
    before="$(state)" || restart_failed "查詢 $CONTAINER 狀態失敗"
    "$DOCKER" restart "$CONTAINER" >/dev/null || restart_failed "重新啟動 $CONTAINER 失敗"
    sleep 5
    now="$(state)" || restart_failed "查詢 $CONTAINER 狀態失敗"
    [ "$now" = "running false ${before##* }" ] || restart_failed "$CONTAINER 沒有在跑"
    echo "$CONTAINER 已重新啟動"
}

export LC_ALL=C
digit='[0-9]'
pair="$digit$digit"
char='[a-zA-Z0-9]'
suffix="$char$char$char$char$char$char"
if [ "$RESTORE" -eq 1 ]; then
    bak=""
    set +f
    for f in "$COREFILE".bak-$pair$pair$pair$pair-$pair$pair$pair-$suffix; do
        [ ! -L "$f" ] && [ -f "$f" ] && [ -s "$f" ] && bak="$f"
    done
    set -f
    [ -n "$bak" ] || die "找不到 $COREFILE 的備份"
    diff "$COREFILE" "$bak" || [ "$?" -eq 1 ]
    [ "$DRY" -eq 0 ] || exit 0
    tmp="$(mktemp "$COREFILE.new.XXXXXX")"
    trap 'rm -f "$tmp"' EXIT
    replace_corefile "$bak" "$tmp"
    echo "已從 $bak 還原 $COREFILE"
    restart
    rm "$bak"
    exit 0
fi

valid_ip() {
    printf '%s\n' "$1" | awk -F. 'NF != 4 { exit 1 } { for (i = 1; i <= 4; i++) if ($i !~ /^(0|[1-9][0-9]?[0-9]?)$/ || $i + 0 > 255) exit 1 }'
}
list=""
for ip in $UPSTREAM; do
    valid_ip "$ip" || die "上游位址格式不對:$ip"
    list="${list:+$list }$ip"
done
[ -n "$list" ] || die "--upstream 至少要一個 IPv4 位址"

ROOT='
function opens(l,  t) { t = l; return gsub(/\{/, "", t) }
function closes(l,  t) { t = l; return gsub(/\}/, "", t) }
d == 0 && /^\.[[:space:]]*\{/ { r = 1 }
{ line = $0; sub(/#.*/, "", line); start = d; d += opens(line) - closes(line) }
r && start == 1 && /^[[:space:]]*forward[[:space:]]+\.[[:space:]]/ { fwd() ; next }
r && d == 0 { r = 0 }
{ out() }
'
n="$(awk "function fwd() { c++ } function out() { return } $ROOT END { print c + 0 }" "$COREFILE")"
[ "$n" -eq 1 ] || die "$COREFILE 的 . { } 區塊要剛好有一行 forward(現在 $n 行),請手動確認"

tmp="$(mktemp "$COREFILE.new.XXXXXX")"
backup_tmp=""
trap 'rm -f "$tmp" "$tmp.p" "$backup_tmp"' EXIT
awk -v up="$list" '
function fwd(  lead, tail, i) {
    match($0, /^[[:space:]]*/); lead = substr($0, 1, RLENGTH)
    i = index($0, "{"); tail = i ? " " substr($0, i) : ""
    print lead "forward . " up tail
}
function out() { print }
'"$ROOT" "$COREFILE" > "$tmp"

if cmp -s "$COREFILE" "$tmp"; then
    echo "上游已經是 $list,不用改"
    exit 0
fi
diff "$COREFILE" "$tmp" || true
if [ "$DRY" -eq 1 ]; then
    echo "(dry-run) 沒有改檔案"
    exit 0
fi

backup_tmp="$(mktemp "$COREFILE.backup.XXXXXX")"
cp -p "$COREFILE" "$backup_tmp"
set +f
while :; do
    stamp="$(date +%Y%m%d-%H%M%S)"
    set -- "$COREFILE.bak-$stamp-"$suffix
    [ -e "$1" ] || [ -L "$1" ] || break
    sleep 1
done
set -f
bak="$COREFILE.bak-$stamp-${backup_tmp##*.}"
mv "$backup_tmp" "$bak"
replace_corefile "$tmp" "$tmp.p"
echo "已改好 $COREFILE(備份 $bak)"

restart
