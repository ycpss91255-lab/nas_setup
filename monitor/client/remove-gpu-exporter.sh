#!/usr/bin/env bash
set -euo pipefail

NAME="nas-gpu-exporter"
PREFIX="/usr/local/lib/$NAME"
UNIT="/etc/systemd/system/$NAME.service"
SELF="$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || true)"
BATCH="$(dirname "$SELF")/../../multi-host/batch.sh"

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

多台時同時移除,sudo 密碼在開頭每台各問一次,每台的輸出各自寫在紀錄檔。

  --hosts-file FILE   機器清單,每行「名稱 [SSH 目標]」,可重複
  --jobs N            多台時同時執行的上限,1 到 50,預設 10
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

remove_many() {
    local self="$SELF" h i ok=() bad=() results=()
    source "$BATCH"
    source <(sed '/^MODE=remote/,$d' "$(dirname "$SELF")/install-gpu-exporter.sh")
    SELF="$self"
    precheck() {
        local i="$1"
        REASON=""
        r_open "$i" || { REASON="SSH 登入失敗"; return 1; }
        get_pw "$i" || { REASON="沒有密碼"; return 1; }
        r_ssh_in "$i" "sudo -S -p '' true" < "${WORK}/pw.$i" >/dev/null 2>&1 \
            || { REASON="${T_SHOW[$i]%@*} 不能 sudo"; return 1; }
        T_SUDO[i]=pw
    }
    run_on() { batch_script "$1" nas-gpu-exporter-rm; }
    WORK="$(mktemp -d /tmp/nas-gpu-exporter-remove.XXXXXX)"; chmod 700 "$WORK"
    trap cleanup EXIT
    printf '#!/bin/sh\nexec cat "$PW_FILE"\n' > "${WORK}/askpass"; chmod 700 "${WORK}/askpass"
    for h in "${HOSTS[@]}"; do add_host "$h"; done
    log "同時檢查 ${#T_HOST[@]} 台"
    batch_check
    for i in "${!T_HOST[@]}"; do
        if batch_result "$i"; then ok+=("$i"); else bad+=("${T_SHOW[$i]}:$REASON"); fi
    done
    B_STATUS=0
    [ ${#ok[@]} -eq 0 ] || batch_run "${ok[@]}"
    echo; log "結果"
    for i in "${results[@]}"; do echo "  $i"; done
    for i in "${bad[@]}";     do echo "  跳過    $i"; done
    batch_finish bash "$0" --jobs "$JOBS"
}

MODE=remote; HOSTS=(); HOST_FILES=(); JOBS=10
while [ $# -gt 0 ]; do
    case "$1" in
        here) MODE=here ;;
        --host) [ $# -ge 2 ] || die "--host 要給值"; IFS=, read -ra h <<<"$2"; HOSTS+=("${h[@]}"); shift ;;
        --hosts-file) [ $# -ge 2 ] || die "--hosts-file 要給值"; HOST_FILES+=("$2"); shift ;;
        --jobs) [[ "${2:-}" =~ ^([1-9]|[1-4][0-9]|50)$ ]] || die "--jobs 要給 1 到 50"; JOBS="$2"; shift ;;
        -h|--help) usage 0 ;;
        *) die "不認得的參數:$1(-h 看說明)" ;;
    esac
    shift
done

if [ "$MODE" = here ]; then remove_here; exit 0; fi
if [ ${#HOST_FILES[@]} -gt 0 ]; then source "$BATCH"; batch_hosts_files HOSTS "${HOST_FILES[@]}"; fi
[ ${#HOSTS[@]} -gt 0 ] || usage 1
for t in "${HOSTS[@]}"; do
    [[ "$t" =~ ^([A-Za-z0-9._][A-Za-z0-9._-]*@)?[A-Za-z0-9._][A-Za-z0-9._-]*$ ]] || die "位址不正確:$t(沒有連線到任何機器)"
done
if [ ${#HOSTS[@]} -gt 1 ]; then remove_many; exit; fi
fail=()
for t in "${HOSTS[@]}"; do log "連線 $t"; run_remote "$t" || fail+=("$t"); done
[ ${#fail[@]} -eq 0 ] || die "失敗:${fail[*]}"
