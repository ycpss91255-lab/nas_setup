#!/usr/bin/env bash
# 移除 install-node-exporter.sh 裝的 node_exporter:刪掉容器 nas-node-exporter 和它的映像檔。
# 主機上沒有其他東西要清。之後記得從 NAS 的 Container/monitor/zabbix/nodes.yml 拿掉這台,並在 Zabbix 網頁刪除這台主機。
#
# 在你自己的電腦上執行:
#   bash remove-node-exporter.sh --host [SSH_USER@]IP[,[SSH_USER@]IP...]
# 在目標機器上直接執行:
#   bash remove-node-exporter.sh here
#
#   -h, --help   顯示這份說明
set -euo pipefail
export DOCKER_HOST=unix:///var/run/docker.sock
unset DOCKER_CONTEXT

IMAGE="prom/node-exporter:v1.13.1"
NAME="nas-node-exporter"
# 用 bash -c 帶到遠端執行時沒有檔案路徑,SELF 只在本機用到
SELF="$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || true)"

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }
usage() { sed -n '2,/^set -euo/p' "$SELF" | sed '$d' | sed -E 's/^# ?//'; exit "${1:-1}"; }

remove_here() {
    command -v docker >/dev/null 2>&1 || { log "$(hostname):沒有 docker,不用移除"; return 0; }
    local d=(docker); docker info >/dev/null 2>&1 || d=(sudo docker)
    "${d[@]}" info >/dev/null 2>&1 || die "$(hostname):無法使用 docker,沒有移除"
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

preset_secret() {
    local f="${INSTALL_ALL_SECRETS:-}/$1"
    [ -n "${INSTALL_ALL_SECRETS:-}" ] && [ -r "$f" ] || return 1
    printf -v "$2" '%s' "$(head -n1 "$f")"
}

run_remote() {
    local target="$1" h="${1##*@}" pw payload
    payload="$(base64 -w0 "$SELF")" && [ -n "$payload" ] || { echo "無法讀取 $SELF" >&2; return 1; }
    if [ -n "${INSTALL_ALL_SECRETS:-}" ]; then
        preset_secret "host-$h" pw && [ -n "$pw" ] || { echo "$target 缺少密碼" >&2; return 1; }
        SSH_ASKPASS="$WORK/askpass" SSH_ASKPASS_REQUIRE=force PW_FILE="$INSTALL_ALL_SECRETS/host-$h" \
            ssh -T -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8 -o NumberOfPasswordPrompts=1 \
            "$target" "sudo -S -p '' bash -c \"\$(echo $payload | base64 -d)\" remove-node-exporter.sh here" <<< "$pw"
        return $?
    fi
    ssh -t "$target" "bash -c \"\$(echo $payload | base64 -d)\" remove-node-exporter.sh here"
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
if [ -n "${INSTALL_ALL_SECRETS:-}" ]; then
    WORK="$(mktemp -d /tmp/node-exporter-remove.XXXXXX)"
    trap 'rm -rf "$WORK"' EXIT
    printf '#!/bin/sh\nexec head -n1 "$PW_FILE"\n' > "$WORK/askpass"
    chmod 700 "$WORK/askpass"
fi
fail=()
for t in "${HOSTS[@]}"; do log "連線 $t"; run_remote "$t" || fail+=("$t"); done
[ ${#fail[@]} -eq 0 ] || die "失敗:${fail[*]}"
