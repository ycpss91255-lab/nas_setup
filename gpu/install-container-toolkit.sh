#!/usr/bin/env bash
set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/package-common.sh"
STATE="$ROOT/var/lib/onboard/nvidia-container-toolkit"
URL=https://nvidia.github.io/libnvidia-container
FPR=C95B321B61E88C1809C4F759DDCAE044F796ECB0
KEY_PATH=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
KEY="$ROOT$KEY_PATH"
LIST="$ROOT/etc/apt/sources.list.d/nvidia-container-toolkit.list"

fetch_key() (
    local home tmp got
    home="$(mktemp -d)"
    trap 'rm -rf "$home"' EXIT
    tmp="$home/nvidia.asc"
    curl -fsSL "$URL/gpgkey" -o "$tmp" || die "下載 $URL/gpgkey 失敗"
    got="$(gpg --homedir "$home" --show-keys --with-colons "$tmp" 2>/dev/null | awk -F: '
        $1 == "pub" { count++ }
        prev == "pub" && $1 == "fpr" { print $10 }
        { prev = $1 }
        END { if (count != 1) exit 1 }
    ')" || die "無法驗證 NVIDIA 金鑰指紋,必須只有一把主金鑰"
    if [ "$got" != "$FPR" ]; then
        die "NVIDIA 金鑰指紋不符(拿到 ${got:-空的},應該是 $FPR)"
    fi
    install -m0755 -d "$(dirname "$KEY")"
    gpg --homedir "$home" --dearmor -o "$home/key.gpg" "$tmp"
    install -m0644 "$home/key.gpg" "$KEY"
)

here() {
    local installed
    installed="$(installed_packages)"
    if grep -Fxq nvidia-container-toolkit <<< "$installed"; then
        echo "已安裝 NVIDIA Container Toolkit"
        return
    fi
    fetch_key
    install -d -m0755 "$(dirname "$LIST")"
    printf 'deb [signed-by=%s] %s/stable/deb/$(ARCH) /\n' "$KEY_PATH" "$URL" > "$LIST"
    apt-get update </dev/null
    DEBIAN_FRONTEND=noninteractive apt-get -y --no-remove install nvidia-container-toolkit </dev/null
    mkdir -p "$STATE"
    echo nvidia-container-toolkit > "$STATE/packages"
}

gpu_target
case "${1:-}" in
    here) here ;;
    check)
        if command -v nvidia-ctk >/dev/null; then echo "  OK   已安裝 nvidia-ctk"
        else echo "  NG   找不到 nvidia-ctk"; exit 1; fi ;;
    remove) remove_packages "$STATE" ;;
    *) die "用法：$0 here | check | remove" ;;
esac
