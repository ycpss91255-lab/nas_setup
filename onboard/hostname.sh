#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
設定這台機器的主機名稱,並讓 /etc/hosts 的 127.0.1.1 那行指向新名稱。

用法(在目標機器上,用 root 執行):
  sudo bash hostname.sh here  --name NAME [--dry-run]
  sudo bash hostname.sh restore  還原原本的主機名稱與設定檔
  bash hostname.sh      check --name NAME

  --name NAME   主機名稱(英數字與 -,開頭結尾不能是 -)
  --dry-run     只顯示會做什麼,不修改

有 cloud-init 時另外寫入 /etc/cloud/cloud.cfg.d/99-onboard-hostname.cfg,
避免重開機後名稱或 /etc/hosts 被改回。修改前的 /etc/hosts 留 /etc/hosts.bak-<日期>。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

BACKUP=/var/lib/onboard/restore/hostname
NAME=""; DRY=0
HOSTS_FILE="/etc/hosts"
CLOUD_DROPIN="/etc/cloud/cloud.cfg.d/99-onboard-hostname.cfg"
STAMP="$(date +%Y%m%d)"

current_name() {
    if command -v hostnamectl >/dev/null 2>&1; then hostnamectl --static 2>/dev/null && return; fi
    cat /etc/hostname 2>/dev/null || true
}

hosts_ok() { grep -Eq "^127\.0\.1\.1[[:space:]]+${NAME}([[:space:]]|$)" "$HOSTS_FILE" && [ "$(grep -c '^127\.0\.1\.1[[:space:]]' "$HOSTS_FILE")" -eq 1 ]; }

backup_once() { [ -e "$1.bak-$STAMP" ] || cp -a "$1" "$1.bak-$STAMP"; }

run() { if [ "$DRY" -eq 1 ]; then echo "  (dry-run) $*"; else "$@"; fi; }

set_name() {
    if command -v hostnamectl >/dev/null 2>&1; then hostnamectl set-hostname "$1"
    else printf '%s\n' "$1" > /etc/hostname; fi
}

save_state() {
    [ -d "$BACKUP" ] && return 0
    local tmp
    mkdir -p "${BACKUP%/*}"
    tmp="$(mktemp -d "$BACKUP.XXXXXX")"
    printf '%s\n' "$1" > "$tmp/name"
    if command -v hostnamectl >/dev/null 2>&1; then hostnamectl --pretty > "$tmp/pretty" 2>/dev/null || true; fi
    cp -aL "$HOSTS_FILE" "$tmp/hosts"
    [ ! -f "$CLOUD_DROPIN" ] || cp -aL "$CLOUD_DROPIN" "$tmp/cloud"
    mv -T "$tmp" "$BACKUP"
}

restore() {
    [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    [ -f "$BACKUP/name" ] || die "找不到主機名稱備份"
    log "還原主機名稱、$HOSTS_FILE 與 cloud-init 設定"
    set_name "$(cat "$BACKUP/name")"
    if command -v hostnamectl >/dev/null 2>&1 && [ -f "$BACKUP/pretty" ]; then hostnamectl set-hostname --pretty "$(cat "$BACKUP/pretty")"; fi
    cat "$BACKUP/hosts" > "$HOSTS_FILE"
    if [ -f "$BACKUP/cloud" ]; then cp -a "$BACKUP/cloud" "$CLOUD_DROPIN"
    else rm -f "$CLOUD_DROPIN"; fi
}

parse() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --name)    NAME="${2:?}"; shift 2 ;;
            --dry-run) DRY=1; shift ;;
            -h|--help) usage 0 ;;
            *)         die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    [ -n "$NAME" ] || die "要給 --name"
    [[ "$NAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || die "主機名稱不合規則:$NAME"
}

write_hosts() {
    local tmp; tmp="$(mktemp)"
    awk -v n="$NAME" 'BEGIN{d=0} /^127\.0\.1\.1[[:space:]]/{ if(!d){print "127.0.1.1 " n; d=1}; next } {print} END{ if(!d) print "127.0.1.1 " n }' "$HOSTS_FILE" > "$tmp"
    backup_once "$HOSTS_FILE"
    cat "$tmp" > "$HOSTS_FILE"; rm -f "$tmp"
}

here() {
    [ "$DRY" -eq 1 ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    local changed=0 old
    old="$(current_name)"
    [ "$DRY" -eq 1 ] || save_state "$old"
    if [ "$old" != "$NAME" ]; then
        log "主機名稱 $old -> $NAME"
        if command -v hostnamectl >/dev/null 2>&1; then run hostnamectl set-hostname "$NAME"
        else [ "$DRY" -eq 1 ] || printf '%s\n' "$NAME" > /etc/hostname; fi
        changed=1
    fi
    if ! hosts_ok; then
        log "$HOSTS_FILE 的 127.0.1.1 改成 $NAME(原檔備份 ${HOSTS_FILE}.bak-$STAMP)"
        [ "$DRY" -eq 1 ] || write_hosts
        changed=1
    fi
    if [ -f /etc/cloud/cloud.cfg ] && { [ ! -f "$CLOUD_DROPIN" ] || ! grep -q 'preserve_hostname: true' "$CLOUD_DROPIN"; }; then
        log "cloud-init:寫入 $CLOUD_DROPIN(保留主機名稱)"
        if [ "$DRY" -eq 0 ]; then
            install -d -m0755 "$(dirname "$CLOUD_DROPIN")"
            printf 'preserve_hostname: true\nmanage_etc_hosts: false\n' > "$CLOUD_DROPIN"
        fi
        changed=1
    fi
    [ "$changed" -eq 1 ] || log "主機名稱已經是 $NAME,不用改"
}

check() {
    local bad=0
    [ "$(current_name)" = "$NAME" ] || { echo "主機名稱是 $(current_name),不是 $NAME"; bad=1; }
    hosts_ok || { echo "$HOSTS_FILE 的 127.0.1.1 沒有指向 $NAME"; bad=1; }
    [ "$bad" -eq 0 ] && echo "主機名稱 $NAME 正確"
    return "$bad"
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
[ "$cmd" != restore ] || [ $# -eq 0 ] || die "不認得的參數:$1(請看 --help)"
case "$cmd" in
    here)  parse "$@"; here ;;
    restore) restore ;;
    check) parse "$@"; check ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
