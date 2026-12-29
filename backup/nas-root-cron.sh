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

usage() {
    cat <<'EOF'
用法:bash nas-root-cron.sh [--config 設定檔] <指令> [選項]

在 NAS 上用管理帳號執行。需要 root 的步驟用 Container Station 的 docker 跑一次性容器
(--rm --network none,只掛需要的路徑),不需要 root 密碼。

指令:
  status                     唯讀檢查:crontab 權限、crontab 與 spool 一致、排程各一行且與設定相同、
                             腳本與 repo 相同且只有 root 可寫、crond 在跑、USB 最新備份。有問題結束碼 1
  deploy fix-homes           安裝 ldap/fix-homes.sh 並設定排程
  deploy usb-backup          安裝 backup/nas-backup-to-usb.sh 並設定排程
  deploy all                 設定檔有填的都部署
  fix-perms                  crontab 改回 644 root;scripts 資料夾與裡面的檔案改成只有 root 可寫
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

die() { echo "nas-root-cron: $*" >&2; exit "${2:-2}"; }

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

if [ -f "$CONFIG" ]; then
    . "$CONFIG"
fi
[ -n "${DOCKER_OPT:-}" ] && DOCKER=$DOCKER_OPT

find_docker() {
    [ -n "$DOCKER" ] && return 0
    local p
    p=$(/sbin/getcfg container-station Install_Path -f /etc/config/qpkg.conf 2>/dev/null || true)
    [ -n "$p" ] && [ -x "$p/bin/docker" ] && { DOCKER="$p/bin/docker"; return 0; }
    DOCKER=$(command -v docker 2>/dev/null || true)
    [ -n "$DOCKER" ] || die "找不到 docker,用 --docker 或設定檔的 DOCKER 指定"
}

real() { readlink -f "$1" 2>/dev/null || echo "$1"; }

safe() {
    case "$2" in
        ''|*[!A-Za-z0-9._/:-]*) die "$1 有不允許的字元(只能英數字與 . _ / : -):$2" ;;
    esac
}

sched() {
    local s=$2 n
    case "$s" in *[!0-9*/,\ -]*|'') die "$1 格式錯誤:$s" ;; esac
    n=$(echo "$s" | awk '{print NF}')
    [ "$n" = 5 ] || die "$1 要有 5 欄:$s"
}

line_fix_homes() {
    case "$FIX_HOMES_GID" in ''|*[!0-9]*) die "FIX_HOMES_GID 要是數字 gid" ;; esac
    safe SYSLOG_HOST "$SYSLOG_HOST"
    safe FIX_HOMES_HOMES "$FIX_HOMES_HOMES"
    sched FIX_HOMES_SCHEDULE "$FIX_HOMES_SCHEDULE"
    local l="$FIX_HOMES_SCHEDULE /bin/bash $NAS_BACKUP/scripts/fix-homes.sh --homes $FIX_HOMES_HOMES --gid $FIX_HOMES_GID" s
    for s in $FIX_HOMES_SKIP; do
        safe FIX_HOMES_SKIP "$s"
        l="$l --skip $s"
    done
    echo "$l --syslog-host $SYSLOG_HOST >/dev/null 2>&1"
}

