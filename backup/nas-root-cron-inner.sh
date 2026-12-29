#!/bin/sh
set -eu
NB=${NB:-/nb}
CFG=${CFG:-/cfg/crontab}
SPOOLD=${SPOOLD:-/spool}
SRCD=${SRCD:-/src}
USBD=${USBD:-/usb}
RESTORE=${RESTORE:-/restore}
PD=${PD:-/p}
TS=${TS:-$(date +%Y%m%d-%H%M%S)}
MARK=${MARK:-}
RMARK=${RMARK:-$MARK}
BK="$NB/root-cron-backup"
SD="$NB/scripts"
FLAG=.nas-root-cron-restore
TIGHTEN=${TIGHTEN:-no}
CFGPATHS=${CFGPATHS:-}

spool_link_ok() {
    [ -L "$SPOOLD/admin" ] || return 1
    t=$(readlink "$SPOOLD/admin")
    for c in $CFGPATHS; do
        [ "$t" = "$c" ] && return 0
    done
    return 1
}

acl_min() {
    python3 - "$@" <<'PY'
import os, stat, struct, sys
def fix(p):
    st = os.lstat(p)
    if stat.S_ISLNK(st.st_mode):
        return
    m = st.st_mode & 0o777
    ents = ((1, (m >> 6) & 7), (4, (m >> 3) & 7), (0x20, m & 7))
    try:
        os.setxattr(p, "system.posix_acl_access", struct.pack("<I", 2) + b"".join(struct.pack("<HHI", t, v, 0xffffffff) for t, v in ents), follow_symlinks=False)
    except OSError as e:
        if e.errno != 95:
            raise
        return
    if stat.S_ISDIR(st.st_mode):
        try:
            os.removexattr(p, "system.posix_acl_default", follow_symlinks=False)
        except OSError as e:
            if e.errno not in (61, 95):
                raise
args = sys.argv[1:]
rec = args and args[0] == "-R"
if rec:
    args = args[1:]
for a in args:
    fix(a)
    if rec and os.path.isdir(a) and not os.path.islink(a):
        for root, dirs, files in os.walk(a):
            for n in dirs + files:
                fix(os.path.join(root, n))
PY
}

acl_extra() {
    python3 - "$1" <<'PY'
import os, struct, sys
p = sys.argv[1]
bad = []
for a in ("system.posix_acl_access", "system.posix_acl_default"):
    try:
        b = os.getxattr(p, a, follow_symlinks=False)
    except OSError as e:
        if e.errno in (61, 95):
            continue
        bad.append("讀不到 ACL(%s)" % e.strerror)
        continue
    if a.endswith("default"):
        bad.append("default")
        continue
    for i in range(4, len(b), 8):
        t, v, q = struct.unpack("<HHI", b[i:i + 8])
        if t in (2, 8) and v & 2:
            bad.append("%s:%d:w" % ("user" if t == 2 else "group", q))
print(" ".join(bad))
PY
}

mkbk() {
    [ -L "$BK" ] && { echo "$BK 是符號連結,不處理(先刪掉這個連結)" >&2; exit 1; }
    mkdir -p "$BK"
    chown 0:0 "$BK"
    chmod 700 "$BK"
    acl_min "$BK"
}

bkcopy() {
    dst="$BK/$2"
    n=1
    while [ -e "$dst" ]; do dst="$BK/$2.$n"; n=$((n + 1)); done
    cp "$1" "$dst"
    chmod 600 "$dst"
    acl_min "$dst"
}

