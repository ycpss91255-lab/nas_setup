#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
檢查未使用的 networkd 與重複的 cloud-init 輪替設定。

用法
  bash host-noise.sh here [--dry-run]  用 root 套用或預演
  bash host-noise.sh check             只檢查
TXT
    exit "${1:-1}"
}

die() { echo "錯誤：$*" >&2; exit 1; }
log() { echo "==> $*"; }

ROOT="${ROOT:-}"
DRY=0
UNITS=(systemd-networkd.socket systemd-networkd.service systemd-networkd-wait-online.service)

completed() {
    local config path
    config="$(systemctl cat "$1")" || return 1
    while IFS= read -r path; do
        [ ! -e "$ROOT$path" ] || return 0
    done < <(awk '
        /^\[/ { unit = ($0 == "[Unit]") }
        unit && /^[[:space:]]*Condition[A-Za-z]+[[:space:]]*=/ {
            sub(/^[[:space:]]*/, "")
            split($0, fields, "=")
            sub(/^[^=]*=[[:space:]]*/, "")
            sub(/[[:space:]]*$/, "")
            if (!$0) n=0
            if (fields[1] ~ /^ConditionPathExists *$/ && /^!\//) paths[++n]=substr($0,2)
        }
        END { for (i=1; i<=n; i++) print paths[i] }
    ' <<< "$config")
    return 1
}

networkd_ready() {
    local f renderers links files unit state rest requires
    [ "$(systemctl is-active NetworkManager)" = active ] || { echo "NetworkManager 未執行"; return 1; }
    for f in "$ROOT"/{etc,run}/systemd/network/*.{network,netdev}; do
        [ ! -f "$f" ] || { echo "有 $f"; return 1; }
    done
    if command -v networkctl >/dev/null && [ "$(systemctl is-active systemd-networkd.service)" = active ]; then
        links="$(networkctl list --no-legend)" || { echo "無法查詢介面"; return 1; }
        awk 'NF && $NF != "unmanaged" {exit 1}' <<< "$links" || { echo "有介面的 SETUP 不是 unmanaged"; return 1; }
    fi
    local plans=("$ROOT"/etc/netplan/*.yaml)
    [ -f "${plans[0]}" ] || { echo "找不到 netplan 設定"; return 1; }
    renderers="$(sed -E "s/#.*//; s/['\"]//g" "${plans[@]}")" || { echo "無法讀取 netplan"; return 1; }
    local key='(^|[[:space:]{,])renderer[[:space:]]*:[[:space:]]*' end='([[:space:]},]|$)'
    if [[ "$renderers" =~ ${key}networkd${end} ]]; then
        echo "netplan 使用 networkd"; return 1
    fi
    [[ "$renderers" =~ ${key}NetworkManager${end} ]] || { echo "netplan 未指定 NetworkManager"; return 1; }

    files="$(systemctl list-unit-files --state=enabled,enabled-runtime --no-legend --no-pager)" || { echo "警告：無法列出啟用的單元"; return 1; }
    while read -r unit state rest; do
        [[ "$state" == enabled || "$state" == enabled-runtime ]] || continue
        [[ "$unit" == *@.* ]] && continue
        requires="$(systemctl show "$unit" -p Requires --value)" || { echo "警告：無法確認 $unit 的相依性"; return 1; }
        [[ " $requires " == *" systemd-networkd.service "* ]] || continue
        completed "$unit" || { echo "警告：$unit 仍需要 networkd，無法確認已完成"; return 1; }
        DONE+=("$unit")
    done <<< "$files"
}

networkd() {
    local unit state active masked=1
    local -a DONE=()
    for unit in "${UNITS[@]}"; do
        state="$(systemctl is-enabled "$unit" 2>/dev/null || true)"
        active="$(systemctl is-active "$unit" 2>/dev/null || true)"
        log "$unit is-enabled=${state:-未知} is-active=${active:-未知}"
        [ "$state" = masked ] || masked=0
    done
    if [ "$masked" = 1 ]; then log "networkd 已處理"; return; fi
    if ! networkd_ready; then log "跳過 networkd"; return; fi
    for unit in "${DONE[@]}"; do
        log "停用已完成的 $unit"
        [ "$DRY" = 1 ] || systemctl disable "$unit"
    done
    log "networkd 適用，停用並遮罩 ${UNITS[*]}"
    if [ "$DRY" = 0 ]; then
        systemctl disable --now "${UNITS[@]}"
        systemctl mask "${UNITS[@]}"
    fi
}

cloudinit_logrotate() {
    local path=/etc/logrotate.d/cloud-init backup
    local old="$ROOT$path"
    log "cloudinit-logrotate"
    [ -f "$old" ] || { log "跳過，沒有 $path"; return; }
    if ! dpkg-query -W -f='${Conffiles}\n' cloud-init | awk -v path="$path" '$1==path && $3=="obsolete" {found=1} END {exit !found}'; then
        log "跳過，無法確認 $path 已標為 obsolete"; return
    fi
    [ -f "$old-base" ] || { log "跳過，沒有 $path-base"; return; }
    cmp -s "$old" "$old-base" || { log "跳過，輪替設定不同"; return; }
    backup="$ROOT/var/backups/nas-setup/logrotate.d-cloud-init.bak-$(date +%Y%m%d)"
    while [ -e "$backup" ]; do backup="$backup-$$"; done
    log "適用，將 $path 移至 $backup"
    [ "$DRY" = 0 ] || return 0
    mkdir -p "$(dirname "$backup")"
    mv "$old" "$backup"
    if ! logrotate --debug "$ROOT/etc/logrotate.conf"; then
        mv "$backup" "$old" || die "還原失敗，備份在 $backup"
        die "logrotate 檢查失敗，已還原 $path"
    fi
}

case "${1:-}" in
    here) [ "$EUID" = 0 ] || die "需要 root"
          case "${2:-}" in --dry-run) DRY=1 ;; "") ;; *) usage ;; esac
          [ "$#" -le 2 ] || usage ;;
    check) [ "$#" -eq 1 ] || usage; DRY=1 ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
networkd
cloudinit_logrotate
