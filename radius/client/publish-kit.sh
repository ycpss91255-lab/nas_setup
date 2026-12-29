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
SHA256SUMS 列的檔案和 SHA256SUMS 本身會被複製過去。
內容相同的不動;不同的舊檔先複製一份 <檔名>.bak-<時間>(SHA256SUMS 不備份),
再換成新的。不在 SHA256SUMS 裡的檔案不動。換完在目的地再核對一次。
有給目的地參數時，不讀設定檔。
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
(cd "$KIT" && sha256sum -c SHA256SUMS >/dev/null) || die "成品的 SHA256SUMS 對不上，先重新產生"
grep -qvE '^[0-9a-f]{64} [ *][^/]+$' "$KIT/SHA256SUMS" && die "SHA256SUMS 的格式不對"
mapfile -t FILES < <(sed -E 's/^[0-9a-f]{64} [ *]//' "$KIT/SHA256SUMS")
FILES+=(SHA256SUMS)
for f in "${FILES[@]}"; do kit_name_ok "$f" || die "SHA256SUMS 裡的檔名不對:$f"; done

sq() { printf "'%s'" "${1//\'/\'\\\'\'}"; }
TS="$(date +%Y%m%d-%H%M%S)"
SCRIPT='set -e
dir="$1"; ts="$2"; shift 2
cd "$dir"
for f in "$@"; do
    if [ -L "$f" ] || { [ -e "$f" ] && [ ! -f "$f" ]; }; then echo "錯誤:$dir/$f 不是一般檔案，不動它" >&2; exit 1; fi
done
tmp="$(mktemp -d ./.publish.XXXXXX)"
trap "rm -rf \"$tmp\"" EXIT
tar -m --no-same-owner -xf - -C "$tmp"
(cd "$tmp" && sha256sum -c SHA256SUMS >/dev/null)
for f in "$@"; do
    chmod a+r "$tmp/$f" 2>/dev/null || true
    if [ -e "$f" ]; then
        if cmp -s "$f" "$tmp/$f"; then continue; fi
        if [ "$f" != SHA256SUMS ]; then
            b="$f.bak-$ts"; n=0
            while [ -e "$b" ]; do n=$((n + 1)); b="$f.bak-$ts-$n"; done
            cp "$f" "$b"
            echo "  備份 $b"
        fi
    fi
    mv -f "$tmp/$f" "$f"
done
sha256sum -c SHA256SUMS >/dev/null'
CHECK='[ -d "$1" ] && [ -w "$1" ]'

run_at() {
    local d="$1" code="$2" host path args="" a
    shift 2
    if kit_remote "$d"; then
        host="${d%%:*}"; path="${d#*:}"
        for a in "$@"; do args="$args $(sq "$a")"; done
        ssh -- "$host" "sh -c $(sq "$code") _ $(sq "$path")$args"
    else
        sh -c "$code" _ "$d" "$@"
    fi
}

for d in "${DESTS[@]}"; do
    case "$d" in -*) die "目的地不能用 - 開頭:$d" ;; esac
    run_at "$d" "$CHECK" </dev/null || die "目的地不存在或不能寫入(隨身碟有插嗎?NAS 連得到嗎?):$d"
done
for d in "${DESTS[@]}"; do
    echo "發佈到 $d"
    (cd "$KIT" && tar -cf - -- "${FILES[@]}") | run_at "$d" "$SCRIPT" "$TS" "${FILES[@]}" || die "發佈到 $d 失敗"
    kit_remote "$d" || sync
    echo "  核對完成"
done
