#!/usr/bin/env bash

NAS_TOOLS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$NAS_TOOLS/images-common.sh"

nas_error() { echo "錯誤：$1" >&2; exit "${2:-1}"; }

nas_lock() {
    local rc=0
    set +u
    read_lock "$1" || rc=$?
    set -u
    [ "$rc" = 0 ] && [ -n "${LOCK_REFS[0]:-}" ] || nas_error "映像檔清單錯誤或空白" 2
}

nas_check() {
    local title="$1"
    shift
    if "$@"; then
        echo "ok  $title"
    else
        echo "NG  $title"
        FAILED=1
    fi
}

nas_checks_ok() { [ "$FAILED" = 0 ]; }

nas_docker() {
    local p
    p="$(getcfg container-station Install_Path -f /etc/config/qpkg.conf 2>/dev/null || true)"
    if [ -n "$p" ] && [ -x "$p/bin/docker" ]; then
        DOCKER="$p/bin/docker"
    else
        DOCKER="$(command -v docker)" || nas_error "找不到 Container Station 的 docker"
    fi
    if [ "${NAS_PREFLIGHT:-0}" = 1 ]; then printf '%s\n' "$DOCKER" >&3; fi
}

nas_share() {
    local base dev
    if [ -d "/share/$1/" ] && base="$(stat -c %d /share)" &&
        dev="$(stat -c %d "/share/$1/")" && [ "$base" != "$dev" ]; then
        return 0
    fi
    echo "請先在 NAS 網頁建立共用資料夾 $1，確認已掛載到獨立的檔案系統" >&2
    return 1
}

nas_inspect() { "$DOCKER" container inspect -f "$2" "$1" 2>/dev/null; }

nas_owner() {
    local name files id
    for name in "$@"; do
        id="$("$DOCKER" ps -aq --filter "name=^/${name}$")" || return 1
        [ -n "$id" ] || continue
        files="$(nas_inspect "$id" '{{index .Config.Labels "com.docker.compose.project.config_files"}}')" || return 1
        if [ "${files%%,*}" != "$DIR/compose.yaml" ]; then
            echo "$name 由 Container Station 網頁或其他專案管理，請先在原處處理" >&2
            case "$ACTION" in plan|check) ;; *) return 1 ;; esac
        fi
    done
}

nas_images() {
    local i ref want got src
    for i in "${!LOCK_REFS[@]}"; do
        ref="${LOCK_REFS[$i]}"
        want="${LOCK_IDS[$i]}"
        got="$("$DOCKER" image inspect -f '{{.Id}}' "$ref" 2>/dev/null || true)"
        if [ "$got" = "$want" ]; then
            echo "保留映像檔 $ref"
        elif [ "$ACTION" = plan ] || [ "${NAS_PREFLIGHT:-0}" = 1 ]; then
            echo "需要準備映像檔 $ref"
        else
            src="${ref%:*}@${LOCK_DIGESTS[$i]}"
            "$DOCKER" pull "$src" >/dev/null &&
                [ "$("$DOCKER" image inspect -f '{{.Id}}' "$src")" = "$want" ] &&
                "$DOCKER" tag "$src" "$ref" &&
                [ "$("$DOCKER" image inspect -f '{{.Id}}' "$ref")" = "$want" ] ||
                nas_error "$ref 拉取失敗或 Image ID 不符"
        fi
    done
}

nas_safe_file() {
    if [ -L "$1" ] || { [ -e "$1" ] && [ ! -f "$1" ]; }; then
        nas_error "$1 是符號連結或不是一般檔案"
    fi
}

nas_mode() {
    local acl
    [ ! -L "$1" ] && [ "$(stat -c %a "$1" 2>/dev/null)" = "$2" ] || return 1
    if command -v getfacl >/dev/null 2>&1; then
        acl="$(getfacl -sp "$1" 2>/dev/null)" || return 1
        [ -z "$acl" ] || return 1
    fi
}

nas_chmod() {
    if command -v setfacl >/dev/null 2>&1; then setfacl -b "$1" || return 1; fi
    chmod "$2" "$1" || return 1
    if [ -d "$1" ]; then chmod ug-s,-t "$1" || return 1; fi
}

nas_atomic() {
    local tmp
    nas_safe_file "$2"
    tmp="$(mktemp "$2.new.XXXXXX")" || return 1
    cat "$1" > "$tmp" && nas_chmod "$tmp" "$3" && mv -f "$tmp" "$2" && return 0
    rm -f "$tmp"
    return 1
}

nas_plan_dir() {
    DIR_MODE="$1"
    CHANGED=0
    PENDING="$DIR/.deploy-pending"
    [ ! -L "$DIR" ] || nas_error "$DIR 是符號連結"
    if [ -e "$DIR" ]; then
        [ -d "$DIR" ] && [ -x "$DIR" ] || nas_error "無法進入 $DIR"
        if [ ! -O "$DIR" ] || [ ! -w "$DIR" ]; then
            echo "$DIR 必須是部署帳號擁有且可寫入的資料夾" >&2
            [ "$ACTION" = plan ] || exit 1
        fi
        nas_safe_file "$PENDING"
        if [ -f "$PENDING" ]; then
            echo "上次部署未完成，需要重建"
            CHANGED=1
        fi
        if ! nas_mode "$DIR" "$DIR_MODE"; then echo "修正 $DIR 權限"; CHANGED=1; fi
    else
        [ -w "${DIR%/*}" ] || nas_error "無法建立 $DIR"
        echo "建立 $DIR"
        CHANGED=1
    fi
    mkdir "$WORK/new" "$WORK/old"
    : > "$WORK/changes"
}

