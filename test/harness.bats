#!/usr/bin/env bats

@test "每支 shell 腳本語法正確" {
    n=0
    while IFS= read -r f; do
        bash -n "$f" || { echo "$f"; return 1; }
        n=$((n + 1))
    done < <(find /repo -name '*.sh' -not -path '*/.git/*')
    [ "$n" -gt 0 ] || { echo "沒有找到任何腳本"; return 1; }
}

@test "測試環境不能改到 repo" {
    run touch /repo/should-not-exist
    [ "$status" -ne 0 ]
}
