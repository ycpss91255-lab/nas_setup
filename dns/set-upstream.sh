#!/bin/sh
set -eu

usage() {
    cat <<'TXT'
更換 CoreDNS 的上游 DNS(Corefile 最後 `. { }` 區塊的 forward),改完重新啟動 dns 容器。
實驗室名稱、公司網域的區塊不動。

用法(在 NAS 上，用管理員執行):
  sh set-upstream.sh --upstream "<IP> [<IP>...]" [--corefile <檔案>] [--container <名稱>] [--no-restart] [--dry-run]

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
[ "$HAVE_UP" -eq 1 ] || usage

valid_ip() {
    printf '%s\n' "$1" | awk -F. 'NF != 4 { exit 1 } { for (i = 1; i <= 4; i++) if ($i !~ /^[0-9]+$/ || $i > 255 || length($i) > 3) exit 1 }'
}
list=""
for ip in $UPSTREAM; do
    valid_ip "$ip" || die "上游位址格式不對:$ip"
    list="${list:+$list }$ip"
done
[ -n "$list" ] || die "--upstream 至少要一個 IPv4 位址"
case "$CONTAINER" in *[!A-Za-z0-9_.-]*|"") die "容器名稱不合法:$CONTAINER" ;; esac
[ -f "$COREFILE" ] || die "找不到 $COREFILE"

n="$(awk '/^\. \{/ { r = 1; next } r && /^\}/ { r = 0 } r && /^[[:space:]]*forward \. / { c++ } END { print c + 0 }' "$COREFILE")"
[ "$n" -eq 1 ] || die "$COREFILE 的 . { } 區塊要剛好有一行 forward(現在 $n 行),請手動確認"

tmp="$(mktemp "$COREFILE.new.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
awk -v up="$list" '
/^\. \{/ { r = 1; print; next }
r && /^\}/ { r = 0 }
r && /^[[:space:]]*forward \. / {
    match($0, /^[[:space:]]*/); lead = substr($0, 1, RLENGTH)
    tail = ($0 ~ /\{[[:space:]]*$/) ? " {" : ""
    print lead "forward . " up tail; next
}
{ print }' "$COREFILE" > "$tmp"

if cmp -s "$COREFILE" "$tmp"; then
    echo "上游已經是 $list,不用改"
    exit 0
fi
diff "$COREFILE" "$tmp" || true
if [ "$DRY" -eq 1 ]; then
    echo "(dry-run) 沒有改檔案"
    exit 0
fi

bak="$COREFILE.bak-$(date +%Y%m%d-%H%M%S)"
cp -p "$COREFILE" "$bak"
cat "$tmp" > "$COREFILE"
echo "已改好 $COREFILE(備份 $bak)"

[ "$RESTART" -eq 1 ] || { echo "沒有重新啟動;要生效請重新啟動 $CONTAINER 容器"; exit 0; }
DOCKER="$(command -v docker || true)"
if [ -z "$DOCKER" ]; then
    for d in /share/*/.qpkg/container-station/bin/docker; do [ -x "$d" ] && DOCKER="$d" && break; done
fi
[ -n "$DOCKER" ] || die "找不到 docker;檔案已經改好，請在 Container Station 重新啟動 $CONTAINER"
"$DOCKER" restart "$CONTAINER" >/dev/null
sleep 3
[ "$("$DOCKER" inspect -f '{{.State.Running}}' "$CONTAINER")" = true ] \
    || die "$CONTAINER 沒有在跑;看容器紀錄，要還原就把 $bak 複製回 $COREFILE 再重新啟動"
echo "$CONTAINER 已重新啟動"
