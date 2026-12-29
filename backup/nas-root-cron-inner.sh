#!/bin/sh
set -eu
NB=${NB:-/nb}
CFG=${CFG:-/cfg/crontab}
SPOOLD=${SPOOLD:-/spool}
TS=${TS:-$(date +%Y%m%d-%H%M%S)}
BK="$NB/root-cron-backup"
SD="$NB/scripts"

acl_min() {
    python3 - "$@" <<'PY'
import os, struct, sys
for p in sys.argv[1:]:
    m = os.stat(p).st_mode & 0o777
    ents = ((1, (m >> 6) & 7), (4, (m >> 3) & 7), (0x20, m & 7))
    os.setxattr(p, "system.posix_acl_access", struct.pack("<I", 2) + b"".join(struct.pack("<HHI", t, v, 0xffffffff) for t, v in ents))
    if os.path.isdir(p):
        try:
            os.removexattr(p, "system.posix_acl_default")
        except OSError:
            pass
PY
}

acl_extra() {
    python3 - "$1" <<'PY'
import os, struct, sys
p = sys.argv[1]
bad = []
for a in ("system.posix_acl_access", "system.posix_acl_default"):
    try:
        b = os.getxattr(p, a)
    except OSError:
        continue
    for i in range(4, len(b), 8):
        t, v, q = struct.unpack("<HHI", b[i:i + 8])
        if a.endswith("default"):
            bad.append("default")
            break
        if t in (2, 8) and v & 2:
            bad.append("%s:%d:w" % ("user" if t == 2 else "group", q))
print(" ".join(bad))
PY
}

backup_cron() {
    mkdir -p "$BK"
    chown 0:0 "$BK"
    chmod 700 "$BK"
    cp "$CFG" "$BK/crontab.config.$TS"
    [ -f "$SPOOLD/admin" ] && cp "$SPOOLD/admin" "$BK/crontab.spool.$TS"
    chmod 600 "$BK"/crontab.*."$TS"
}

