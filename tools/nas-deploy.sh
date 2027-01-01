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
        echo "ok  $title" || true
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
    local name files id ids strict=0
    if [ "${1:-}" = --strict ]; then strict=1; shift; fi
    ids="$("$DOCKER" ps -aq --filter "label=com.docker.compose.project=$PROJECT")" || return 1
    for name in "$@"; do
        ids="$ids $("$DOCKER" ps -aq --filter "name=^/${name}$")" || return 1
    done
    for id in $ids; do
        files="$(nas_inspect "$id" '{{index .Config.Labels "com.docker.compose.project.config_files"}}')" || return 1
        if [ "$strict" = 1 ]; then
            if [ "$files" = "$DIR/compose.yaml,$OVERRIDE" ] &&
                [ "$(nas_inspect "$id" '{{index .Config.Labels "com.docker.compose.project"}}')" = "$PROJECT" ]; then continue; fi
        elif [ "${files%%,*}" = "$DIR/compose.yaml" ]; then
            continue
        fi
        echo "$PROJECT 的容器 $id 由 Container Station 網頁或其他專案管理，請先在原處處理" >&2
        case "$ACTION:$strict" in plan:*|check:0) ;; *) return 1 ;; esac
    done
}

nas_acquire() {
    local lock="${DIR%/*}/.$PROJECT.deploy-lock" pid
    if ! mkdir "$lock" 2>/dev/null; then
        [ -d "$lock" ] && [ ! -L "$lock" ] && [ -O "$lock" ] &&
            [ ! -L "$lock/pid" ] && read -r pid < "$lock/pid" &&
            [[ "$pid" =~ ^[1-9][0-9]*$ ]] || nas_error "無法取得部署鎖 $lock"
        [ ! -d "/proc/$pid" ] || nas_error "$PROJECT 正在部署或移除（PID $pid）。確認沒有在執行時，刪除 $lock 再重跑"
        mkdir "$lock/take" 2>/dev/null || nas_error "其他程序正在接手 $lock"
        if [ "$(cat "$lock/pid")" != "$pid" ]; then
            rmdir "$lock/take"
            nas_error "部署鎖已由其他程序接手"
        fi
    fi
    DEPLOY_LOCK="$lock"
    printf '%s\n' "$$" > "$lock/pid"
    rmdir "$lock/take" 2>/dev/null || true
}

nas_release() {
    if [ -n "${DEPLOY_LOCK:-}" ]; then
        rm -f "$DEPLOY_LOCK/pid"
        rmdir "$DEPLOY_LOCK"
    fi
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
    [ ! -L "$1" ] && [ "$(stat -c %a "$1" 2>/dev/null)" = "${2%:*}" ] || return 1
    if [[ "$2" == *:* ]]; then [ "$(stat -c %g "$1")" = "${2#*:}" ] || return 1; fi
    if command -v getfacl >/dev/null 2>&1; then
        acl="$(getfacl -sp "$1" 2>/dev/null)" || return 1
        [ -z "$acl" ] || return 1
    fi
}

nas_chmod() {
    if command -v setfacl >/dev/null 2>&1; then setfacl -b "$1" || return 1; fi
    if [[ "$2" == *:* ]]; then chgrp "${2#*:}" "$1" || return 1; fi
    chmod "${2%:*}" "$1" || return 1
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
        if ! "${3:-nas_mode}" "$DIR" "$DIR_MODE"; then echo "修正 $DIR 權限"; CHANGED=1; fi
    else
        [ -w "${2:-${DIR%/*}}" ] || nas_error "無法建立 $DIR"
        echo "建立 $DIR"
        CHANGED=1
    fi
    mkdir -p "$WORK/new"
    : > "$WORK/files"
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
    if [[ "$name" == */* ]]; then mkdir -p "$WORK/new/${name%/*}"; fi
    cat "$src" > "$WORK/new/$name" || nas_error "無法讀取 $name"
    printf '%s %s\n' "$name" "$kind" >> "$WORK/files"
    if ! cmp -s "$WORK/new/$name" "$dst" || ! nas_mode "$dst" "$mode" || [ ! -O "$dst" ]; then
        if cmp -s "$src" "$dst"; then echo "修正 $name 權限"; fi
        printf '%s %s %s\n' "$name" "$mode" "$backup" >> "$WORK/changes"
        CHANGED=1
    fi
}

nas_backup() {
    local bak
    bak="$(mktemp "$DIR/$1.bak-$(date +%Y%m%d-%H%M%S)-XXXXXX")" || return 1
    nas_chmod "$bak" 600 && cat "$DIR/$1" > "$bak" || return 1
    echo "已備份到 $bak" || true
}

nas_snapshot_name() {
    if [ ! -f "$WORK/recovery" ]; then
        [[ "$1" =~ ^[a-zA-Z0-9_-][a-zA-Z0-9_.-]*$ ]]
        return
    fi
    [[ "$1" =~ ^([a-zA-Z0-9_-]+/)?[a-zA-Z0-9_-][a-zA-Z0-9_.-]*$ ]] &&
        grep -Fxq "$1 $2" "$WORK/files" && [ ! -L "$DIR/$1" ] && [ ! -L "$OLD/$1" ] || return 1
    if [[ "$1" == */* ]]; then
        [ ! -L "$DIR/${1%/*}" ] && [ ! -L "$OLD/${1%/*}" ] || return 1
    fi
}

