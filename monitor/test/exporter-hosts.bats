#!/usr/bin/env bats

load ../../multi-host/test/batch

NODE="monitor/client/install-node-exporter.sh --yes"
GPU="monitor/client/install-gpu-exporter.sh --yes"
NODE_RM=monitor/client/remove-node-exporter.sh
GPU_RM=monitor/client/remove-gpu-exporter.sh

setup() {
    lab_setup
    [[ "$BATS_TEST_DESCRIPTION" != gpu* ]] || gpu_lab
}
teardown() { lab_teardown; }

gpu_lab() {
    printf '#!/bin/bash\necho x86_64\n' > "$S/remote/uname"
    printf '#!/bin/bash\nexit 0\n' > "$S/remote/nvidia-smi"
    printf '#!/bin/bash\necho inactive\n' > "$S/remote/systemctl"
    printf '#!/bin/bash\n[ "$1" = -c ] && exec cat > /dev/null\nexit 0\n' > "$S/bin/sha256sum"
    printf '#!/bin/bash\necho curl >> "$S/downloads"\ntouch "$3"\n' > "$S/bin/curl"
    chmod +x "$S/remote/"* "$S/bin/"*
}

@test "node 安裝:三台同時執行" { runs_together $NODE; }
@test "node 安裝:主機清單和同時數量" { limits_jobs $NODE; }
@test "node 安裝:一台失敗,其他繼續,列出重跑指令" { one_fails $NODE --port 9200; grep -q 'u@b' <<< "$retry"; grep -q -- '--port 9200' <<< "$retry"; grep -q '^b here --port 9200' "$S/runs"; }
@test "node 安裝:一台連不上,其他繼續" { one_offline $NODE; }
@test "node 安裝:密碼錯誤只試一台,相同密碼不再試" { wrong_password $NODE; }
@test "node 安裝:密碼不同的機器照常執行,密碼不進紀錄" { other_password_continues $NODE; }
@test "node 安裝:中斷時停下遠端工作並清掉暫存" { interrupted $NODE; }
@test "node 安裝:同一台寫兩次就停下" { same_host_twice $NODE; }

@test "node 安裝:用金鑰登入、docker 要 sudo 密碼時也只試一台" {
    touch "$S"/{a,b,c}.sudodocker
    lab_passwords wrong
    lab_run $NODE --host a,b,c
    [ "$status" -ne 0 ]
    [ ! -s "$S/runs" ]
    [ "$(wc -l < "$S/tries")" -eq 1 ]
}

