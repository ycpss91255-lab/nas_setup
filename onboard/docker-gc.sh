#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
限制 Docker 建置快取的大小，並定期清理沒有名稱的舊映像。

用法（在目標機器上用 root 執行）
  sudo bash docker-gc.sh here     安裝定期清理，寫入系統 Docker 的快取上限，不重啟 Docker
  sudo bash docker-gc.sh run      立刻清理一次
  sudo bash docker-gc.sh check    檢查設定
  sudo bash docker-gc.sh remove   移除本腳本的設定

只刪建置快取，以及沒有名稱、沒有容器使用、建立超過 7 天的映像。
不刪有名稱的映像、volume 和容器。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤：$*" >&2; exit 1; }
log() { echo "==> $*"; }

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
DOCKER=/usr/bin/docker
BIN=/usr/local/sbin/lab-docker-gc
NAME=lab-docker-gc
SERVICE=/etc/systemd/system/$NAME.service
TIMER=/etc/systemd/system/$NAME.timer
CONF=/etc/docker/daemon.json
RESERVED=2GB
WORK=""
trap '[ -z "$WORK" ] || rm -rf "$WORK"' EXIT

service_text() {
    cat <<CONF
[Unit]
Description=Limit Docker build cache and remove old unnamed images

[Service]
Type=oneshot
ExecStart=$BIN run
TimeoutStartSec=2h
Nice=19
IOSchedulingClass=idle
CONF
}

timer_text() {
    cat <<'CONF'
[Unit]
Description=Run lab-docker-gc every 6 hours

[Timer]
OnCalendar=*-*-* 00/6:00:00
RandomizedDelaySec=30min
Persistent=true

[Install]
WantedBy=timers.target
CONF
}

limits() {
    local size
    size="$(timeout 30 df -B1 --output=size -- "$1" | tail -n 1 | tr -d ' ')" && [[ "$size" =~ ^[0-9]+$ ]] || return 1
    size=$(( size / 1000000000 ))
    MAX=$(( size / 10 )); [ "$MAX" -ge 5 ] || MAX=5; [ "$MAX" -le 50 ] || MAX=50
    FREE=$(( size / 5 )); [ "$FREE" -le 100 ] || FREE=100
    MAX="${MAX}GB"; FREE="${FREE}GB"
}

system_limits() {
    local root
    root="$("$DOCKER" info -f '{{.DockerRootDir}}')" && limits "$root" || die "查不到系統 Docker 的資料位置或磁碟大小"
}

conf_py() {
    python3 -I - "$CONF" "$@" <<'PYTHON'
import json
import sys

path, action, *rest = sys.argv[1:]
try:
    with open(path, encoding="utf-8") as handle:
        config = json.load(handle)
    builder = config.setdefault("builder", {})
    current = builder.get("gc")
except FileNotFoundError:
    config, current = {"builder": {}}, None
    builder = config["builder"]
except (ValueError, AttributeError) as error:
    sys.exit(f"{path} 無法解析：{error}")
if action == "remove":
    builder.pop("gc", None)
    if not builder:
        del config["builder"]
else:
    wanted = dict(zip(("defaultMaxUsedSpace", "defaultMinFreeSpace", "defaultReservedSpace"), rest), enabled=True)
    if action == "check":
        sys.exit(current != wanted)
    builder["gc"] = wanted
if config:
    print(json.dumps(config, indent=4, ensure_ascii=False))
PYTHON
}

write_conf() {
    local new="$WORK/daemon.json"
    conf_py "$@" > "$new" || die "$CONF 沒有修改"
    if [ ! -s "$new" ]; then rm -f "$CONF"; return; fi
    dockerd --validate --config-file "$new" >/dev/null || die "dockerd 驗證設定失敗，$CONF 沒有修改"
    mkdir -p "$(dirname "$CONF")"
    if [ -e "$CONF" ]; then
        cp -p "$CONF" "$CONF.bak-$(date +%Y%m%d-%H%M%S)"
        chmod --reference="$CONF" "$new"; chown --reference="$CONF" "$new"
    else
        chmod 644 "$new"
    fi
    cp -p "$new" "$CONF.new"
    mv "$CONF.new" "$CONF"
}

here() {
    [ -x "$DOCKER" ] || { log "沒有 Docker，不需要清理"; return; }
    system_limits
    WORK="$(mktemp -d)"
    if ! conf_py check "$MAX" "$FREE" "$RESERVED"; then
        write_conf set "$MAX" "$FREE" "$RESERVED"
        log "已寫入 $CONF，下次 Docker 啟動時生效"
    fi
    [ "$SELF" = "$BIN" ] || install -m 755 "$SELF" "$BIN"
    service_text > "$SERVICE"
    timer_text > "$TIMER"
    systemctl daemon-reload
    systemctl enable --now "$NAME.timer"
    log "每 6 小時清理一次，建置快取上限 $MAX，磁碟最低可用 $FREE"
}

