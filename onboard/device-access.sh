#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
安裝外接設備授權(../devices/lab-device),讓已登錄的設備只給設備群組的成員使用。

用法(在目標機器上,用 root 執行):
  sudo bash device-access.sh here  --group NAME
  sudo bash device-access.sh check --group NAME

  --group NAME  設備用的 LDAP 群組(onboard.conf 的 DEVICE_GROUP)

新主機的對應表是空的,不會改變任何設備的權限。已經有對應表和設定時照樣保留,只更新程式與群組。
登錄設備在管理端用 ../devices/deploy.sh。check 只檢查,不修改。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$DIR/../devices/lab-device"
BIN=/usr/local/bin/lab-device
TABLE=/etc/lab-device/devices.csv
CONFIG=/etc/lab-device/config
GROUP=""; WORK=""
trap '[ -z "$WORK" ] || rm -rf "$WORK"' EXIT

ACTION="${1:-}"
case "$ACTION" in here|check) shift ;; -h|--help) usage 0 ;; *) usage ;; esac
while [ $# -gt 0 ]; do
    case "$1" in
        --group)   GROUP="${2:?}"; shift 2 ;;
        -h|--help) usage 0 ;;
        *)         die "不認得的參數:$1(請看 --help)" ;;
    esac
done
[ -n "$GROUP" ] || die "要給 --group"
[ "$EUID" -eq 0 ] || die "請用 root 執行"
[ -f "$SRC" ] || die "找不到 $SRC"

has_group() { getent -s sss group "$GROUP" >/dev/null 2>&1 || die "查不到設備群組 $GROUP,請確認 LDAP 登入已設定、群組名稱正確"; }

install_packages() {
    local p missing=()
    for p in acl sssd-tools sssd-dbus; do
        dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || missing+=("$p")
    done
    [ ${#missing[@]} -gt 0 ] || return 0
    log "安裝套件:${missing[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q "${missing[@]}" </dev/null || die "安裝 ${missing[*]} 失敗"
}

here() {
    install_packages
    has_group
    WORK="$(mktemp -d)"
    if [ -f "$TABLE" ]; then cp "$TABLE" "$WORK/table"; else echo host,name,vendor,product,serial,port > "$WORK/table"; fi
    echo "GROUP=$GROUP" > "$WORK/config"
    [ ! -f "$CONFIG" ] || sed '/^GROUP=/d' "$CONFIG" >> "$WORK/config"
    install -m 0755 "$SRC" "$WORK/lab-device"
    "$WORK/lab-device" validate --table "$WORK/table" --config "$WORK/config" || die "對應表或設定驗證失敗，沒有更換程式"
    [ ! -f "$BIN" ] || cp "$BIN" "$WORK/old"
    install -o root -g root -m 0755 "$SRC" "$BIN"
    "$BIN" install --table "$WORK/table" --config "$WORK/config" || {
        [ ! -f "$WORK/old" ] || install -o root -g root -m 0755 "$WORK/old" "$BIN"
        die "安裝外接設備授權失敗"
    }
    log "完成:外接設備授權已安裝"
}

check() {
    [ -x "$BIN" ] && [ -f "$TABLE" ] && [ -f "$CONFIG" ] || die "沒有安裝外接設備授權"
    cmp -s "$SRC" "$BIN" || die "外接設備授權的程式版本和 repo 不同"
    grep -Fxq "GROUP=$GROUP" "$CONFIG" || die "外接設備授權設定的群組不是 $GROUP"
    has_group
    systemctl is-enabled --quiet lab-device-sync.timer && systemctl is-active --quiet lab-device-sync.timer || die "外接設備授權的計時器沒有啟用"
    "$BIN" check || die "外接設備授權檢查沒過,請執行 sudo lab-device check"
    echo "外接設備授權已安裝,檢查通過"
}

"$ACTION"
