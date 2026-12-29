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