fix_perms() {
    if [ "$TIGHTEN" = yes ]; then
        chown 0:0 "$NB"
        chmod 755 "$NB"
        acl_min "$NB"
    fi
    chown 0:0 "$CFG"
    chmod 644 "$CFG"
    acl_min "$CFG"
    if spool_link_ok; then
        :
    elif [ -L "$SPOOLD/admin" ]; then
        echo "$SPOOLD/admin 是符號連結,但不是連到 crontab,不處理" >&2
        exit 1
    elif [ -f "$SPOOLD/admin" ]; then
        chown 0:0 "$SPOOLD/admin"
        chmod 600 "$SPOOLD/admin"
        acl_min "$SPOOLD/admin"
    fi
    [ -L "$SD" ] && { echo "$SD 是符號連結,不處理" >&2; exit 1; }
    mkdir -p "$SD"
    chown 0:0 "$SD"
    chmod 755 "$SD"
    acl_min "$SD"
    skipped=0
    for f in "$SD"/* "$SD"/.[!.]* "$SD"/..?*; do
        if [ -L "$f" ]; then echo "略過符號連結 $f(確認後手動刪掉)" >&2; skipped=1; continue; fi
        [ -e "$f" ] || continue
        if [ ! -f "$f" ]; then echo "略過不是一般檔案的 $f(確認後手動處理)" >&2; skipped=1; continue; fi
        chown 0:0 "$f"
        case "$f" in
            *.sh) chmod 755 "$f" ;;
            *) chmod 600 "$f" ;;
        esac
        acl_min "$f"
    done
    if [ -L "$BK" ]; then
        echo "$BK 是符號連結,不處理" >&2
        skipped=1
    elif [ -d "$BK" ]; then
        chown -R 0:0 "$BK"
        chmod 700 "$BK"
        find "$BK" -type f -exec chmod 600 {} +
        acl_min -R "$BK"
    fi
    [ "$skipped" = 0 ] || { echo "有項目沒有處理,見上面" >&2; return 1; }
}

install_script() {
    name=$1
    src=$SRCD/$name
    [ -f "$src" ] || { echo "找不到 $src" >&2; exit 1; }
    mkbk
    if [ -L "$SD/$name" ]; then
        echo "$SD/$name 是符號連結,不處理" >&2
        exit 1
    fi
    if [ -f "$SD/$name" ]; then
        if cmp -s "$src" "$SD/$name"; then
            echo "腳本不變:$name"
            return 0
        fi
        bkcopy "$SD/$name" "$name.$TS"
    fi
    rm -f "$SD/.$name.tmp"
    cp "$src" "$SD/.$name.tmp"
    chown 0:0 "$SD/.$name.tmp"
    chmod 755 "$SD/.$name.tmp"
    acl_min "$SD/.$name.tmp"
    mv -f "$SD/.$name.tmp" "$SD/$name"
    echo "已安裝腳本:$name"
}

matchawk='{ s = $0; sub(/^[ \t]+/, "", s); hit = (substr(s, 1, 1) != "#") && (index($0 " ", a " ") || index($0 " ", b " ")) }'

set_cron() {
    name=$1
    line=$2
    [ -L "$SPOOLD/cron.update" ] && { echo "$SPOOLD/cron.update 是符號連結,不處理" >&2; exit 1; }
    link=no
    if spool_link_ok; then
        link=yes
    elif [ -L "$SPOOLD/admin" ]; then
        echo "$SPOOLD/admin 是符號連結,但不是連到 crontab,不處理" >&2
        exit 1
    fi
    tmp=$(mktemp)
    awk -v a="$MARK$name" -v b="$RMARK$name" -v l="$line" "$matchawk"' hit { if (!d) { print l; d = 1 } next } { print } END { if (!d) print l }' "$CFG" > "$tmp"
    if cmp -s "$tmp" "$CFG" && { [ "$link" = yes ] || { [ -f "$SPOOLD/admin" ] && cmp -s "$CFG" "$SPOOLD/admin"; }; }; then
        echo "排程不變"
        rm -f "$tmp"
        return 0
    fi
    mkbk
    bkcopy "$CFG" "crontab.config.$TS.$name"
    [ "$link" = no ] && [ -f "$SPOOLD/admin" ] && bkcopy "$SPOOLD/admin" "crontab.spool.$TS.$name"
    cat "$tmp" > "$CFG"
    rm -f "$tmp"
    if [ "$link" = no ]; then
        cat "$CFG" > "$SPOOLD/admin"
        chown 0:0 "$SPOOLD/admin"
        chmod 600 "$SPOOLD/admin"
    fi
    echo admin >> "$SPOOLD/cron.update"
    echo "排程已更新:$line"
}

count_lines() {
    awk -v a="$MARK$1" -v b="$RMARK$1" "$matchawk"' hit { n++ } END { print n + 0 }' "$CFG"
}

R=0
ok() { echo "ok  $*"; }
ng() { echo "NG  $*"; R=1; }

aclchk() {
    x=$(acl_extra "$1")
    [ -z "$x" ] || ng "$1 有多餘的 ACL:$x"
}

st_exact() {
    if [ -L "$1" ]; then ng "$1 是符號連結"; return; fi
    got=$(stat -c '%a %u:%g' "$1" 2>/dev/null || echo missing)
    if [ "$got" = "$2" ]; then ok "$1 $got"; else ng "$1 是 $got,應該是 $2"; fi
    [ "$got" = missing ] || aclchk "$1"
}

root_only() {
    if [ -L "$1" ]; then ng "$1 是符號連結"; return; fi
    o=$(stat -c '%u:%g %a' "$1" 2>/dev/null || echo missing)
    case "$o" in
        0:*\ *[0145][0145]) ok "$1 只有 root 可寫($o)" ;;
        *) ng "$1 不是 root 擁有或其他帳號可寫($o)" ;;
    esac
    [ "$o" = missing ] || aclchk "$1"
}

sha_ok() {
    d=$1 f=$2
    [ -f "$d/$f.sha256" ] || return 1
    [ "$(wc -l < "$d/$f.sha256")" -eq 1 ] || return 1
    [ "$(awk '{print $2}' "$d/$f.sha256")" = "$f" ] || return 1
    (cd "$d" && sha256sum -c "$f.sha256" >/dev/null 2>&1)
}

status() {
    if [ "$TIGHTEN" = yes ]; then
        root_only "$NB"
    else
        o=$(stat -c '%u:%g %a' "$NB")
        x=$(acl_extra "$NB")
        case "$o" in
            0:*\ *[0145][0145]) [ -z "$x" ] && ok "$NB 只有 root 可寫($o)" || echo "注意 $NB 有其他帳號可寫的 ACL:$x(TIGHTEN_NAS_BACKUP=yes 才會收緊)" ;;
            *) echo "注意 $NB 其他帳號可寫($o${x:+,ACL:$x}),能寫的帳號可以換掉 scripts/(TIGHTEN_NAS_BACKUP=yes 才會收緊)" ;;
        esac
    fi
    st_exact "$CFG" "644 0:0"
    if spool_link_ok; then
        ok "$SPOOLD/admin 是連到 crontab 的符號連結(QNAP 開機時建立)"
    else
        st_exact "$SPOOLD/admin" "600 0:0"
        if [ -f "$SPOOLD/admin" ] && cmp -s "$CFG" "$SPOOLD/admin"; then ok "crontab 與 spool 相同"; else ng "crontab 與 spool 不同(crond 用的是 spool)"; fi
    fi
    st_exact "$SD" "755 0:0"
    if [ -L "$BK" ]; then
        ng "$BK 是符號連結(刪掉這個連結)"
    elif [ -e "$BK" ] && [ "$TIGHTEN" = yes ]; then
        st_exact "$BK" "700 0:0"
    elif [ -e "$BK" ]; then
        got=$(stat -c '%a %u:%g' "$BK")
        case "$got" in
            7[0-7]0\ 0:0) ok "$BK $got" ;;
            *) ng "$BK 是 $got,應該是 root 擁有、其他帳號不能進入" ;;
        esac
        x=$(acl_extra "$BK")
        [ -z "$x" ] || echo "注意 $BK 有從 $NB 繼承的 ACL:$x(和 $NB 本身相同,TIGHTEN_NAS_BACKUP=yes 才會收緊)"
    fi
    for f in "$SD"/* "$SD"/.[!.]* "$SD"/..?*; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        root_only "$f"
    done
    while [ $# -ge 3 ]; do
        name=$1 sha=$2 line=$3
        shift 3
        st_exact "$SD/$name" "755 0:0"
        got=$(sha256sum "$SD/$name" 2>/dev/null | cut -d' ' -f1)
        if [ "$got" = "$sha" ]; then ok "$name 與 repo 相同"; else ng "$name 與 repo 不同(重新 deploy)"; fi
        n=$(count_lines "$name")
        if [ "$n" = 1 ] && grep -qxF "$line" "$CFG"; then ok "$name 排程:$line"; else ng "$name 排程有 $n 行或內容與設定不同,應該是:$line"; fi
    done
    if [ -d "$USBD" ]; then
        f=$(ls "$USBD/daily" 2>/dev/null | grep '^nas-backup-[0-9]\{8\}\.tar\.gz\.enc$' | sort | tail -1 || true)
        if [ -z "$f" ]; then
            ng "USB 上沒有每日備份"
        else
            d=$(echo "$f" | sed 's/^nas-backup-\([0-9]\{8\}\).*/\1/')
            if [ "$d" -gt "$MAX_DAY" ]; then ng "USB 上有未來日期的備份 $f(檔名日期晚於 $MAX_DAY)"
            elif [ "$d" -ge "$MIN_DAY" ]; then ok "USB 最新備份 $f"
            else ng "USB 最新備份 $f 太舊(應該不早於 $MIN_DAY)"; fi
            st_exact "$USBD/daily/$f" "600 0:0"
            if sha_ok "$USBD/daily" "$f"; then ok "$f sha256 OK"; else ng "$f sha256 不符或檢查檔不對"; fi
        fi
    fi
    exit $R
}

