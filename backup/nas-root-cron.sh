#!/bin/bash
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/.." && pwd)
INNER="$HERE/nas-root-cron-inner.sh"
CONFIG="$HERE/nas-root-cron.env"

DOCKER=""
IMAGE=python:3.13-alpine
NAS_BACKUP=/share/nas-backup
CRONTAB=/etc/config/crontab
SPOOL=/tmp/cron/crontabs
SYSLOG_HOST=""
FIX_HOMES_GID=""
FIX_HOMES_SKIP=""
FIX_HOMES_HOMES=/share/homes
FIX_HOMES_SCHEDULE="*/15 * * * *"
USB_DEST=""
USB_KEY=/share/nas-backup/keys/usb-backup.key
USB_SCHEDULE="30 2 * * *"
USB_MAX_AGE_DAYS=2
TIGHTEN_NAS_BACKUP=no
ACCEPT_WRITABLE="/tmp"

usage() {
    cat <<'EOF'
用法:bash nas-root-cron.sh [--config 設定檔] [--docker docker 路徑] <指令> [選項]

在 NAS 上用管理帳號執行。需要 root 的步驟用 Container Station 的 docker 跑一次性容器
(--rm --network none,只掛需要的路徑),不需要 root 密碼。

指令:
  status                     唯讀檢查:crontab 權限、crontab 與 spool 一致、排程各一行且與設定相同、
                             腳本與 repo 相同且只有 root 可寫、crond 在跑、USB 最新備份。有問題結束碼 1
  deploy fix-homes           安裝 ldap/fix-homes.sh 並設定排程
  deploy usb-backup          安裝 backup/nas-backup-to-usb.sh 並設定排程
  deploy all                 設定檔有填的都部署
  fix-perms                  只留 root 可寫:scripts/ 與裡面的檔案、root-cron-backup/、crontab(644)、
                             spool(600),並改成最小 ACL。<NAS_BACKUP> 本身只有 TIGHTEN_NAS_BACKUP=yes 才改
  usb-verify [--date 日期]   檢查 USB 備份的 sha256,解密後列出筆數(預設最新一份,日期格式 YYYYMMDD)
  usb-restore --date 日期 --to 資料夾
                             解密還原到新的 700 資料夾(絕對路徑、不能已存在、不能在備份資料夾底下)
  usb-restore-clean --to 資料夾
                             刪掉 usb-restore 產生的資料夾(裡面是 root 的檔案)
  help                       顯示這段說明

設定檔(預設 backup/nas-root-cron.env,範例 nas-root-cron.env.example):
  SYSLOG_HOST、FIX_HOMES_GID、FIX_HOMES_SKIP、USB_DEST 等,沒填的指令不能用。
  修改前的 crontab 與被取代的腳本備份在 <NAS_BACKUP>/root-cron-backup/(700 root)。
EOF
}

die() { echo "nas-root-cron: $1" >&2; exit "${2:-2}"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --config) [ $# -ge 2 ] || die "--config 要給檔案"; CONFIG=$2; shift 2 ;;
        --docker) [ $# -ge 2 ] || die "--docker 要給路徑"; DOCKER_OPT=$2; shift 2 ;;
        -h|--help|help) usage; exit 0 ;;
        *) break ;;
    esac
done
[ $# -gt 0 ] || { usage >&2; exit 2; }
CMD=$1
shift

[ -f "$CONFIG" ] || die "找不到設定檔 $CONFIG(從 nas-root-cron.env.example 複製一份)"
. "$CONFIG"
[ -n "${DOCKER_OPT:-}" ] && DOCKER=$DOCKER_OPT

find_docker() {
    [ -n "$DOCKER" ] && return 0
    local p
    p=$(/sbin/getcfg container-station Install_Path -f /etc/config/qpkg.conf 2>/dev/null || true)
    [ -n "$p" ] && [ -x "$p/bin/docker" ] && { DOCKER="$p/bin/docker"; return 0; }
    DOCKER=$(command -v docker 2>/dev/null || true)
    [ -n "$DOCKER" ] || die "找不到 docker,用 --docker 或設定檔的 DOCKER 指定"
}

real() {
    local r
    r=$(readlink -f "$1" 2>/dev/null) && [ -n "$r" ] || die "無法解析路徑 $1"
    echo "$r"
}

safe() {
    case "$2" in
        ''|*[!A-Za-z0-9._/:-]*) die "$1 有不允許的字元(只能英數字與 . _ / : -):$2" ;;
    esac
}

