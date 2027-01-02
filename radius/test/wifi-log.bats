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

log() { sh /repo/radius/conf/wifi-log.sh 192.0.2.9 514 5 10 3 "$@"; }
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
    sent | grep -qxF -- "--rfc3164 --tcp --server 192.0.2.9 --port 514 --tag wifi-radius --priority authpriv.err -- Wi-Fi login failures: account member failed 6 times in 10 min (AP wifi_ap, device 02-00-00-00-00-06)."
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
    sent | grep -qxF -- "--rfc3164 --tcp --server 192.0.2.9 --port 514 --tag wifi-radius --priority authpriv.err -- Wi-Fi login failures: device 02-00-00-00-00-01 failed 6 times in 10 min, last account a7 (AP wifi_ap)."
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
    [ "$(sent | grep -c 'Wi-Fi login failures: account member failed ')" = 1 ]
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

@test "不存在的帳號只算裝置次數，不算帳號次數" {
    for i in 1 2 3 4 5 6 7; do log unknown nobody wifi_ap "02-00-00-00-00-0$i"; done
    [ "$(alerts)" = 0 ]
    [ "$(sent | grep -c 'Login incorrect: \[nobody\]')" = 7 ]
    for i in 1 2 3 4 5 6; do log unknown "nobody$i" wifi_ap 02-00-00-00-00-aa; done
    [ "$(alerts)" = 1 ]
    sent | grep -qF 'Wi-Fi login failures: device 02-00-00-00-00-aa failed 6 times in 10 min'
}

@test "帳號是 <invalid> 時不算帳號次數" {
    for i in 1 2 3 4 5 6 7; do fail '<invalid>' "02-00-00-00-00-0$i"; done
    [ "$(alerts)" = 0 ]
}

@test "帳號的 err 每段時間最多 3 筆，超過送一筆暫停通知，靜默事件只記 Notice 且不寄摘要或恢復信" {
    for u in u1 u2 u3 u4 u5; do
        for i in 1 2 3 4 5 6; do fail "$u" "02-00-00-00-$u-0$i"; done
    done
    [ "$(sent | grep -- authpriv.err | grep -c 'Wi-Fi login failures: account ')" = 3 ]
    [ "$(sent | grep -- '--priority authpriv.err' | grep -cF "Wi-Fi alerts paused: further account alerts suppressed until $(date -d @1000600 +%H:%M) (limit 3 per 10 min).")" = 1 ]
    [ "$(alerts)" = 4 ]
    [ "$(sent | grep -cF -- '--priority authpriv.notice -- Wi-Fi login failures: account u')" = 2 ]
    [ ! -e "$WIFI_LOG_STATE/g-account-names" ]
    export WIFI_LOG_NOW=1000601
    for i in 1 2 3 4 5 6; do fail u4 "other$i"; done
    log ok u4 wifi_ap other
    [ "$(alerts)" = 4 ]
    [ "$(sent | grep -c 'Wi-Fi alert summary' || true)" = 0 ]
    for i in 1 2 3 4 5 6; do fail u6 "02-00-00-00-u6-0$i"; done
    [ "$(alerts)" = 5 ]
    sent | grep -qF 'Wi-Fi login failures: account u6'
}

@test "第一筆被壓下的通知，stderr 沒有輸出" {
    for u in u1 u2 u3 u4; do
        for i in 1 2 3 4 5 6; do fail "$u" "02-00-00-00-0${u#u}-0$i"; done
    done 2> "$T/err"
    [ "$(sent | grep -c 'Wi-Fi alerts paused')" = 1 ]
    cat "$T/err"
    [ ! -s "$T/err" ]
}

