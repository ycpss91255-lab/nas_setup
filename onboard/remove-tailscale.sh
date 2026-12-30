#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
移除這台機器的 tailscale(實驗室改由 NAS 的網路管理,不再用 tailscale 連進來)。

用法(在目標機器上,用 root 執行):
  sudo bash remove-tailscale.sh here [--dry-run]
  sudo bash remove-tailscale.sh restore  還原套件來源並重裝,須用 tailscale up 重新認證
  bash remove-tailscale.sh      check

會做的事:tailscale down、停用 tailscaled、apt purge tailscale,
套件來源 /etc/apt/sources.list.d/tailscale.list 改名為 *.bak-<日期>;
/var/lib/tailscale(含這台的節點金鑰)直接刪除,不留備份。
沒有安裝時什麼都不做。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

DRY=0
STAMP="$(date +%Y%m%d)"
LIST="/etc/apt/sources.list.d/tailscale.list"
STATE="/var/lib/tailscale"
BACKUP=/var/lib/onboard/restore/remove-tailscale

installed() { dpkg-query -W -f='${Status}' tailscale 2>/dev/null | grep -q 'install ok installed'; }

run() { if [ "$DRY" -eq 1 ]; then echo "  (dry-run) $*"; else "$@"; fi; }

move_aside() {
    [ -e "$1" ] || return 0
    local dst="$1.bak-$STAMP"; [ ! -e "$dst" ] || dst="$1.bak-$STAMP-$$"
    log "$1 -> $dst"
    run mv "$1" "$dst"
}

save_state() {
    [ -d "$BACKUP" ] && return 0
    local tmp f
    mkdir -p "${BACKUP%/*}"
    tmp="$(mktemp -d "$BACKUP.XXXXXX")"
    for f in "$LIST" "$LIST.save"; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        cp -aP "$f" "$tmp/"
    done
    printf '%s\n' "$1" > "$tmp/installed"
    mv -T "$tmp" "$BACKUP"
}

restore() {
    [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    [ -f "$BACKUP/installed" ] || die "找不到 tailscale 備份"
    local f b
    log "還原 tailscale 套件來源"
    for f in "$LIST" "$LIST.save"; do
        b="$BACKUP/${f##*/}"
        [ -e "$b" ] || [ -L "$b" ] || continue
        rm -f "$f"
        cp -aP "$b" "$f"
    done
    [ "$(cat "$BACKUP/installed")" = yes ] || return 0
    apt-get update -q
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 install -y tailscale
    systemctl enable --now tailscaled
    log "節點金鑰無法還原,請執行 sudo tailscale up 重新認證並加入網路。"
}

here() {
    [ "$DRY" -eq 1 ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    local was_installed=no
    if installed; then was_installed=yes; fi
    [ "$DRY" -eq 1 ] || save_state "$was_installed"
    if [ "$was_installed" = no ]; then
        log "tailscale 沒有安裝,不用移除"
        for f in "$LIST" "$LIST.save"; do move_aside "$f"; done
        return 0
    fi
    log "移除 tailscale"
    if command -v tailscale >/dev/null 2>&1; then run tailscale down || true; fi
    run systemctl disable --now tailscaled || true
    run env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 purge -y tailscale
    for f in "$LIST" "$LIST.save"; do move_aside "$f"; done
    if [ -e "$STATE" ]; then
        log "刪除 $STATE(節點金鑰)"
        if [ "$DRY" -eq 0 ]; then
            find "$STATE" -type f -exec shred -u {} + 2>/dev/null || true
            rm -rf "$STATE"
        fi
    fi
    log "tailscale 已移除。管理網頁上的這台機器請另外刪除。"
}

check() {
    if installed; then echo "tailscale 還裝著"; return 1; fi
    echo "tailscale 沒有安裝"
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
[ "$cmd" != restore ] || [ $# -eq 0 ] || die "不認得的參數:$1(請看 --help)"
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY=1; shift ;;
        -h|--help) usage 0 ;;
        *) die "不認得的參數:$1(請看 --help)" ;;
    esac
done
case "$cmd" in
    here)  here ;;
    restore) restore ;;
    check) check ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