apath() {
    case "$2" in
        /*) ;;
        *) die "$1 要是絕對路徑:$2" ;;
    esac
    case "$2" in
        */|*//*|*[!A-Za-z0-9._/-]*) die "$1 格式錯誤(不能結尾 /、不能有 //,只能英數字與 . _ / -):$2" ;;
    esac
    [ "$2" != / ] || die "$1 不能是 /"
}

sched() {
    local s=$2 n f
    case "$s" in *[!0-9*/,\ -]*|'') die "$1 格式錯誤:$s" ;; esac
    n=$(echo "$s" | awk '{print NF}')
    [ "$n" = 5 ] || die "$1 要有 5 欄:$s"
    set -f
    for f in $s; do
        echo "$f" | grep -Eq '^(\*|[0-9]+(-[0-9]+)?)(/[1-9][0-9]*)?(,(\*|[0-9]+(-[0-9]+)?)(/[1-9][0-9]*)?)*$' || die "$1 欄位格式錯誤:$f"
    done
    set +f
}

line_fix_homes() {
    case "$FIX_HOMES_GID" in ''|*[!0-9]*) die "FIX_HOMES_GID 要是數字 gid" ;; esac
    safe SYSLOG_HOST "$SYSLOG_HOST"
    safe FIX_HOMES_HOMES "$FIX_HOMES_HOMES"
    sched FIX_HOMES_SCHEDULE "$FIX_HOMES_SCHEDULE"
    local l="$FIX_HOMES_SCHEDULE /bin/bash $NAS_BACKUP/scripts/fix-homes.sh --homes $FIX_HOMES_HOMES --gid $FIX_HOMES_GID" s
    set -f
    for s in $FIX_HOMES_SKIP; do
        safe FIX_HOMES_SKIP "$s"
        case "$s" in -*) die "FIX_HOMES_SKIP 不能用 - 開頭:$s" ;; esac
        l="$l --skip $s"
    done
    set +f
    echo "$l --syslog-host $SYSLOG_HOST >/dev/null 2>&1"
}

line_usb_backup() {
    [ -n "$USB_DEST" ] || die "設定檔沒有 USB_DEST"
    safe USB_DEST "$USB_DEST"
    safe SYSLOG_HOST "$SYSLOG_HOST"
    sched USB_SCHEDULE "$USB_SCHEDULE"
    safe USB_KEY "$USB_KEY"
    local x=""
    [ "$NAS_BACKUP" = /share/nas-backup ] || x="$x --src $NAS_BACKUP"
    [ "$USB_KEY" = /share/nas-backup/keys/usb-backup.key ] || x="$x --key $USB_KEY"
    echo "$USB_SCHEDULE /bin/bash $NAS_BACKUP/scripts/nas-backup-to-usb.sh --dest $USB_DEST$x --syslog-host $SYSLOG_HOST >/dev/null 2>&1"
}

src_of() {
    case "$1" in
        fix-homes) echo "$REPO/ldap/fix-homes.sh" ;;
        usb-backup) echo "$REPO/backup/nas-backup-to-usb.sh" ;;
    esac
}
file_of() {
    case "$1" in
        fix-homes) echo fix-homes.sh ;;
        usb-backup) echo nas-backup-to-usb.sh ;;
    esac
}

TS=$(date +%Y%m%d-%H%M%S)
apath NAS_BACKUP "$NAS_BACKUP"
apath CRONTAB "$CRONTAB"
apath SPOOL "$SPOOL"
apath USB_KEY "$USB_KEY"
apath FIX_HOMES_HOMES "$FIX_HOMES_HOMES"
[ -z "$USB_DEST" ] || apath USB_DEST "$USB_DEST"
set -f
for a in $ACCEPT_WRITABLE; do apath ACCEPT_WRITABLE "$a"; done
set +f
case "$TIGHTEN_NAS_BACKUP" in yes|no) ;; *) die "TIGHTEN_NAS_BACKUP 只能是 yes 或 no" ;; esac
case "$USB_MAX_AGE_DAYS" in ''|*[!0-9]*) die "USB_MAX_AGE_DAYS 要是天數(數字):$USB_MAX_AGE_DAYS" ;; esac

