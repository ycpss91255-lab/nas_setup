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

dir_check() {
    local d=$1 strict=${2:-} o m acl
    while :; do
        [ ! -L "$d" ] || { echo "$d 是符號連結"; return 1; }
        o=$(stat -c %u "$d") m=$(stat -c %a "$d")
        [ "$o" = 0 ] || { echo "上層資料夾 $d 不是 root 擁有，擁有者可以換掉它"; return 1; }
        if (( (8#$m & 8#022) != 0 )) && { [ -n "$strict" ] || (( (8#$m & 8#1000) == 0 )); }; then
            echo "上層資料夾 $d 是 $m,其他帳號可寫"
            return 1
        fi
        if command -v getfacl >/dev/null 2>&1; then
            acl=$(getfacl -cpn "$d" 2>/dev/null | grep -E '^(user|group):[0-9]+:.w' || true)
            [ -z "$acl" ] || { echo "上層資料夾 $d 有寫入 ACL"; return 1; }
        fi
        strict=""
        [ "$d" != / ] || break
        d=$(dirname "$d")
    done
}

dir_safe() {
    local why
    why=$(dir_check "$@") || die "$why,不安裝"
}

noacl() { if command -v setfacl >/dev/null 2>&1; then setfacl -b "$@" 2>/dev/null || true; fi; }

acl_w() {
    command -v getfacl >/dev/null 2>&1 || return 0
    getfacl -cpn "$1" 2>/dev/null | awk -F: '
        /^default:/ { next }
        $1 == "mask" { mask = substr($3, 1, 3) }
        ($1 == "user" || $1 == "group") && $2 != "" { n++; who[n] = $1 ":" $2; p[n] = substr($3, 1, 3) }
        END { for (i = 1; i <= n; i++) if (substr(p[i], 2, 1) == "w" && (mask == "" || substr(mask, 2, 1) == "w")) print who[i] }'
}

BK=""

swap_in() {
    local src=$1 real=$2 tmpd=$3 tmp m o
    m=$(stat -c %a "$real") && o=$(stat -c %u:%g "$real") || return 1
    tmp=$(mktemp "$tmpd/.nas-dhcp-helper.XXXXXX") || return 1
    if cat "$src" > "$tmp" && chown "$o" "$tmp" && chmod "$m" "$tmp" && mv -f "$tmp" "$real"; then
        return 0
    fi
    rm -f "$tmp"
    return 1
}

edit_cron() {
    local f=$1 dir=$2 want=$3 tmpd=$4 real new
    real=$(readlink -f -- "$f") && [ -f "$real" ] || return 2
    [ -n "$tmpd" ] || tmpd=$(dirname -- "$real")
    new=$(mktemp "$tmpd/.nas-dhcp-helper-new.XXXXXX") || return 2
    if ! awk -v key="/$ROOT run" -v d="$dir/" -v l="$want" '
        l == "" && index($0, d) && index($0, key) { next }
        l != "" && $0 !~ /^[ \t]*#/ && index($0, key) { if (!done) print l; done = 1; next }
        { print }
        END { if (l != "" && !done) print l }' "$real" > "$new"; then
        rm -f "$new"
        return 2
    fi
    if cmp -s "$new" "$real"; then rm -f "$new"; return 1; fi
    if [ "$tmpd" = "$(dirname -- "$real")" ]; then
        local m o
        if m=$(stat -c %a "$real") && o=$(stat -c %u:%g "$real") && chown "$o" "$new" && chmod "$m" "$new" && mv -f "$new" "$real"; then
            return 0
        fi
        rm -f "$new"
        return 2
    fi
    if swap_in "$new" "$real" "$(dirname -- "$real")"; then rm -f "$new"; return 0; fi
    rm -f "$new"
    return 2
}

spool_is_link() {
    [ -L "$SPOOL/admin" ] || return 1
    local t
    t=$(readlink "$SPOOL/admin")
    [ "$t" = "$CRONTAB" ] || [ "$t" = "$(readlink -f "$CRONTAB")" ] || die "$SPOOL/admin 是符號連結但不是連到 $CRONTAB,不處理"
}

set_cron() {
    local dir=$1 want=$2 ch=0 rc real
    [ ! -L "$SPOOL/cron.update" ] || die "$SPOOL/cron.update 是符號連結，不處理"
    rc=0; edit_cron "$CRONTAB" "$dir" "$want" "" || rc=$?
    case "$rc" in
        0) ch=1 ;;
        1) ;;
        *) die "沒辦法更新 $CRONTAB,排程沒有改(備份在 $BK)" ;;
    esac
    if ! spool_is_link && [ -f "$SPOOL/admin" ]; then
        rc=0; edit_cron "$SPOOL/admin" "$dir" "$want" "$(dirname -- "$SPOOL")" || rc=$?
        case "$rc" in
            0) ch=1 ;;
            1) ;;
            *)
                if [ "$ch" = 1 ]; then
                    real=$(readlink -f -- "$CRONTAB")
                    swap_in "$BK/crontab" "$real" "$(dirname -- "$real")" \
                        || die "沒辦法更新 $SPOOL/admin,$CRONTAB 也沒辦法自動還原，請用 $BK/crontab 手動還原"
                    die "沒辦法更新 $SPOOL/admin,已把 $CRONTAB 還原成修改前(備份在 $BK)"
                fi
                die "沒辦法更新 $SPOOL/admin,排程沒有改(備份在 $BK)" ;;
        esac
        chown 0:0 "$SPOOL/admin" && chmod 600 "$SPOOL/admin" || die "沒辦法設定 $SPOOL/admin 的權限"
    fi
    if [ "$ch" = 1 ]; then
        echo admin >> "$SPOOL/cron.update" || die "排程已寫入，但沒辦法通知 crond 重新載入($SPOOL/cron.update)"
        echo "排程已更新"
    else
        echo "排程不變"
    fi
}

