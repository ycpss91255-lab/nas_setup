#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"
    mkdir -p "$T/bin"
    printf '#!/bin/sh\n[ -z "$LOGGER_SLEEP" ] || sleep "$LOGGER_SLEEP"\nprintf "%%s\\n" "$*" >> "%s/sent"\n' "$T" > "$T/bin/logger"
    chmod +x "$T/bin/logger"
    PATH="$T/bin:$PATH"
    export WIFI_LOG_STATE="$T/state" WIFI_LOG_NOW=1000000
}

teardown() {
    chmod -R u+w "$T" 2>/dev/null || true
    rm -rf "$T"
}

log() { sh /repo/radius/conf/wifi-log.sh 192.0.2.9 514 5 10 "$@"; }
fail() { log fail "$1" wifi_ap "${2:-02-00-00-00-00-01}"; }
sent() { cat "$T/sent" 2>/dev/null || true; }
alerts() { sent | grep -c -- '--priority authpriv.err' || true; }

@test "每次登入都送一行，成功 info、失敗 notice,外層拒絕 notice" {
    log ok member wifi_ap 02-00-00-00-00-01
    fail member
    log outer anonymous wifi_ap 02-00-00-00-00-01
    [ "$(sent | sed -n 1p)" = "--rfc3164 --tcp --server 192.0.2.9 --port 514 --tag wifi-radius --priority authpriv.info -- Login OK: [member] (client wifi_ap cli 02-00-00-00-00-01)" ]
    [ "$(sent | sed -n 2p)" = "--rfc3164 --tcp --server 192.0.2.9 --port 514 --tag wifi-radius --priority authpriv.notice -- Login incorrect: [member] (client wifi_ap cli 02-00-00-00-00-01)" ]
    [ "$(sent | sed -n 3p)" = "--rfc3164 --tcp --server 192.0.2.9 --port 514 --tag wifi-radius --priority authpriv.notice -- Login incorrect: [anonymous] (client wifi_ap cli 02-00-00-00-00-01)" ]
}

@test "同一帳號連續失敗第 6 次送一筆 err,之後同一段時間內不再送" {
    for i in 1 2 3 4 5; do fail member "02-00-00-00-00-0$i"; done
    [ "$(alerts)" = 0 ]
    fail member 02-00-00-00-00-06
    [ "$(alerts)" = 1 ]
    sent | grep -qxF -- "--rfc3164 --tcp --server 192.0.2.9 --port 514 --tag wifi-radius --priority authpriv.err -- repeated login failures: [member] count=6 within 10m (client wifi_ap cli 02-00-00-00-00-06)"
    fail member 02-00-00-00-00-07
    fail member 02-00-00-00-00-08
    [ "$(alerts)" = 1 ]
}

@test "帳號成功登入後重新計算" {
    for i in 1 2 3 4 5; do fail member "02-00-00-00-00-0$i"; done
    log ok member wifi_ap 02-00-00-00-00-09
    fail member 02-00-00-00-00-09
    [ "$(alerts)" = 0 ]
}

@test "超過時間範圍後重新計算，下一段時間可以再送" {
    for i in 1 2 3 4 5; do fail member "02-00-00-00-00-0$i"; done
    WIFI_LOG_NOW=$((1000000 + 601)) fail member 02-00-00-00-00-06
    [ "$(alerts)" = 0 ]
    for i in 1 2 3 4 5; do WIFI_LOG_NOW=$((1000000 + 602)) fail member "02-00-00-00-00-1$i"; done
    [ "$(alerts)" = 1 ]
}

@test "同一台裝置試不同帳號，第 6 次失敗送一筆 err,其他帳號成功不會重新計算" {
    for u in a1 a2 a3; do fail "$u"; done
    log ok a4 wifi_ap 02-00-00-00-00-01
    for u in a5 a6; do fail "$u"; done
    [ "$(alerts)" = 0 ]
    fail a7
    [ "$(alerts)" = 1 ]
    sent | grep -qxF -- "--rfc3164 --tcp --server 192.0.2.9 --port 514 --tag wifi-radius --priority authpriv.err -- repeated login failures from device: cli 02-00-00-00-00-01 count=6 within 10m (client wifi_ap last [a7])"
    fail a8
    [ "$(alerts)" = 1 ]
}

@test "外層拒絕(沒有進到帳密檢查)不計次" {
    for i in 1 2 3 4 5 6 7; do log outer anonymous wifi_ap 02-00-00-00-00-01; done
    [ "$(alerts)" = 0 ]
}

@test "MAC 是 <invalid> 時不算裝置次數" {
    for u in a1 a2 a3 a4 a5 a6 a7; do fail "$u" '<invalid>'; done
    [ "$(alerts)" = 0 ]
}

@test "同時很多個失敗，只送一筆帳號的 err,次數正確" {
    for i in $(seq 12); do fail member "02-00-00-00-01-$(printf %02d "$i")" & done
    wait
    [ "$(sent | grep -c 'Login incorrect: \[member\]')" = 12 ]
    [ "$(sent | grep -c 'repeated login failures: \[member\]')" = 1 ]
}

@test "記錄次數的資料夾不能寫時，照樣送一般紀錄，不會失敗" {
    touch "$WIFI_LOG_STATE"
    run fail member
    [ "$status" -eq 0 ]
    [ "$(sent | grep -c 'Login incorrect: \[member\]')" = 1 ]
}

@test "Syslog 伺服器沒有回應時，最多等 5 秒就放棄" {
    start=$(date +%s)
    LOGGER_SLEEP=30 run fail member
    [ "$status" -eq 0 ]
    [ $(($(date +%s) - start)) -le 8 ]
}
