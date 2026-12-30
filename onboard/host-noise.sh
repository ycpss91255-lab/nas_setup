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

netplan_ready() {
    python3 -I - "$ROOT" <<'PYTHON' || { echo "無法確認 netplan 由 NetworkManager 管理"; return 1; }
import sys
from pathlib import Path

try:
    import yaml
except ImportError:
    sys.exit("缺少 python3-yaml")


def renderers(node):
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "renderer":
                yield value
            yield from renderers(value)
    elif isinstance(node, list):
        for value in node:
            yield from renderers(value)


effective = {}
for directory in ("lib", "usr/lib", "etc", "run"):
    folder = Path(sys.argv[1] or "/") / directory / "netplan"
    try:
        paths = list(folder.iterdir())
    except FileNotFoundError:
        continue
    for path in paths:
        if path.suffix != ".yaml":
            continue
        effective[path.name] = path

found = False
for path in effective.values():
    try:
        data = yaml.safe_load(path.read_text())
        if data is None:
            continue
        for renderer in renderers(data):
            if renderer == "networkd":
                sys.exit(f"{path} 使用 networkd")
            if renderer == "NetworkManager":
                found = True
        network = data["network"]
        default = network.get("renderer")
        for key, group in network.items():
            if key in ("version", "renderer") or not isinstance(group, dict):
                continue
            for name, device in group.items():
                if device.get("renderer", default) != "NetworkManager":
                    sys.exit(f"{path} 的 {name} 未指定 NetworkManager")
    except (OSError, ValueError, yaml.YAMLError, KeyError, TypeError, AttributeError, RecursionError):
        sys.exit(f"無法解析 {path}")
if not found:
    sys.exit("netplan 未指定 NetworkManager")
PYTHON
}

networkd_ready() {
    local f links target unit users incomplete=0
    local -a row
    local -A seen=()
    [ "$(systemctl is-active NetworkManager)" = active ] || { echo "NetworkManager 未執行"; return 1; }
    for f in "$ROOT"/{etc,run}/systemd/network/*.{network,netdev}; do
        [ ! -f "$f" ] || { echo "有 $f"; return 1; }
    done
    if [ "$(systemctl is-active systemd-networkd.service)" = active ]; then
        command -v networkctl >/dev/null || { echo "找不到 networkctl"; return 1; }
        links="$(networkctl list --no-legend)" || { echo "無法查詢介面"; return 1; }
        awk 'NF && $NF != "unmanaged" {exit 1}' <<< "$links" || { echo "有介面的 SETUP 不是 unmanaged"; return 1; }
    fi
    netplan_ready || return 1

    for unit in "${UNITS[@]}"; do seen[$unit]=1; done
    for target in "${UNITS[@]}"; do
        users="$(systemctl show "$target" -p RequiredBy,RequisiteOf,BoundBy --value)" || {
            echo "警告：無法確認 $target 的反向相依性"; return 1
        }
        while read -r -a row; do
            for unit in "${row[@]}"; do
                [ -z "${seen[$unit]:-}" ] || continue
                seen[$unit]=1
                if ! completed "$unit"; then
                    echo "警告：$unit 仍需要 networkd，無法確認已完成"
                    incomplete=1
                    continue
                fi
                DONE+=("$unit")
            done
        done <<< "$users"
    done
    [ "$incomplete" = 0 ]
}

unit_state() {
    systemctl is-enabled "$1" 2>/dev/null || true
}

disable_ready() {
    local unit link state
    for unit in "${DONE[@]}"; do
        for link in "$ROOT"/{usr/lib,lib,run}/systemd/system/*.wants/"$unit"; do
            if [ -L "$link" ] || [ -e "$link" ]; then
                log "$unit 由 $link 拉起"
                return 1
            fi
        done
        state="$(unit_state "$unit")"
        case "$state" in
            enabled|disabled|masked) original[$unit]="$state" ;;
            *) log "$unit is-enabled=${state:-未知}，無法確認可停用"; return 1 ;;
        esac
    done
}

restore_units() {
    local unit
    for unit in "${attempted[@]}"; do
        case "${original[$unit]}" in
            enabled) systemctl enable "$unit" || log "警告：還原 $unit 失敗" ;;
            enabled-runtime) systemctl enable --runtime "$unit" || log "警告：還原 $unit 失敗" ;;
        esac
    done
    for unit in "$@"; do
        systemctl start "$unit" || log "警告：重啟 $unit 失敗"
    done
}

networkd() {
    local unit state active masked=1
    local -a DONE=() attempted=() running=()
    local -A original=()
    for unit in systemd-networkd-varlink.socket systemd-networkd-resolve-hook.socket; do
        if systemctl cat "$unit" >/dev/null 2>&1 ||
            systemctl list-unit-files "$unit" --no-legend --no-pager | awk -v name="$unit" '$1 == name { found=1 } END { exit !found }'; then
            UNITS+=("$unit")
        fi
    done
    for unit in "${UNITS[@]}"; do
        state="$(unit_state "$unit")"
        original[$unit]="$state"
        active="$(systemctl is-active "$unit" 2>/dev/null || true)"
        [ "$active" != active ] || running+=("$unit")
        log "$unit is-enabled=${state:-未知} is-active=${active:-未知}"
        [ "$state" = masked ] || masked=0
    done
    if [ "$masked" = 1 ]; then log "networkd 已處理"; return; fi
    if ! networkd_ready || ! disable_ready; then log "跳過 networkd"; return; fi
    for unit in "${DONE[@]}"; do
        [ "${original[$unit]}" = enabled ] || continue
        log "停用已完成的 $unit"
        [ "$DRY" = 0 ] || continue
        attempted+=("$unit")
        if ! systemctl disable "$unit"; then
            restore_units
            log "停用 $unit 失敗，跳過 networkd"
            return
        fi
        state="$(unit_state "$unit")"
        case "$state" in
            disabled|masked) ;;
            *)
                restore_units
                log "$unit 停用後 is-enabled=${state:-未知}，跳過 networkd"
                return ;;
        esac
    done
    log "networkd 適用，停用並遮罩 ${UNITS[*]}"
    if [ "$DRY" = 0 ]; then
        if ! systemctl disable --now "${UNITS[@]}"; then
            attempted+=("${UNITS[@]}")
            restore_units "${running[@]}"
            log "停用 networkd 失敗，跳過 networkd"
            return
        fi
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