untar() {
    [ -d "$RESTORE" ] && [ ! -L "$RESTORE" ] || exit 1
    chown 0:0 "$RESTORE"
    chmod 700 "$RESTORE"
    acl_min "$RESTORE"
    : > "$RESTORE/$FLAG"
    chmod 600 "$RESTORE/$FLAG"
    acl_min "$RESTORE/$FLAG"
    mkdir -m 700 "$RESTORE/data"
    acl_min "$RESTORE/data"
    rc=0
    tar xzf - --numeric-owner -C "$RESTORE/data" || rc=1
    chmod 700 "$RESTORE/data"
    acl_min -R "$RESTORE"
    [ "$rc" = 0 ] || { echo "解壓失敗" >&2; exit 1; }
    echo "還原完成:$(find "$RESTORE/data" | wc -l) 個項目"
}

rm_restore() {
    n=$1
    case "$n" in ''|.|..|*/*) echo "不允許的名稱:$n" >&2; exit 3 ;; esac
    t="$PD/$n"
    if [ -L "$t" ] || [ ! -d "$t" ]; then echo "$n 不是資料夾" >&2; exit 3; fi
    if [ ! -f "$t/$FLAG" ] || [ -L "$t/$FLAG" ] || [ "$(stat -c %u:%g "$t/$FLAG")" != 0:0 ] || [ "$(stat -c %u "$t")" != 0 ]; then
        echo "$n 不是 usb-restore 建的(沒有 root 的 $FLAG)" >&2
        exit 3
    fi
    rm -rf "$t"
}

op=${1:-}
[ $# -gt 0 ] && shift
case "$op" in
    deploy) fix_perms; install_script "$1"; set_cron "$1" "$2"; fix_perms ;;
    fix-perms) fix_perms; echo "權限已修正" ;;
    status) status "$@" ;;
    usb-latest) ls "$USBD/daily" 2>/dev/null | grep '^nas-backup-[0-9]\{8\}\.tar\.gz\.enc$' | sort | tail -1 ;;
    usb-sha) if sha_ok "$USBD/$1" "$2"; then echo "sha256 OK"; else echo "sha256 不符或檢查檔不對:$1/$2" >&2; exit 1; fi ;;
    usb-cat) cat "$USBD/$1/$2" ;;
    usb-find) if [ -f "$USBD/daily/$1" ]; then echo daily; elif [ -f "$USBD/weekly/$1" ]; then echo weekly; else exit 1; fi ;;
    untar) untar ;;
    rm-restore) rm_restore "$1" ;;
    *) echo "不認得的內部指令:$op" >&2; exit 2 ;;
esac