nas_snapshot() {
    local name kind mode
    if [ -f "$PENDING" ]; then
        [ -O "$OLD" ] && nas_mode "$OLD" 700 && nas_mode "$OLD/service" 600 &&
            nas_mode "$OLD/files" 600 || return 1
        read -r WAS_RUNNING OLD_ID OLD_REF < "$OLD/service" || return 1
        [ "$WAS_RUNNING" = 0 ] || { [ "$WAS_RUNNING" = 1 ] && is_sha256 "$OLD_ID" && is_ref "$OLD_REF"; } || return 1
        while read -r name kind mode; do
            nas_snapshot_name "$name" "$kind" || return 1
            if [ "$kind" = site ] && [ -f "$DIR/$name" ] && ! cmp -s "$OLD/$name" "$DIR/$name"; then
                nas_backup "$name" || return 1
            fi
        done < "$OLD/files"
        return 0
    fi
    rm -rf "$OLD" || return 1
    mkdir "$OLD" && nas_chmod "$OLD" 700 || return 1
    if [ -f "$WORK/recovery" ]; then nas_atomic "$WORK/recovery" "$OLD/recovery" 600 || return 1; fi
    printf '%s %s %s\n' "$WAS_RUNNING" "$OLD_ID" "$OLD_REF" > "$OLD/service" || return 1
    while read -r name kind; do
        mode=missing
        if [ -f "$DIR/$name" ]; then
            mode="$(stat -c %a "$DIR/$name")" || return 1
            if [[ "$name" == */* ]]; then mkdir -p "$OLD/${name%/*}" || return 1; fi
            if [ -f "$WORK/recovery" ] && [ "$(stat -c %g "$DIR/$name")" = 0 ]; then mode="$mode:0"; fi
            nas_atomic "$DIR/$name" "$OLD/$name" 600 || return 1
        fi
        printf '%s %s %s\n' "$name" "$kind" "$mode" >> "$OLD/files" || return 1
    done < "$WORK/files"
    nas_chmod "$OLD/service" 600 && nas_chmod "$OLD/files" 600 &&
        nas_atomic /dev/null "$PENDING" 600
}

nas_finish() {
    rm -f "$PENDING" && rm -rf "$OLD"
}

nas_install() {
    local name mode backup
    [ -d "$DIR" ] || mkdir "$DIR" || return 1
    if [ "${1:-}" != prepared ]; then nas_chmod "$DIR" "$DIR_MODE" || return 1; fi
    nas_snapshot || return 1
    TRANSACTION=1
    while read -r name mode backup; do
        if [ "$backup" = 1 ]; then
            nas_backup "$name" || return 1
        fi
        nas_atomic "$WORK/new/$name" "$DIR/$name" "$mode" || return 1
    done < "$WORK/changes"
}

nas_restore() {
    local name kind mode
    while read -r name kind mode; do
        nas_snapshot_name "$name" "$kind" || return 1
        if [ "$mode" = missing ]; then
            [ "$kind" = program ] || rm -f "$DIR/$name" || return 1
        else
            [[ "$mode" =~ ^[0-7]{1,4}$ ]] || { [ -f "$WORK/recovery" ] && [[ "$mode" =~ ^[0-7]{1,4}:0$ ]]; } || return 1
            mode="${1:-$mode}"
            if nas_mode "$DIR/$name" "$mode" && cmp -s "$OLD/$name" "$DIR/$name"; then continue; fi
            nas_atomic "$OLD/$name" "$DIR/$name" "$mode" || return 1
        fi
    done < "$OLD/files"
}

nas_instance_compose() {
    awk -v suffix="-$2" -v base="$3" -v cpus="${4:-0.5}" -v memory="${5:-128m}" '
        /^[^ ]/ {services=($1=="services:")}
        services && /^  [^ ]/ {
            print
            print "    cpus: " cpus
            print "    mem_limit: " memory
            next
        }
        services && /^    (cpus|mem_limit):/ {next}
        services && /^    container_name:/ {$0=$0 suffix}
        {gsub(base,base suffix); print}
    ' "$1"
}

nas_compose() {
    local rc=0 file="$DIR/compose.yaml"
    [ -f "$file" ] || file="${COMPOSE_SOURCE:-$MODULE/compose.yaml}"
    if [ -n "${OVERRIDE:-}" ]; then set -- -f "$OVERRIDE" "$@"; fi
    "$DOCKER" compose -p "$PROJECT" -f "$file" "$@" > "$WORK/compose.log" 2>&1 || rc=$?
    awk '{print substr($0,1,300)}' "$WORK/compose.log" >&2 || true
    return "$rc"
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
        trap '' PIPE
        trap 'trap \"\" HUP INT TERM PIPE; rm -rf \"\$d\"' EXIT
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
    local bundle="$1" script="$2" lock="$3" arg remote_docker prepare=""
    shift 3
    if [ "${1:-}" = --prepare ]; then prepare="$2"; shift 2; fi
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
        if [ -n "$prepare" ]; then "$prepare" "$bundle"; fi
        SSH="${SSH_CMD[*]}" DOCKER="$remote_docker" bash "$NAS_TOOLS/stage-image.sh" --nas "$NAS" -y "$lock" || return 1
    fi
    nas_send "$bundle" "$script" 0 "$@"
}
