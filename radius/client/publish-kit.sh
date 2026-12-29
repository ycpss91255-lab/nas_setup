#!/usr/bin/env bash
set -euo pipefail
usage() {
    cat <<'USAGE'
把 build-kit.sh 產生的成品發佈到 NAS 共用資料夾、隨身碟等地方。

  bash publish-kit.sh <成品資料夾> <目的地>...
  bash publish-kit.sh [--config <設定檔>]

目的地:
  /本機/資料夾        例如隨身碟 /run/media/<帳號>/<隨身碟>/wifi-guide
  主機:/資料夾         用 ssh 傳，例如 NAS

--config 讀設定檔的 OUT(成品)和 PUBLISH(目的地，可以有多行);
沒給參數時讀 ~/.config/lab-wifi/kit.conf。

會先核對成品的 SHA256SUMS。目的地要先存在。
SHA256SUMS 列的檔案和 SHA256SUMS 本身會被複製過去;
內容不同的舊檔先改名成 <檔名>.bak-<時間>,其他檔案不動。複製完在目的地再核對一次。
USAGE
}
die() { echo "錯誤:$*" >&2; exit 1; }
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/kit-conf.sh"

CONFIG=""; POS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --config) [ $# -ge 2 ] || die "--config 要接一個值"; CONFIG="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        -*) usage >&2; exit 2 ;;
        *) POS+=("$1"); shift ;;
    esac
done
CONF_OUT=""
if [ ${#POS[@]} -gt 0 ]; then
    KIT="${POS[0]}"; DESTS=("${POS[@]:1}")
else
    if [ -n "$CONFIG" ]; then kit_conf_load "$CONFIG"
    elif [ -f "$KIT_CONF_DEFAULT" ]; then kit_conf_load "$KIT_CONF_DEFAULT"
    else usage >&2; exit 2; fi
    KIT="$CONF_OUT"; DESTS=("${KIT_PUBLISH[@]}")
fi
[ -n "$KIT" ] || die "沒有指定成品資料夾"
[ ${#DESTS[@]} -gt 0 ] || die "沒有指定目的地"
[ -f "$KIT/SHA256SUMS" ] || die "成品資料夾裡沒有 SHA256SUMS:$KIT"
(cd "$KIT" && sha256sum -c --quiet SHA256SUMS) || die "成品的 SHA256SUMS 對不上，先重新產生"
mapfile -t FILES < <(sed -E 's/^[0-9a-f]{64} [ *]//' "$KIT/SHA256SUMS")
FILES+=(SHA256SUMS)
for f in "${FILES[@]}"; do [[ "$f" =~ ^[^/]+$ ]] || die "SHA256SUMS 裡的檔名不對:$f"; done

sq() { printf "'%s'" "${1//\'/\'\\\'\'}"; }
TS="$(date +%Y%m%d-%H%M%S)"
SCRIPT='set -e
dir="$1"; ts="$2"
cd "$dir"
tmp="$(mktemp -d ./.publish.XXXXXX)"
trap "rm -rf \"$tmp\"" EXIT
tar -xf - -C "$tmp"
for f in $(cd "$tmp" && ls -A); do
    if [ -e "$f" ] && ! cmp -s "$f" "$tmp/$f"; then cp "$f" "$f.bak-$ts"; echo "  備份 $f.bak-$ts"; fi
    cp "$tmp/$f" "$f"
done
sha256sum -c --quiet SHA256SUMS
sync'
CHECK='[ -d "$1" ] && [ -w "$1" ]'

remote() { [[ "$1" =~ ^[A-Za-z0-9._@-]+: ]]; }
run_at() {
    local d="$1" code="$2" host path
    shift 2
    if remote "$d"; then
        host="${d%%:*}"; path="${d#*:}"
        ssh "$host" "sh -c $(sq "$code") _ $(sq "$path") $(for a in "$@"; do printf ' %s' "$(sq "$a")"; done)"
    else
        sh -c "$code" _ "$d" "$@"
    fi
}

for d in "${DESTS[@]}"; do
    run_at "$d" "$CHECK" </dev/null || die "目的地不存在或不能寫入(隨身碟有插嗎?NAS 連得到嗎?):$d"
done
for d in "${DESTS[@]}"; do
    echo "發佈到 $d"
    (cd "$KIT" && tar -cf - "${FILES[@]}") | run_at "$d" "$SCRIPT" "$TS" || die "發佈到 $d 失敗"
    echo "  核對完成"
done
