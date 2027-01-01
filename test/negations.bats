#!/usr/bin/env bats

@test "測試中途的否定斷言必須明確處理失敗" {
    local files=()
    find /repo -path /repo/.git -prune -o -type f \( -name '*.bats' -o -name '*.bash' \) -print0 > "$BATS_TEST_TMPDIR/files"
    mapfile -d '' -t files < "$BATS_TEST_TMPDIR/files"
    [ "${#files[@]}" -gt 0 ]
    awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "${files[@]}"
}

@test "否定斷言掃描會抓出中途未處理失敗或吞掉失敗的命令" {
    local sample="$BATS_TEST_TMPDIR/bad.bats"
    printf '%s\n' '@test "中途" {' '    ! cmd' '    next_cmd' '}' \
        '@test "單行" { ! cmd; next_cmd; }' \
        '@test "清理" { ! cmd || cleanup; next_cmd; }' \
        '@test "成功" { ! cmd || return 0; next_cmd; }' \
        '@test "非行尾" { ! cmd || false || true; next_cmd; }' \
        '@test "heredoc" {' '    cat <<- "TAG"' '}' $'\tTAG' '    ! cmd' '    next_cmd' '}' \
        '@test "內層區塊" { a || { cleanup; return 1; }; ! cmd; next_cmd; }' \
        '@test "分支" { if a; then ! cmd; else ! cmd; fi; }' \
        '@test "迴圈" { while a; do ! cmd; done; }' \
        '@test "群組" { { ! cmd; }; next_cmd; }' \
        '@test "子殼層" { ( ! cmd; next_cmd ); next_cmd; }' \
        '@test "右側" { a && ! b; next_cmd; }' \
        '@test "here-string" {' '    cat <<< value' '    ! cmd' '    next_cmd' '}' \
        'helper() { ! cmd; next_cmd; }' > "$sample"
    run awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample"
    [ "$status" -eq 1 ]
    [ "${#lines[@]}" -eq 15 ]
    [[ "${lines[0]}" == "$sample:2:"* ]]
}

@test "否定斷言掃描允許末行、續行和明確回報失敗的分支" {
    local sample="$BATS_TEST_TMPDIR/good.bats"
    printf '%s\n' '@test "末行" {' '    ! cmd' '    }' \
        '@test "單行" { cmd; ! cmd; }' \
        '@test "中途" { ! cmd || false; next_cmd; }' \
        '@test "續行" {' '    ! cmd \' '        || return 1' \
        '    ! cmd || exit 2' '    next_cmd' '}' \
        '@test "heredoc" {' "    cat <<'TAG'" '}' '! ignored' 'next_cmd' 'TAG' '    ! cmd' '}' \
        '@test "內層區塊" { a || { cleanup; return 1; }; ! cmd; }' \
        '@test "分支" { if a; then ! cmd || false; fi; }' \
        '@test "子殼層" { ( ! cmd || false ); next_cmd; }' \
        '@test "右側" { a && ! b || return 1; next_cmd; }' \
        'helper() { next_cmd; ! cmd; }' > "$sample"
    awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample"
}

@test "否定區塊、條件群組和內層函式結束後仍會掃描" {
    local sample="$BATS_TEST_TMPDIR/groups.bash"
    cat > "$sample" <<'SAMPLE'
function outer {
    ! { a | b; }; next_cmd
    ! after_group; next_cmd
    if { a; }; then x; elif { b; }; then y; fi
    while { a; }; do x; done
    until { b; }; do y; done
    ! after_condition; next_cmd
    f() {
        ! nested; next_cmd
    }
    function g { ! inside; next_cmd; }
    ! after_function; next_cmd
    cmd || ! rhs; next_cmd
}
h1() { true; }; h2() { ! second; next_cmd; }
SAMPLE
    printf '%s\n' '@test "一" { true; }; @test "二" { ! second_test; next_cmd; }' >> "$sample"
    run awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample"
    [ "$status" -eq 1 ]
    [ "${#lines[@]}" -eq 9 ]
    local n
    for n in 2 3 7 9 11 12 13 15 16; do
        [[ "$output" == *"$sample:$n:"* ]]
    done
}

@test "群組結尾可接重導向、管線、失敗分支或子殼層結尾" {
    local sample="$BATS_TEST_TMPDIR/groups.bats"
    printf '%s\n' '@test "群組" {' > "$sample"
    cat >> "$sample" <<'SAMPLE'
    { a; b; } 2>/dev/null
    { a; }>"$T/out"
    { a; }| grep x
    { a; } || return 1
    ({ a; })
    ! last
}
helper() { ! middle; next_cmd; }
SAMPLE
    run awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample"
    [ "$status" -eq 1 ]
    [ "${#lines[@]}" -eq 1 ]
    [[ "$output" == "$sample:9:"* ]]
}

@test "條件內的否定、受保護的否定和末行否定區塊都合法" {
    local sample="$BATS_TEST_TMPDIR/conditions.bats"
    printf '%s\n' '@test "條件" {' > "$sample"
    cat >> "$sample" <<'SAMPLE'
    if a && ! b; then x; elif c && ! d; then y; fi
    while a && ! b; do x; done
    until c && ! d; do y; done
    if ! { a; }; then x; fi
    cmd || ! a || false; next_cmd
    ! { a; b; } || false; next_cmd
    ! { c; } || return 1; next_cmd
    f() {
        ! last
    }
    function g { ! last; }
    ! { a | b; }
}
function helper() { ! last; }
SAMPLE
    awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample"
}

