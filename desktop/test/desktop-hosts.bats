#!/usr/bin/env bats

load ../../multi-host/test/batch

ADD="desktop/install-desktop-fixes.sh --yes"
RM="desktop/remove-desktop-fixes.sh --yes"

setup() {
    lab_setup
    printf '%s\n' '機器:Ubuntu 桌面機' '  待套用 portal      項目' '  已套用 spice       項目' > "$S/check"
}
teardown() { lab_teardown; }

@test "安裝:三台同時執行" { runs_together $ADD; [[ "$output" == *"要處理:portal"* ]]; }
@test "安裝:主機清單和同時數量" { limits_jobs $ADD; }
@test "安裝:一台失敗,其他繼續,列出重跑指令" { one_fails $ADD; }
@test "安裝:一台連不上,其他繼續" { one_offline $ADD; no_leftovers; }
@test "安裝:密碼錯誤只試一台,相同密碼不再試" { wrong_password $ADD; }
@test "安裝:用金鑰登入、sudo 密碼錯誤也只試一台" {
    lab_passwords wrong
    lab_run $ADD --host a,b,c
    [ "$status" -ne 0 ]
    [ "$(wc -l < "$S/tries")" -eq 1 ]
    ! grep -q ' here ' "$S/runs" || false
    no_leftovers
}
@test "安裝:密碼不同的機器照常執行,密碼不進紀錄" { other_password_continues $ADD; }
@test "安裝:中斷時停下遠端工作並清掉暫存" { interrupted $ADD; }
@test "安裝:單台照原本的流程" {
    touch "$S/a.nopw"
    lab_run $ADD --host a
    [ "$status" -eq 0 ]
    [[ "$output" == *"==> 檢查 "*"==> ========== "*"==> 結果"*完成* ]]
    [[ "$output" != *同時檢查* ]]
    [ ! -e "$S/state" ]
}

@test "只看狀態:每台的結果都印出來,一台連不上就回傳失敗" {
    lab_run desktop/install-desktop-fixes.sh --check --host a,b
    [ "$status" -eq 0 ]
    [ "$(grep -c '待套用 portal' <<< "$output")" -eq 2 ]
    [[ "$output" == *"成功 2 台，失敗 0 台，未執行 0 台"* ]]
    touch "$S/b.offline"
    lab_run desktop/install-desktop-fixes.sh --check --host a,b
    [ "$status" -eq 1 ]
    [ "$(grep -c '待套用 portal' <<< "$output")" -eq 1 ]
    [[ "$output" == *"成功 1 台，失敗 1 台，未執行 0 台"* ]]
    [[ "$output" == *"--check --host b"* ]]
    [ ! -s "$S/tries" ]
}

@test "移除:三台同時執行" { runs_together $RM; [[ "$output" == *"要處理:spice"* ]]; }
@test "移除:主機清單和同時數量" { limits_jobs $RM; }
@test "移除:一台失敗,其他繼續,列出重跑指令" { one_fails $RM; grep -q -- --remove <<< "$retry"; }
@test "移除:中斷時停下遠端工作並清掉暫存" { interrupted $RM; }

@test "安裝:後面的主機拒絕密碼時,還沒試的不再試" { rejected_later $ADD; }
@test "安裝:登入成功但不能 sudo 時,其他主機照常執行" { no_sudo_keeps_others $ADD; }
@test "安裝:用金鑰登入後 sudo 拒絕密碼時,還沒試的不再試" { key_login_rejected_later $ADD; }
@test "安裝:密碼被拒不影響密碼不同的主機" { rejected_keeps_others $ADD; }
@test "安裝:沒輸入密碼的主機跳過,紀錄檔寫明原因" { empty_password $ADD; }
@test "安裝:密碼不會匯出到子程序" { no_exported_password $ADD; }
@test "安裝:中斷時等遠端子程序結束才清暫存" { waits_for_children $ADD; }
@test "安裝:驗證次數過多也當成密碼被拒" { too_many_failures $ADD; }
@test "安裝:檢查時斷線不當成密碼錯誤" { dropped_during_check $ADD; }
@test "安裝:中斷後無法確認遠端時保留暫存並提醒" { unknown_after_interrupt $ADD; }
@test "安裝:檢查時還沒拿到暫存目錄名稱就中斷時提醒" { interrupted_before_start $ADD; }
@test "安裝:檢查時中斷又刪不掉暫存時提醒" {
    touch "$S/checkhang"
    interrupted_run $ADD
    [ "$(grep -c '沒有刪除,請登入確認' "$S/out")" -eq 2 ]
}
