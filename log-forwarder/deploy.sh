#!/usr/bin/env bash
set -euo pipefail

NAS="${NAS:-}"
REMOTE_DIR="${REMOTE_DIR:-/share/Container/log-forwarder}"
read -r -a SSH_CMD <<<"${SSH:-ssh}"

FILES=(compose.yaml fluent-bit.yaml docker-meta.lua)
YES=0
DRY_RUN=0

usage() {
    cat <<EOF
用法:[SSH="ssh <選項>"] $(basename "$0") --nas <SSH 目標> [-y] [--dry-run]

把 log-forwarder 的設定上傳到 NAS 的 $REMOTE_DIR,再用 Container Station 的 docker compose 啟動。
重複執行是安全的：檔案沒變就不重建容器。

  --nas <SSH 目標>  NAS 的 SSH 目標(可用 ~/.ssh/config 的名稱)
  -y               不詢問，直接執行
  --dry-run        只列出要做的事，不改 NAS
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --nas) [ $# -ge 2 ] || { usage >&2; exit 2; }; NAS="$2"; shift 2 ;;
        -y|--yes) YES=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "不認得的參數:$1" >&2; usage >&2; exit 2 ;;
    esac
done
[ -n "$NAS" ] || { usage >&2; exit 2; }

cd "$(dirname "$0")"
for f in "${FILES[@]}" images.lock; do
    [ -f "$f" ] || { echo "找不到 $f" >&2; exit 1; }
done

remote() { "${SSH_CMD[@]}" "$NAS" "$@" </dev/null; }
upload() { "${SSH_CMD[@]}" "$NAS" "$@"; }

DOCKER="$(remote 'p="$(getcfg container-station Install_Path -f /etc/config/qpkg.conf)"; [ -n "$p" ] && [ -x "$p/bin/docker" ] && echo "$p/bin/docker"')" || true
[ -n "$DOCKER" ] || { echo "NAS 上找不到 Container Station 的 docker,請先安裝 Container Station" >&2; exit 1; }

SSH="${SSH:-ssh}" DOCKER="$DOCKER" bash ../tools/check-images.sh --nas "$NAS" images.lock || exit 1

CHANGED=()
for f in "${FILES[@]}"; do
    local_sum="$(sha256sum "$f" | cut -d' ' -f1)"
    remote_sum="$(remote "sha256sum '$REMOTE_DIR/$f' 2>/dev/null | cut -d' ' -f1" || true)"
    [ "$local_sum" = "$remote_sum" ] || CHANGED+=("$f")
done
RUNNING="$(remote "'$DOCKER' inspect -f '{{.State.Running}}' log-forwarder 2>/dev/null" || true)"

echo "NAS:$NAS"
echo "目錄:$REMOTE_DIR"
if [ "${#CHANGED[@]}" -eq 0 ]; then
    echo "要上傳的檔案：無(都和 NAS 上的一樣)"
else
    echo "要上傳的檔案:${CHANGED[*]}"
fi
if [ "${#CHANGED[@]}" -gt 0 ]; then
    echo "容器：重新建立 log-forwarder"
elif [ "$RUNNING" = "true" ]; then
    echo "容器:log-forwarder 已在執行，不變動"
else
    echo "容器：啟動 log-forwarder"
fi

if [ "${#CHANGED[@]}" -eq 0 ] && [ "$RUNNING" = "true" ]; then
    echo "不需要變更"
    exit 0
fi
if [ "$DRY_RUN" -eq 1 ]; then
    echo "(--dry-run,未變更 NAS)"
    exit 0
fi
if [ "$YES" -ne 1 ]; then
    read -r -p "確定執行?[y/N] " ans
    case "$ans" in y|Y|yes) ;; *) echo "取消"; exit 1 ;; esac
fi

remote "mkdir -p '$REMOTE_DIR'"
for f in "${CHANGED[@]}"; do
    upload "cat > '$REMOTE_DIR/.$f.new' && mv '$REMOTE_DIR/.$f.new' '$REMOTE_DIR/$f'" < "$f"
done

if [ "${#CHANGED[@]}" -gt 0 ]; then
    remote "cd '$REMOTE_DIR' && LOG_FORWARDER_DIR='$REMOTE_DIR' '$DOCKER' compose -f compose.yaml up -d --force-recreate"
else
    remote "cd '$REMOTE_DIR' && LOG_FORWARDER_DIR='$REMOTE_DIR' '$DOCKER' compose -f compose.yaml up -d"
fi

state() { remote "'$DOCKER' inspect -f '{{.State.Running}}' log-forwarder 2>/dev/null" || true; }
restarts() { remote "'$DOCKER' inspect -f '{{.RestartCount}}' log-forwarder 2>/dev/null" || true; }
fail() {
    echo "$1,最後的紀錄:" >&2
    remote "'$DOCKER' logs --tail 30 log-forwarder" >&2 || true
    exit 1
}
for _ in $(seq 1 15); do
    RUNNING="$(state)"
    [ "$RUNNING" = "true" ] && break
    sleep 2
done
[ "$RUNNING" = "true" ] || fail "log-forwarder 沒有在執行"
BEFORE="$(restarts)"
sleep "${READY_WAIT:-15}"
RUNNING="$(state)"
AFTER="$(restarts)"
[ "$RUNNING" = "true" ] && [ "$BEFORE" = "$AFTER" ] || fail "log-forwarder 啟動後一直重啟(設定可能有錯)"
echo "log-forwarder 已在執行。到 NAS 網頁 Syslog 伺服器 → Syslog 檢視器確認收到容器的紀錄(見 README「部署後確認」)。"
