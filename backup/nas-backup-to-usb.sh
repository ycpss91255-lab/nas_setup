#!/bin/bash
set -u
umask 077
SRC=/share/nas-backup
DEST=
KEY=/share/nas-backup/keys/usb-backup.key
KEEP_DAILY=7
KEEP_WEEKLY=4
ITER=200000
TAG=nas-backup-usb
SYSLOG_HOST=
SYSLOG_PORT=514

send() {
    if [ -z "$SYSLOG_HOST" ]; then
        command -v logger >/dev/null 2>&1 && logger -t "$TAG" -p "user.$1" "$2"
        return 0
    fi
    code=13
    [ "$1" = err ] && code=11
    if ! { printf '<%s>%s %s %s: %s\n' "$code" "$(LC_ALL=C date '+%b %e %H:%M:%S')" "$(hostname 2>/dev/null || uname -n)" "$TAG" "$2" > "/dev/tcp/$SYSLOG_HOST/$SYSLOG_PORT"; } 2>/dev/null; then
        echo "$TAG: syslog 送不出去($SYSLOG_HOST:$SYSLOG_PORT)" >&2
    fi
    return 0
}
log() { echo "$*"; send notice "$*"; }
die() { echo "error: $*"; send err "error: $*"; exit 1; }
usage() { echo "用法: $0 --dest <USB 目錄> [--src 目錄] [--key 金鑰檔] [--keep-daily N] [--keep-weekly N] [--syslog-host HOST] [--syslog-port PORT] | --init-key <金鑰檔>" >&2; exit 2; }

init_key() {
    [ -e "$1" ] && die "$1 已存在，不覆蓋"
    ( umask 077 && openssl rand -base64 48 > "$1" ) || die "無法建立 $1"
    chmod 600 "$1"
    log "已建立金鑰 $1"
    exit 0
}

prune() {
    n=$(ls "$1" 2>/dev/null | grep -c '\.tar\.gz\.enc$')
    [ "$n" -le "$2" ] && return 0
    ls "$1" | grep '\.tar\.gz\.enc$' | sort | head -n $((n - $2)) | while read -r f; do
        rm -f "$1/$f" "$1/$f.sha256"
        log "刪除舊備份 $1/$f"
    done
}

while [ $# -gt 0 ]; do
    case "$1" in
        --src) SRC=$2; shift 2 ;;
        --dest) DEST=$2; shift 2 ;;
        --key) KEY=$2; shift 2 ;;
        --keep-daily) KEEP_DAILY=$2; shift 2 ;;
        --keep-weekly) KEEP_WEEKLY=$2; shift 2 ;;
        --syslog-host) [ $# -ge 2 ] || usage; SYSLOG_HOST=$2; shift 2 ;;
        --syslog-port) [ $# -ge 2 ] || usage; SYSLOG_PORT=$2; shift 2 ;;
        --init-key) [ $# -ge 2 ] || usage; init_key "$2" ;;
        *) usage ;;
    esac
done

[ -n "$DEST" ] || usage
case "$SYSLOG_PORT" in ''|*[!0-9]*) usage ;; esac
[ -d "$SRC" ] || die "來源 $SRC 不存在"
[ -d "$(dirname "$DEST")" ] || die "USB 目錄 $(dirname "$DEST") 不存在(沒有掛載?)"
[ -f "$KEY" ] || die "金鑰 $KEY 不存在，先執行 --init-key"
[ "$(stat -c %a "$KEY")" = 600 ] || die "金鑰 $KEY 權限不是 600"

DAY=${NOW:-$(date +%Y%m%d)}
WEEKDAY=$(date -d "$DAY" +%u 2>/dev/null || date -D %Y%m%d -d "$DAY" +%u)
NAME=nas-backup-$DAY.tar.gz.enc
mkdir -p "$DEST/daily" "$DEST/weekly" || die "無法建立 $DEST"
TMP="$DEST/daily/.$NAME.tmp"
rm -f "$TMP"

set -- --exclude=./@Recycle --exclude=./.@__thumb
case "$KEY" in
    "$SRC"/*) set -- "$@" "--exclude=./${KEY#"$SRC"/}" ;;
esac

if ! { tar -czf - -C "$SRC" "$@" . | openssl enc -aes-256-cbc -salt -pbkdf2 -iter "$ITER" -pass file:"$KEY" -out "$TMP"; }; then
    rm -f "$TMP"
    die "備份失敗"
fi
mv -f "$TMP" "$DEST/daily/$NAME"
( cd "$DEST/daily" && sha256sum "$NAME" > "$NAME.sha256" )
chmod 600 "$DEST/daily/$NAME" "$DEST/daily/$NAME.sha256"
log "完成 $DEST/daily/$NAME ($(wc -c < "$DEST/daily/$NAME") bytes)"

if [ "$WEEKDAY" = 7 ]; then
    cp -f "$DEST/daily/$NAME" "$DEST/weekly/$NAME"
    cp -f "$DEST/daily/$NAME.sha256" "$DEST/weekly/$NAME.sha256"
    chmod 600 "$DEST/weekly/$NAME" "$DEST/weekly/$NAME.sha256"
    log "另存每週備份 $DEST/weekly/$NAME"
fi

prune "$DEST/daily" "$KEEP_DAILY"
prune "$DEST/weekly" "$KEEP_WEEKLY"
exit 0