backup() {
    local out rc
    [ ! -L "$BACKUP" ] || die "備份資料夾 $BACKUP 是符號連結，不處理"
    if [ ! -e "$BACKUP" ]; then
        mkdir -m 700 "$BACKUP" 2>/dev/null || die "沒辦法建立備份資料夾 $BACKUP(上一層要先存在)"
    fi
    [ -d "$BACKUP" ] || die "備份位置 $BACKUP 不是資料夾"
    rc=0
    out=$(
        cd -P -- "$BACKUP" || exit 3
        [ "$(stat -c %u .)" = 0 ] || exit 4
        m=$(stat -c %a .)
        (( (8#$m & 8#022) == 0 )) || exit 5
        [ -z "$(acl_w .)" ] || exit 6
        b=$(mktemp -d "./dhcp-helper-$TS.XXXXXX") || exit 7
        cd -- "$b" || exit 7
        cp "$CRONTAB" crontab || exit 8
        if [ -f "$SPOOL/admin" ]; then cp "$SPOOL/admin" spool-admin || exit 8; fi
        if [ $# -gt 0 ]; then
            for f in "$@"; do
                if [ -f "$f" ]; then cp "$f" "${f##*/}" || exit 8; fi
            done
        fi
        chmod 600 ./* || exit 8
        noacl . ./*
        pwd -P
    ) || rc=$?
    case "$rc" in
        0) BK=$out; echo "備份:$BK" ;;
        4) die "備份資料夾 $BACKUP 不是 root 擁有，不處理" ;;
        5) die "備份資料夾 $BACKUP 其他帳號可寫，不處理" ;;
        6) die "備份資料夾 $BACKUP 有寫入 ACL,不處理" ;;
        *) die "備份失敗($BACKUP),沒有修改" ;;
    esac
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

owner_is() { [ "$(stat -c %u "$1")" = "$2" ]; }

okname() {
    case "${1##*/}" in
        *[!A-Za-z0-9._-]*) BAD="$(dirname -- "$1") 裡有檔名含特殊字元(換行、空白等)的項目"; return 1 ;;
    esac
}

BAD=""
layout_ok() {
    local d=$1 uid=$2 f b g
    BAD=""
    owner_is "$d" 0 || { BAD="$d 不是 root 擁有"; return 1; }
    for f in "$d"/* "$d"/.[!.]* "$d"/..?*; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        okname "$f" || return 1
        b=${f##*/}
        case "$b" in
            "$ROOT"|helper.conf|"$ROOT.tmp"|helper.conf.tmp)
                [ -f "$f" ] && [ ! -L "$f" ] && owner_is "$f" 0 || { BAD="$f 不是 root 的一般檔案"; return 1; } ;;
            work|results)
                [ -d "$f" ] && [ ! -L "$f" ] && owner_is "$f" 0 || { BAD="$f 不是 root 的資料夾"; return 1; } ;;
            requests)
                [ -d "$f" ] && [ ! -L "$f" ] || { BAD="$f 不是資料夾"; return 1; }
                [ -z "$uid" ] || owner_is "$f" "$uid" || { BAD="$f 的擁有者不是設定的帳號"; return 1; } ;;
            *) BAD="$f 不是小幫手的檔案"; return 1 ;;
        esac
    done
    if [ -f "$d/helper.conf" ]; then
        [ "$(sed -n 's/^DIR=//p' "$d/helper.conf" | head -n1)" = "$d" ] || { BAD="$d/helper.conf 的 DIR 不是 $d"; return 1; }
    fi
    if [ -d "$d/work" ]; then
        for f in "$d/work"/* "$d/work"/.[!.]* "$d/work"/..?*; do
            [ -e "$f" ] || [ -L "$f" ] || continue
            okname "$f" || return 1
            b=${f##*/}
            case "$b" in
                lock)
                    [ -d "$f" ] && [ ! -L "$f" ] || { BAD="$f 不是資料夾"; return 1; }
                    for g in "$f"/* "$f"/.[!.]* "$f"/..?*; do
                        [ -e "$g" ] || [ -L "$g" ] || continue
                        [ "${g##*/}" = pid ] || { BAD="$f 裡有不認得的檔案"; return 1; }
                    done ;;
                backup-*)
                    [[ "$b" =~ ^backup-[0-9]{8}-[0-9]{6}-[A-Za-z0-9]{6}$ ]] &&
                        [ -d "$f" ] && [ ! -L "$f" ] && owner_is "$f" 0 ||
                        { BAD="$f 不是 root 的租期備份資料夾"; return 1; }
                    for g in "$f"/* "$f"/.[!.]* "$f"/..?*; do
                        [ -e "$g" ] || [ -L "$g" ] || continue
                        okname "$g" || return 1
                        [[ ${g##*/} == nm_dhcpd.conf || ${g##*/} == dhcpd_*.conf ]] &&
                            [ -f "$g" ] && [ ! -L "$g" ] ||
                            { BAD="$g 不是租期備份檔案"; return 1; }
                    done ;;
                req.*|qs.out) [ ! -d "$f" ] || [ -L "$f" ] || { BAD="$f 是資料夾"; return 1; } ;;
                *) BAD="$f 不是小幫手的檔案"; return 1 ;;
            esac
        done
    fi
    if [ -d "$d/results" ]; then
        for f in "$d/results"/* "$d/results"/.[!.]* "$d/results"/..?*; do
            [ -e "$f" ] || [ -L "$f" ] || continue
            okname "$f" || return 1
            b=${f##*/}
            case "$b" in
                *.res|.*.tmp|.last-run) [ ! -d "$f" ] || [ -L "$f" ] || { BAD="$f 是資料夾"; return 1; } ;;
                *) BAD="$f 不是小幫手的檔案"; return 1 ;;
            esac
        done
    fi
    if [ -d "$d/requests" ]; then
        for f in "$d/requests"/* "$d/requests"/.[!.]* "$d/requests"/..?*; do
            [ -e "$f" ] || [ -L "$f" ] || continue
            okname "$f" || return 1
            [ ! -d "$f" ] || [ -L "$f" ] || { BAD="$f 是資料夾"; return 1; }
        done
    fi
    return 0
}

mkd() {
    local d=$1 mode=$2 owner=$3
    [ ! -L "$d" ] || die "$d 是符號連結，不處理"
    if [ -e "$d" ]; then
        [ -d "$d" ] || die "$d 不是資料夾，不處理"
        owner_is "$d" "${owner%%:*}" || die "$d 的擁有者不對，不接管(確認後手動處理)"
    else
        mkdir "$d" || die "沒辦法建立 $d"
        chown "$owner" "$d" || die "沒辦法設定 $d 的擁有者"
    fi
    chmod "$mode" "$d" || die "沒辦法設定 $d 的權限"
    noacl "$d"
}

VT=""
install() {
    local src=$1 sha_root=$2 sha_conf=$3 st dir uid nm dh
    [ "$(id -u)" = 0 ] || die "install 要用 root 執行(sudo)"
    [ -f "$src/$ROOT" ] && [ -f "$src/helper.conf" ] || die "暫存資料夾 $src 裡沒有要安裝的檔案"
    VT=$(mktemp -d /tmp/nas-dhcp-helper-verify.XXXXXX) || die "沒辦法建立 root 的暫存資料夾"
    trap 'rm -rf "$VT"' EXIT
    chmod 700 "$VT"
    cp -- "$src/$ROOT" "$VT/$ROOT" && cp -- "$src/helper.conf" "$VT/helper.conf" || die "沒辦法複製要安裝的檔案"
    [ "$(sha256sum < "$VT/$ROOT" | cut -d' ' -f1)" = "$sha_root" ] || die "$ROOT 和送出前的 sha256 不同，不安裝"
    [ "$(sha256sum < "$VT/helper.conf" | cut -d' ' -f1)" = "$sha_conf" ] || die "helper.conf 和送出前的 sha256 不同，不安裝"
    st=$VT
    dir=$(conf_dir "$st/helper.conf")
    uid=$(sed -n 's/^REQ_UID=//p' "$st/helper.conf" | head -n1)
    [[ "$uid" =~ ^[0-9]+$ ]] || die "helper.conf 的 REQ_UID 不正確"
    nm=$(sed -n 's/^NM_CONF=//p' "$st/helper.conf" | head -n1)
    dh=$(sed -n 's/^DHCPD_CONF=//p' "$st/helper.conf" | head -n1)
    [ -f "$CRONTAB" ] || die "找不到 $CRONTAB"
    [ -d "$SPOOL" ] || die "找不到 $SPOOL"
    dir_safe "$(dirname "$dir")" strict
    [ ! -L "$dir" ] || die "$dir 是符號連結，不安裝"
    if [ -e "$dir" ]; then
        [ -d "$dir" ] || die "$dir 不是資料夾，不安裝"
        layout_ok "$dir" "$uid" || die "$dir 已經存在，但不像小幫手的資料夾($BAD),不接管;確認後手動處理"
    fi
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

helper_running() {
    local p
    p=$(tr -dc '0-9' 2>/dev/null < "$1/work/lock/pid" || true)
    [ -n "$p" ] && kill -0 "$p" 2>/dev/null && tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -qF "$ROOT"
}

rmfiles() {
    local f
    for f in "$1"/* "$1"/.[!.]* "$1"/..?*; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        okname "$f" || return 1
        if [ -d "$f" ] && [ ! -L "$f" ]; then continue; fi
        rm -f -- "$f" || return 1
    done
}

uninstall() {
    local dir=$1 i
    [ "$(id -u)" = 0 ] || die "uninstall 要用 root 執行(sudo)"
    apath DIR "$dir"
    [ "$dir" != / ] || die "DIR 不能是 /" 2
    [ ! -L "$dir" ] || die "$dir 是符號連結，不處理"
    if [ -e "$dir" ]; then
        [ -d "$dir" ] || die "$dir 不是資料夾，不處理"
        layout_ok "$dir" "" || die "$dir 裡有不是小幫手的內容($BAD),不刪;確認後手動處理"
    fi
    backup
    set_cron "$dir" ""
    if [ ! -d "$dir" ]; then
        echo "沒有 $dir"
        return 0
    fi
    for ((i = 0; i < 70; i++)); do
        helper_running "$dir" || break
        sleep 1
    done
    ! helper_running "$dir" || die "小幫手還在執行，排程已拿掉;等一分鐘後再跑一次 uninstall"
    layout_ok "$dir" "" || die "$dir 裡有不是小幫手的內容($BAD),排程已拿掉，資料夾沒刪;確認後手動處理"
    if [ -d "$dir/work/lock" ]; then
        rmfiles "$dir/work/lock" && rmdir -- "${dir:?}/work/lock" || die "刪不掉 $dir/work/lock,排程已拿掉;確認後手動處理"
    fi
    for i in "$dir/work"/backup-*; do
        [ -d "$i" ] || continue
        rmfiles "$i" && rmdir -- "$i" || die "刪不掉 $i"
    done
    rmfiles "$dir/requests" && rmfiles "$dir/results" && rmfiles "$dir/work" && rmfiles "$dir" \
        || die "刪除 $dir 裡的檔案失敗，排程已拿掉;確認後手動處理"
    for i in requests results work; do
        if [ -d "$dir/$i" ]; then
            rmdir -- "${dir:?}/$i" || die "$dir/$i 裡還有東西，排程已拿掉，資料夾沒刪;確認後手動處理"
        fi
    done
    rmdir -- "${dir:?}" || die "$dir 裡還有東西，排程已拿掉，資料夾沒刪;確認後手動處理"
    echo "已刪除 $dir"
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
    local dir=$1 sha_root=$2 uid=$3 sha_conf=${4:-} line n age why p a
    apath DIR "$dir"
    line=$(cronline "$dir")
    if [ ! -d "$dir" ]; then ng "沒有安裝($dir 不存在)"; echo "有問題，見上面 NG"; exit 1; fi
    st "$dir" "0 755"
    st "$dir/$ROOT" "0 755"
    st "$dir/helper.conf" "0 644"
    st "$dir/work" "0 700"
    st "$dir/results" "0 755"
    st "$dir/requests" "$uid 700"
    if why=$(dir_check "$(dirname "$dir")" strict); then ok "上層資料夾只有 root 可寫"; else ng "$why"; fi
    for p in "$dir" "$dir/$ROOT" "$dir/helper.conf" "$dir/work" "$dir/results"; do
        a=$(acl_w "$p" | tr '\n' ' ')
        [ -z "$a" ] || ng "$p 有寫入 ACL:$a"
    done
    if [ "$(sha256sum < "$dir/$ROOT" 2>/dev/null | cut -d' ' -f1)" = "$sha_root" ]; then ok "$ROOT 與 repo 相同"; else ng "$ROOT 與 repo 不同(重新 install)"; fi
    if [ -n "$sha_conf" ]; then
        if [ "$(sha256sum < "$dir/helper.conf" 2>/dev/null | cut -d' ' -f1)" = "$sha_conf" ]; then ok "helper.conf 與設定檔相同"; else ng "helper.conf 與設定檔算出來的不同(改過設定檔要重新 install)"; fi
    fi
    n=$(grep -v '^[[:space:]]*#' "$CRONTAB" | grep -cF "/$ROOT run" || true)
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
    status) [ $# -eq 4 ] || [ $# -eq 5 ] || die "用法:status 資料夾 sha256(腳本) uid [sha256(設定)]" 2; status "$2" "$3" "$4" "${5:-}" ;;
    *) die "不認得的指令:$op(install|uninstall|status)" 2 ;;
esac
