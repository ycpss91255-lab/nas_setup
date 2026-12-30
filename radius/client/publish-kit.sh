#!/usr/bin/env bash
set -euo pipefail
usage() {
    cat <<'USAGE'
把 build-kit.sh 產生的成品發佈到 NAS 共用資料夾、隨身碟等地方。

  bash publish-kit.sh --config <設定檔>
  bash publish-kit.sh --backup <備份位置> <成品資料夾> <目的地>...
  bash publish-kit.sh restore --config <設定檔> <git 版本>

restore 用指定版本的 build-kit.sh 在暫存資料夾重新產生並發佈到所有 PUBLISH。
不改 OUT，不需要也不使用 PUBLISH_BACKUP，不另做備份。
設定、CA 等不在 git 的檔案要回到舊版時，用 NAS 快照還原。

目的地:
  /本機/資料夾        例如隨身碟 /run/media/<帳號>/<隨身碟>/wifi-guide
  主機:/資料夾         用 ssh 傳，例如 NAS

--config 讀設定檔的 OUT(成品)、PUBLISH(目的地，可以有多行)和
PUBLISH_BACKUP(寫在每個 PUBLISH 下一行，那個目的地的備份位置)。
有給目的地參數時，不讀設定檔，全部目的地都用 --backup。

備份位置和目的地在同一台機器上(NAS 的目的地就備份在 NAS 上)。
實際的備份資料夾是 <備份位置>-<日期>,目的地裡不會留下備份檔。

會先核對成品的 .SHA256SUMS(隱藏檔)。目的地和備份位置的上一層要先存在。
.SHA256SUMS 列的檔案(可以在子資料夾裡，例如 Linux/wifi-setup-linux.sh)
和 .SHA256SUMS 本身會被複製過去，沒有的子資料夾會建立。
目的地最上層未列入新清單的舊版 SHA256SUMS 和已知平放版檔案會先備份再刪掉。
內容相同的不動;不同的舊檔先複製到備份資料夾的同一個相對位置
(.SHA256SUMS 不備份),再換成新的。其他不在 .SHA256SUMS 裡的檔案不動。
換完在目的地再核對一次。
USAGE
}
die() { echo "錯誤:$*" >&2; exit 1; }
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/kit-conf.sh"

