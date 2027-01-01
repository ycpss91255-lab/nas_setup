#!/usr/bin/env bash
set -euo pipefail

DIR="$(dirname "${BASH_SOURCE[0]}")"
source "$DIR/package-common.sh"
source "$DIR/next-kernel.sh"
STATE="$ROOT/var/lib/onboard/nvidia-driver"
VERSION="$ROOT/proc/driver/nvidia/version"

loaded_version() {
    [ -r "$VERSION" ] || return 1
    awk '/NVRM version/ {for (i=1;i<=NF;i++) if ($i ~ /^[0-9]+\.[0-9.]+$/) {print $i; exit}}' "$VERSION"
}

next_module() {
    local kernel
    kernel="$(next_kernel)"
    if [ -n "$kernel" ] && modinfo -k "$kernel" nvidia >/dev/null 2>&1; then
        echo "  OK   下次開機核心 $kernel 有 NVIDIA 模組"
    else
        echo "  NG   下次開機核心 ${kernel:-未知} 找不到 NVIDIA 模組"
        return 1
    fi
}

hold_packages() {
    local installed="$1" modules="$2" driver="$3" suffix="$4" branch="$5" held p new=()
    held="$(apt-mark showhold)"
    while read -r p; do
        case "$p" in
            "$modules"|"$driver"|"linux-image-$suffix"|"linux-headers-$suffix"|"linux-$suffix") ;;
            libnvidia-*|nvidia-*|xserver-xorg-video-nvidia-*)
                [[ "$p" =~ -${branch}(-|$) ]] || continue ;;
            *) continue ;;
        esac
        grep -Fxq "$p" <<< "$held" || new+=("$p")
    done <<< "$installed"
    if [ "${#new[@]}" -gt 0 ]; then
        apt-mark hold "${new[@]}"
        printf '%s\n' "${new[@]}" >> "$STATE/holds"
    fi
}

here() {
    local branch="$1" driver="nvidia-driver-$1-open" installed existing arch suffix modules plan unsafe p before rc=0
    installed="$(installed_packages)"
    existing="$(grep -E '^nvidia-(driver|headless|dkms)-' <<< "$installed" || true)"
    if [ -n "$existing" ] || [ -e "$VERSION" ]; then
        if [ ! -f "$STATE/installing" ] || [ "$(< "$STATE/installing")" != "$branch" ] ||
            ! grep -Fxq "$driver" <<< "$existing" || grep -Evq "^nvidia-(driver|headless|dkms)-$branch(-|$)" <<< "$existing"; then
            echo "保留既有驅動 ${existing:-$(loaded_version || true)}，設定分支 $branch，不變更套件或 hold"
            next_module
            return
        fi
    fi
    arch="$(uname -m)"
    [ "$arch" = x86_64 ] && grep -Eq '^ID="?ubuntu"?$' "$ROOT/etc/os-release" || die "只支援 x86_64 Ubuntu，目前架構 $arch"
    suffix="$(sed -nE 's/^linux-image-(generic(-hwe-[0-9.]+)?)$/\1/p' <<< "$installed" | sort -V | tail -1)"
    [ -n "$suffix" ] || die "找不到已安裝的 linux-image-generic 或 HWE 核心 meta 套件"
    modules="linux-modules-nvidia-$branch-open-$suffix"
    local args=(install --no-install-recommends "$modules" "$driver" "linux-image-$suffix" "linux-headers-$suffix")
    apt-get update </dev/null
    plan="$(LC_ALL=C apt-get -s "${args[@]}" </dev/null)" || die "模擬安裝 NVIDIA 驅動失敗：$plan"
    unsafe="$(grep -E '^(Remv |Purg |Inst nvidia-dkms-)' <<< "$plan" || true)"
    [ -z "$unsafe" ] || die "模擬安裝會移除套件或安裝 DKMS，停止安裝
$unsafe"
    mkdir -p "$STATE"
    echo "$branch" > "$STATE/installing"
    before="$installed"
    DEBIAN_FRONTEND=noninteractive apt-get -y --no-remove "${args[@]}" </dev/null || rc=$?
    installed="$(installed_packages)"
    for p in "$modules" "$driver"; do
        grep -Fxq "$p" <<< "$installed" || continue
        grep -Fxq "$p" <<< "$before" || grep -Fxsq "$p" "$STATE/packages" || echo "$p" >> "$STATE/packages"
    done
    [ "$rc" -eq 0 ] || die "安裝 NVIDIA 驅動失敗"
    next_module
    hold_packages "$installed" "$modules" "$driver" "$suffix" "$branch"
    if [ ! -e "$VERSION" ]; then
        [ -e "$ROOT/run/reboot-required" ] || touch "$ROOT/run/reboot-required"
        grep -Fxsq "$driver" "$ROOT/run/reboot-required.pkgs" || echo "$driver" >> "$ROOT/run/reboot-required.pkgs"
    fi
    rm -f "$STATE/installing"
}

check() {
    local rc=0 loaded current installed held p image a b
    next_module || rc=1
    loaded="$(loaded_version || true)"
    current="$(modinfo -k "$(uname -r)" -F version nvidia 2>/dev/null || true)"
    if [ -n "$loaded" ] && [ "$loaded" = "$current" ]; then
        echo "  OK   已載入的 NVIDIA 模組與目前核心版本相符 ($loaded)"
    else
        echo "  NG   已載入 ${loaded:-無}，目前核心模組 ${current:-無}"
        rc=1
    fi
    if nvidia-smi -L >/dev/null 2>&1; then echo "  OK   nvidia-smi -L"
    else echo "  NG   nvidia-smi -L 失敗"; rc=1; fi
    installed="$(installed_packages)"
    if ! grep -q '^nvidia-dkms-' <<< "$installed"; then
        held="$(apt-mark showhold)"
        while read -r p; do
            [[ "$p" =~ ^linux-modules-nvidia-[0-9]+(-server)?(-open)?-(generic(-hwe-[0-9.]+)?)$ ]] || continue
            image="linux-image-${BASH_REMATCH[3]}"
            a=0; b=0
            grep -Fxq "$p" <<< "$held" && a=1
            grep -Fxq "$image" <<< "$held" && b=1
            if [ "$a" = "$b" ]; then echo "  OK   $p 和 $image 的 hold 一致"
            else echo "  NG   $p 和 $image 只有一邊 hold"; rc=1; fi
        done <<< "$installed"
    fi
    return "$rc"
}

case "${1:-}" in
    here)
        shift
        branch=595; require=""
        while [ $# -gt 0 ]; do
            case "$1" in
                --branch) branch="${2:?請指定分支}"; shift 2 ;;
                --require-gpu) require="$1"; shift ;;
                *) die "不認得的參數 $1" ;;
            esac
        done
        [[ "$branch" =~ ^[0-9]{3}$ ]] || die "分支必須是三位數字"
        gpu_target "$require"
        here "$branch" ;;
    check) gpu_target; check ;;
    remove) gpu_target; remove_packages "$STATE" ;;
    *) die "用法：$0 here [--branch 595] [--require-gpu] | check | remove" ;;
esac
