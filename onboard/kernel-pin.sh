#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
把預設開機核心固定在指定版本，不重開機。

用法:
  sudo bash kernel-pin.sh here <核心版本>   固定，並避免該核心被自動移除
  sudo bash kernel-pin.sh check <核心版本>  檢查開機設定、核心、initramfs 與 NVIDIA 模組
  sudo bash kernel-pin.sh remove            取消固定
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

R=${KP_ROOT:-}
CONF=$R/etc/default/grub.d/zz-lab-kernel-pin.cfg
CFG=$R/boot/grub/grub.cfg
STATE=$R/var/lib/onboard/kernel-pin

build() {
    tmp=$(mktemp "$R/boot/grub/.grub.cfg.XXXXXX")
    grub-mkconfig > "$tmp" || die "產生開機設定失敗"
    grub-script-check "$tmp" || die "開機設定語法錯誤"
}

entry() {
    local sub item
    sub=$(grep -oE "'gnulinux-advanced-[^']+'" "$1" | head -1 | tr -d "'") || true
    item=$(grep -oE "'gnulinux-$2-advanced-[^']+'" "$1" | head -1 | tr -d "'") || true
    [ -n "$sub" ] && [ -n "$item" ] || die "開機選單沒有核心 $2"
    echo "$sub>$item"
}

packages() {
    dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' "linux-image-$1" "linux-modules-$1" "linux-modules-extra-$1" "linux-modules-nvidia-*-$1" 2>/dev/null |
        awk '/^[ih]i/ {print $2}' || true
}

module_ok() {
    [ ! -e "$R/sys/module/nvidia/version" ] || modinfo -k "$1" -F version nvidia > /dev/null || die "核心 $1 沒有 NVIDIA 模組"
}

check() {
    local want
    want=$(entry "$CFG" "$1")
    grep -Fqx "GRUB_DEFAULT=\"$want\"" "$CONF" || die "$CONF 內容不符"
    grep -Fq "set default=\"$want\"" "$CFG" || die "$CFG 的預設項目不是核心 $1"
    grub-script-check "$CFG" || die "$CFG 語法錯誤"
    [ -s "$R/boot/vmlinuz-$1" ] && [ -s "$R/boot/initrd.img-$1" ] || die "缺少核心或 initramfs"
    lsinitramfs "$R/boot/initrd.img-$1" > /dev/null || die "initramfs 讀取失敗"
    module_ok "$1"
    log "預設開機核心固定在 $1"
}

cmd=${1:-}
case "$cmd" in
    here|check) [ $# = 2 ] || usage ;;
    remove) [ $# = 1 ] || usage ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
[ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
tmp=
case "$cmd" in
    here)
        [ -s "$R/boot/vmlinuz-$2" ] || die "找不到核心 $2"
        module_ok "$2"
        [ ! -e "$CONF" ] || { check "$2"; exit 0; }
        mkdir -p "$STATE" "${CONF%/*}"
        bak=$STATE/grub.cfg-$(date +%Y%m%d-%H%M%S)
        cp -a "$CFG" "$bak"
        log "備份 $bak"
        want=$(entry "$CFG" "$2")
        trap 'rm -f "$tmp" "$CONF"' EXIT
        echo "GRUB_DEFAULT=\"$want\"" > "$CONF"
        build
        grep -Fq "set default=\"$want\"" "$tmp" || die "產生的預設項目不是核心 $2"
        [ "$(entry "$tmp" "$2")" = "$want" ] || die "產生的選單沒有核心 $2"
        chmod --reference="$CFG" "$tmp"
        mapfile -t pkgs < <(packages "$2")
        apt-mark showauto "${pkgs[@]}" > "$STATE/auto"
        apt-mark manual "${pkgs[@]}"
        mv "$tmp" "$CFG"
        trap - EXIT
        check "$2" ;;
    check) check "$2" ;;
    remove)
        [ -e "$CONF" ] || { log "沒有固定核心"; exit 0; }
        mv "$CONF" "$STATE/removed.cfg"
        trap 'rm -f "$tmp"; [ ! -e "$STATE/removed.cfg" ] || mv "$STATE/removed.cfg" "$CONF"' EXIT
        build
        chmod --reference="$CFG" "$tmp"
        mv "$tmp" "$CFG"
        rm -f "$STATE/removed.cfg"
        if [ -s "$STATE/auto" ]; then xargs -r apt-mark auto < "$STATE/auto"; fi
        rm -f "$STATE/auto"
        log "已取消固定核心" ;;
esac