CONFIG=""; BACKUP=""; POS=()
COMMIT=""
if [ "${1:-}" = restore ]; then
    [ $# -eq 4 ] && [ "$2" = --config ] && [ -n "$3" ] && [ -n "$4" ] || { usage >&2; exit 2; }
    COMMIT="$(git -C "$HERE" rev-parse --verify --end-of-options "$4^{commit}")" || die "找不到 git 版本:$4"
    CONFIG="$3"
    shift 4
fi
while [ $# -gt 0 ]; do
    case "$1" in
        --config) [ $# -ge 2 ] || die "--config 要接一個值"; CONFIG="$2"; shift 2 ;;
        --backup) [ $# -ge 2 ] || die "--backup 要接一個值"; BACKUP="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        -*) usage >&2; exit 2 ;;
        *) POS+=("$1"); shift ;;
    esac
done
CONF_OUT=""; BACKUPS=()
if [ ${#POS[@]} -gt 0 ]; then
    KIT="${POS[0]}"; DESTS=("${POS[@]:1}")
    for d in "${DESTS[@]}"; do BACKUPS+=("$BACKUP"); done
elif [ -n "$CONFIG" ]; then
    [ -z "$BACKUP" ] || die "用 --config 時，備份位置寫在設定檔的 PUBLISH_BACKUP,不要再給 --backup"
    kit_conf_load "$CONFIG"
    KIT="$CONF_OUT"; DESTS=("${KIT_PUBLISH[@]}"); BACKUPS=("${KIT_PUBLISH_BACKUP[@]}")
else
    usage >&2; exit 2
fi
if [ -n "$COMMIT" ]; then
    WORK="$(mktemp -d)"
    RCONF="$(mktemp "$(dirname "$CONFIG")/.restore.XXXXXX")"
    trap 'rm -rf "$WORK" "$RCONF"' EXIT
    sed -E 's/^[[:space:]]*PUBLISH_BACKUP=.*$//' "$CONFIG" > "$RCONF"
    git -C "$HERE/../.." archive "$COMMIT" radius | tar -xf - -C "$WORK"
    KIT="$WORK/kit"
    bash "$WORK/radius/client/build-kit.sh" --config "$RCONF" --out "$KIT"
    [ -f "$KIT/.SHA256SUMS" ] || [ ! -f "$KIT/SHA256SUMS" ] || mv "$KIT/SHA256SUMS" "$KIT/.SHA256SUMS"
fi
[ -n "$KIT" ] || die "沒有指定成品資料夾"
[ ${#DESTS[@]} -gt 0 ] || die "沒有指定目的地"
for i in "${!DESTS[@]}"; do
    d="${DESTS[$i]}"
    while [[ "$d" == */ ]]; do d="${d%/}"; done
    DESTS[i]="$d"
    dp="$d"; kit_remote "$dp" && dp="${dp#*:}"
    [ -n "$dp" ] || die "目的地不能是空值或 /"
    if [ -n "$COMMIT" ]; then BACKUPS[i]=""; continue; fi
    b="${BACKUPS[$i]}"
    while [ "${b%/}" != "$b" ]; do b="${b%/}"; done
    [ -n "${BACKUPS[$i]}" ] || die "沒有設定 ${DESTS[$i]} 的備份位置(--backup 或 PUBLISH_BACKUP)"
    case "$b" in /?*) ;; *) die "備份位置要寫完整路徑，不能是 /:${BACKUPS[$i]}" ;; esac
    case "$b/" in "$dp"/*) die "備份位置不能在目的地裡面(使用者會看到):${BACKUPS[$i]}" ;; esac
    BACKUPS[i]="$b"
done
[ -f "$KIT/.SHA256SUMS" ] || die "成品資料夾裡沒有 .SHA256SUMS:$KIT"
grep -qvE '^[0-9a-f]{64} [ *].+$' "$KIT/.SHA256SUMS" && die ".SHA256SUMS 的格式不對"
mapfile -t FILES < <(sed -E 's/^[0-9a-f]{64} [ *]//' "$KIT/.SHA256SUMS")
for f in "${FILES[@]}"; do kit_path_ok "$f" || die ".SHA256SUMS 裡的檔名不對:$f"; done
FILES+=(.SHA256SUMS)
(cd "$KIT" && sha256sum -c .SHA256SUMS >/dev/null) || die "成品的 .SHA256SUMS 對不上，先重新產生"

sq() { printf "'%s'" "${1//\'/\'\\\'\'}"; }
DAY="$(date +%Y%m%d)"; HMS="$(date +%H%M%S)"
CHECK='set -e
dir="$1"; bdir="${2:+$2-$3}"; hms="$4"; restore="$5"; shift 5
writable_dir() {
    [ ! -L "$1" ] && [ -d "$1" ] && [ -w "$1" ] && [ -x "$1" ]
}
writable_dir "$dir" || exit 1
if [ -n "$bdir" ]; then
    parent="$(dirname "$bdir")"
    [ -d "$parent" ] && [ -w "$parent" ] && [ -x "$parent" ] || exit 1
    if [ -e "$bdir" ] || [ -L "$bdir" ]; then writable_dir "$bdir" || exit 1; fi
fi
cd "$dir"
dirs_ok() {
    up="$(dirname "$2")"
    while [ "$up" != . ]; do
        if [ -e "$1/$up" ] || [ -L "$1/$up" ]; then
            writable_dir "$1/$up" || { echo "錯誤:$1/$up 不是可寫入的資料夾" >&2; exit 1; }
        fi
        up="$(dirname "$up")"
    done
}
for f in "$@"; do
    dirs_ok . "$f"
    if [ -e "$bdir" ]; then dirs_ok "$bdir" "$f"; fi
    if [ -L "$f" ] || { [ -e "$f" ] && [ ! -f "$f" ]; }; then echo "錯誤:$dir/$f 不是一般檔案，不動它" >&2; exit 1; fi
done'
SCRIPT="$CHECK"'
mkd() {
    [ -d "$1" ] && return 0
    mkd "$(dirname "$1")"
    mkdir "$1"
    chmod a+rx "$1" 2>/dev/null || true
}
backup() {
    [ -n "$bdir" ] || return 0
    mkdir -p "$bdir"
    dirs_ok "$bdir" "$1"
    mkdir -p "$(dirname "$bdir/$1")"
    b="$bdir/$1"; n=0
    if [ "$1" = SHA256SUMS ] || [ -e "$b" ] || [ -L "$b" ]; then b="$bdir/$1.$hms"; fi
    while [ -e "$b" ] || [ -L "$b" ]; do n=$((n + 1)); b="$bdir/$1.$hms-$n"; done
    cp "./$1" "$b"
    echo "  備份 $b"
}
listed() {
    name="$1"; shift
    printf "%s\n" "$@" | grep -Fix -e "$name" >/dev/null
}
tmp="$(mktemp -d ./.publish.XXXXXX)"
trap "rm -rf \"$tmp\"" EXIT
tar -m --no-same-owner -xf - -C "$tmp"
(cd "$tmp" && sha256sum -c .SHA256SUMS >/dev/null)
prev=""
if [ -n "$restore" ] && [ -f .SHA256SUMS ] && [ ! -L .SHA256SUMS ]; then prev="$(sed -nE "s/^[0-9a-f]{64} [ *](.+)$/\\1/p" .SHA256SUMS)"; fi
for f in "$@"; do
    chmod a+r "$tmp/$f" 2>/dev/null || true
    if [ -e "$f" ]; then
        if cmp -s "$f" "$tmp/$f"; then continue; fi
        if [ "$f" != .SHA256SUMS ]; then
            backup "$f"
        fi
    fi
    mkd "$(dirname "$f")"
    mv -f "$tmp/$f" "$f"
done
for f in SHA256SUMS CONNECT.md 連線說明.md wifi-ca.pem wifi-ca.crt wifi-setup-linux.sh wifi-setup-windows.cmd wifi-setup-windows.ps1 *.mobileconfig; do
    if [ -f "$f" ] && [ ! -L "$f" ] && ! listed "$f" "$@"; then
        backup "$f"
        rm "./$f"
    fi
done
printf "%s\n" "$prev" | while IFS= read -r f; do
    [ -n "$f" ] || continue
    case "$f" in /* | ../* | */../* | */.. | ..) continue ;; esac
    up="$(dirname "$f")"; safe=1
    while [ "$up" != . ]; do
        if [ -L "$up" ] || [ ! -d "$up" ]; then safe=""; fi
        up="$(dirname "$up")"
    done
    [ -n "$safe" ] || continue
    if [ -f "$f" ] && [ ! -L "$f" ] && ! listed "$f" "$@"; then
        backup "$f"
        rm "./$f"
    fi
done
sha256sum -c .SHA256SUMS >/dev/null'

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

for i in "${!DESTS[@]}"; do
    d="${DESTS[$i]}"
    case "$d" in -*) die "目的地不能用 - 開頭:$d" ;; esac
    run_at "$d" "$CHECK" "${BACKUPS[$i]}" "$DAY" "$HMS" "$COMMIT" "${FILES[@]}" </dev/null || die "目的地或備份位置不存在、不能寫入(隨身碟有插嗎?NAS 連得到嗎?):$d(備份 ${BACKUPS[$i]})"
done
for i in "${!DESTS[@]}"; do
    d="${DESTS[$i]}"
    echo "發佈到 $d"
    (cd "$KIT" && tar -cf - -- "${FILES[@]}") | run_at "$d" "$SCRIPT" "${BACKUPS[$i]}" "$DAY" "$HMS" "$COMMIT" "${FILES[@]}" || die "發佈到 $d 失敗"
    kit_remote "$d" || sync
    echo "  核對完成"
done