fix_perms() {
    chown 0:0 "$CFG"
    chmod 644 "$CFG"
    mkdir -p "$SD"
    chown 0:0 "$SD"
    chmod 755 "$SD"
    acl_min "$SD"
    for f in "$SD"/* "$SD"/.[!.]*; do
        [ -f "$f" ] || continue
        chown 0:0 "$f"
        case "$f" in
            *.sh) chmod 755 "$f" ;;
            *) chmod 600 "$f" ;;
        esac
        acl_min "$f"
    done
}

install_script() {
    name=$1
    src=/src/$name
    [ -f "$src" ] || { echo "找不到 $src" >&2; exit 1; }
    mkdir -p "$BK" "$SD"
    chown 0:0 "$BK"
    chmod 700 "$BK"
    if [ -f "$SD/$name" ]; then
        if cmp -s "$src" "$SD/$name"; then
            echo "腳本不變:$name"
            return 0
        fi
        cp "$SD/$name" "$BK/$name.$TS"
        chmod 600 "$BK/$name.$TS"
    fi
    cp "$src" "$SD/.$name.tmp"
    chown 0:0 "$SD/.$name.tmp"
    chmod 755 "$SD/.$name.tmp"
    acl_min "$SD/.$name.tmp"
    mv -f "$SD/.$name.tmp" "$SD/$name"
    echo "已安裝腳本:$name"
}

set_cron() {
    mark=$1
    line=$2
    tmp=$(mktemp)
    awk -v m="$mark" -v l="$line" 'index($0, m) { if (!d) { print l; d = 1 } next } { print } END { if (!d) print l }' "$CFG" > "$tmp"
    if cmp -s "$tmp" "$CFG" && [ -f "$SPOOLD/admin" ] && cmp -s "$CFG" "$SPOOLD/admin"; then
        echo "排程不變"
        rm -f "$tmp"
        return 0
    fi
    backup_cron
    cat "$tmp" > "$CFG"
    rm -f "$tmp"
    cat "$CFG" > "$SPOOLD/admin"
    chown 0:0 "$SPOOLD/admin"
    chmod 600 "$SPOOLD/admin"
    echo admin >> "$SPOOLD/cron.update"
    echo "排程已更新:$line"
}

R=0
ok() { echo "ok  $*"; }
ng() { echo "NG  $*"; R=1; }

st_file() {
    p=$1
    want=$2
    got=$(stat -L -c '%a %u:%g' "$p" 2>/dev/null || echo missing)
    if [ "$got" = "$want" ]; then ok "$p $got"; else ng "$p 是 $got,應該是 $want"; fi
    if [ "$got" != missing ]; then
        x=$(acl_extra "$p")
        if [ -n "$x" ]; then ng "$p 有多餘的 ACL:$x"; fi
    fi
}

status() {
    st_file "$CFG" "644 0:0"
    if [ -f "$SPOOLD/admin" ] && cmp -s "$CFG" "$SPOOLD/admin"; then ok "crontab 與 spool 相同"; else ng "crontab 與 spool 不同(crond 用的是 spool)"; fi
    st_file "$SD" "755 0:0"
    for f in "$SD"/* "$SD"/.[!.]*; do
        [ -e "$f" ] || continue
        o=$(stat -L -c '%u:%g %a' "$f")
        case "$o" in
            0:0\ *[0145][0145]) ;;
            *) ng "$f 不是 root 擁有或其他帳號可寫($o)" ;;
        esac
    done
    while [ $# -ge 3 ]; do
        name=$1 sha=$2 line=$3
        shift 3
        st_file "$SD/$name" "755 0:0"
        got=$(sha256sum "$SD/$name" 2>/dev/null | cut -d' ' -f1)
        if [ "$got" = "$sha" ]; then ok "$name 與 repo 相同"; else ng "$name 與 repo 不同(重新 deploy)"; fi
        n=$(grep -cF "$MARK$name" "$CFG" || true)
        if [ "$n" = 1 ] && grep -qxF "$line" "$CFG"; then ok "$name 排程:$line"; else ng "$name 排程有 $n 行或內容與設定不同,應該是:$line"; fi
    done
    if [ -d /usb ]; then
        f=$(ls /usb/daily 2>/dev/null | grep '^nas-backup-[0-9]\{8\}\.tar\.gz\.enc$' | sort | tail -1 || true)
        if [ -z "$f" ]; then
            ng "USB 上沒有每日備份"
        else
            d=$(echo "$f" | sed 's/^nas-backup-\([0-9]\{8\}\).*/\1/')
            if [ "$d" -ge "${MIN_DAY:-0}" ]; then ok "USB 最新備份 $f"; else ng "USB 最新備份 $f 太舊(應該不早於 $MIN_DAY)"; fi
            st_file "/usb/daily/$f" "600 0:0"
            if (cd /usb/daily && sha256sum -c "$f.sha256" >/dev/null 2>&1); then ok "$f sha256 OK"; else ng "$f sha256 不符"; fi
        fi
    fi
    exit $R
}

usb_sha() {
    if (cd "/usb/$1" && sha256sum -c "$2.sha256" >/dev/null 2>&1); then echo "sha256 OK"; else echo "sha256 不符:$1/$2" >&2; exit 1; fi
}

op=${1:-}
[ $# -gt 0 ] && shift
case "$op" in
    deploy) install_script "$1"; set_cron "$MARK$1" "$2"; fix_perms ;;
    fix-perms) fix_perms; echo "權限已修正" ;;
    status) status "$@" ;;
    usb-latest) ls /usb/daily 2>/dev/null | grep '^nas-backup-[0-9]\{8\}\.tar\.gz\.enc$' | sort | tail -1 ;;
    usb-sha) usb_sha "$1" "$2" ;;
    usb-cat) cat "/usb/$1/$2" ;;
    untar) tar xzf - -C /restore && chmod 700 /restore && echo "還原完成:$(find /restore | wc -l) 個項目" ;;
    rm-restore) rm -rf "/p/$1" ;;
    *) echo "不認得的內部指令:$op" >&2; exit 2 ;;
esac
