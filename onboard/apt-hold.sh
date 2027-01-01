#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
設定 APT 自動更新並排除指定套件。

用法:
  sudo bash apt-hold.sh here    套用設定
  bash apt-hold.sh check        檢查內容
  sudo bash apt-hold.sh remove  還原原有設定
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

DIR=/etc/apt/apt.conf.d
NAME=99zz-lab-auto-upgrades
FILE="$DIR/$NAME"
STATE=/var/lib/onboard/apt-hold
ORIG="$STATE/$NAME.orig"
ABSENT="$STATE/$NAME.absent"

expected() {
    cat <<'CONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Package-Blacklist {
    "nvidia-";
    "libnvidia-";
    "xserver-xorg-video-nvidia";
    "cuda";
    "linux-";
    "docker";
    "containerd";
};
CONF
}

cmd="${1:-}"
[ "$#" -le 1 ] || die "不認得的參數:$2(請看 --help)"
case "$cmd" in
    here|check|remove) ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
[ "$cmd" = check ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"

case "$cmd" in
    here)
        mkdir -p "$STATE"
        if cmp -s "$FILE" <(expected); then
            log "$FILE 內容相同,不用改"
            exit 0
        fi
        log "寫入 $FILE"
        tmp=
        trap 'rm -f "$tmp"' EXIT
        if [ ! -e "$ORIG" ] && [ ! -L "$ORIG" ] && [ ! -e "$ABSENT" ]; then
            if [ -e "$FILE" ] || [ -L "$FILE" ]; then
                tmp="$(mktemp "$STATE/.$NAME.XXXXXX")"
                cp -a "$FILE" "$tmp"
                mv "$tmp" "$ORIG"
            else
                : > "$ABSENT"
            fi
        fi
        tmp="$(mktemp "$STATE/.$NAME.XXXXXX")"
        expected > "$tmp"
        chmod 0644 "$tmp"
        mv "$tmp" "$FILE" ;;
    check)
        [ -f "$FILE" ] || die "找不到 $FILE"
        cmp -s "$FILE" <(expected) || die "$FILE 內容不符"
        log "$FILE 內容正確" ;;
    remove)
        if [ -e "$ORIG" ] || [ -L "$ORIG" ]; then
            log "還原 $FILE"
            mv "$ORIG" "$FILE"
        elif [ -e "$ABSENT" ]; then
            log "移除 $FILE 與標記"
            rm -f "$FILE" "$ABSENT"
        else
            log "沒有需要還原的設定"
        fi ;;
esac
