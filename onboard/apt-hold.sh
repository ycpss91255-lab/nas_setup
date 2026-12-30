#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
設定 APT 自動更新並排除指定套件。

用法:
  sudo bash apt-hold.sh here [--dry-run]    套用設定
  bash apt-hold.sh check                   檢查內容與權限
  sudo bash apt-hold.sh remove [--dry-run]  還原原有設定

  --dry-run  只顯示會做什麼,不修改
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

DIR=/etc/apt/apt.conf.d
NAME=99zz-lab-auto-upgrades
FILE="$DIR/$NAME"
ORIG="$DIR/.$NAME.onboard-orig"
ABSENT="$DIR/.$NAME.onboard-absent"
DRY=0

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
case "$cmd" in
    here|check|remove) shift ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY=1 ;;
        -h|--help) usage 0 ;;
        *) die "不認得的參數:$arg(請看 --help)" ;;
    esac
done
[ "$cmd" = check ] || [ "$DRY" -eq 1 ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"

case "$cmd" in
    here)
        if cmp -s "$FILE" <(expected) && [ "$(stat -c %a "$FILE")" = 644 ]; then
            log "$FILE 內容與權限相同,不用改"
            exit 0
        fi
        log "寫入 $FILE"
        [ "$DRY" -eq 0 ] || exit 0
        if [ ! -e "$ORIG" ] && [ ! -e "$ABSENT" ]; then
            if [ -e "$FILE" ]; then
                cp -a "$FILE" "$ORIG"
            else
                : > "$ABSENT"
            fi
        fi
        tmp="$(mktemp "$DIR/.$NAME.XXXXXX")"
        trap 'rm -f "$tmp"' EXIT
        expected > "$tmp"
        chmod 0644 "$tmp"
        mv "$tmp" "$FILE" ;;
    check)
        [ -f "$FILE" ] || die "找不到 $FILE"
        cmp -s "$FILE" <(expected) || die "$FILE 內容不符"
        [ "$(stat -c %a "$FILE")" = 644 ] || die "$FILE 權限應為 0644"
        log "$FILE 內容與權限正確" ;;
    remove)
        if [ -e "$ORIG" ]; then
            log "還原 $FILE"
            [ "$DRY" -eq 1 ] || mv "$ORIG" "$FILE"
        elif [ -e "$ABSENT" ]; then
            log "移除 $FILE 與標記"
            [ "$DRY" -eq 1 ] || rm -f "$FILE" "$ABSENT"
        else
            log "沒有需要還原的設定"
        fi ;;
esac
