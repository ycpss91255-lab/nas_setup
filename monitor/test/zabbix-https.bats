#!/usr/bin/env bats

ports() { awk '/^    ports:/ {p=1; next} p && /^      - / {print; next} {p=0}' /repo/monitor/zabbix/compose.yaml; }

@test "compose 發布的埠都只聽 127.0.0.1" {
    ports
    [ -n "$(ports)" ]
    [ -z "$(ports | grep -vE '^ +- "127\.0\.0\.1:')" ]
}
