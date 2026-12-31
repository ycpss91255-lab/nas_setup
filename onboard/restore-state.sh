#!/usr/bin/env bash

state_keep() {
    local path="$1" dest="$STATE_DIR/files$1" absent="$STATE_DIR/absent" tmp target
    [[ "$path" == /* && "$path" != *$'\n'* ]] || {
        printf '錯誤:記錄路徑須為絕對路徑且不可含換行字元: %q\n' "$path" >&2
        return 1
    }
    if [ -e "$dest" ] || [ -L "$dest" ]; then return 0; fi
    if [ -f "$absent" ] && grep -Fxq -- "$path" "$absent"; then return 0; fi
    install -d -m0700 "$STATE_DIR" || return 1
    if [ -L "$path" ]; then
        target="$(readlink -f "$path")" || return 1
        state_keep "$target" || return 1
    elif [ ! -e "$path" ]; then
        while [ -n "$path" ] && [ ! -e "$path" ] && [ ! -L "$path" ]; do
            if [ ! -f "$absent" ] || ! grep -Fxq -- "$path" "$absent"; then
                printf '%s\n' "$path" >> "$absent" || return 1
            fi
            path="${path%/*}"
        done
        return 0
    fi
    [ -f "$path" ] || [ -L "$path" ] || {
        printf '錯誤:只能記錄一般檔案或符號連結: %q\n' "$path" >&2
        return 1
    }
    mkdir -p "${dest%/*}" || return 1
    tmp="$(mktemp -d "$STATE_DIR/tmp.XXXXXX")" || return 1
    if ! cp -a "$path" "$tmp/file" || ! mv -T "$tmp/file" "$dest"; then
        rm -rf "$tmp"
        return 1
    fi
    rmdir "$tmp"
}

state_put() {
    local dest="$STATE_DIR/values/$1" tmp
    [ ! -f "$dest" ] || return 0
    install -d -m0700 "$STATE_DIR" || return 1
    mkdir -p "$STATE_DIR/values" || return 1
    tmp="$(mktemp "$STATE_DIR/tmp.XXXXXX")" || return 1
    printf '%s\n' "$2" > "$tmp" && mv -T "$tmp" "$dest"
}

state_get() {
    cat "$STATE_DIR/values/$1"
}

state_has() {
    local dir
    [ ! -s "$STATE_DIR/absent" ] || return 0
    for dir in "$STATE_DIR/files" "$STATE_DIR/values"; do
        if [ -d "$dir" ] && [ -n "$(find "$dir" ! -type d -print -quit)" ]; then return 0; fi
    done
    return 1
}

state_restore_files() (
    local file path
    list="$(mktemp "$STATE_DIR/tmp.XXXXXX")" || return 1
    trap 'rm -f "$list"' EXIT
    if [ -d "$STATE_DIR/files" ]; then
        find "$STATE_DIR/files" ! -type d -print0 > "$list" || return 1
        while IFS= read -r -d '' file; do
            path="${file#"$STATE_DIR/files"}"
            mkdir -p "$(dirname "$path")" || return 1
            if [ -L "$file" ] || [ -L "$path" ]; then
                rm -f "$path" || return 1
            fi
            cp -aT "$file" "$path" || return 1
        done < "$list"
    fi
    if [ -f "$STATE_DIR/absent" ]; then
        LC_ALL=C sort -r "$STATE_DIR/absent" > "$list" || return 1
        while IFS= read -r path; do
            if [ -d "$path" ] && [ ! -L "$path" ]; then
                rmdir --ignore-fail-on-non-empty "$path" || return 1
            else
                rm -f "$path" || return 1
            fi
        done < "$list"
    fi
)

state_clear() {
    rm -rf -- "${STATE_DIR:?}"
}
