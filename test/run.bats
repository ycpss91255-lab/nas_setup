#!/usr/bin/env bats

setup() {
    TMP="$(mktemp -d)"
    mkdir "$TMP/bin"
    cat > "$TMP/bin/docker" <<'EOF'
#!/bin/bash
[ "$1" = run ] || exit 0
while [[ "$1" != nas-setup-test:* ]]; do shift; done
shift
exec "$@"
EOF
    chmod +x "$TMP/bin/docker"
    printf '@test "會通過" {\n    true\n}\n' > "$TMP/pass.bats"
    printf '@test "會失敗" {\n    false\n}\n' > "$TMP/fail.bats"
    printf 'helper() { true; }\n' > "$TMP/none.bats"
}

teardown() { rm -rf "$TMP"; }

run_sh() { PATH="$TMP/bin:$PATH" run /repo/test/run.sh "$@"; }

@test "run.sh:測試通過時成功" {
    run_sh "$TMP/pass.bats"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"會通過"* ]]
}

@test "run.sh:測試失敗時失敗" {
    run_sh "$TMP/fail.bats"
    echo "$output"
    [ "$status" -ne 0 ]
}

@test "run.sh:檔案不存在時失敗" {
    run_sh "$TMP/missing.bats"
    echo "$output"
    [ "$status" -ne 0 ]
}

@test "run.sh:參數是空字串時失敗" {
    run_sh ""
    echo "$output"
    [ "$status" -ne 0 ]
}

@test "run.sh:空字串和正常檔案一起給時也失敗" {
    run_sh "$TMP/pass.bats" ""
    echo "$output"
    [ "$status" -ne 0 ]
}

@test "run.sh:檔案裡沒有測試時失敗" {
    run_sh "$TMP/none.bats"
    echo "$output"
    [ "$status" -ne 0 ]
}

@test "harness.bats:找不到任何腳本時失敗" {
    mkdir "$TMP/empty"
    sed "s#/repo#$TMP/empty#g" /repo/test/harness.bats > "$TMP/harness.bats"
    run bats -f "語法正確" "$TMP/harness.bats"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"語法正確"* ]]
}
