#!/usr/bin/env bash
# 在目標機器用 docker 跑 node_exporter,讓 NAS 上的 Prometheus 來抓 CPU、記憶體、磁碟、網路、溫度。
#
# 只用 docker:不裝套件、不改系統設定、不留任何檔案。主機上只有一個容器
# (nas-node-exporter,開機自動啟動)和它的映像檔。移除用同目錄的 remove-node-exporter.sh。
# 目標機器要已經裝好 docker;登入的帳號要能用 docker(docker 群組或 sudo)。
#
# 主要用法:在你自己的電腦上執行,可以一次多台。
#   bash install-node-exporter.sh --host [SSH_USER@]IP[,[SSH_USER@]IP...]
#   每台會用 SSH 登入(需要時輸入密碼或 sudo 密碼)。
#
# 在目標機器上直接執行:
#   bash install-node-exporter.sh here     # 安裝或更新這一台
#   bash install-node-exporter.sh check    # 只看狀態
#
# 裝好後在 NAS 的 Container/monitor/prometheus/targets/nodes.yml 加上這台(見 monitor/README.md)。
#
# 參數(沒給的先用下面「預設值」區塊的值)
#   --host [SSH_USER@]IP   目標機器,可重複或用逗號 a,b,c
#   --port N               node_exporter 的埠,預設 9100
#   -h, --help             顯示這份說明
set -euo pipefail

# ===== 預設值(可以直接改)=================================================
CFG_HOSTS=""   # --host,例如 admin@192.168.1.21,admin@192.168.1.22
CFG_PORT=9100  # --port
# =========================================================================

IMAGE="prom/node-exporter:v1.13.1"
NAME="nas-node-exporter"
# 用 bash -c 帶到遠端執行時沒有檔案路徑,SELF 只在本機用到
SELF="$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || true)"

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }
usage() { sed -n '2,/^set -euo/p' "$SELF" | sed '$d' | sed -E 's/^# ?//'; exit "${1:-1}"; }

# 能直接用 docker 就直接用,不行再用 sudo
pick_docker() {
    command -v docker >/dev/null 2>&1 || die "$(hostname) 沒有 docker,請先安裝 docker"
    if docker info >/dev/null 2>&1; then DOCKER=(docker)
    elif sudo docker info >/dev/null; then DOCKER=(sudo docker)
    else die "$(hostname) 無法使用 docker(帳號不在 docker 群組,也不能 sudo)"; fi
}

install_here() {
    local port="$1"
    pick_docker
    local cur
    cur="$("${DOCKER[@]}" inspect -f '{{.Config.Image}} {{join .Args " "}}' "$NAME" 2>/dev/null || true)"
    if [ "$cur" = "$IMAGE --path.rootfs=/host --web.listen-address=:$port" ] \
       && [ "$("${DOCKER[@]}" inspect -f '{{.State.Running}}' "$NAME")" = true ]; then
        log "$(hostname):已經在跑($IMAGE,埠 $port),不用改"
    else
        [ -n "$cur" ] && { log "$(hostname):換掉舊的容器($cur)"; "${DOCKER[@]}" rm -f "$NAME" >/dev/null; }
        log "$(hostname):啟動 $NAME($IMAGE,埠 $port)"
        # 官方 README 的 docker 做法:用主機網路與 PID,整個根目錄唯讀掛進去
        "${DOCKER[@]}" run -d --name "$NAME" --restart unless-stopped \
            --net host --pid host -v /:/host:ro,rslave \
            --log-opt max-size=10m --log-opt max-file=3 \
            "$IMAGE" --path.rootfs=/host --web.listen-address=":$port" >/dev/null
    fi
    local _
    for _ in 1 2 3 4 5; do
        # 先存成變數再比對(直接接 grep -q 會讓 wget 收到 SIGPIPE,pipefail 判成失敗)
        local out; out="$("${DOCKER[@]}" exec "$NAME" wget -qO- "http://127.0.0.1:$port/metrics" 2>/dev/null || true)"
        if grep -q '^node_load1 ' <<<"$out"; then
            log "$(hostname):正常,Prometheus 可以抓 http://<這台的 IP>:$port/metrics"
            return 0
        fi
        sleep 2
    done
    "${DOCKER[@]}" logs --tail 20 "$NAME" >&2 || true
    die "$(hostname):$NAME 沒有回應(埠 $port 被占用?)"
}

check_here() {
    pick_docker
    if "${DOCKER[@]}" inspect "$NAME" >/dev/null 2>&1; then
        "${DOCKER[@]}" inspect -f "$(hostname):{{.Name}} {{.Config.Image}} 執行中={{.State.Running}} 自動啟動={{.HostConfig.RestartPolicy.Name}}" "$NAME"
    else
        echo "$(hostname):沒有安裝 $NAME"
    fi
}

# 把這支腳本整個帶到遠端執行(用參數傳,保留 tty,sudo 才能問密碼)
run_remote() {
    local target="$1"; shift
    local b64; b64="$(base64 -w0 "$SELF")"
    ssh -t "$target" "bash -c \"\$(echo $b64 | base64 -d)\" install-node-exporter.sh $*"
}

MODE=remote; PORT=""; HOSTS=()
while [ $# -gt 0 ]; do
    case "$1" in
        here|check) MODE="$1" ;;
        --host) [ $# -ge 2 ] || die "--host 要給值"; IFS=, read -ra h <<<"$2"; HOSTS+=("${h[@]}"); shift ;;
        --port) [ $# -ge 2 ] || die "--port 要給值"; PORT="$2"; shift ;;
        -h|--help) usage 0 ;;
        *) die "不認得的參數:$1(-h 看說明)" ;;
    esac
    shift
done
PORT="${PORT:-$CFG_PORT}"
if ! [[ "$PORT" =~ ^[0-9]+$ ]] || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then die "埠不對:$PORT"; fi

case "$MODE" in
    here)  install_here "$PORT" ;;
    check) check_here ;;
    remote)
        if [ ${#HOSTS[@]} -eq 0 ] && [ -n "$CFG_HOSTS" ]; then IFS=, read -ra HOSTS <<<"$CFG_HOSTS"; fi
        [ ${#HOSTS[@]} -gt 0 ] || usage 1
        fail=()
        for t in "${HOSTS[@]}"; do
            log "連線 $t"
            run_remote "$t" here --port "$PORT" || fail+=("$t")
        done
        [ ${#fail[@]} -eq 0 ] || die "失敗:${fail[*]}"
        log "全部完成。記得把這些機器加進 NAS 的 targets/nodes.yml"
        ;;
esac
