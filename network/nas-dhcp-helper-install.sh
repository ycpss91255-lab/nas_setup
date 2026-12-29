#!/bin/bash
set -eu
export LC_ALL=C
PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin
umask 022

CRONTAB=${NDH_CRONTAB:-/etc/config/crontab}
SPOOL=${NDH_SPOOL:-/tmp/cron/crontabs}
BACKUP=${NDH_BACKUP:-/share/nas-backup/root-cron-backup}
ROOT=nas-dhcp-helper-root.sh
TS=$(date +%Y%m%d-%H%M%S)

die() { echo "nas-dhcp-helper: $1" >&2; exit "${2:-1}"; }

apath() {
    [[ "$2" =~ ^/[A-Za-z0-9._/-]+$ ]] && [[ "$2" != */ ]] && [[ "$2" != *//* ]] && [[ "/$2/" != */../* ]] && [[ "/$2/" != */./* ]] \
        || die "$1 要是絕對路徑，只能有英數字與 . _ / -:$2" 2
}

conf_dir() {
    local d
    d=$(sed -n 's/^DIR=//p' "$1" | head -n1)
    apath DIR "$d"
    [ "$d" != / ] || die "DIR 不能是 /" 2
    echo "$d"
}

cronline() { echo "* * * * * /bin/bash $1/$ROOT run >/dev/null 2>&1"; }

dir_safe() {
    local d=$1 o m acl
    while :; do
        [ ! -L "$d" ] || die "$d 是符號連結，不安裝"
        o=$(stat -c %u "$d") m=$(stat -c %a "$d")
        [ "$o" = 0 ] || die "上層資料夾 $d 不是 root 擁有，擁有者可以換掉它，不安裝"
        if (( (8#$m & 8#022) != 0 )) && (( (8#$m & 8#1000) == 0 )); then
            die "上層資料夾 $d 是 $m,其他帳號可寫，不安裝"
        fi
        if command -v getfacl >/dev/null 2>&1; then
            acl=$(getfacl -cpn "$d" 2>/dev/null | grep -E '^(user|group):[0-9]+:.w' || true)
            [ -z "$acl" ] || die "上層資料夾 $d 有寫入 ACL,不安裝"
        fi
        [ "$d" != / ] || break
        d=$(dirname "$d")
    done
}

noacl() { if command -v setfacl >/dev/null 2>&1; then setfacl -b "$@" 2>/dev/null || true; fi; }

edit_cron() {
    local f=$1 dir=$2 want=$3 tmp
    tmp=$(mktemp)
    awk -v key="/$ROOT run" -v d="$dir/" -v l="$want" '
        index($0, d) && index($0, key) { next }
        { print }
        END { if (l != "") print l }' "$f" > "$tmp"
    if cmp -s "$tmp" "$f"; then rm -f "$tmp"; return 1; fi
    cat "$tmp" > "$f"
    rm -f "$tmp"
    return 0
}

spool_is_link() {
    [ -L "$SPOOL/admin" ] || return 1
    local t
    t=$(readlink "$SPOOL/admin")
    [ "$t" = "$CRONTAB" ] || [ "$t" = "$(readlink -f "$CRONTAB")" ] || die "$SPOOL/admin 是符號連結但不是連到 $CRONTAB,不處理"
}

set_cron() {
    local dir=$1 want=$2 ch=0
    [ ! -L "$SPOOL/cron.update" ] || die "$SPOOL/cron.update 是符號連結，不處理"
    edit_cron "$CRONTAB" "$dir" "$want" && ch=1
    if ! spool_is_link && [ -f "$SPOOL/admin" ]; then
        edit_cron "$SPOOL/admin" "$dir" "$want" && ch=1
        chown 0:0 "$SPOOL/admin"; chmod 600 "$SPOOL/admin"
    fi
    if [ "$ch" = 1 ]; then
        echo admin >> "$SPOOL/cron.update"
        echo "排程已更新"
    else
        echo "排程不變"
    fi
}

backup() {
    local b f
    [ -d "$BACKUP" ] && [ ! -L "$BACKUP" ] || { mkdir -p "$BACKUP"; chown 0:0 "$BACKUP"; chmod 700 "$BACKUP"; }
    b="$BACKUP/dhcp-helper-$TS"
    n=1
    while [ -e "$b" ]; do b="$BACKUP/dhcp-helper-$TS.$n"; n=$((n + 1)); done
    mkdir -m 700 "$b"
    cp "$CRONTAB" "$b/crontab"
    [ ! -f "$SPOOL/admin" ] || cp "$SPOOL/admin" "$b/spool-admin"
    for f in "$@"; do [ ! -f "$f" ] || cp "$f" "$b/${f##*/}"; done
    chmod 600 "$b"/*
    echo "備份:$b"
}

put() {
    local src=$1 dst=$2 mode=$3 sha=$4
    [ "$(sha256sum < "$src" | cut -d' ' -f1)" = "$sha" ] || die "$src 和送出前的 sha256 不同，不安裝"
    if [ -f "$dst" ] && [ ! -L "$dst" ] && cmp -s "$src" "$dst"; then
        chown 0:0 "$dst"; chmod "$mode" "$dst"; noacl "$dst"
        return 0
    fi
    rm -f "$dst.tmp"
    cp "$src" "$dst.tmp"
    chown 0:0 "$dst.tmp"; chmod "$mode" "$dst.tmp"; noacl "$dst.tmp"
    [ "$(sha256sum < "$dst.tmp" | cut -d' ' -f1)" = "$sha" ] || die "複製後 sha256 不符"
    mv -f "$dst.tmp" "$dst"
    echo "已安裝 ${dst##*/}"
}

mkd() {
    local d=$1 mode=$2 owner=$3
    [ ! -L "$d" ] || die "$d 是符號連結，不處理"
    [ -d "$d" ] || mkdir "$d"
    chown "$owner" "$d"; chmod "$mode" "$d"; noacl "$d"
}

install() {
    local st=$1 sha_root=$2 sha_conf=$3 dir uid nm dh
    [ "$(id -u)" = 0 ] || die "install 要用 root 執行(sudo)"
    [ -f "$st/$ROOT" ] && [ -f "$st/helper.conf" ] || die "暫存資料夾 $st 裡沒有要安裝的檔案"
    dir=$(conf_dir "$st/helper.conf")
    uid=$(sed -n 's/^REQ_UID=//p' "$st/helper.conf" | head -n1)
    [[ "$uid" =~ ^[0-9]+$ ]] || die "helper.conf 的 REQ_UID 不正確"
    nm=$(sed -n 's/^NM_CONF=//p' "$st/helper.conf" | head -n1)
    dh=$(sed -n 's/^DHCPD_CONF=//p' "$st/helper.conf" | head -n1)
    [ -f "$CRONTAB" ] || die "找不到 $CRONTAB"
    [ -d "$SPOOL" ] || die "找不到 $SPOOL"
    dir_safe "$(dirname "$dir")"
    backup "${nm:-/etc/config/nm_dhcpd.conf}" "${dh:-/etc/dhcp/dhcpd_eth0.conf}"
    mkd "$dir" 755 0:0
    mkd "$dir/work" 700 0:0
    mkd "$dir/results" 755 0:0
    mkd "$dir/requests" 700 "$uid"
    put "$st/$ROOT" "$dir/$ROOT" 755 "$sha_root"
    put "$st/helper.conf" "$dir/helper.conf" 644 "$sha_conf"
    set_cron "$dir" "$(cronline "$dir")"
    echo "安裝完成:$dir"
}

uninstall() {
    local dir=$1
    [ "$(id -u)" = 0 ] || die "uninstall 要用 root 執行(sudo)"
    apath DIR "$dir"
    set_cron "$dir" ""
    if [ -d "$dir" ] && [ ! -L "$dir" ]; then
        [ -f "$dir/$ROOT" ] || [ -z "$(ls -A "$dir")" ] || die "$dir 裡沒有 $ROOT,不像小幫手的資料夾，不刪"
        rm -rf -- "$dir"
        echo "已刪除 $dir"
    else
        echo "沒有 $dir"
    fi
}

R=0
ok() { echo "ok  $*"; }
ng() { echo "NG  $*"; R=1; }

st() {
    local p=$1 want=$2 got
    if [ -L "$p" ]; then ng "$p 是符號連結"; return; fi
    got=$(stat -c '%u %a' "$p" 2>/dev/null || echo missing)
    if [ "$got" = "$want" ]; then ok "$p $got"; else ng "$p 是 $got,應該是 $want"; fi
}

status() {
    local dir=$1 sha_root=$2 uid=$3 line n age
    apath DIR "$dir"
    line=$(cronline "$dir")
    if [ ! -d "$dir" ]; then ng "沒有安裝($dir 不存在)"; echo "有問題，見上面 NG"; exit 1; fi
    st "$dir" "0 755"
    st "$dir/$ROOT" "0 755"
    st "$dir/helper.conf" "0 644"
    st "$dir/work" "0 700"
    st "$dir/results" "0 755"
    st "$dir/requests" "$uid 700"
    if [ "$(sha256sum < "$dir/$ROOT" 2>/dev/null | cut -d' ' -f1)" = "$sha_root" ]; then ok "$ROOT 與 repo 相同"; else ng "$ROOT 與 repo 不同(重新 install)"; fi
    n=$(grep -cF "/$ROOT run" "$CRONTAB" || true)
    if [ "$n" = 1 ] && grep -qxF "$line" "$CRONTAB"; then ok "排程:$line"; else ng "$CRONTAB 的排程有 $n 行或內容不對，應該是:$line"; fi
    if [ -f "$dir/results/.last-run" ]; then
        age=$(( $(date +%s) - $(stat -c %Y "$dir/results/.last-run") ))
        if [ "$age" -le 180 ]; then ok "小幫手 $age 秒前執行過"; else ng "小幫手 $age 秒沒有在跑(crond 沒載入排程?)"; fi
    else
        ng "小幫手沒有在跑過(沒有 results/.last-run)"
    fi
    if [ "$R" = 0 ]; then echo "全部正常"; else echo "有問題，見上面 NG"; fi
    exit "$R"
}

op=${1:-}
case "$op" in
    install) [ $# -eq 4 ] || die "用法:install 暫存資料夾 sha256(腳本) sha256(設定)" 2; install "$2" "$3" "$4" ;;
    uninstall) [ $# -eq 2 ] || die "用法:uninstall 資料夾" 2; uninstall "$2" ;;
    status) [ $# -eq 4 ] || die "用法:status 資料夾 sha256(腳本) uid" 2; status "$2" "$3" "$4" ;;
    *) die "不認得的指令:$op(install|uninstall|status)" 2 ;;
esac
