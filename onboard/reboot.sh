#!/usr/bin/env bash
set -euo pipefail

die() { echo "錯誤:$*" >&2; exit 1; }

ROOT="${REBOOT_ROOT:-}"
required="$ROOT/run/reboot-required"

next_kernel() {
    local file line choice="" version versions=()
    for file in "$ROOT/etc/default/grub" "$ROOT"/etc/default/grub.d/*.cfg; do
        [ -f "$file" ] || continue
        while IFS= read -r line || [ -n "$line" ]; do
            [[ "$line" =~ ^[[:space:]]*GRUB_DEFAULT= ]] && choice="${line%%#*}"
        done < "$file"
    done
    if [[ "$choice" =~ vmlinuz-([0-9][a-zA-Z0-9.+_~-]*) ]]; then
        echo "${BASH_REMATCH[1]}"
    elif [[ "$choice" =~ gnulinux-([0-9][a-zA-Z0-9.+_~-]*)-(advanced|recovery|simple)- ]]; then
        echo "${BASH_REMATCH[1]}"
    else
        for file in "$ROOT"/boot/vmlinuz-*; do
            [ -f "$file" ] || continue
            version="${file##*/vmlinuz-}"
            if [[ "$choice" == *"gnulinux-$version-"* ]]; then echo "$version"; return; fi
            versions+=("$version")
        done
        printf '%s\n' "${versions[@]}" | sort -V | tail -n1
    fi
}

gpu_pending() {
    local dev
    [ ! -e "$ROOT/etc/nv_tegra_release" ] && [ ! -e "$ROOT/proc/driver/nvidia/version" ] || return 1
    for dev in "$ROOT"/sys/bus/pci/devices/*; do
        [ -r "$dev/vendor" ] && [ -r "$dev/class" ] || continue
        [[ "$(< "$dev/vendor")" = 0x10de && "$(< "$dev/class")" == 0x03* ]] && return 0
    done
    return 1
}

action="${1:-}"; mode=""; allow=""; gpu=0
case "$action" in
    check|here) shift ;;
    *) die "用法:bash onboard/reboot.sh check 或 here --mode auto|manual [--allow-users LIST] [--gpu]" ;;
esac
while [ $# -gt 0 ]; do
    case "$1" in
        --mode) mode="${2:?--mode 要給值}"; shift 2 ;;
        --allow-users) allow="${2:?--allow-users 要給值}"; shift 2 ;;
        --gpu) gpu=1; shift ;;
        *) die "不認得的參數:$1" ;;
    esac
done
[ "$action" = check ] || [[ "$mode" = auto || "$mode" = manual ]] || die "--mode 要給 auto 或 manual"
if [ ! -e "$required" ]; then echo "不用重開機，沒有 /run/reboot-required"; exit 0; fi
if [ "$action" = check ]; then
    echo "需要重開機，系統已建立 /run/reboot-required"
    [ ! -f "$required.pkgs" ] || cat "$required.pkgs"
    exit 1
fi

drivers="$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 'nvidia-driver-*' 2>/dev/null || true)"
if grep -q '^.i ' <<< "$drivers"; then
    kernel="$(next_kernel)"
    if [ -z "$kernel" ] || ! modinfo -k "$kernel" -F version nvidia >/dev/null 2>&1; then
        die "下次開機的核心(${kernel:-找不到})缺少 NVIDIA 模組，重開後 GPU 會不能用，請先修復驅動程式"
    fi
fi

if [ "$mode" = auto ]; then
    sessions="$(loginctl list-sessions --no-legend --no-pager)" || die "查不到登入帳號，停止重開機"
    others="$(
        while read -r id _; do
            [ -n "$id" ] || continue
            info="$(loginctl show-session "$id" -p Name -p Class 2>/dev/null)" || continue
            name=""; class=""
            while IFS='=' read -r prop value; do
                case "$prop" in Name) name="$value" ;; Class) class="$value" ;; esac
            done <<< "$info"
            [[ "$class" == user* && -n "$name" && "$name" != root && ",$allow," != *",$name,"* ]] || continue
            printf '%s\n' "$name"
        done <<< "$sessions" | sort -u | paste -sd, -
    )"
    if [ -z "$others" ]; then
        systemd-run --on-active=5 --timer-property=AccuracySec=100ms systemctl reboot || die "無法排定重開機"
        echo "已排定 5 秒後重開機"
        exit 5
    fi
    echo "還有人登入($others)，不自動重開機"
fi
echo "這台還需要重開機"
if [ "$gpu" -eq 1 ] && gpu_pending; then
    echo "NVIDIA 驅動尚未載入，請重開機後再做 GPU 步驟"
    exit 4
fi
