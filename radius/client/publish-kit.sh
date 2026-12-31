#!/usr/bin/env bash
set -euo pipefail
usage() {
    cat <<'USAGE'
把 build-kit.sh 產生的成品發佈到 NAS 共用資料夾、隨身碟等地方。

  bash publish-kit.sh --config <設定檔>
  bash publish-kit.sh <成品資料夾> <目的地>...

目的地:
  /本機/資料夾        例如隨身碟 /run/media/<帳號>/<隨身碟>/wifi-guide
  主機:/資料夾         用 ssh 傳，例如 NAS

--config 讀設定檔的 OUT(成品)和 PUBLISH(目的地，可以有多行)。
直接指定成品資料夾和目的地時，不讀設定檔。

會先核對成品的 管理員用/SHA256SUMS。目的地要先存在。
管理員用/SHA256SUMS 列的檔案(可以在子資料夾裡，例如 Linux/wifi-setup-linux.sh)
和 管理員用/SHA256SUMS 本身會被複製過去，沒有的子資料夾會建立。
未列入新清單的舊版核對清單、已知平放版檔案、舊的連線說明和 Windows 資料夾裡的舊腳本會直接刪掉。
內容相同的不動，內容不同的直接換新，不再備份。其他未列入清單的檔案不動。
換完在目的地再核對一次。
USAGE
}
die() { echo "錯誤:$*" >&2; exit 1; }
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/kit-conf.sh"

CONFIG=""; POS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --config) [ $# -ge 2 ] || die "--config 要接一個值"; CONFIG="$2"; shift 2 ;;
        --backup|--backup=*) die "發佈時不再備份，請移除 --backup" ;;
        -h|--help) usage; exit 0 ;;
        -*) usage >&2; exit 2 ;;
        *) POS+=("$1"); shift ;;
    esac
done
CONF_OUT=""
if [ ${#POS[@]} -gt 0 ]; then
    KIT="${POS[0]}"; DESTS=("${POS[@]:1}")
elif [ -n "$CONFIG" ]; then
    kit_conf_load "$CONFIG"
    KIT="$CONF_OUT"; DESTS=("${KIT_PUBLISH[@]}")
else
    usage >&2; exit 2
fi
[ -n "$KIT" ] || die "沒有指定成品資料夾"
[ ${#DESTS[@]} -gt 0 ] || die "沒有指定目的地"
for i in "${!DESTS[@]}"; do
    d="${DESTS[$i]}"
    while [[ "$d" == */ ]]; do d="${d%/}"; done
    DESTS[i]="$d"
    dp="$d"; kit_remote "$dp" && dp="${dp#*:}"
    [ -n "$dp" ] || die "目的地不能是空值或 /"
done
[ -f "$KIT/管理員用/SHA256SUMS" ] || die "成品資料夾裡沒有 管理員用/SHA256SUMS:$KIT"
grep -qvE '^[0-9a-f]{64} [ *].+$' "$KIT/管理員用/SHA256SUMS" && die "管理員用/SHA256SUMS 的格式不對"
mapfile -t FILES < <(sed -E 's/^[0-9a-f]{64} [ *]//' "$KIT/管理員用/SHA256SUMS")
for f in "${FILES[@]}"; do kit_path_ok "$f" || die "管理員用/SHA256SUMS 裡的檔名不對:$f"; done
FILES+=(管理員用/SHA256SUMS)
(cd "$KIT" && sha256sum -c 管理員用/SHA256SUMS >/dev/null) || die "成品的 管理員用/SHA256SUMS 對不上，先重新產生"

sq() { printf "'%s'" "${1//\'/\'\\\'\'}"; }
CHECK='set -e
dir="$1"; shift
writable_dir() {
    [ ! -L "$1" ] && [ -d "$1" ] && [ -w "$1" ] && [ -x "$1" ]
}
writable_dir "$dir" || exit 1
cd "$dir"
for f in "$@"; do
    up="$(dirname "$f")"
    while [ "$up" != . ]; do
        if [ -e "$up" ] || [ -L "$up" ]; then
            writable_dir "$up" || { echo "錯誤:$up 不是可寫入的資料夾" >&2; exit 1; }
        fi
        up="$(dirname "$up")"
    done
    if [ -L "$f" ] || { [ -e "$f" ] && [ ! -f "$f" ]; }; then echo "錯誤:$dir/$f 不是一般檔案，不動它" >&2; exit 1; fi
done'
SCRIPT="$CHECK"'
mkd() {
    [ -d "$1" ] && return 0
    mkd "$(dirname "$1")"
    mkdir "$1"
    chmod a+rx "$1" 2>/dev/null || true
}
listed() {
    name="$1"; shift
    printf "%s\n" "$@" | grep -Fix -e "$name" >/dev/null
}
tmp="$(mktemp -d ./.publish.XXXXXX)"
trap "rm -rf \"$tmp\"" EXIT
tar -m --no-same-owner -xf - -C "$tmp"
(cd "$tmp" && sha256sum -c 管理員用/SHA256SUMS >/dev/null)
for f in "$@"; do
    chmod a+r "$tmp/$f" 2>/dev/null || true
    if [ -e "$f" ] && cmp -s "$f" "$tmp/$f"; then continue; fi
    mkd "$(dirname "$f")"
    mv -f "$tmp/$f" "$f"
done
for f in SHA256SUMS .SHA256SUMS Windows/wifi-setup-windows.ps1 Windows/wifi-mac-windows.ps1 Windows/wifi-setup-windows.cmd Windows/wifi-mac-windows.cmd CONNECT.md \
    連線說明.md 連線說明.pdf \
    Windows/連線說明-Windows.md Windows/連線說明-Windows.pdf \
    Android/連線說明-Android.md Android/連線說明-Android.pdf \
    Linux/連線說明-Linux.md Linux/連線說明-Linux.pdf \
    macOS與iPhone/連線說明-macOS.md macOS與iPhone/連線說明-macOS.pdf \
    macOS與iPhone/連線說明-iPhone.md macOS與iPhone/連線說明-iPhone.pdf \
    wifi-ca.pem wifi-ca.crt wifi-setup-linux.sh wifi-setup-windows.cmd wifi-setup-windows.ps1 wifi-mac-linux.sh wifi-mac-macos.command wifi-mac-windows.cmd wifi-mac-windows.ps1 *.mobileconfig; do
    case "$f" in Windows/*) [ ! -L Windows ] || continue ;; esac
    if [ -f "$f" ] && [ ! -L "$f" ] && ! listed "$f" "$@"; then
        rm "./$f"
    fi
done
sha256sum -c 管理員用/SHA256SUMS >/dev/null'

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
    run_at "$d" "$CHECK" "${FILES[@]}" </dev/null || die "目的地不存在、不能寫入(隨身碟有插嗎?NAS 連得到嗎?):$d"
done
for d in "${DESTS[@]}"; do
    echo "發佈到 $d"
    (cd "$KIT" && tar -cf - -- "${FILES[@]}") | run_at "$d" "$SCRIPT" "${FILES[@]}" || die "發佈到 $d 失敗"
    kit_remote "$d" || sync
    echo "  核對完成"
done