line_usb_backup() {
    [ -n "$USB_DEST" ] || die "設定檔沒有 USB_DEST"
    safe USB_DEST "$USB_DEST"
    safe SYSLOG_HOST "$SYSLOG_HOST"
    sched USB_SCHEDULE "$USB_SCHEDULE"
    echo "$USB_SCHEDULE /bin/bash $NAS_BACKUP/scripts/nas-backup-to-usb.sh --dest $USB_DEST --syslog-host $SYSLOG_HOST >/dev/null 2>&1"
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
safe NAS_BACKUP "$NAS_BACKUP"

crun() {
    find_docker
    "$DOCKER" run --rm --network none -e TS="$TS" -e MARK="$NAS_BACKUP/scripts/" \
        -v "$INNER:/nrc-inner.sh:ro" "$@"
}

base_mounts() {
    M=(-v "$(real "$NAS_BACKUP"):/nb" -v "$(real "$CRONTAB"):/cfg/crontab" -v "$(real "$SPOOL"):/spool")
}

deploy_one() {
    local job=$1 line src name
    line=$("line_${job//-/_}") || exit 2
    src=$(src_of "$job")
    name=$(file_of "$job")
    [ -f "$src" ] || die "找不到 $src"
    [ -f "$(real "$CRONTAB")" ] || die "找不到 $CRONTAB"
    [ -d "$(real "$SPOOL")" ] || die "找不到 $SPOOL"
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

cmd_status() {
    local args=() j rc=0 min usbm=()
    for j in fix-homes usb-backup; do
        configured "$j" || continue
        args+=("$(file_of "$j")" "$(sha256sum < "$(src_of "$j")" | cut -d' ' -f1)" "$("line_${j//-/_}")")
    done
    if [ -n "$USB_DEST" ] && [ -d "$(real "$USB_DEST")" ]; then
        usbm=(-v "$(real "$USB_DEST"):/usb:ro")
    elif [ -n "$USB_DEST" ]; then
        echo "NG  USB 目錄 $USB_DEST 不存在(沒有掛載?)"
        rc=1
    fi
    min=$(date -d "@$(( $(date +%s) - USB_MAX_AGE_DAYS * 86400 ))" +%Y%m%d)
    crun -v "$(real "$NAS_BACKUP"):/nb:ro" -v "$(real "$CRONTAB"):/cfg/crontab:ro" -v "$(real "$SPOOL"):/spool:ro" \
        ${usbm[@]+"${usbm[@]}"} -e MIN_DAY="$min" "$IMAGE" sh /nrc-inner.sh status ${args[@]+"${args[@]}"} || rc=1
    if ps 2>/dev/null | grep -q '[c]rond'; then echo "ok  crond 在跑"; else echo "NG  crond 沒有在跑"; rc=1; fi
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
    local date=$1 f
    if [ -z "$date" ]; then
        f=$(crun "${UM[@]}" "$IMAGE" sh /nrc-inner.sh usb-latest)
        [ -n "$f" ] || die "USB 上沒有每日備份" 1
        echo "daily $f"
        return 0
    fi
    case "$date" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;; *) die "日期格式是 YYYYMMDD:$date" ;; esac
    f=nas-backup-$date.tar.gz.enc
    if [ -e "$(real "$USB_DEST")/daily/$f" ]; then echo "daily $f"
    elif [ -e "$(real "$USB_DEST")/weekly/$f" ]; then echo "weekly $f"
    else die "找不到 $f" 1
    fi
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
    read -r sub f <<<"$(pick "$DATE")" || exit 1
    [ -n "$f" ] || exit 1
    echo "檔案:$sub/$f"
    crun "${UM[@]}" "$IMAGE" sh /nrc-inner.sh usb-sha "$sub" "$f" || die "sha256 不符" 1
    n=$(decrypt "$sub" "$f" | tar tzf - | wc -l) || die "解密或解壓失敗" 1
    [ "$n" -gt 0 ] || die "解密後沒有內容" 1
    echo "解密 OK:$n 筆"
}

cmd_usb_restore() {
    parse_date_to "$@"
    [ -n "$DATE" ] || die "usb-restore 要給 --date"
    [ -n "$TO" ] || die "usb-restore 要給 --to"
    case "$TO" in /*) ;; *) die "--to 要是絕對路徑" ;; esac
    safe --to "$TO"
    [ -e "$TO" ] && die "$TO 已存在"
    local nb parent
    nb=$(real "$NAS_BACKUP")
    parent=$(real "$(dirname "$TO")")
    [ -d "$parent" ] || die "上層資料夾 $(dirname "$TO") 不存在"
    case "$parent/" in "$nb"/*|"$NAS_BACKUP"/*) die "不能還原到 $NAS_BACKUP 底下(會被打包進下一次備份)" ;; esac
    usb_mount
    set -o pipefail
    local sub f
    read -r sub f <<<"$(pick "$DATE")" || exit 1
    [ -n "$f" ] || exit 1
    crun "${UM[@]}" "$IMAGE" sh /nrc-inner.sh usb-sha "$sub" "$f" || die "sha256 不符" 1
    mkdir -m 700 "$TO" || die "無法建立 $TO" 1
    if ! decrypt "$sub" "$f" | crun -i -v "$parent/$(basename "$TO"):/restore" "$IMAGE" sh /nrc-inner.sh untar; then
        die "還原失敗,$TO 可能不完整,用 usb-restore-clean 刪掉" 1
    fi
    echo "已還原到 $TO(檔案屬於 root,看內容用 docker 或 usb-restore-clean 刪除)"
}

cmd_usb_restore_clean() {
    parse_date_to "$@"
    [ -n "$TO" ] || die "要給 --to"
    case "$TO" in /*) ;; *) die "--to 要是絕對路徑" ;; esac
    safe --to "$TO"
    [ -d "$TO" ] || die "$TO 不存在"
    local nb parent
    nb=$(real "$NAS_BACKUP")
    parent=$(real "$(dirname "$TO")")
    case "$parent/" in "$nb"/*|"$NAS_BACKUP"/*) die "不刪 $NAS_BACKUP 底下的東西" ;; esac
    crun -v "$parent:/p" "$IMAGE" sh /nrc-inner.sh rm-restore "$(basename "$TO")" || die "刪除失敗" 1
    echo "已刪除 $TO"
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