crun() {
    find_docker
    "$DOCKER" run --rm --network none -e TS="$TS" -e MARK="$NAS_BACKUP/scripts/" -e RMARK="$(real "$NAS_BACKUP")/scripts/" \
        -e TIGHTEN="$TIGHTEN_NAS_BACKUP" -e CFGPATHS="$CRONTAB $(real "$CRONTAB")" \
        -v "$INNER:/nrc-inner.sh:ro" "$@"
}

need_paths() {
    [ -d "$(real "$NAS_BACKUP")" ] || die "找不到 $NAS_BACKUP" 1
    [ -f "$(real "$CRONTAB")" ] || die "找不到 $CRONTAB" 1
    [ -d "$(real "$SPOOL")" ] || die "找不到 $SPOOL" 1
}

base_mounts() {
    need_paths
    M=(-v "$(real "$NAS_BACKUP"):/nb" -v "$(real "$CRONTAB"):/cfg/crontab" -v "$(real "$SPOOL"):/spool")
}

deploy_one() {
    local job=$1 line src name
    line=$("line_${job//-/_}") || exit 2
    src=$(src_of "$job")
    name=$(file_of "$job")
    [ -f "$src" ] || die "找不到 $src"
    base_mounts
    echo "== deploy $job"
    crun "${M[@]}" -v "$src:/src/$name:ro" "$IMAGE" sh /nrc-inner.sh deploy "$name" "$line" || die "deploy $job 失敗" 1
}

configured() {
    case "$1" in
        fix-homes) [ -n "$FIX_HOMES_GID" ] ;;
        usb-backup) [ -n "$USB_DEST" ] ;;
    esac
}

cmd_deploy() {
    [ $# -ge 1 ] || die "deploy 要指定 fix-homes、usb-backup 或 all"
    case "$1" in
        fix-homes|usb-backup) deploy_one "$1" ;;
        all)
            local j n=0
            for j in fix-homes usb-backup; do
                if configured "$j"; then deploy_one "$j"; n=$((n + 1)); fi
            done
            [ "$n" -gt 0 ] || die "設定檔沒有任何要部署的項目"
            ;;
        *) die "不認得的 deploy 項目:$1" ;;
    esac
}

accepted() {
    local a
    set -f
    for a in $ACCEPT_WRITABLE; do
        [ "$a" = "$1" ] && { set +f; return 0; }
    done
    set +f
    return 1
}

dir_ok() {
    local d=$1 o acl
    if accepted "$d"; then
        o=$(stat -c '%u %a' "$d" 2>/dev/null || echo missing)
        case "$o" in
            0\ 1[0-7][0-7][0-7]|0\ [0-7][0145][0145]|0\ [0-7][0-7][0145][0145]) ;;
            *) echo "注意 上層資料夾 $d 其他帳號可寫($o),設定為已接受(ACCEPT_WRITABLE)" ;;
        esac
        return 0
    fi
    o=$(stat -c '%u %a' "$d" 2>/dev/null || echo missing)
    case "$o" in
        0\ 1[0-7][0-7][0-7]|0\ [0-7][0145][0145]|0\ [0-7][0-7][0145][0145]) ;;
        *) echo "NG  上層資料夾 $d 不是 root 擁有或其他帳號可寫($o)"; return 1 ;;
    esac
    if command -v getfacl >/dev/null 2>&1; then
        acl=$(getfacl -cpn "$d" 2>/dev/null | grep -E '^(user|group):[^:]+:.w' || true)
        [ -z "$acl" ] || { echo "NG  上層資料夾 $d 有寫入 ACL:$(echo $acl)"; return 1; }
    fi
    return 0
}

chain_ok() {
    local p=$1 d rc=0 o
    d=$p
    while [ "$d" != / ]; do
        if [ -L "$d" ]; then
            o=$(stat -c '%u' "$d" 2>/dev/null || echo missing)
            [ "$o" = 0 ] || { echo "NG  符號連結 $d 不是 root 擁有($o)"; rc=1; }
        fi
        d=$(dirname "$d")
        dir_ok "$d" || rc=1
    done
    return "$rc"
}

ancestors_ok() {
    local rc=0 p
    for p in "$NAS_BACKUP" "$(real "$NAS_BACKUP")" "$SPOOL" "$(real "$SPOOL")" "$(real "$CRONTAB")"; do
        chain_ok "$p" || rc=1
    done
    [ "$rc" = 0 ] && echo "ok  上層資料夾都只有 root 可寫"
    return "$rc"
}

