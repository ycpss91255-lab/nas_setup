#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"
    export S
    export TMPDIR="$S/tmp"
    mkdir -p "$TMPDIR" "$S/bin" "$S/devices" "$S/remote/tmp" "$S/remote/usr/local/bin"
    cp "$BATS_TEST_DIRNAME/../deploy.sh" "$S/devices/"
    cp "$BATS_TEST_DIRNAME/../lab-device" "$S/real"
    for name in ssh scp sudo rsync; do
        ln -s "$BATS_TEST_DIRNAME/fake/transport" "$S/bin/$name"
    done
    cp "$BATS_TEST_DIRNAME/fake/transport" "$S/devices/lab-device"
    cp "$S/devices/lab-device" "$S/remote/usr/local/bin/"
    export PATH="$S/bin:$PATH"
    printf '  sample $! %s  \n' "$RANDOM$RANDOM" > "$S/pw"
    chmod 600 "$S/pw"
    printf 'box1 target-one\nbox2 target-two\nbox3 target-three\n' > "$S/hosts"
    header=host,name,vendor,product,serial,port
    cam=box1,cam,ab12,0123,S-1,1-2.3
    mic=box1,mic,beef,0002,,2-3
    other=box2,other-private,ab12,0123,S-1,
    printf '%s\n' "$header" "$cam" "$other" > "$S/table"
    printf 'GROUP=example-group\nMAX_STALE_HOURS=9\nON_STALE=keep\nON_REVOKE=kill\n' > "$S/expected.conf"
    printf 'TABLE=%s/table\nHOSTS_LIST=%s/hosts\n' "$S" "$S" > "$S/conf"
    cat "$S/expected.conf" >> "$S/conf"
    touch "$S/events"
}

teardown() { rm -rf "$S"; }

deploy_action() {
    local action=$1
    shift
    cp "$S/table" "$S/before"
    case "$action" in
        add|remove) touch "$S/editing" ;;
    esac
    run bash "$S/devices/deploy.sh" "$action" --conf "$S/conf" --password-file "$S/pw" "$@"
    echo "$output"
    ! grep -q '^拒絕 ' "$S/events" || false
    [[ $output != *"$(<"$S/pw")"* ]]
}

add_mic() {
    deploy_action add --host box1 --name mic --vendor beef --product 0002 --port 2-3 "$@"
}

same_rows() {
    local file=$1
    shift
    [ "$(head -n 1 "$file" | tr -d '\r')" = "$header" ]
    diff -u <(printf '%s\n' "$@" | sort) <(tail -n +2 "$file" | tr -d '\r' | sort)
}

validated_first() {
    [ "$(head -n 1 "$S/events")" = validate ]
    diff -u <(sort "$S/expected.conf") <(sort "$S/validated.conf")
}

@test "管理端缺少、空白或非法 GROUP 時不連線也不換表" {
    sed '/^GROUP=/d' "$S/conf" > "$S/base"
    for line in '' 'GROUP=' 'GROUP=  ' 'GROUP=-bad' 'GROUP=.bad' 'GROUP=a b' 'GROUP=g/h' "GROUP=$(printf '%065d' 0)"; do
        cp "$S/base" "$S/conf"
        if [[ $line ]]; then printf '%s\n' "$line" >> "$S/conf"; fi
        deploy_action deploy --host box1
        [ "$status" -ne 0 ]
        [[ $output != *標題錯誤* ]]
        ! grep -Eq '^(ssh|scp|遠端) ' "$S/events" || false
        cmp "$S/before" "$S/table"
    done
}

@test "新增把 --group 視為未知參數，不驗證也不派送" {
    add_mic --group example-group
    [ "$status" -ne 0 ]
    [[ $output == *未知參數*--group* ]]
    [ ! -s "$S/events" ]
    cmp "$S/before" "$S/table"
}

@test "新增先驗證完整暫存表，只派送指定主機，成功才換表" {
    rm "$S/remote/usr/local/bin/lab-device"
    add_mic
    [ "$status" -eq 0 ]
    validated_first
    same_rows "$S/validated" "$cam" "$mic" "$other"
    same_rows "$S/received" "$cam" "$mic"
    same_rows "$S/table" "$cam" "$mic" "$other"
    diff -u <(sort "$S/expected.conf") <(sort "$S/received.conf")
    grep -Fx '遠端 target-one install' "$S/events"
    cmp "$S/devices/lab-device" "$S/remote/usr/local/bin/lab-device"
    [ "$(stat -c '%u:%g:%a' "$S/remote/usr/local/bin/lab-device")" = 0:0:755 ]
}

