#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
移除這台機器的 tailscale(實驗室改由 NAS 的網路管理,不再用 tailscale 連進來)。

用法(在目標機器上,用 root 執行):
  sudo bash remove-tailscale.sh here [--dry-run]
  sudo bash remove-tailscale.sh restore  還原套件來源,原有安裝時才重裝、還原服務狀態並提示用 tailscale up 重新認證
  bash remove-tailscale.sh      check

會做的事:tailscale down、停用 tailscaled、apt purge tailscale,
刪除套件來源 /etc/apt/sources.list.d/tailscale.list 和 tailscale.list.save。
/var/lib/tailscale(含這台的節點金鑰)直接刪除,不留備份。
沒有安裝時只處理套件來源。

here 在各項設定第一次修改前記錄原狀。沒有記錄表示尚未修改,restore 會報錯。
restore 成功後刪除記錄,失敗時保留供重試。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

DRY=0
LIST="/etc/apt/sources.list.d/tailscale.list"
DEFAULTS="/etc/default/tailscaled"
STATE="/var/lib/tailscale"
. "$(dirname "${BASH_SOURCE[0]}")/restore-state.sh"
readonly STATE_DIR=/var/lib/onboard/restore/remove-tailscale

installed() { dpkg-query -W -f='${Status}' tailscale 2>/dev/null | grep -q 'install ok installed'; }

run() { if [ "$DRY" -eq 1 ]; then echo "  (dry-run) $*"; else "$@"; fi; }

restore() {
    [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    state_has || die "找不到 tailscale 記錄($STATE_DIR)"
    local was_installed enabled active
    log "還原 tailscale 套件來源"
    state_restore_files
    was_installed="$(state_get installed)"
    if [ "$was_installed" = yes ]; then
        enabled="$(state_get enabled)"
        active="$(state_get active)"
        apt-get update -q
        DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 -o Dpkg::Options::=--force-confold install -y tailscale
        rm -f "$DEFAULTS.dpkg-dist"
        systemctl "$enabled" tailscaled
        systemctl "$active" tailscaled
        log "節點金鑰無法還原,請執行 sudo tailscale up 重新認證並加入網路。"
    fi
    state_clear
}

here() {
    [ "$DRY" -eq 1 ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    local was_installed=no f enabled=disable active=stop
    if installed; then
        was_installed=yes
        if [ "$DRY" -eq 0 ]; then
            if systemctl is-enabled --quiet tailscaled; then enabled=enable; fi
            if systemctl is-active --quiet tailscaled; then active=start; fi
            state_put enabled "$enabled"
            state_put active "$active"
            state_put installed yes
            state_keep "$DEFAULTS"
        fi
    else
        log "tailscale 沒有安裝,不用移除"
    fi
    for f in "$LIST" "$LIST.save"; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        log "移除套件來源 $f"
        if [ "$DRY" -eq 0 ]; then
            state_put installed "$was_installed"
            state_keep "$f"
            rm -f "$f"
        fi
    done
    [ "$was_installed" = yes ] || return 0
    log "移除 tailscale"
    if command -v tailscale >/dev/null 2>&1; then run tailscale down || true; fi
    run systemctl disable --now tailscaled || true
    run env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 purge -y tailscale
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
