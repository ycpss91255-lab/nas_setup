#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"
    export S
}

teardown() { rm -rf "$S"; }

scenario() {
    python3 -B "$BATS_TEST_DIRNAME/harness.py" "$1"
}

@test "一般使用者可驗證 CSV，拒絕錯誤標題、欄數、字元與長度" {
    scenario validation
}

@test "舊七欄對應表一律視為標題錯誤" {
    scenario legacy_header
}

@test "拒絕同主機重名及序號或孔位可能重疊的設備" {
    scenario conflicts
}

@test "主機端缺少或空白 GROUP 時拒絕驗證與安裝，不查詢也不修改主機" {
    scenario required_group
}

@test "設定只讀鍵值，拒絕未知鍵、非法值與指令替換" {
    scenario validation_config
}

@test "一般使用者不能安裝、同步、檢查或移除" {
    scenario privileges
}

@test "list 顯示固定名稱、節點與實際讀寫權限，沒有設備時提示" {
    scenario listing
}

@test "只查 LDAP 群組與帳號，略過不明成員和低 UID，拒絕低 GID" {
    scenario ldap
}

@test "同步先原子寫入狀態再一次設定完整 ACL，無變動不重寫，空群組撤權" {
    scenario atomic
}

@test "每輪只查一次群組與成員，兩台設備同步授權與撤權" {
    scenario shared_group
}

@test "網域、快取、群組或前後連線檢查失敗時保留舊授權，兩台設備共用查詢結果" {
    scenario offline
}

@test "換群組後查詢失敗，即使設定保留也不沿用舊名單" {
    scenario changed_group_offline
}

@test "查詢失敗時只有資料未變的設備保留舊授權" {
    scenario changed_device_offline
}

@test "失敗起點、次數、時間倒退、預設七十二小時上限、保留與恢復紀錄" {
    scenario stale
}

@test "只同步完整的 udev 節點，開啟後名稱或設備號改變就略過" {
    scenario race
}

@test "apply 在查設備號與拿鎖之前先關閉同一個 inode 的權限" {
    scenario apply_ok
}

@test "apply 遇到設備號錯誤、狀態缺損或部分寫入失敗都回到 root 0600" {
    scenario apply_fail
}

@test "apply 拒絕符號連結、一般檔案與設備目錄外的路徑" {
    scenario invalid_node
}

@test "apply 等鎖最多十秒，逾時不讀狀態且維持關閉" {
    scenario timeout
}

@test "依 subuid 辨識擁有者，重複掃描不重報，送訊號前用 pidfd 重查" {
    scenario processes
}

@test "自動中斷先撤 ACL，逾期只擋新開，明確要求才中斷" {
    scenario auto_kill
}

@test "udev 先關權限再匯入介面號，IIO 固定名稱含介面號與節點編號" {
    scenario rules
}

@test "IIO 同步只授權設備群組，check 偵測權限異常，移除時還原且不動未登記設備" {
    scenario iio
}

@test "設備說明列出 IIO 節點與固定名稱格式" {
    local doc="$BATS_TEST_DIRNAME/../README.md"
    grep -Fq '/dev/iio:device' "$doc"
    grep -Eq 'lab-[^[:space:]]+-iio[^[:space:]]+-[^[:space:]]+' "$doc"
}

@test "安裝啟用服務與計時器，依序重載同步觸發，成員變動不重寫表和規則" {
    scenario installation
}

@test "只有標題列的空表可安裝並通過 check，重跑不改寫安裝檔案" {
    cd "$BATS_TEST_DIRNAME"
    python3 -B - rows <<'PY'
import os
from harness import call, epoch, lab, table

call("install")
assert lab.TABLE.read_bytes() == table.read_bytes()
call("check")
files = (lab.TABLE, lab.CONFIG, lab.RULES, lab.SERVICE, lab.TIMER)
for path in files:
    os.utime(path, (epoch, epoch))
call("install")
assert all(path.stat().st_mtime == epoch for path in files)
call("check")
PY
}