ask() {
    local limit="$1" uid="$2" gid="$3" sock="$4"; shift 4
    setsid -w timeout -k 5 "$limit" setpriv --reuid "$uid" --regid "$gid" --clear-groups \
        env -i PATH=/usr/bin:/bin HOME="$WORK/config" DOCKER_CONFIG="$WORK/config" BUILDX_CONFIG="$WORK/$uid" \
        DOCKER_HOST="unix://$sock" "$DOCKER" "$@" </dev/null >"$WORK/out" 2>"$WORK/err"
}

clean_one() {
    local uid="$1" gid="$2" sock="$3" cache images repo id n=0
    install -d -m 700 -o "$uid" -g "$gid" "$WORK/$uid" || return 1
    ask 60 "$@" info -f '{{.DockerRootDir}}' && limits "$(head -n 1 "$WORK/out")" || return 1
    ask 1800 "$@" buildx prune --builder default -af \
        --max-used-space "$MAX" --min-free-space "$FREE" --reserved-space "$RESERVED" || return 1
    cache="$(tail -n 1 "$WORK/out" | tr -s '[:space:]' ' ')"
    ask 300 "$@" image ls --no-trunc --filter dangling=true --filter until=168h --format '{{.Repository}} {{.ID}}' || return 1
    images="$(cat "$WORK/out")"
    while read -r repo id; do
        [ "$repo" = '<none>' ] || continue
        ask 60 "$@" image inspect -f '{{join .RepoTags " "}}' "$id" || { [ $? -ne 124 ] && continue; return 1; }
        [ -z "$(tr -d '[:space:]' < "$WORK/out")" ] || continue
        if ask 300 "$@" image rm "$id"; then n=$(( n + 1 )); elif [ $? -eq 124 ]; then return 1; fi
    done <<< "$images"
    log "$sock 建置快取 ${cache}，沒有名稱的映像刪除 $n 個"
}

run_all() {
    local sock uid gid
    [ -x "$DOCKER" ] || return 0
    WORK="$(mktemp -d)"
    chmod 711 "$WORK"
    install -d -m 755 "$WORK/config"
    if systemctl is-active -q docker.service; then
        clean_one 0 0 /run/docker.sock || echo "<4>系統 Docker 清理失敗"
    fi
    for sock in /run/user/*/docker.sock; do
        [ -S "$sock" ] || continue
        uid="${sock#/run/user/}"; uid="${uid%/docker.sock}"
        [ "$(stat -c %u "$sock")" = "$uid" ] || continue
        gid="$(stat -c %g "/run/user/$uid")"
        clean_one "$uid" "$gid" "$sock" || echo "<4>$sock 清理失敗"
    done
}

check() {
    [ -x "$DOCKER" ] || { echo "沒有 Docker，不需要清理"; return; }
    system_limits
    cmp -s "$SELF" "$BIN" || die "$BIN 不存在或不是目前版本"
    cmp -s "$SERVICE" <(service_text) && cmp -s "$TIMER" <(timer_text) || die "定期清理的 systemd 設定不符"
    systemctl is-enabled "$NAME.timer" >/dev/null && systemctl is-active "$NAME.timer" >/dev/null || die "$NAME.timer 沒有啟用"
    conf_py check "$MAX" "$FREE" "$RESERVED" || die "$CONF 的建置快取上限不符"
    echo "Docker 定期清理已啟用，建置快取上限 $MAX，磁碟最低可用 $FREE"
}

remove() {
    systemctl disable --now "$NAME.timer" 2>/dev/null || true
    rm -f "$SERVICE" "$TIMER" "$BIN"
    systemctl daemon-reload
    if [ -e "$CONF" ]; then
        WORK="$(mktemp -d)"
        write_conf remove
    fi
    log "已移除定期清理與建置快取上限"
}

[ $# -eq 1 ] || { [ $# -eq 0 ] && usage; die "不認得的參數：$2（請看 --help）"; }
case "$1" in
    here|run|check|remove) [ "$EUID" -eq 0 ] || die "需要 root" ;;
    -h|--help) usage 0 ;;
    *) usage ;;
esac
case "$1" in
    here) here ;;
    run) run_all ;;
    check) check ;;
    remove) remove ;;
esac