@test "heredoc 完整分隔符後恢復掃描" {
    local sample="$BATS_TEST_TMPDIR/words.bats"
    printf '%s\n' '@test "完整分隔符" {' > "$sample"
    cat >> "$sample" <<'SAMPLE'
    cat <<'END-TAG'
END
! ignored; next_cmd
END-TAG
    cat <<EOF-1
}
EOF-1
    cat <<"END.TAG 2"
}
END.TAG 2
    cat <<\END.3
}
END.3
    ! after; next_cmd
}
SAMPLE
    run awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample"
    [ "$status" -eq 1 ]
    [ "${#lines[@]}" -eq 1 ]
    [[ "$output" == "$sample:15:"* ]]
}

@test "case 分支、換行函式和子殼層內的中途否定都會回報" {
    local sample="$BATS_TEST_TMPDIR/scope.bash" n
    cat > "$sample" <<'SAMPLE'
my-helper()
{
    case "$x" in a) { cmd; } ;; b) ! branch; next_cmd ;; esac
    ! after_case; next_cmd
    case "$x" in
        (a|b) ! another; next_cmd ;;
    esac
    ( ! middle; next_cmd )
}
helper() ( ! middle; next_cmd )
function my-other { ! middle; next_cmd; }
helper()
{
    ! middle; next_cmd
}
SAMPLE
    run awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample"
    [ "$status" -eq 1 ]
    [ "${#lines[@]}" -eq 7 ]
    for n in 3 4 6 8 10 11 14; do
        [[ "$output" == *"$sample:$n:"* ]]
    done
}

@test "引號和條件結束後恢復掃描並拒絕會吞掉失敗的分支" {
    local sample="$BATS_TEST_TMPDIR/guards.bash" n
    cat > "$sample" <<'SAMPLE'
helper() {
    stub cmd 'text
} if <<TAG # ! ignored; next_cmd
end'; ! after_single; next_cmd
    echo "text
} while <<TAG # ! ignored; next_cmd
end"; ! after_double; next_cmd
    if ((x == 1)) then ! inside; fi
    while (cmd) do ! inside; done
    ! after_condition; next_cmd
    ! cmd || false && other; next_cmd
    ! { cmd; } || false && other; next_cmd
    ! cmd || { echo "err"; return 0; }; next_cmd
    echo "$(cmd "arg # }")"; ! after_nested; next_cmd
    x=$(( 1 << 24 )); ! after_shift; next_cmd
    diff <( { a; b; } | c ) >( { d; e; } | f )
    ! after_process; next_cmd
    x="$(cmd <<'X'
" }
X
)"
    ! after_heredoc; next_cmd
}
SAMPLE
    run awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample"
    [ "$status" -eq 1 ]
    [ "${#lines[@]}" -eq 12 ]
    for n in 4 7 8 9 10 11 12 13 14 15 17 22; do
        [[ "$output" == *"$sample:$n:"* ]]
    done
}

@test "子殼層末行、條件和明確離開的分支都合法" {
    local sample="$BATS_TEST_TMPDIR/valid.bash"
    cat > "$sample" <<'SAMPLE'
my-helper()
{
    case "$x" in a) { ! cmd || false; } ;; *) ! cmd || exit 2 ;; esac
    ( ! cmd ); next_cmd
    ( ! cmd || false; next_cmd )
    if ((x == 1)) then ! cmd || false; fi
    while ( ! cmd ) do next_cmd; done
    ! cmd || return 1 && other; next_cmd
    ! cmd || exit 2 && other; next_cmd
    ! cmd || { echo "err"; return 1; }; next_cmd
    x=$(( 1 << 24 ))
    diff <( { a; b; } | c ) >( { d; e; } | f )
    ! after_process || false
    x="$(cmd <<'X'
" }
X
)"
    ! after_heredoc || false
    echo "$(cmd "arg # }")"
    stub cmd 'text
} if <<TAG # ! ignored; next_cmd
end'
    echo "text
} while <<TAG # ! ignored; next_cmd
end"
}
function my-other { ! last; }
helper() ( ! last )
SAMPLE
    awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample"
}

@test "切換檔案和掃描結束都會回報未閉合或異常的解析狀態" {
    local sample="$BATS_TEST_TMPDIR/incomplete.bash" good="$BATS_TEST_TMPDIR/valid.bats"
    printf '%s\n' '@test "合法" { ! last; }' > "$good"
    local bad
    for bad in 'helper() {' 'cat <<END-TAG' '}' 'helper() { if cmd; }' \
        "echo 'open" 'echo "open' 'if_missing() { while cmd; }' 'if cmd' 'case x in a) true' 'helper() ( true'; do
        printf '%s\n' 'true' "$bad" 'next_cmd' > "$sample"
        run awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample" "$good"
        [ "$status" -eq 1 ]
        [ "${#lines[@]}" -eq 1 ]
        [[ "$output" == "$sample:2:"* ]]
        run awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$good" "$sample"
        [ "$status" -eq 1 ]
        [ "${#lines[@]}" -eq 1 ]
        [[ "$output" == "$sample:2:"* ]]
    done
}