@test "裝置的 err 另外計算，不會用掉帳號的額度" {
    for m in 1 2 3 4; do
        for i in 1 2 3 4 5 6; do log unknown "x$m$i" wifi_ap "02-00-00-00-0$m-aa"; done
    done
    [ "$(sent | grep -- authpriv.err | grep -c 'Wi-Fi login failures: device ')" = 3 ]
    [ "$(sent | grep -cF "Wi-Fi alerts paused: further device alerts suppressed until $(date -d @1000600 +%H:%M) (limit 3 per 10 min).")" = 1 ]
    for i in 1 2 3 4 5 6 7; do fail realuser "02-00-00-00-77-0$i"; done
    sent | grep -- '--priority authpriv.err' | grep -qF 'Wi-Fi login failures: account realuser failed 6 times in 10 min'
}

@test "裝置的計數檔太多時先刪最舊的，帳號還是能送 err" {
    mkdir -p "$WIFI_LOG_STATE"
    (cd "$WIFI_LOG_STATE" && seq 2000 | sed 's/^/d-/' | xargs touch -d '-1 min')
    for i in 1 2 3 4 5 6; do fail member "02-00-00-00-00-0$i"; done
    sent | grep -- '--priority authpriv.err' | grep -qF 'Wi-Fi login failures: account member failed 6 times in 10 min'
    [ "$(find "$WIFI_LOG_STATE" -name 'd-*' | wc -l)" -le 1500 ]
}

@test "計數檔寫不進去時送一筆 notice" {
    mkdir -p "$WIFI_LOG_STATE/a-$(printf %s member | sha256sum | cut -c1-64)"
    fail member
    sent | grep -qF -- '--priority authpriv.notice -- login failure counter storage full: [member]'
}

@test "很長的帳號也能計次" {
    long="$(printf 'a%.0s' $(seq 300))"
    for i in 1 2 3 4 5 6; do fail "$long" "02-00-00-00-00-0$i"; done
    [ "$(alerts)" = 1 ]
    [ "$(find "$WIFI_LOG_STATE" -name 'a-*' | xargs -n1 basename | awk '{print length($0)}')" = 66 ]
}

@test "鎖不到時送一筆 notice 說明這次沒有計次" {
    mkdir -p "$WIFI_LOG_STATE"
    flock "$WIFI_LOG_STATE/lock" sleep 5 &
    sleep 0.5
    fail member
    wait
    sent | grep -qF -- '--priority authpriv.notice -- login failure counter skipped'
}

@test "狀態目錄可寫但 lock 開不起來時，照常記錄登入失敗並送一筆 notice，不計次" {
    mkdir -p "$WIFI_LOG_STATE/lock"
    [ -w "$WIFI_LOG_STATE" ]
    rc=0
    fail member 2>"$T/err" || rc=$?
    [ "$rc" -eq 0 ]
    [ ! -s "$T/err" ]
    [ "$(sent | wc -l)" -eq 2 ]
    sent | grep -qF -- '--priority authpriv.notice -- Login incorrect: [member] (client wifi_ap cli 02-00-00-00-00-01)'
    sent | grep -qF -- '--priority authpriv.notice -- login failure counter skipped: [member] (client wifi_ap cli 02-00-00-00-00-01)'
    [ -z "$(find "$WIFI_LOG_STATE" -name '[ad]-*')" ]
}

@test "超過時間範圍的計數檔會被刪掉" {
    mkdir -p "$WIFI_LOG_STATE"
    touch -d '-20 min' "$WIFI_LOG_STATE/a-old" "$WIFI_LOG_STATE/d-old"
    touch -d '-5 min' "$WIFI_LOG_STATE/a-recent"
    fail member
    [ ! -e "$WIFI_LOG_STATE/a-old" ]
    [ ! -e "$WIFI_LOG_STATE/d-old" ]
    [ -e "$WIFI_LOG_STATE/a-recent" ]
}

