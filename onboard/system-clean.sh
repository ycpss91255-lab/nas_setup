#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
限制系統紀錄 (journald) 的用量，並每週清一次 apt 下載的套件檔。

用法（在目標機器上用 root 執行）
  sudo bash system-clean.sh here     寫入 journald 上限，安裝每週的 apt 快取清理
  sudo bash system-clean.sh check    檢查設定
  sudo bash system-clean.sh remove   移除本腳本的設定

超過上限時 journald 會刪掉最舊的本機紀錄，刪了無法復原。
不碰使用者的家目錄、rootless Docker 和任何映像。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤：$*" >&2; exit 1; }
log() { echo "==> $*"; }

NAME=lab-apt-clean
SERVICE=/etc/systemd/system/$NAME.service
TIMER=/etc/systemd/system/$NAME.timer
CONF=/etc/systemd/journald.conf.d/90-lab-limit.conf

conf_text() {
    cat <<'CONF'
[Journal]
SystemMaxUse=500M
CONF
}

service_text() {
    cat <<'CONF'
[Unit]
Description=Remove downloaded apt package files

[Service]
Type=oneshot
ExecStart=/bin/sh -c '/usr/bin/apt-get clean || echo "<4>apt 快取清理失敗，下次再清"'
Nice=19
IOSchedulingClass=idle
CONF
}

timer_text() {
    cat <<'CONF'
[Unit]
Description=Run lab-apt-clean weekly

[Timer]
OnCalendar=weekly
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
CONF
}

here() {
    if ! cmp -s "$CONF" <(conf_text); then
        mkdir -p "$(dirname "$CONF")"
        conf_text > "$CONF"
        chmod 644 "$CONF"
        if ! systemctl restart systemd-journald.service; then
            : > "$CONF"
            die "journald 重啟失敗，重跑 here 會再套用"
        fi
    fi
    service_text > "$SERVICE"
    timer_text > "$TIMER"
    chmod 644 "$SERVICE" "$TIMER"
    systemctl daemon-reload
    systemctl enable --now "$NAME.timer"
    check >/dev/null
    log "系統紀錄上限 500M，apt 快取每週清一次"
}

check() {
    cmp -s "$CONF" <(conf_text) || die "$CONF 不存在或內容不符"
    cmp -s "$SERVICE" <(service_text) && cmp -s "$TIMER" <(timer_text) || die "定期清理的 systemd 設定不符"
    systemctl is-enabled "$NAME.timer" >/dev/null && systemctl is-active "$NAME.timer" >/dev/null || die "$NAME.timer 沒有啟用"
    echo "系統紀錄上限與 apt 快取清理已啟用"
}

remove() {
    systemctl disable --now "$NAME.timer" 2>/dev/null || true
    rm -f "$SERVICE" "$TIMER"
    systemctl daemon-reload
    if [ -e "$CONF" ]; then
        rm -f "$CONF"
        systemctl restart systemd-journald.service
    fi
    log "已移除系統紀錄上限與 apt 快取清理"
}

[ $# -eq 1 ] || { [ $# -eq 0 ] && usage; die "不認得的參數：$2（請看 --help）"; }
case "$1" in
    here|check|remove) [ "$EUID" -eq 0 ] || die "需要 root"; "$1" ;;
    -h|--help) usage 0 ;;
    *) usage ;;
esac