@test "移除部分設備驗證後安裝剩餘列並傳遞中斷選項" {
    echo "$mic" >> "$S/table"
    deploy_action remove --host box1 --name cam --kill
    [ "$status" -eq 0 ]
    validated_first
    same_rows "$S/validated" "$mic" "$other"
    same_rows "$S/received" "$mic"
    same_rows "$S/table" "$mic" "$other"
    grep -Fx '遠端 target-one install --kill' "$S/events"
}

@test "移除最後一列時安裝空表並傳遞 --kill，保留別台資料" {
    deploy_action remove --host box1 --name cam --kill
    [ "$status" -eq 0 ]
    validated_first
    same_rows "$S/validated" "$other"
    same_rows "$S/table" "$other"
    [ "$(grep '^遠端 ' "$S/events")" = '遠端 target-one install --kill' ]
    diff -u <(echo "$header") "$S/received"
    diff -u <(sort "$S/expected.conf") <(sort "$S/received.conf")
}

@test "新增和移除遇到派送失敗保留原表並提示重新派送" {
    touch "$S/failure"
    for action in add remove; do
        : > "$S/events"
        if [ "$action" = add ]; then
            add_mic
            grep -Fx '遠端 target-one install' "$S/events"
        else
            deploy_action remove --host box1 --name cam
            grep -Fx '遠端 target-one install' "$S/events"
        fi
        [ "$status" -ne 0 ]
        cmp "$S/before" "$S/table"
        [[ $output == *deploy* && $output == *主機* ]]
    done
}

@test "驗證失敗不連線也不換表" {
    touch "$S/invalid"
    add_mic
    [ "$status" -ne 0 ]
    [ "$(<"$S/events")" = validate ]
    cmp "$S/before" "$S/table"
    : > "$S/events"
    deploy_action remove --host box1 --name cam
    [ "$status" -ne 0 ]
    [ "$(<"$S/events")" = validate ]
    cmp "$S/before" "$S/table"
}

@test "手動派送只含目標列和主機設定，支援指定登入者與唯讀密碼檔" {
    ln -s "$BATS_TEST_DIRNAME/fake/transport" "$S/bin/timeout"
    chmod 400 "$S/pw"
    deploy_action deploy --host box1 --login fixtureuser
    [ "$status" -eq 0 ]
    grep -Fx '遠端 fixtureuser@target-one install' "$S/events"
    grep -Fx '外層 -k 5s 740s' "$S/events"
    grep -Fx '遠端逾時 -k 120s 600s' "$S/events"
    same_rows "$S/received" "$cam"
    diff -u <(sort "$S/expected.conf") <(sort "$S/received.conf")
    cmp "$S/before" "$S/table"
}

@test "手動派送到未登錄設備的主機會安裝程式、空表和相同設定" {
    rm "$S/remote/usr/local/bin/lab-device"
    deploy_action deploy --host box3
    [ "$status" -eq 0 ]
    [ "$(grep '^遠端 ' "$S/events")" = '遠端 target-three install' ]
    cmp "$S/devices/lab-device" "$S/remote/usr/local/bin/lab-device"
    diff -u <(echo "$header") "$S/received"
    diff -u <(sort "$S/expected.conf") <(sort "$S/received.conf")
    cmp "$S/before" "$S/table"
}

@test "同步只傳指定主機與明確要求的中斷選項" {
    deploy_action sync --host box1
    [ "$status" -eq 0 ]
    deploy_action sync --host box2 --kill
    [ "$status" -eq 0 ]
    diff -u <(printf '%s\n' '遠端 target-one sync' '遠端 target-two sync --kill') <(grep '^遠端 ' "$S/events")
    cmp "$S/before" "$S/table"
}

@test "檢查主機清單每台一次並列出總數，也能只查一台" {
    echo "$mic" >> "$S/table"
    deploy_action check
    [ "$status" -eq 0 ]
    diff -u <(printf '%s\n' '遠端 target-one check' '遠端 target-three check' '遠端 target-two check') <(grep '^遠端 ' "$S/events" | sort)
    [[ ${lines[-1]} =~ (^|[^0-9a-zA-Z])3([^0-9]|$) ]]
    : > "$S/events"
    deploy_action check --host box2
    [ "$status" -eq 0 ]
    [ "$(grep '^遠端 ' "$S/events")" = '遠端 target-two check' ]
}

@test "空表時遇到檢查失敗和連線失敗仍查完清單，彙報總數和失敗主機並回傳非零" {
    echo "$header" > "$S/table"
    export CHECK_FAILURE=target-one UNREACHABLE=target-two
    deploy_action check
    [ "$status" -ne 0 ]
    grep -Fx 'ssh target-two' "$S/events"
    diff -u <(printf '%s\n' '遠端 target-one check' '遠端 target-three check') <(grep '^遠端 ' "$S/events" | sort)
    summary=$(awk '/^box[123]$/ {s=""; next} {s=s $0 ORS} END {print s}' <<< "$output")
    [[ $summary =~ (^|[^0-9a-zA-Z])3([^0-9]|$) ]]
    [[ $summary == *失敗* && $summary == *box1* && $summary == *box2* ]]
    [[ $summary != *box3* ]]
}

