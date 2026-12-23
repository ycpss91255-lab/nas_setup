#!/usr/bin/env bash
set -euo pipefail

NAS=""
read -r -a SSH_CMD <<<"${SSH:-ssh}"
LOCKS=()

usage() {
    cat <<EOF
用法:[SSH="ssh <選項>"] [DOCKER=<NAS 上 docker 的路徑>] $(basename "$0") --nas <SSH 目標> <images.lock>...

檢查 lock 檔列的映像檔都已在 NAS 上，且 Image ID 和 lock 相同。只讀，不改 NAS。
有缺少或不符時回傳 1,用 stage-image.sh 搬過去。參數或 lock 檔錯誤回傳 2,SSH 連不到 NAS 回傳 3。
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --nas) NAS="${2:-}"; shift; [ $# -eq 0 ] || shift ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "不認得的參數:$1" >&2; usage >&2; exit 2 ;;
        *) LOCKS+=("$1"); shift ;;
    esac
done
. "$(dirname "$0")/images-common.sh"
check_nas_arg && [ "${#LOCKS[@]}" -gt 0 ] || { usage >&2; exit 2; }
check_docker_arg || exit 2
for f in "${LOCKS[@]}"; do read_lock "$f" || exit 2; done
check_ssh || exit 3
find_remote_docker || exit 1

BAD=0
for i in "${!LOCK_REFS[@]}"; do
    ref="${LOCK_REFS[$i]}"
    want="${LOCK_IDS[$i]}"
    got="$(remote_id "$ref")"
    if [ "$got" = "$want" ]; then
        echo "正確:$ref"
    elif [ -z "$got" ]; then
        echo "缺少:$ref" >&2
        BAD=1
    else
        echo "不符:$ref(NAS:$got,lock:$want)" >&2
        BAD=1
    fi
done
if [ "$BAD" -ne 0 ]; then
    echo "先用 tools/stage-image.sh --nas $NAS ${LOCKS[*]} 把映像檔搬到 NAS" >&2
    exit 1
fi
