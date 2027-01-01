#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
移除這台機器的 tailscale(實驗室改由 NAS 的網路管理,不再用 tailscale 連進來)。

用法(在目標機器上,用 root 執行):
  sudo bash remove-tailscale.sh here [--dry-run]
  bash remove-tailscale.sh      check

會做的事:tailscale down、停用 tailscaled、apt purge tailscale,
套件來源 /etc/apt/sources.list.d/tailscale.list 改名為 *.bak-<日期>;
/var/lib/tailscale(含這台的節點金鑰)直接刪除,不留備份。
沒有安裝時只處理套件來源。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

DRY=0
STAMP="$(date +%Y%m%d)"
LIST="/etc/apt/sources.list.d/tailscale.list"
STATE="/var/lib/tailscale"

installed() { dpkg-query -W -f='${Status}' tailscale 2>/dev/null | grep -q 'install ok installed'; }

run() { if [ "$DRY" -eq 1 ]; then echo "  (dry-run) $*"; else "$@"; fi; }

move_aside() {
    [ -e "$1" ] || return 0
    local dst="$1.bak-$STAMP"; [ ! -e "$dst" ] || dst="$1.bak-$STAMP-$$"
    log "$1 -> $dst"
    run mv "$1" "$dst"
}

here() {
    [ "$DRY" -eq 1 ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    if ! installed; then
        log "tailscale 沒有安裝,不用移除"
        for f in "$LIST" "$LIST.save"; do move_aside "$f"; done
        return 0
    fi
    log "移除 tailscale"
    if command -v tailscale >/dev/null 2>&1; then run tailscale down || true; fi
    run systemctl disable --now tailscaled || true
    run env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=900 purge -y tailscale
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
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY=1; shift ;;
        -h|--help) usage 0 ;;
        *) die "不認得的參數:$1(請看 --help)" ;;
    esac
done
case "$cmd" in
    here)  here ;;
    check) check ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