nas_plan_file() {
    local kind="$1" src="$2" name="$3" mode="$4" dst="$DIR/$3" backup=0
    nas_safe_file "$dst"
    if [ ! -f "$dst" ]; then
        echo "建立 $name"
    elif ! cmp -s "$src" "$dst"; then
        if [ "$kind" = site ] && [ "$REPLACE" = 0 ]; then
            echo "$name 內容不同，保留 NAS 上的檔案"
            src="$dst"
        elif [ "$kind" = site ]; then
            echo "備份並替換 $name"
            backup=1
        else
            echo "更新 $name"
        fi
    else
        echo "保留 $name"
    fi
    cat "$src" > "$WORK/new/$name" || nas_error "無法讀取 $name"
    if ! cmp -s "$WORK/new/$name" "$dst" || ! nas_mode "$dst" "$mode" || [ ! -O "$dst" ]; then
        if [ -f "$dst" ]; then
            cat "$dst" > "$WORK/old/$name"
            stat -c %a "$dst" > "$WORK/old/$name.mode"
            if cmp -s "$src" "$dst"; then echo "修正 $name 權限"; fi
        fi
        printf '%s %s %s\n' "$name" "$mode" "$backup" >> "$WORK/changes"
        CHANGED=1
    fi
}

nas_install() {
    local name mode backup bak
    [ "$CHANGED" = 1 ] || return 0
    [ -d "$DIR" ] || mkdir "$DIR" || return 1
    nas_chmod "$DIR" "$DIR_MODE" || return 1
    nas_atomic /dev/null "$PENDING" 600 || return 1
    while read -r name mode backup; do
        if [ "$backup" = 1 ]; then
            bak="$(mktemp "$DIR/$name.bak-$(date +%Y%m%d-%H%M%S)-XXXXXX")" || return 1
            nas_chmod "$bak" 600 && cat "$WORK/old/$name" > "$bak" || return 1
            echo "已備份到 $bak"
        fi
        nas_atomic "$WORK/new/$name" "$DIR/$name" "$mode" || return 1
    done < "$WORK/changes"
}

nas_restore() {
    local name mode backup
    while read -r name mode backup; do
        if [ -f "$WORK/old/$name" ]; then
            nas_atomic "$WORK/old/$name" "$DIR/$name" "$(cat "$WORK/old/$name.mode")" || return 1
        else
            rm -f "$DIR/$name" || return 1
        fi
    done < "$WORK/changes"
}

nas_compose() {
    if [ -n "${OVERRIDE:-}" ]; then set -- -f "$OVERRIDE" "$@"; fi
    "$DOCKER" compose -p "$PROJECT" -f "$DIR/compose.yaml" "$@"
}

nas_up() {
    if [ "$CHANGED" = 1 ]; then
        nas_compose up -d --force-recreate
    else
        nas_compose up -d
    fi
}

nas_logs() {
    "$DOCKER" logs --tail 20 "$1" 2>&1 | awk '{print substr($0,1,300)}' >&2 || true
}

nas_stable() {
    local last="" state i
    for ((i=0; i<8; i++)); do
        state="$(nas_inspect "$1" '{{.State.Status}} {{.RestartCount}}')" || return 1
        if [[ "$state" == running* ]] && [ "$state" = "$last" ]; then return 0; fi
        case "$state" in exited*|dead*) break ;; esac
        last="$state"
        sleep 1
    done
    echo "$1 沒有穩定執行" >&2
    return 1
}

nas_send() {
    local bundle="$1" script="$2" phase="$3" rc=0
    shift 3
    tar -C "$bundle" -cf - . | "${SSH_CMD[@]}" "$NAS" "
        set -e
        umask 077
        d=\$(mktemp -d)
        trap 'rm -rf \"\$d\"' EXIT
        trap 'exit 1' HUP INT TERM
        cd \"\$d\"
        tar -xf -
        if [ $phase = 1 ]; then
            NAS_PREFLIGHT=1 bash $script $* 3>&1 >&2
        else
            NAS_PREFLIGHT=0 bash $script $*
        fi
    " || rc=$?
    case "$rc" in 0|2) return "$rc" ;; *) return 1 ;; esac
}

nas_remote() {
    local bundle="$1" script="$2" lock="$3" arg remote_docker
    shift 3
    check_nas_arg && [[ "$NAS" != *[!A-Za-z0-9_@.:-]* ]] || nas_error "SSH 目標格式錯誤" 2
    for arg in "$script" "$@"; do
        [[ "$arg" =~ ^[A-Za-z0-9_./-]+$ ]] || nas_error "遠端參數格式錯誤" 2
    done
    read -r -a SSH_CMD <<<"${SSH:-ssh}"
    if [ "${#SSH_CMD[@]}" -gt 1 ]; then
        SSH_CMD=("${SSH_CMD[0]}" -o BatchMode=yes "${SSH_CMD[@]:1}")
    else
        SSH_CMD=("${SSH_CMD[0]}" -o BatchMode=yes)
    fi
    mkdir -p "$bundle/tools"
    cp "$NAS_TOOLS"/{nas-deploy,images-common}.sh "$bundle/tools/"
    if [ "$ACTION" = here ]; then
        remote_docker="$(nas_send "$bundle" "$script" 1 "$@")" || return $?
        SSH="${SSH_CMD[*]}" DOCKER="$remote_docker" bash "$NAS_TOOLS/stage-image.sh" --nas "$NAS" -y "$lock" || return 1
    fi
    nas_send "$bundle" "$script" 0 "$@"
}
