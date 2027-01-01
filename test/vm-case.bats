#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"
    mkdir -p "$T/repo/test/vm/cases"
    export VM_REPO="$T/repo" VM_STATE="$T/state"
}

teardown() { rm -rf "$T"; }

run_case() {
    printf '%s\n' "$1" > "$T/repo/test/vm/cases/x.sh"
    run bash /repo/test/vm/case.sh x before
}

@test "虛擬機案例:檢查全部通過時成功" {
    run_case 'before() { check 名稱 1 1; }'
    [ "$status" -eq 0 ]
}

@test "虛擬機案例:檢查不符時失敗" {
    run_case 'before() { check 名稱 1 2; check 名稱 1 1; }'
    [ "$status" -ne 0 ]
}

@test "虛擬機案例:檔案不存在、語法錯誤或缺少階段時失敗" {
    run bash /repo/test/vm/case.sh none before
    [ "$status" -ne 0 ]
    run_case 'before() { check 名稱 1 1;'
    [ "$status" -ne 0 ]
    run_case 'after() { check 名稱 1 1; }'
    [ "$status" -ne 0 ]
}

@test "虛擬機案例:中途離開或沒有跑任何檢查時失敗" {
    run_case 'before() { check 名稱 1 1; exit 0; }'
    [ "$status" -ne 0 ]
    run_case 'before() { check 名稱 1 1; return 3; }'
    [ "$status" -ne 0 ]
    run_case 'before() { :; }'
    [ "$status" -ne 0 ]
}
