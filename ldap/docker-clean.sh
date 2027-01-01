#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
用法:docker-clean [install|remove|status]

  (不帶參數)  清理你在這台的 rootless docker:建置快取,以及沒有名稱、沒有容器使用的映像。
              會先列出再詢問。不用 sudo
  install     安裝這個指令。用 sudo 執行裝在系統(全部使用者可用),不用 sudo 裝在自己的目錄(只有自己可用)
  remove      移除這個指令。用 sudo 移除系統那份,不用 sudo 移除自己那份
  status      列出系統和自己目錄裡的版本,以及會用到哪一份
TXT
    exit "${1:-1}"
}

die()  { echo "錯誤:$*" >&2; exit 1; }
warn() { echo "警告:$*" >&2; }

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
REAL_DOCKER=/usr/bin/docker
SYS=/usr/local/bin/docker-clean
OWN="${HOME:-}/.local/bin/docker-clean"
if [ "$(id -u)" -eq 0 ]; then DST="$SYS"; else DST="$OWN"; fi

present() { [ -e "$1" ] || [ -L "$1" ]; }
ours() { [ -f "$1" ] && [ ! -L "$1" ] && grep -qxF '用法:docker-clean [install|remove|status]' "$1"; }
version() { sha256sum "$1" | cut -c1-8; }

install_main() {
    ! present "$DST" || ours "$DST" || die "$DST 已經存在而且不是這支腳本裝的,沒有安裝"
    if [ ! "$SELF" -ef "$DST" ]; then
        install -D -m0755 "$SELF" "$DST" || die "無法安裝 $DST"
    elif [ "$(stat -c '%u %a' "$DST")" != "$(id -u) 755" ]; then
        die "$DST 的擁有者或權限不對,請用 repo 裡的 docker-clean.sh install 重新安裝"
    fi
    echo "已安裝 $DST,版本 $(version "$DST")"
    case ":$PATH:" in *":${DST%/*}:"*) ;; *) echo "目前的 shell 還找不到這個指令:重新登入後再試,或直接執行 $DST" ;; esac
}

remove_main() {
    present "$DST" || { echo "沒有安裝 $DST"; exit 0; }
    ours "$DST" || die "$DST 不是這支腳本裝的,沒有移除"
    rm -f "$DST" || die "無法移除 $DST"
    echo "已移除 $DST"
}

show() {
    if ours "$2"; then echo "$1:$2,版本 $(version "$2")"
    elif present "$2"; then echo "$1:$2 是別的檔案"
    else echo "$1:沒有安裝"; fi
}

status_main() {
    local used
    show 系統 "$SYS"
    show 個人 "$OWN"
    if ours "$SYS" && ours "$OWN"; then
        if cmp -s "$SYS" "$OWN"; then echo "兩份相同"; else echo "兩份的版本不同。要把個人那份換成系統那份,執行 $SYS install"; fi
    fi
    used="$(type -P docker-clean)" || used="目前的 shell 找不到 docker-clean"
    echo "輸入 docker-clean 會用到:$used"
}

clean_main() {
    local uid sock opts cache used images answer id names n=0 left=0
    uid="$(id -u)"; sock="/run/user/${uid}/docker.sock"
    [ "$uid" -ne 0 ] || die "不要用 sudo 或 root 執行,這個指令只清你自己的 docker"
    if [ ! -S "$sock" ] || [ -L "$sock" ] || [ "$(stat -c %u "$sock")" != "$uid" ]; then
        echo "你在這台沒有執行中的 rootless docker,沒有清理。用過但目前停著的話,先執行 docker info 再試。"
        exit 0
    fi
    unset DOCKER_CONTEXT
    export DOCKER_HOST="unix://${sock}" BUILDX_BUILDER=default
    opts="$("$REAL_DOCKER" info -f '{{json .SecurityOptions}}')" || die "你的 docker 沒有回應,沒有清理"
    [[ "$opts" == *name=rootless* ]] || die "連到的 docker 不是 rootless,沒有清理"
    cache="$("$REAL_DOCKER" system df --format '{{.Type}}\t{{.Size}}' | sed -n 's/^Build Cache\t//p')"
    used="$("$REAL_DOCKER" ps -aq --no-trunc | xargs -r "$REAL_DOCKER" inspect -f '{{.Image}}')" || die "讀不到你的容器清單,沒有清理,請再試一次"
    images="$("$REAL_DOCKER" image ls --no-trunc --filter dangling=true --format '{{.Repository}}\t{{.ID}}\t{{.Size}}\t{{.CreatedSince}}' |
        awk -F'\t' 'NR == FNR { skip[$1]; next } $1 == "<none>" && !($2 in skip) { print "  " $2 "  " $3 "  " $4 }' <(echo "$used") -)"
    echo "目前用量:"
    "$REAL_DOCKER" system df
    echo
    if [[ "${cache:-0B}" == 0B* ]] && [ -z "$images" ]; then echo "沒有可以清的項目。"; exit 0; fi
    echo "會刪除:"
    echo "- 全部的建置快取,共 ${cache:-0B}(和映像共用的部分不會空出空間;下次建置會比較慢)"
    echo "- 沒有名稱、沒有容器使用的映像:"
    echo "${images:-  沒有}"
    echo "不會動到:容器、volume、有名稱的映像。"
    read -r -p "要刪除嗎?輸入 y 確認:" answer || true
    case "$answer" in y|Y|yes) ;; *) echo "沒有刪除。"; exit 0 ;; esac
    "$REAL_DOCKER" builder prune -af | tail -n 1 || warn "建置快取沒有清完"
    while read -r id _; do
        [ -n "$id" ] || continue
        names="$("$REAL_DOCKER" image inspect -f '{{join .RepoTags " "}}' "$id" 2>/dev/null)" || continue
        [ -z "${names//[[:space:]]/}" ] || continue
        if "$REAL_DOCKER" image rm "$id" >/dev/null 2>&1; then n=$(( n + 1 )); else left=$(( left + 1 )); fi
    done <<< "$images"
    echo "刪除了 $n 個沒有名稱的映像。"
    [ "$left" -eq 0 ] || warn "有 $left 個沒有刪掉,可能剛被使用,請再執行一次"
    echo "清理後的用量:"
    "$REAL_DOCKER" system df
    exit 0
}

cmd="${1:-}"
[ $# -le 1 ] || usage
case "$cmd" in
    "") clean_main ;;
    install) install_main ;;
    remove) remove_main ;;
    status) status_main ;;
    -h|--help) usage 0 ;;
    *) usage ;;
esac
