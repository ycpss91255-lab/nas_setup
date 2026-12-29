#!/usr/bin/env bats

@test "每支 shell 腳本語法正確" {
    while IFS= read -r f; do
        bash -n "$f" || { echo "$f"; return 1; }
    done < <(find /repo -name '*.sh' -not -path '*/.git/*')
}

@test "測試環境不能改到 repo" {
    run touch /repo/should-not-exist
    [ "$status" -ne 0 ]
}

@test "test/run.sh 不收有自己測試映像的 onboard、jump" {
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    printf '#!/bin/bash\nprintf "%%s\\n" "$@" >> "%s/args"\n' "$BATS_TEST_TMPDIR" > "$BATS_TEST_TMPDIR/bin/docker"
    chmod +x "$BATS_TEST_TMPDIR/bin/docker"
    PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash /repo/test/run.sh
    grep -q '^\./test/harness\.bats$' "$BATS_TEST_TMPDIR/args"
    run grep -E '^\./(onboard|jump)/' "$BATS_TEST_TMPDIR/args"
    [ "$status" -eq 1 ]
}
