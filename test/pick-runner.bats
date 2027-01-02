#!/usr/bin/env bats

setup() {
    TMP="$(mktemp -d)"
    mkdir "$TMP/bin"
    cat > "$TMP/bin/gh" <<'SH'
#!/bin/bash
echo "$*" >> "$TMP/calls"
n="$(wc -l < "$TMP/calls")"
line="$(sed -n "${n}p" "$TMP/states")"
[ -n "$line" ] || line="$(tail -1 "$TMP/states")"
[ "$line" != error ] || exit 1
echo "$line"
SH
    printf '#!/bin/bash\n' > "$TMP/bin/sleep"
    chmod +x "$TMP/bin/gh" "$TMP/bin/sleep"
    export TMP
}

teardown() { rm -rf "$TMP"; }

pick() {
    printf '%s\n' "$@" > "$TMP/states"
    : > "$TMP/calls"
    run env PATH="$TMP/bin:$PATH" GITHUB_REPOSITORY=o/r GITHUB_RUN_ID=1 GITHUB_RUN_ATTEMPT=1 PROBE_TRIES=5 \
        bash -c 'bash /repo/test/pick-runner.sh 2>/dev/null'
    echo "$output"
}

@test "試跑成功時用自己的主機" {
    pick queued/ in_progress/ completed/success
    [ "$status" -eq 0 ]
    [ "$output" = cluster ]
    [ "$(wc -l < "$TMP/calls")" -eq 3 ]
}

@test "試跑一直排隊或跑不完時改用 GitHub 主機" {
    local s
    for s in queued/ in_progress/; do
        pick "$s"
        [ "$status" -eq 0 ]
        [ "$output" = github ]
        [ "$(wc -l < "$TMP/calls")" -eq 5 ]
    done
}

@test "試跑失敗、取消、略過時立刻改用 GitHub 主機" {
    local s
    for s in failure cancelled skipped timed_out; do
        pick "completed/$s"
        [ "$status" -eq 0 ]
        [ "$output" = github ]
        [ "$(wc -l < "$TMP/calls")" -eq 1 ]
    done
}

@test "查詢偶爾失敗時繼續等，一直失敗時改用 GitHub 主機" {
    pick error completed/success
    [ "$output" = cluster ]
    pick error
    [ "$status" -eq 0 ]
    [ "$output" = github ]
}
