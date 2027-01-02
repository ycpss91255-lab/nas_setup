#!/usr/bin/env bats

render() {
    run bash -c 'source /repo/syslog/install-syslog.sh; render_conf nas.example 514'
}

@test "render_conf:brcmfmac 換頻道失敗(reason -52)不送 NAS" {
    render
    [ "$status" -eq 0 ]
    [[ "$output" == *'not ($programname == "kernel" and $msg contains "brcmf_set_channel: set chanspec" and $msg contains "fail, reason -52")'* ]]
}

@test "render_conf:kern 其他 Err 照常送出,不整個擋掉 kernel" {
    render
    [[ "$output" != *'not ($programname == "kernel")'* ]]
    [[ "$output" == *'$syslogseverity <= 4'* ]]
}

@test "重試錯誤只留本機，保留恢復與無限重試" {
    render
    [[ "$output" == *'not ($programname == "rsyslogd" and ('*'$msg contains "cannot resolve hostname"'*'$msg contains "seems to have closed connection"'* ]]
    [[ "$output" == *"omfwd' resumed"*'action.resumeRetryCount="-1"'* ]]
    [[ "$output" != *reportSuspension* ]]
}

@test "rasdaemon 只排除兩種 extlog 訊息" {
    render
    [[ "$output" == *'not ($programname == "rasdaemon" and ('*"Can't get traces from ras:extlog_mem_event"*'or $msg contains '*"Can't get ras:extlog_mem_event traces\"))"* ]]
    [[ "$output" != *mc_event* && "$output" != *aer_event* ]]
}

@test "kernel 的 ACPI AE_ALREADY_EXISTS 只留本機，其他 ACPI 錯誤照常送" {
    render
    [[ "$output" == *'not ($programname == "kernel" and $msg contains "ACPI" and $msg contains "AE_ALREADY_EXISTS")'* ]]
    [[ "$output" != *'not ($programname == "kernel" and $msg contains "ACPI")'* ]]
}

@test "kernel 內容是空白的紀錄只留本機" {
    render
    [[ "$output" == *'not ($programname == "kernel" and ltrim($msg) == "")'* ]]
}

@test "兩段佇列每次都只處理 1 筆" {
    render
    [ "$(grep -o 'queue.dequeueBatchSize="[0-9]*"' <<<"$output")" = $'queue.dequeueBatchSize="1"\nqueue.dequeueBatchSize="1"' ]
}