@test "不在白名單:擋下時送 notice,只記錄時也送 notice,都不算失敗次數、不送 err" {
    for i in 1 2 3 4 5 6 7; do log macdeny anonymous wifi_ap 02-00-00-00-00-0E; done
    log macreport anonymous wifi_ap 02-00-00-00-00-0F
    [ "$(sent | sed -n 1p)" = "--rfc3164 --tcp --server 192.0.2.9 --port 514 --tag wifi-radius --priority authpriv.notice -- Login rejected, device not in Wi-Fi allowlist: [anonymous] (client wifi_ap cli 02-00-00-00-00-0E)" ]
    [ "$(sent | sed -n 8p)" = "--rfc3164 --tcp --server 192.0.2.9 --port 514 --tag wifi-radius --priority authpriv.notice -- Device not in Wi-Fi allowlist (report only, allowed): [anonymous] (client wifi_ap cli 02-00-00-00-00-0F)" ]
    [ "$(alerts)" = 0 ]
    [ ! -e "$T/state/lock" ]
}

@test "裝置或帳號無法辨識時，信裡寫無法辨識" {
    for i in 1 2 3 4 5 6; do log fail member wifi_ap '<invalid>'; done
    sent | grep -qxF -- "--rfc3164 --tcp --server 192.0.2.9 --port 514 --tag wifi-radius --priority authpriv.err -- Wi-Fi login failures: account member failed 6 times in 10 min (AP wifi_ap, device unknown)."
    for i in 1 2 3 4 5 6; do log fail '<invalid>' wifi_ap 02-00-00-00-00-0a; done
    sent | grep -qxF -- "--rfc3164 --tcp --server 192.0.2.9 --port 514 --tag wifi-radius --priority authpriv.err -- Wi-Fi login failures: device 02-00-00-00-00-0a failed 6 times in 10 min, last account unknown (AP wifi_ap)."
}

six() { for i in 1 2 3 4 5 6; do fail "$1" "$2"; done; }

@test "同時超過只寄一封，跨時段不重寄，只有連結的裝置成功才寄一次恢復信" {
    export TZ=Asia/Taipei
    fail member phone
    export WIFI_LOG_NOW=1000060
    for i in 1 2 3 4 5; do fail member phone; done
    [ "$(alerts)" = 1 ]
    sent | grep -qF -- '--priority authpriv.err -- Wi-Fi login failures: account member on device phone failed 6 times in 10 min (AP wifi_ap).'
    export WIFI_LOG_NOW=1000660
    log ok member wifi_ap laptop
    six member phone
    [ "$(alerts)" = 1 ]
    log ok member wifi_ap phone
    log ok member wifi_ap phone
    [ "$(alerts)" = 2 ]
    sent | grep -qF -- "--priority authpriv.err -- Wi-Fi login recovered at $(date -d @1000660 '+%Y-%m-%d %H:%M'): account member on device phone (failing since $(date -d @1000000 '+%Y-%m-%d %H:%M'))."
    six member phone
    [ "$(alerts)" = 3 ]
}

@test "只連結帳號時可從任一裝置恢復" {
    for i in 1 2 3 4 5 6; do fail member "phone$i"; done
    log ok member wifi_ap laptop
    [ "$(alerts)" = 2 ]
    sent | grep -qF 'account member on device laptop (failing since'
}

@test "先連結帳號再加入裝置和另一帳號，恢復清除所有連結和計數" {
    for i in 1 2 3 4 5 6; do fail member "phone$i"; done
    six member tablet
    six other tablet
    log ok member wifi_ap laptop
    six other phone
    [ "$(alerts)" = 1 ]
    log ok other wifi_ap phone
    [ "$(alerts)" = 2 ]
    fail other tablet
    fail member phone
    [ "$(alerts)" = 2 ]
    six other tablet
    [ "$(alerts)" = 3 ]
}

@test "最後失敗滿一天靜默結束，清理保留有新失敗的事件" {
    six old phone
    six active tablet
    WIFI_LOG_NOW=1086399 fail active tablet
    export WIFI_LOG_NOW=1086400
    log ok old wifi_ap phone
    [ "$(alerts)" = 2 ]
    log ok active wifi_ap tablet
    [ "$(alerts)" = 3 ]
    sent | grep -qF 'account active on device tablet (failing since'
    six old phone
    [ "$(alerts)" = 4 ]
}

