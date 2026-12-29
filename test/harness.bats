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

@test "test/run.sh 不收有自己測試映像的 onboard、jump、gateway" {
    local d
    d="$(mktemp -d)"
    mkdir -p "$d/bin"
    printf '#!/bin/bash\nprintf "%%s\\n" "$@" >> "%s/args"\n' "$d" > "$d/bin/docker"
    chmod +x "$d/bin/docker"
    PATH="$d/bin:$PATH" bash /repo/test/run.sh
    grep -q '^\./test/harness\.bats$' "$d/args"
    run grep -E '^\./(onboard|jump|gateway)/' "$d/args"
    [ "$status" -eq 1 ]
}