@test "移除最後一台設備後裝空表，撤權、中斷、還原節點並保留計時器" {
    scenario empty_last
}

@test "安裝時只換群組，依新成員調整 ACL 且不移除設備" {
    scenario install_group
}

@test "缺少指令或輸入錯誤不安裝，後段失敗不留下新增授權" {
    scenario preflight
}

@test "換表先撤權並依要求中斷，觸發新舊設備，同步清除刪除項目" {
    scenario deletion
}

@test "換表後觸發已移除設備時已還原訊號處理，觸發失敗只警告仍成功" {
    scenario add_failure
}

@test "完整移除先撤權並中斷，再清檔、停計時器、重載與觸發" {
    scenario removal
}

@test "check 唯讀檢查接線、上次同步、權限、規則、違規程序和重複設備" {
    scenario diagnostics
}

@test "apply 開啟後路徑被重用，只修改原先的 inode" {
    scenario reused
}

@test "清除群組快取接受結束碼 0 與 2，其餘視為查詢失敗" {
    scenario cache_codes
}

@test "同步鎖和狀態鎖新建與重用時都是 0600" {
    scenario lock_modes
}

@test "掃描以 statx DONT_SYNC 取得 fd 身分" {
    scenario no_sync_stat
}

@test "掃描隔離個別 PID 和 fd 的讀取錯誤並容忍無效編碼" {
    scenario scan_errors
}

@test "掃描排除 O_PATH、不明 subuid 擁有者和身分不符的節點" {
    scenario fd_identity
}

@test "同步、apply 和 check 核對 USB 實體，錯配不授權也不中斷" {
    scenario physical
}

@test "apply 依逾期策略、成功時間與設定檔決定授權" {
    scenario apply_guard
}

@test "apply 在設定與狀態群組不同時關閉節點" {
    scenario apply_group
}

@test "apply 只在目前表中同名設備整列與狀態一致時授權" {
    scenario apply_table
}

@test "apply 鎖內讀取狀態失敗時再次關閉節點" {
    scenario apply_lock
}

@test "狀態拒絕不完整的設備資料與未成功卻有授權的紀錄" {
    scenario state_schema
}

@test "同步、安裝和移除遇到損壞狀態先記錄並關閉所有節點" {
    scenario damaged_state
}

@test "logger 限時五秒，失敗後只寫標準錯誤且仍收回 ACL" {
    scenario logger_failure
}

@test "關閉節點逐步嘗試撤權並回報第一個錯誤" {
    scenario close_errors
}

@test "單一節點失敗仍記錄並中斷其他設備的違規程序" {
    scenario partial_reconcile
}

@test "群組查詢失敗時所有設備停用自動中斷，仍可明確要求中斷" {
    scenario failed_query
}

@test "SIGTERM 送出失敗立即關閉 pidfd，不等待也不送 SIGKILL" {
    scenario failed_term
}

@test "SIGKILL 後用 poll 等待多個 pidfd，合計最多五秒再重掃" {
    scenario kill_wait
}

@test "中斷後只對新程序再執行一輪並回報殘留" {
    scenario rescan
}

@test "查完所有 UID 再確認連線，略過名單改變才記錄" {
    scenario member_changes
}

@test "只觸發符合表的非集線器 USB 實體路徑" {
    scenario targeted_trigger
}

@test "check 回報已接上卻缺少 LAB_DEVICE 標記的設備" {
    scenario unmarked
}

@test "remove-all 設定損壞時停止，表仍在但設定缺失時以 block 移除" {
    scenario remove_missing_config
}

@test "群組從未同步成功時 check 回報失敗，同步成功後通過" {
    scenario never_synced
}

@test "完整移除失敗可重跑，容許缺表和額外檔案" {
    scenario retry_remove
}

@test "安裝收到 SIGTERM 或 SIGHUP 時回復並還原訊號處理" {
    scenario rollback_signals
}

@test "安裝回復各步失敗仍繼續並保留原始錯誤" {
    scenario rollback_errors
}