cmd_status() {
    local args=() j rc=0 min max usbm=() n=0 l
    for j in fix-homes usb-backup; do
        configured "$j" || continue
        l=$("line_${j//-/_}") || exit 2
        args+=("$(file_of "$j")" "$(sha256sum < "$(src_of "$j")" | cut -d' ' -f1)" "$l")
        n=$((n + 1))
    done
    [ "$n" -gt 0 ] || { echo "NG  設定檔沒有任何要檢查的項目(FIX_HOMES_GID、USB_DEST 都沒填)"; rc=1; }
    if [ -n "$USB_DEST" ] && [ -d "$USB_DEST" ]; then
        usbm=(-v "$(real "$USB_DEST"):/usb:ro")
    elif [ -n "$USB_DEST" ]; then
        echo "NG  USB 目錄 $USB_DEST 不存在(沒有掛載?)"
        rc=1
    fi
    min=$(date -d "@$(( $(date +%s) - USB_MAX_AGE_DAYS * 86400 ))" +%Y%m%d 2>/dev/null) || die "date -d 不能用,無法計算備份期限" 1
    case "$min" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;; *) die "無法計算備份期限" 1 ;; esac
    max=$(date -d "@$(( $(date +%s) + 86400 ))" +%Y%m%d 2>/dev/null) || die "date -d 不能用,無法計算備份期限" 1
    if [ -d "$NAS_BACKUP" ] && [ -f "$CRONTAB" ] && [ -d "$SPOOL" ]; then
        ancestors_ok || rc=1
        set -o pipefail
        crun -v "$(real "$NAS_BACKUP"):/nb:ro" -v "$(real "$CRONTAB"):/cfg/crontab:ro" -v "$(real "$SPOOL"):/spool:ro" \
            ${usbm[@]+"${usbm[@]}"} -e MIN_DAY="$min" -e MAX_DAY="$max" "$IMAGE" sh /nrc-inner.sh status ${args[@]+"${args[@]}"} \
            | sed -e "s#/nb/#$NAS_BACKUP/#g; s#/nb #$NAS_BACKUP #g; s#/cfg/crontab#$CRONTAB#g; s#/spool/#$SPOOL/#g; s#/usb/#$USB_DEST/#g" || rc=1
    else
        echo "NG  找不到 $NAS_BACKUP、$CRONTAB 或 $SPOOL"
        rc=1
    fi
    local procs
    procs=$(ps 2>/dev/null || true)
    if printf '%s\n' "$procs" | grep -E '(^|[ /])crond( |$)' >/dev/null; then echo "ok  crond 在跑"; else echo "NG  crond 沒有在跑"; rc=1; fi
    [ "$rc" = 0 ] && echo "全部正常" || echo "有問題,見上面 NG"
    exit "$rc"
}

cmd_fix_perms() {
    base_mounts
    crun "${M[@]}" "$IMAGE" sh /nrc-inner.sh fix-perms || die "fix-perms 失敗" 1
}

usb_mount() {
    [ -n "$USB_DEST" ] || die "設定檔沒有 USB_DEST"
    [ -d "$(real "$USB_DEST")" ] || die "USB 目錄 $USB_DEST 不存在(沒有掛載?)" 1
    UM=(-v "$(real "$USB_DEST"):/usb:ro")
}

pick() {
    local date=$1 f sub
    if [ -z "$date" ]; then
        f=$(crun "${UM[@]}" "$IMAGE" sh /nrc-inner.sh usb-latest)
        [ -n "$f" ] || die "USB 上沒有每日備份" 1
        echo "daily $f"
        return 0
    fi
    case "$date" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;; *) die "日期格式是 YYYYMMDD:$date" ;; esac
    f=nas-backup-$date.tar.gz.enc
    sub=$(crun "${UM[@]}" "$IMAGE" sh /nrc-inner.sh usb-find "$f") || die "找不到 $f" 1
    echo "$sub $f"
}

iter() { sed -n 's/^ITER=\([0-9]*\)$/\1/p' "$REPO/backup/nas-backup-to-usb.sh"; }

