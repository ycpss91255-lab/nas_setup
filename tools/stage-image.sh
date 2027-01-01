#!/usr/bin/env bash
set -euo pipefail

NAS=""
read -r -a SSH_CMD <<<"${SSH:-ssh}"
PLATFORM="linux/amd64"
YES=0
DRY_RUN=0
MODE=stage
ARGS=()

usage() {
    cat <<EOF
用法:
  $(basename "$0") lock [--platform <平台>] <name:tag@sha256:digest>...
  [SSH="ssh <選項>"] [DOCKER=<NAS 上 docker 的路徑>] $(basename "$0") --nas <SSH 目標> [--platform <平台>] [-y] [--dry-run] <images.lock>...
  $(basename "$0") remove --nas <SSH 目標> [-y] [--dry-run] <images.lock>...

remove   移除 NAS 上 Image ID 和 lock 相同的 tag
lock     依 digest 拉下映像檔，印出 lock 檔的一行:<name:tag> <digest> <image id>
--nas    把 lock 檔列的映像檔搬到 NAS:依 digest 拉下、確認 Image ID、docker save | ssh docker load、
         再確認 NAS 上的 Image ID。NAS 上 ID 已正確的跳過，重複執行是安全的。

  --platform <平台>  預設 linux/amd64
  -y                 不詢問，直接執行
  --dry-run          只列出要做的事，不拉也不改 NAS

結束碼:0 成功,1 失敗,2 參數或 lock 檔錯誤,3 SSH 連不到 NAS
EOF
}

case "${1:-}" in lock|remove) MODE="$1"; shift ;; esac
while [ $# -gt 0 ]; do
    case "$1" in
        --nas) NAS="${2:-}"; shift; [ $# -eq 0 ] || shift ;;
        --platform) PLATFORM="${2:-}"; shift; [ $# -eq 0 ] || shift ;;
        -y|--yes) YES=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "不認得的參數:$1" >&2; usage >&2; exit 2 ;;
        *) ARGS+=("$1"); shift ;;
    esac
done
[ -n "$PLATFORM" ] && [ "${#ARGS[@]}" -gt 0 ] || { usage >&2; exit 2; }

. "$(dirname "$0")/images-common.sh"
if [ "$MODE" = lock ] && { [ -n "$NAS" ] || [ "$YES" -eq 1 ] || [ "$DRY_RUN" -eq 1 ]; }; then
    echo "lock 不接受 --nas、-y、--dry-run" >&2
    exit 2
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fetch() {
    docker pull --platform "$PLATFORM" "$1@$2" >/dev/null &&
        docker tag "$1@$2" "$1" &&
        docker save "$1" > "$TMP/image.tar" &&
        tar_image_id "$TMP/image.tar"
}

if [ "$MODE" = lock ]; then
    for a in "${ARGS[@]}"; do
        ref="${a%@*}"
        digest="${a##*@}"
        if [[ "$a" != *@* ]] || ! is_ref "$ref" || ! is_sha256 "$digest"; then
            echo "格式應為 name:tag@sha256:<digest>:$a" >&2
            exit 2
        fi
        id="$(fetch "$ref" "$digest")" || { echo "拉不到 $a" >&2; exit 1; }
        rm -f "$TMP/image.tar"
        echo "$ref $digest $id"
    done
    exit 0
fi

check_nas_arg || { usage >&2; exit 2; }
check_docker_arg || exit 2
for f in "${ARGS[@]}"; do read_lock "$f" || exit 2; done
check_ssh || exit 3
find_remote_docker || exit 1

remove_id() {
    local out rc
    out="$(remote "$(printf '%q image inspect -f %q %q' "$DOCKER" '{{.Id}}' "$1") 2>&1")" && rc=0 || rc=$?
    if [ "$rc" -eq 0 ] && is_sha256 "$out"; then
        echo "$out"
    elif [ "$rc" -eq 1 ] && [[ "$out" == *"No such image: $1" || "$out" == *"No such object: $1" ]]; then
        return 0
    else
        echo "查詢 NAS 上 $1 的 Image ID 失敗($rc):$out" >&2
        return 1
    fi
}

matches_lock() {
    local ref="${LOCK_REFS[$1]}" id
    id="$(remove_id "$ref")" || exit 1
    if [ -z "$id" ]; then
        echo "NAS 上沒有 $ref，跳過"
    elif [ "$id" != "${LOCK_IDS[$1]}" ]; then
        echo "$ref 的 Image ID 和 lock 不同，跳過"
    else
        return 0
    fi
    return 1
}

TODO=()
for i in "${!LOCK_REFS[@]}"; do
    if [ "$MODE" = remove ]; then
        matches_lock "$i" || continue
        TODO+=("$i")
        echo "要從 NAS 移除:${LOCK_REFS[$i]}"
    elif [ "$(remote_id "${LOCK_REFS[$i]}")" = "${LOCK_IDS[$i]}" ]; then
        echo "已在 NAS:${LOCK_REFS[$i]}"
    else
        TODO+=("$i")
        echo "要搬到 NAS:${LOCK_REFS[$i]}($PLATFORM)"
    fi
done
if [ "${#TODO[@]}" -eq 0 ]; then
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

if [ "$MODE" = remove ]; then
    failed=0
    for i in "${TODO[@]}"; do
        matches_lock "$i" || continue
        ref="${LOCK_REFS[$i]}"
        if ! containers="$(remote "'$DOCKER' ps -a -q --filter 'ancestor=${LOCK_IDS[$i]}'")"; then
            echo "查詢 NAS 上使用 $ref 的容器失敗" >&2
            exit 1
        fi
        if [ -n "$containers" ]; then
            echo "保留 $ref，仍有容器使用該映像檔：$containers" >&2
            failed=1
            continue
        fi
        if ! remote "'$DOCKER' rmi '$ref'"; then
            echo "NAS 上的 $ref 移除失敗" >&2
            failed=1
        fi
    done
    exit "$failed"
fi

for i in "${TODO[@]}"; do
    ref="${LOCK_REFS[$i]}"
    digest="${LOCK_DIGESTS[$i]}"
    want="${LOCK_IDS[$i]}"
    got="$(fetch "$ref" "$digest")" || { echo "拉不到 $ref@$digest" >&2; exit 1; }
    if [ "$got" != "$want" ]; then
        echo "$ref 拉下來的 Image ID 是 $got,和 lock 的 $want 不同，不搬" >&2
        exit 1
    fi
    remote_load < "$TMP/image.tar" >/dev/null || { echo "$ref 在 NAS 上 docker load 失敗" >&2; exit 1; }
    rm -f "$TMP/image.tar"
    got="$(remote_id "$ref")"
    if [ "$got" != "$want" ]; then
        echo "NAS 上 $ref 的 Image ID 是 ${got:-(沒有)},和 lock 的 $want 不同" >&2
        exit 1
    fi
    echo "已搬到 NAS:$ref"
done
