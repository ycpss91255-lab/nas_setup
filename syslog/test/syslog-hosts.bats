#!/usr/bin/env bats

load ../../multi-host/test/batch

ADD="syslog/install-syslog.sh --yes --nas nas.example"
RM="syslog/remove-syslog.sh --yes"
CONF=/etc/rsyslog.d/90-nas-syslog.conf

setup() {
    lab_setup
    if [[ "$BATS_TEST_DESCRIPTION" == 移除* ]]; then
        export LAB_TTY=1
        mkdir -p "${CONF%/*}"; touch "$CONF"
    fi
}
teardown() {
    [ -n "$S" ] || return 0
    lab_teardown
    rm -f "$CONF"
}

@test "安裝:三台同時執行" { runs_together $ADD; }
@test "安裝:主機清單和同時數量" { limits_jobs $ADD; }
@test "安裝:一台失敗,其他繼續,列出重跑指令" {
    one_fails $ADD --port 1514
    grep -q -- '--nas nas.example --port 1514 --timezone Asia/Taipei' <<< "$retry"
}
@test "安裝:一台連不上,其他繼續" { one_offline $ADD; }
@test "安裝:密碼錯誤只試一台,相同密碼不再試" { wrong_password $ADD; }
@test "安裝:密碼不同的機器照常執行,密碼不進紀錄" { other_password_continues $ADD; }
@test "安裝:中斷時停下遠端工作並清掉暫存" { interrupted $ADD; }
@test "安裝:同一台寫兩次就停下" { same_host_twice $ADD; }
@test "安裝:單台不載入共用模組,輸出和原本一樣" {
    lab_passwords right
    lab_run $ADD --host a
    [ "$status" -eq 0 ]
    [[ "$output" == *"==> 檢查 "*"==> ========== "*"==> 結果"*完成* ]]
    [[ "$output" != *同時檢查* ]]
    [ ! -e "$S/state" ]
}

@test "移除:三台同時執行" { runs_together $RM; }
@test "移除:主機清單和同時數量" { limits_jobs $RM; }
@test "移除:一台失敗,其他繼續,列出重跑指令" { one_fails $RM; }
@test "移除:一台連不上,其他繼續" { one_offline $RM; }
@test "移除:密碼錯誤只試一台,相同密碼不再試" { wrong_password $RM; }
@test "移除:中斷時停下遠端工作並清掉暫存" { interrupted $RM; }
@test "移除:單台照原本的流程" {
    lab_passwords right
    lab_run $RM --host a
    [ "$status" -eq 0 ]
    [[ "$output" == *"==> 檢查 "*"==> 結果"*完成* ]]
    [ ! -e "$S/state" ]
}

@test "安裝:後面的主機拒絕密碼時,還沒試的不再試" { rejected_later $ADD; }
@test "安裝:登入成功但不能 sudo 時,其他主機照常執行" { no_sudo_keeps_others $ADD; }
@test "安裝:密碼被拒不影響密碼不同的主機" { rejected_keeps_others $ADD; }
@test "安裝:密碼不會匯出到子程序" { no_exported_password $ADD; }
@test "安裝:中斷時等遠端子程序結束才清暫存" { waits_for_children $ADD; }
@test "移除:後面的主機拒絕密碼時,還沒試的不再試" { rejected_later $RM; }
@test "移除:登入成功但不能 sudo 時,其他主機照常執行" { no_sudo_keeps_others $RM; }
@test "移除:密碼被拒不影響密碼不同的主機" { rejected_keeps_others $RM; }
@test "移除:密碼不會匯出到子程序" { no_exported_password $RM; }
@test "移除:中斷時等遠端子程序結束才清暫存" { waits_for_children $RM; }
@test "安裝:驗證次數過多也當成密碼被拒" { too_many_failures $ADD; }
@test "安裝:檢查時斷線不當成密碼錯誤" { dropped_during_check $ADD; }
@test "安裝:中斷後無法確認遠端時保留暫存並提醒" { unknown_after_interrupt $ADD; }
@test "移除:全部都沒安裝過時列出總數" {
    rm -f "$CONF"
    lab_passwords right
    lab_run $RM --host a,b
    [ "$status" -eq 0 ]
    [[ "$output" == *"成功 2 台，失敗 0 台，未執行 0 台"*都不需要移除* ]]
}
@test "安裝:給了主機清單就不加上預設主機" {
    mkdir -p "$S/repo/syslog"
    cp /repo/syslog/alert-tags.conf "$S/repo/syslog/"
    ln -s /repo/multi-host "$S/repo/multi-host"
    sed 's/^CFG_HOSTS=""/CFG_HOSTS="c"/' /repo/syslog/install-syslog.sh > "$S/repo/syslog/install-syslog.sh"
    grep -q '^CFG_HOSTS="c"' "$S/repo/syslog/install-syslog.sh"
    lab_passwords right
    printf 'a\nb\n' > "$S/hosts"
    run timeout 60 bash "$S/repo/syslog/install-syslog.sh" --yes --nas nas.example --hosts-file "$S/hosts" < /dev/null
    echo "$output"
    [ "$status" -eq 0 ]
    [ -e "$S/finished.b" ]; [ ! -e "$S/started.c" ]
}
