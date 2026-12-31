#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    STATE_DIR="$BATS_TEST_TMPDIR/state"
    root="$BATS_TEST_TMPDIR/data"
    mkdir -p "$root"
    . "$BATS_TEST_DIRNAME/../restore-state.sh"
}

@test "restore-state:空目錄不算有記錄，同一個鍵只保留第一次的值" {
    mkdir -p "$STATE_DIR"
    ! state_has || false
    state_put pretty 'Old Name'
    state_put pretty 'New Name'
    state_has
    [ "$(state_get pretty)" = 'Old Name' ]
    state_clear
    [ ! -e "$STATE_DIR" ]
    ! state_has || false
}

@test "restore-state:原本不存在的檔案只記一次，還原時移除空目錄並保留管理者的檔案" {
    file="$root/new/nested/config"
    state_keep "$file"
    state_has
    [ "$(stat -c %a "$STATE_DIR")" = 700 ]
    mkdir -p "$root/new/nested"
    echo applied > "$file"
    echo admin > "$root/new/other"
    state_keep "$file"
    for path in "$file" "$root/new/nested" "$root/new"; do
        [ "$(grep -Fxc "$path" "$STATE_DIR/absent")" = 1 ]
    done
    state_restore_files
    [ ! -e "$root/new/nested" ]
    [ "$(cat "$root/new/other")" = admin ]
}

@test "restore-state:還原一般檔案時不寫穿後來建立的符號連結" {
    echo original > "$root/config"
    state_keep "$root/config"
    echo admin > "$root/other"
    ln -sfn other "$root/config"
    state_restore_files
    [ ! -L "$root/config" ]
    [ "$(cat "$root/config")" = original ]
    [ "$(cat "$root/other")" = admin ]
}

@test "restore-state:還原路徑被擋住時失敗，移除障礙後重建上層目錄並還原" {
    mkdir "$root/dir"
    echo original > "$root/dir/config"
    state_keep "$root/dir/config"
    rm -r "$root/dir"
    echo obstacle > "$root/dir"
    run state_restore_files
    [ "$status" -ne 0 ]
    state_has
    rm "$root/dir"
    state_restore_files
    [ "$(cat "$root/dir/config")" = original ]
}

@test "restore-state:複製中途失敗不留下不完整的檔案，重試能保存原檔" {
    echo original > "$root/config"
    run env STATE_DIR="$STATE_DIR" bash -c '. "$1"
        cp() { command cp "$@"; return 1; }
        state_keep "$2"' _ "$BATS_TEST_DIRNAME/../restore-state.sh" "$root/config"
    [ "$status" -ne 0 ]
    [ ! -e "$STATE_DIR/files$root/config" ]
    state_keep "$root/config"
    echo changed > "$root/config"
    state_restore_files
    [ "$(cat "$root/config")" = original ]
}
