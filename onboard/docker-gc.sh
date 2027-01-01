#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
限制系統 Docker 建置快取的大小，並定期清理沒有名稱的舊映像。

用法（在目標機器上用 root 執行）
  sudo bash docker-gc.sh here     安裝定期清理，寫入系統 Docker 的快取上限，不重啟 Docker
  sudo bash docker-gc.sh run      立刻清理一次
  sudo bash docker-gc.sh check    檢查設定
  sudo bash docker-gc.sh remove   移除本腳本的設定

只刪建置快取，以及沒有名稱、沒有容器使用、建立超過 7 天的映像。
不刪有名稱的映像、volume 和容器。只管系統 Docker，不碰使用者的 rootless Docker。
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
RESTORE=""
trap finish EXIT

finish() {
    if [ -n "$RESTORE" ]; then
        if [ ! -e "$WORK/orig.json" ]; then rm -f "$CONF" "$CONF.new"
        elif ! { cp -p "$WORK/orig.json" "$CONF.new" && mv "$CONF.new" "$CONF"; }; then
            echo "錯誤：$CONF 還原失敗，原檔在 $WORK/orig.json" >&2
            return
        fi
        echo "沒有完成，$CONF 已還原" >&2
    fi
    [ -z "$WORK" ] || rm -rf "$WORK"
}

service_text() {
    cat <<CONF
[Unit]
Description=Limit system Docker build cache and remove old unnamed images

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

dk() {
    local limit="$1"; shift
    timeout -k 5 "$limit" env DOCKER_CONFIG="$WORK" DOCKER_HOST=unix:///run/docker.sock "$DOCKER" "$@"
}

limits() {
    local root size
    root="$(dk 60 info -f '{{.DockerRootDir}}')" || return 1
    size="$(df -B1 --output=size -- "$root" | tail -n 1 | tr -d ' ')" && [[ "$size" =~ ^[0-9]+$ ]] || return 1
    size=$(( size / 1000000000 ))
    MAX=$(( size / 10 )); [ "$MAX" -ge 5 ] || MAX=5; [ "$MAX" -le 50 ] || MAX=50
    FREE=$(( size / 5 )); [ "$FREE" -le 100 ] || FREE=100
    MAX="${MAX}GB"; FREE="${FREE}GB"
}

need_limits() { limits || die "查不到系統 Docker 的資料位置或磁碟大小"; }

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
    keys = {"enabled", "defaultMaxUsedSpace", "defaultMinFreeSpace", "defaultReservedSpace"}
    if isinstance(current, dict) and set(current) == keys and current["defaultReservedSpace"] == rest[0]:
        del builder["gc"]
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
    [ ! -e "$CONF" ] || cp -p "$CONF" "$WORK/orig.json"
    if [ ! -s "$new" ]; then rm -f "$CONF"; return; fi
    dockerd --validate --config-file "$new" >/dev/null || die "dockerd 驗證設定失敗，$CONF 沒有修改"
    mkdir -p "$(dirname "$CONF")"
    if [ -e "$CONF" ]; then
        chmod --reference="$CONF" "$new"; chown --reference="$CONF" "$new"
    else
        chmod 644 "$new"
    fi
    RESTORE=1
    cp -p "$new" "$CONF.new"
    mv "$CONF.new" "$CONF"
}

here() {
    [ -x "$DOCKER" ] || { log "沒有 Docker，不需要清理"; return; }
    need_limits
    if ! conf_py check "$MAX" "$FREE" "$RESERVED"; then
        write_conf set "$MAX" "$FREE" "$RESERVED"
        log "已寫入 $CONF，下次 Docker 啟動時生效"
    fi
    [ "$SELF" = "$BIN" ] || install -m 755 "$SELF" "$BIN"
    service_text > "$SERVICE"
    timer_text > "$TIMER"
    systemctl daemon-reload
    systemctl enable --now "$NAME.timer"
    check >/dev/null
    RESTORE=""
    log "每 6 小時清理一次，建置快取上限 $MAX，磁碟最低可用 $FREE"
}

clean() {
    local cache images names repo id n=0
    limits || return 1
    cache="$(dk 1800 buildx prune --builder default -af \
        --max-used-space "$MAX" --min-free-space "$FREE" --reserved-space "$RESERVED")" || return 1
    cache="$(tail -n 1 <<< "$cache" | tr -s '[:space:]' ' ')"
    images="$(dk 300 image ls --no-trunc --filter dangling=true --filter until=168h --format '{{.Repository}} {{.ID}}')" || return 1
    while read -r repo id; do
        [ "$repo" = '<none>' ] || continue
        names="$(dk 60 image inspect -f '{{join .RepoTags " "}}' "$id" 2>/dev/null)" || continue
        [ -z "${names//[[:space:]]/}" ] || continue
        if dk 300 image rm "$id" >/dev/null 2>&1; then n=$(( n + 1 )); elif [ $? -ge 124 ]; then return 1; fi
    done <<< "$images"
    log "建置快取 ${cache}，沒有名稱的映像刪除 $n 個"
}

run_gc() {
    [ -x "$DOCKER" ] && systemctl is-active -q docker.service || return 0
    clean || echo "<4>系統 Docker 清理失敗"
}

check() {
    [ -x "$DOCKER" ] || { echo "沒有 Docker，不需要清理"; return; }
    need_limits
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
        write_conf remove "$RESERVED"
        RESTORE=""
    fi
    log "已移除定期清理與建置快取上限"
}

[ $# -eq 1 ] || { [ $# -eq 0 ] && usage; die "不認得的參數：$2（請看 --help）"; }
case "$1" in
    here|run|check|remove) [ "$EUID" -eq 0 ] || die "需要 root" ;;
    -h|--help) usage 0 ;;
    *) usage ;;
esac
WORK="$(mktemp -d)"
case "$1" in
    here) here ;;
    run) run_gc ;;
    check) check ;;
    remove) remove ;;
esac
