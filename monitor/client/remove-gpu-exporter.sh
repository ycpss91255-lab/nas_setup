#!/usr/bin/env bash
set -euo pipefail

NAME="nas-gpu-exporter"
PREFIX="/usr/local/lib/$NAME"
UNIT="/etc/systemd/system/$NAME.service"
SELF="$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || true)"

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }
usage() {
    cat <<'EOF'
移除 install-gpu-exporter.sh 裝的 GPU exporter:停止並刪除 systemd 服務 nas-gpu-exporter、
/usr/local/lib/nas-gpu-exporter/ 和系統帳號 nas-gpu-exporter。不動驅動和 jetson-stats。
之後記得拿掉 NAS 的 Container/monitor/zabbix/nodes.yml 裡這台的 gpu 標籤,再重跑 zabbix-setup。

在你自己的電腦上執行(會問 sudo 密碼):
  bash remove-gpu-exporter.sh --host [SSH_USER@]IP[,[SSH_USER@]IP...]
在目標機器上直接執行:
  sudo bash remove-gpu-exporter.sh here

  -h, --help   顯示這份說明
EOF
    exit "${1:-1}"
}

remove_here() {
    [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo bash remove-gpu-exporter.sh here)"
    if [ -f "$UNIT" ]; then
        systemctl disable --now "$NAME.service" >/dev/null 2>&1 || true
        rm -f "$UNIT"
        systemctl daemon-reload
        log "$(hostname):已刪除服務 $NAME"
    else
        log "$(hostname):沒有服務 $NAME"
    fi
    if [ -d "$PREFIX" ]; then rm -rf "${PREFIX:?}"; log "$(hostname):已刪除 $PREFIX"; fi
    if getent passwd "$NAME" >/dev/null; then
        userdel "$NAME" && log "$(hostname):已刪除系統帳號 $NAME"
    fi
    if getent group "$NAME" >/dev/null; then groupdel "$NAME" || true; fi
}

run_remote() {
    local target="$1"
    ssh -t "$target" "sudo bash -c \"\$(echo $(base64 -w0 "$SELF") | base64 -d)\" remove-gpu-exporter.sh here"
}

MODE=remote; HOSTS=()
while [ $# -gt 0 ]; do
    case "$1" in
        here) MODE=here ;;
        --host) [ $# -ge 2 ] || die "--host 要給值"; IFS=, read -ra h <<<"$2"; HOSTS+=("${h[@]}"); shift ;;
        -h|--help) usage 0 ;;
        *) die "不認得的參數:$1(-h 看說明)" ;;
    esac
    shift
done

if [ "$MODE" = here ]; then remove_here; exit 0; fi
[ ${#HOSTS[@]} -gt 0 ] || usage 1
for t in "${HOSTS[@]}"; do
    [[ "$t" =~ ^([A-Za-z0-9._][A-Za-z0-9._-]*@)?[A-Za-z0-9._][A-Za-z0-9._-]*$ ]] || die "位址不正確:$t(沒有連線到任何機器)"
done
fail=()
for t in "${HOSTS[@]}"; do log "連線 $t"; run_remote "$t" || fail+=("$t"); done
[ ${#fail[@]} -eq 0 ] || die "失敗:${fail[*]}"