@test "node 安裝:單台不載入共用模組,輸出和原本一樣" {
    lab_run $NODE --host a
    [ "$status" -eq 0 ]
    [[ "$output" == *"==> 檢查 "*"==> ========== "*"==========
"*"==> 結果"*完成* ]]
    [[ "$output" != *同時檢查* ]]
    [ ! -e "$S/state" ]
}

@test "node 安裝:多台只確認一次,不同意就不修改" {
    run timeout 60 script -qec "bash /repo/monitor/client/install-node-exporter.sh --host a,b" /dev/null <<< n
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(grep -c '確定套用' <<< "$output")" -eq 1 ]
    [ ! -s "$S/runs" ]
}

@test "gpu 安裝:三台同時執行,檔案只下載一次" {
    runs_together $GPU
    [ "$(wc -l < "$S/downloads")" -eq 1 ]
}
@test "gpu 安裝:主機清單和同時數量" { limits_jobs $GPU; }
@test "gpu 安裝:一台失敗,其他繼續,列出重跑指令" { one_fails $GPU; }
@test "gpu 安裝:密碼錯誤只試一台,相同密碼不再試" { wrong_password $GPU; }
@test "gpu 安裝:中斷時停下遠端工作並清掉暫存" { interrupted $GPU; }
@test "gpu 安裝:單台照原本的流程" {
    touch "$S/a.nopw"
    lab_run $GPU --host a
    [ "$status" -eq 0 ]
    [[ "$output" == *"==> 檢查 "* ]]
    [ ! -e "$S/state" ]
}

@test "node 移除:三台同時執行" { runs_together $NODE_RM; }
@test "node 移除:主機清單和同時數量" { limits_jobs $NODE_RM; }
@test "node 移除:一台失敗,其他繼續,列出重跑指令" { one_fails $NODE_RM; }
@test "node 移除:一台連不上,其他繼續" { one_offline $NODE_RM; }
@test "node 移除:密碼錯誤只試一台,相同密碼不再試" { wrong_password $NODE_RM; }
@test "node 移除:中斷時停下遠端工作並清掉暫存" { interrupted $NODE_RM; }

@test "gpu 移除:三台同時執行" { runs_together $GPU_RM; }
@test "gpu 移除:主機清單和同時數量" { limits_jobs $GPU_RM; }
@test "gpu 移除:一台失敗,其他繼續,列出重跑指令" { one_fails $GPU_RM; }
@test "gpu 移除:密碼錯誤只試一台,相同密碼不再試" { wrong_password $GPU_RM; }
@test "gpu 移除:中斷時停下遠端工作並清掉暫存" { interrupted $GPU_RM; }

@test "gpu 安裝:後面的主機拒絕密碼時,還沒試的不再試" { rejected_later $GPU; }
@test "gpu 安裝:登入成功但不能 sudo 時,其他主機照常執行" { no_sudo_keeps_others $GPU; }
@test "gpu 安裝:用金鑰登入後 sudo 拒絕密碼時,還沒試的不再試" { key_login_rejected_later $GPU; }
@test "gpu 安裝:密碼被拒不影響密碼不同的主機" { rejected_keeps_others $GPU; }
@test "gpu 安裝:密碼不會匯出到子程序" { no_exported_password $GPU; }
@test "gpu 安裝:中斷時等遠端子程序結束才清暫存" { waits_for_children $GPU; }
@test "gpu 移除:後面的主機拒絕密碼時,還沒試的不再試" { rejected_later $GPU_RM; }
@test "gpu 移除:登入成功但不能 sudo 時,其他主機照常執行" { no_sudo_keeps_others $GPU_RM; }
@test "gpu 移除:用金鑰登入後 sudo 拒絕密碼時,還沒試的不再試" { key_login_rejected_later $GPU_RM; }
@test "gpu 移除:密碼被拒不影響密碼不同的主機" { rejected_keeps_others $GPU_RM; }
@test "gpu 移除:密碼不會匯出到子程序" { no_exported_password $GPU_RM; }
@test "gpu 移除:中斷時等遠端子程序結束才清暫存" { waits_for_children $GPU_RM; }
@test "node 安裝:密碼不會匯出到子程序" { no_exported_password $NODE; }
@test "node 安裝:中斷時等遠端子程序結束才清暫存" { waits_for_children $NODE; }
@test "gpu 安裝:驗證次數過多也當成密碼被拒" { too_many_failures $GPU; }
@test "gpu 安裝:檢查時斷線不當成密碼錯誤" { dropped_during_check $GPU; }
@test "gpu 安裝:中斷後無法確認遠端時保留暫存並提醒" { unknown_after_interrupt $GPU; }
@test "gpu 安裝:還沒拿到暫存目錄名稱就中斷時提醒" { interrupted_before_start $GPU; }
@test "node 安裝:一台的 docker 服務沒回應,密碼相同的其他台照常執行" {
    printf '#!/bin/bash\n[ -n "${BY_SUDO:-}" ] || exit 1\n[ "$HOST" != a ] || { echo "client version is too new" >&2; exit 1; }\n' > "$S/remote/docker"
    lab_passwords right
    lab_run $NODE --host a,b,c
    [ "$status" -ne 0 ]
    [[ "$output" == *"docker 服務沒有回應"* ]]
    [ ! -e "$S/started.a" ]; [ -e "$S/finished.b" ]; [ -e "$S/finished.c" ]
}
@test "node 移除:一台的 docker 服務沒回應,密碼相同的其他台照常執行" {
    printf '#!/bin/bash\n[ -n "${BY_SUDO:-}" ] || exit 1\n[ "$HOST" != a ] || { echo "client version is too new" >&2; exit 1; }\n' > "$S/remote/docker"
    lab_passwords right
    lab_run $NODE_RM --host a,b,c
    [ "$status" -ne 0 ]
    [[ "$output" == *"docker 服務沒有回應"* ]]
    [ ! -e "$S/started.a" ]; [ -e "$S/finished.b" ]; [ -e "$S/finished.c" ]
}
@test "gpu 移除:免密碼 sudo 的主機不能證明密碼正確" { free_sudo_proves_nothing $GPU_RM; }
@test "node 移除:免密碼 sudo 的主機不能證明密碼正確" { free_sudo_proves_nothing $NODE_RM; }
@test "node 安裝:sudo 檢查免密碼、執行 docker 時拒絕密碼,也只試一台" { docker_sudo_rejected $NODE; }
@test "node 移除:sudo 檢查免密碼、執行 docker 時拒絕密碼,也只試一台" { docker_sudo_rejected $NODE_RM; }