decrypt() {
    [ -r "$USB_KEY" ] || die "讀不到金鑰 $USB_KEY" 1
    command -v openssl >/dev/null 2>&1 || die "找不到 openssl" 1
    crun "${UM[@]}" "$IMAGE" sh /nrc-inner.sh usb-cat "$1" "$2" \
        | openssl enc -d -aes-256-cbc -pbkdf2 -iter "$(iter)" -pass file:"$USB_KEY"
}

parse_date_to() {
    DATE="" TO=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --date) [ $# -ge 2 ] || die "--date 要給值"; DATE=$2; shift 2 ;;
            --to) [ $# -ge 2 ] || die "--to 要給值"; TO=$2; shift 2 ;;
            *) die "不認得的選項:$1" ;;
        esac
    done
}

cmd_usb_verify() {
    parse_date_to "$@"
    usb_mount
    set -o pipefail
    local sub f n
    PICKED=$(pick "$DATE") || exit $?
    read -r sub f <<<"$PICKED"
    echo "檔案:$sub/$f"
    crun "${UM[@]}" "$IMAGE" sh /nrc-inner.sh usb-sha "$sub" "$f" || die "sha256 不符" 1
    n=$(decrypt "$sub" "$f" | tar tzf - | wc -l) || die "解密或解壓失敗" 1
    [ "$n" -gt 0 ] || die "解密後沒有內容" 1
    echo "解密 OK:$n 筆"
}

check_target() {
    apath --to "$TO"
    case "$(basename "$TO")" in .|..|'') die "--to 不能是 . 或 .." ;; esac
    [ -L "$TO" ] && die "$TO 是符號連結"
    local nb t
    nb=$(real "$NAS_BACKUP")
    PARENT=$(real "$(dirname "$TO")")
    [ -d "$PARENT" ] || die "上層資料夾 $(dirname "$TO") 不存在"
    case "$PARENT" in /|/share|/share/[!/]*_DATA|/share/homes) die "--to 要在使用者資料夾底下,不能是第一、二層的系統資料夾:$TO" ;; esac
    t="$PARENT/$(basename "$TO")"
    case "$t/" in "$nb"/*|"$NAS_BACKUP"/*) die "不能用 $NAS_BACKUP 或它底下的路徑" ;; esac
    case "$nb/" in "$t"/*) die "不能用 $NAS_BACKUP 的上層" ;; esac
    TARGET=$t
}

cmd_usb_restore() {
    parse_date_to "$@"
    [ -n "$DATE" ] || die "usb-restore 要給 --date"
    [ -n "$TO" ] || die "usb-restore 要給 --to"
    check_target
    [ -e "$TO" ] && die "$TO 已存在"
    usb_mount
    set -o pipefail
    local sub f
    PICKED=$(pick "$DATE") || exit $?
    read -r sub f <<<"$PICKED"
    crun "${UM[@]}" "$IMAGE" sh /nrc-inner.sh usb-sha "$sub" "$f" || die "sha256 不符" 1
    mkdir -m 700 "$TARGET" || die "無法建立 $TO" 1
    if ! decrypt "$sub" "$f" | crun -i -v "$TARGET:/restore" "$IMAGE" sh /nrc-inner.sh untar; then
        die "還原失敗,$TO 可能不完整,用 usb-restore-clean 刪掉" 1
    fi
    echo "已還原到 $TO/data(檔案屬於 root;看內容用 docker,用完以 usb-restore-clean 刪除)"
}

cmd_usb_restore_clean() {
    parse_date_to "$@"
    [ -n "$TO" ] || die "要給 --to"
    check_target
    [ -d "$TARGET" ] || die "$TO 不存在"
    crun -v "$PARENT:/p" "$IMAGE" sh /nrc-inner.sh rm-restore "$(basename "$TARGET")"
    case $? in
        0) echo "已刪除 $TO" ;;
        3) die "拒絕刪除 $TO(不是 usb-restore 建的資料夾)" ;;
        *) die "刪除失敗" 1 ;;
    esac
}

case "$CMD" in
    status) cmd_status ;;
    deploy) cmd_deploy "$@" ;;
    fix-perms) cmd_fix_perms ;;
    usb-verify) cmd_usb_verify "$@" ;;
    usb-restore) cmd_usb_restore "$@" ;;
    usb-restore-clean) cmd_usb_restore_clean "$@" ;;
    *) usage >&2; die "不認得的指令:$CMD" ;;
esac