@test "最近失敗的帳號成功會清除裝置計數" {
    for u in a b c d e; do fail "$u" phone; done
    log ok e wifi_ap phone
    fail f phone
    [ "$(alerts)" = 0 ]
}

@test "同一裝置和帳號並行失敗只開一個事件" {
    for i in $(seq 12); do fail member phone & done
    wait
    [ "$(sent | grep -c 'Login incorrect')" = 12 ]
    [ "$(alerts)" = 1 ]
    log ok member wifi_ap phone
    [ "$(alerts)" = 2 ]
}

@test "合併事件只用帳號額度，裝置額度獨立" {
    for i in a b c d; do six "$i" "$i"; done
    [ "$(alerts)" = 4 ]
    sent | grep -qF 'Wi-Fi alerts paused: further account'
    for u in a b c d e f; do log unknown "$u" wifi_ap phone; done
    [ "$(alerts)" = 5 ]
    log ok d wifi_ap d
    [ "$(alerts)" = 5 ]
    log ok real wifi_ap phone
    [ "$(alerts)" = 6 ]
}

@test "事件數達上限仍保留進行中的事件，空出位置才再開事件" {
    six member phone
    for i in $(seq 129); do
        fail "user$i" "dev$i"
        sh /repo/radius/conf/wifi-log.sh 192.0.2.9 514 1 10 200 fail "user$i" wifi_ap "dev$i"
    done
    [ "$(find "$WIFI_LOG_STATE" -name 'e-*' | wc -l)" = 128 ]
    [ "$(alerts)" = 128 ]
    log ok member wifi_ap phone
    [ "$(alerts)" = 129 ]
    sent | grep -qF 'account member on device phone (failing since'
    sh /repo/radius/conf/wifi-log.sh 192.0.2.9 514 1 10 200 fail user129 wifi_ap dev129
    [ "$(alerts)" = 130 ]
}

@test "清掉過期計數仍可恢復，帳號計數檔有上限" {
    six member phone
    touch -d '-20 min' "$WIFI_LOG_STATE"/[ad]-*
    (cd "$WIFI_LOG_STATE" && seq 300 | sed 's/^/a-/' | xargs touch)
    fail other laptop
    [ "$(find "$WIFI_LOG_STATE" -name 'a-*' | wc -l)" -le 256 ]
    log ok member wifi_ap phone
    [ "$(alerts)" = 2 ]
}

@test "熱替換讀取舊計數且清掉舊名單" {
    mkdir -p "$WIFI_LOG_STATE"
    printf '5 1000000 0\n' > "$WIFI_LOG_STATE/a-$(printf %s member | sha256sum | cut -c1-64)"
    touch "$WIFI_LOG_STATE/g-account-names" "$WIFI_LOG_STATE/g-device-names"
    fail member phone
    log ok member wifi_ap laptop
    [ "$(alerts)" = 2 ]
    [ ! -e "$WIFI_LOG_STATE/g-account-names" ]
    [ ! -e "$WIFI_LOG_STATE/g-device-names" ]
}

@test "單一事件的連結額滿時保留原有連結並記錄 Notice" {
    six member phone
    event="$(find "$WIFI_LOG_STATE" -name 'e-*' -type f)"
    [ -f "$event" ]
    read -r record < "$event"
    {
        printf '%s' "$record"
        for i in $(seq 58); do printf ' d-%064d' "$i"; done
        printf '\n'
    } > "$event"
    six member tablet
    [ "$(wc -c < "$event")" -le 4096 ]
    sent | grep -qF -- '--priority authpriv.notice -- login failure counter storage full'
    log ok member wifi_ap tablet
    [ "$(alerts)" = 1 ]
    log ok member wifi_ap phone
    [ "$(alerts)" = 2 ]
}