@test "主機清單是空的或名稱重複時停下，不回報檢查完成" {
    : > "$S/hosts"
    deploy_action check
    [ "$status" -ne 0 ]
    [[ $output == *空的* ]]
    printf 'box1 target-one\nbox2 target-two\nbox1 target-three\n' > "$S/hosts"
    deploy_action check
    [ "$status" -ne 0 ]
    [[ $output == *box1* ]]
    ! grep -q '^遠端 ' "$S/events" || false
}

@test "拒絕不安全的密碼檔、未知主機及含未知主機的對應表" {
    for mode in 644 640 700; do
        chmod "$mode" "$S/pw"
        deploy_action sync --host box1
        [ "$status" -ne 0 ]
    done
    chmod 600 "$S/pw"
    deploy_action sync --host unknown
    [ "$status" -ne 0 ]
    echo 'unknown,b,dead,0001,B,' >> "$S/table"
    deploy_action deploy --host box1
    [ "$status" -ne 0 ]
    ! grep -Eq '^(ssh|scp) ' "$S/events" || false
}

@test "管理端設定不執行命令，其他主機的壞列也阻止派送" {
    cp "$S/conf" "$S/good"
    printf 'TABLE=$(touch %s/ran)\n' "$S" >> "$S/conf"
    deploy_action deploy --host box1
    [ "$status" -ne 0 ]
    [ ! -e "$S/ran" ]
    cp "$S/good" "$S/conf"
    echo 'box2,b,zzzz,0001,B,' >> "$S/table"
    deploy_action deploy --host box1
    [ "$status" -ne 0 ]
    ! grep -Eq '^(ssh|scp) ' "$S/events" || false
}

@test "沒有密碼檔時從終端機隱藏輸入並透過標準輸入交給 sudo" {
    cp "$S/table" "$S/before"
    "$BATS_TEST_DIRNAME/fake/terminal"
    grep -Fx '遠端 target-one sync' "$S/events"
    ! grep -q '^拒絕 ' "$S/events" || false
}

@test "派送、新增和移除從讀表到完成全程持有表旁的排他鎖" {
    touch "$S/verify-lock"
    ln -s "$BATS_TEST_DIRNAME/fake/transport" "$S/bin/mv"
    export BASH_ENV="$S/verify-read"
    cat > "$BASH_ENV" <<'EOF'
verify_table_read() {
    if [[ $BASH_COMMAND == *read* && /proc/$$/fd/0 -ef $S/table ]]; then
        if flock -sn "$S/table.lock" true; then
            echo '拒絕 讀表未持鎖' >> "$S/events"
        fi
        echo 讀表 >> "$S/events"
    fi
}
trap verify_table_read DEBUG
EOF
    for action in deploy add remove; do
        : > "$S/events"
        if [ "$action" = deploy ]; then
            deploy_action deploy --host box1
        elif [ "$action" = add ]; then
            add_mic
        else
            deploy_action remove --host box1 --name mic
        fi
        [ "$status" -eq 0 ]
        grep -Fx 讀表 "$S/events"
        if [ "$action" != deploy ]; then
            grep -Fx 換表 "$S/events"
        fi
        flock -n "$S/table.lock" true
    done
}

@test "新增和移除換表保留原檔模式" {
    chmod 640 "$S/table"
    add_mic
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$S/table")" = 640 ]
    chmod 664 "$S/table"
    deploy_action remove --host box1 --name mic
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$S/table")" = 664 ]
}

@test "遠端安裝成功但清理暫存失敗仍換表並提示" {
    touch "$S/cleanup-failure"
    add_mic
    [ "$status" -eq 0 ]
    grep -Fx '遠端 target-one install' "$S/events"
    grep -Fx '清理失敗' "$S/events"
    same_rows "$S/table" "$cam" "$mic" "$other"
    [[ $output == *暫存* && $output =~ 未清|清理失敗|清除失敗|無法清 ]]
    : > "$S/events"
    deploy_action remove --host box1 --name mic
    [ "$status" -eq 0 ]
    grep -Fx '遠端 target-one install' "$S/events"
    grep -Fx '清理失敗' "$S/events"
    same_rows "$S/table" "$cam" "$other"
    [[ $output == *暫存* && $output =~ 未清|清理失敗|清除失敗|無法清 ]]
}
