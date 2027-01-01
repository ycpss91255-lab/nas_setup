#!/usr/bin/env bash
# 移除 install-node-exporter.sh 裝的 node_exporter:刪掉容器 nas-node-exporter 和它的映像檔。
# 主機上沒有其他東西要清。之後記得從 NAS 的 Container/monitor/zabbix/nodes.yml 拿掉這台,並在 Zabbix 網頁刪除這台主機。
#
# 在你自己的電腦上執行:
#   bash remove-node-exporter.sh --host [SSH_USER@]IP[,[SSH_USER@]IP...]
# 在目標機器上直接執行:
#   bash remove-node-exporter.sh here
#
#   多台時同時移除,需要密碼的機器在開頭各問一次,每台的輸出各自寫在紀錄檔。
#   --hosts-file FILE   機器清單,每行「名稱 [SSH 目標]」,可重複
#   --jobs N            多台時同時執行的上限,1 到 50,預設 10
#   -h, --help   顯示這份說明
set -euo pipefail
export DOCKER_HOST=unix:///var/run/docker.sock
unset DOCKER_CONTEXT

IMAGE="prom/node-exporter:v1.13.1"
NAME="nas-node-exporter"
# 用 bash -c 帶到遠端執行時沒有檔案路徑,SELF 只在本機用到
SELF="$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || true)"
BATCH="$(dirname "$SELF")/../../multi-host/batch.sh"

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }
usage() { sed -n '2,/^set -euo/p' "$SELF" | sed '$d' | sed -E 's/^# ?//'; exit "${1:-1}"; }

remove_here() {
    command -v docker >/dev/null 2>&1 || { log "$(hostname):沒有 docker,不用移除"; return 0; }
    local d=(docker); docker info >/dev/null 2>&1 || d=(sudo docker)
    local img=""
    if "${d[@]}" inspect "$NAME" >/dev/null 2>&1; then
        img="$("${d[@]}" inspect -f '{{.Config.Image}}' "$NAME")"
        "${d[@]}" rm -f "$NAME" >/dev/null
        log "$(hostname):已刪除容器 $NAME"
    else
        log "$(hostname):沒有容器 $NAME"
    fi
    # 只刪這支腳本用的映像檔,而且沒有其他容器在用時才刪
    local i
    for i in $(printf '%s\n' "$IMAGE" "$img" | sort -u); do
        "${d[@]}" image inspect "$i" >/dev/null 2>&1 || continue
        if [ -z "$("${d[@]}" ps -aq --filter "ancestor=$i")" ]; then
            "${d[@]}" rmi "$i" >/dev/null && log "$(hostname):已刪除映像檔 $i"
        else
            log "$(hostname):映像檔 $i 還有其他容器在用,保留"
        fi
    done
}

run_remote() {
    local target="$1"
    ssh -t "$target" "bash -c \"\$(echo $(base64 -w0 "$SELF") | base64 -d)\" remove-node-exporter.sh here"
}

remove_many() {
    local self="$SELF" h i ok=() bad=() results=()
    source "$BATCH"
    source <(sed '/^MODE=remote/,$d' "$(dirname "$SELF")/install-node-exporter.sh")
    SELF="$self"
    precheck() {
        local i="$1"
        REASON=""
        r_open "$i" || { REASON="SSH 登入失敗"; return 1; }
        if ! r_ssh "$i" 'command -v docker || echo none' > "$WORK/docker.$i" 2>/dev/null; then
            REASON="無法檢查 docker"; return 1
        fi
        if [ "$(cat "$WORK/docker.$i")" = none ] \
           || r_ssh "$i" 'DOCKER_HOST=unix:///var/run/docker.sock docker info' >/dev/null 2>&1; then
            T_SUDO[i]=none; return 0
        fi
        get_pw "$i" || { REASON="沒有密碼"; return 1; }
        r_ssh_in "$i" "sudo -S -p '' -v" < "${WORK}/pw.$i" >/dev/null 2>&1 \
            || { REASON="${T_SHOW[$i]%@*} 不能 sudo"; return 1; }
        r_ssh_in "$i" "sudo -S -p '' docker info" < "${WORK}/pw.$i" >/dev/null 2>&1 \
            || { REASON="docker 服務沒有回應,或 sudo 不允許執行 docker"; return 1; }
        T_SUDO[i]=pw
    }
    run_on() { batch_script "$1" nas-node-exporter-rm; }
    WORK="$(mktemp -d /tmp/nas-node-exporter-remove.XXXXXX)"; chmod 700 "$WORK"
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
