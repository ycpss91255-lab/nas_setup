#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"
}

teardown() {
    rm -rf "$T"
}

@test "zabbix-syslog:清掉七天前的限流紀錄，仍送出長期問題的恢復通知" {
    export ZABBIX_SYSLOG_STATE="$T/state"
    mkdir "$T/bin"
    printf '%s\n' '#!/bin/bash' 'echo "$6"' > "$T/bin/timeout"
    chmod +x "$T/bin/timeout"
    PATH="$T/bin:$PATH"
    script="$BATS_TEST_DIRNAME/../zabbix/alertscripts/zabbix-syslog.sh"
    bash "$script" 192.0.2.2 514 600 +08:00 PROBLEM $'event=1\ntrigger_id=2'
    touch -d '8 days ago' "$ZABBIX_SYSLOG_STATE"/{event-1,trigger-2}
    bash "$script" 192.0.2.2 514 600 +08:00 PROBLEM $'event=3\ntrigger_id=4'
    [ ! -e "$ZABBIX_SYSLOG_STATE/trigger-2" ]
    run bash "$script" 192.0.2.2 514 600 +08:00 RECOVERY $'event=1\ntrigger_id=2'
    [ "$status" -eq 0 ]
    [[ "$output" == *"zabbix-alert: Monitoring recovered: "*"(event 1) resolved at "* ]]
    [ ! -e "$ZABBIX_SYSLOG_STATE/event-1" ]
}
