#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"
    D="$S/nas/expiry"
    mkdir -p "$D" "$S/bin"
    cp "${BATS_TEST_DIRNAME}/../expiry-reminder.sh" "$D/"
    printf 'SYSLOG_HOST=127.0.0.1\nSYSLOG_PORT=5515\n' > "$D/expiry-reminder.conf"
    : > "$S/syslog"
    python3 -c '
import socket, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", 5515)); s.listen(5)
open(sys.argv[1] + "/ready", "w").close()
with open(sys.argv[1] + "/syslog", "ab") as f:
    while True:
        c, _ = s.accept()
        while True:
            b = c.recv(4096)
            if not b:
                break
            f.write(b); f.flush()
        c.close()
' "$S" 3>&- & LPID=$!
    for _ in $(seq 50); do [ -e "$S/ready" ] && break; sleep 0.1; done
}

teardown() {
    kill "$LPID" 2>/dev/null || true
    rm -rf "$S"
}

items() { printf '%s\n' "$@" > "$D/expiry-items.conf"; }

run_on() {
    EXPIRY_TODAY="$1" run bash "$D/expiry-reminder.sh"
    sleep 0.3
}

sent() { grep -c 'expiry-reminder: ' "$S/syslog" || true; }

recoveries() {
    grep -Ec '^<27>.* expiry-reminder: Expiry reminder: the item list is back \(missing or empty since [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}, recovered [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}\)\.$' "$S/syslog" || true
}

recovered() {
    grep -q "the item list is back (missing or empty since $1 [0-9:]*, recovered $2 [0-9:]*)" "$S/syslog"
}

list_errors() {
    grep -c '^<27>.* expiry-reminder: Expiry reminder: the item list is missing or empty\.$' "$S/syslog" || true
}

@test "expiry-reminder:清單不存在只送一次 Err，恢復時再送一次含兩個時間，再遺失才重送" {
    run_on 2030-01-01
    [ "$(list_errors)" -eq 1 ]
    run_on 2030-01-02
    [ "$(sent)" -eq 1 ]
    items 'later-item|2030-06-01'
    run_on 2030-01-03
    [ "$(sent)" -eq 2 ]
    [ "$(recoveries)" -eq 1 ]
    recovered 2030-01-01 2030-01-03
    run_on 2030-01-03
    [ "$(sent)" -eq 2 ]
    rm "$D/expiry-items.conf"
    run_on 2030-01-04
    [ "$(list_errors)" -eq 2 ]
    [ "$(sent)" -eq 3 ]
}

@test "expiry-reminder:連結斷掉只送一次 Err，還原檔案後可再次偵測" {
    ln -s "$S/expiry-items.conf" "$D/expiry-items.conf"
    run_on 2030-01-01
    [ "$(list_errors)" -eq 1 ]
    run_on 2030-01-02
    [ "$(sent)" -eq 1 ]
    items 'past-item|2029-12-31'
    run_on 2030-01-03
    [ "$(sent)" -eq 2 ]
    recovered 2030-01-01 2030-01-03
    rm "$S/expiry-items.conf"
    run_on 2030-01-04
    [ "$(list_errors)" -eq 2 ]
    [ "$(sent)" -eq 3 ]
}

@test "expiry-reminder:只有註解、空行與無效項目時只送一次 Err" {
    items '#example-item|2030-01-31' '' 'no-date' 'bad-item|2030-02-30' '  |2030-01-31'
    run_on 2030-01-01
    [ "$(list_errors)" -eq 1 ]
    run_on 2030-01-02
    [ "$(sent)" -eq 1 ]
}

@test "expiry-reminder:恢復通知送不出去時保留發生時間，下次補送一次" {
    run_on 2030-01-01
    items 'later-item|2030-06-01'
    sed -i 's/^SYSLOG_PORT=.*/SYSLOG_PORT=5599/' "$D/expiry-reminder.conf"
    run_on 2030-01-02
    [ "$(recoveries)" -eq 0 ]
    sed -i 's/^SYSLOG_PORT=.*/SYSLOG_PORT=5515/' "$D/expiry-reminder.conf"
    run_on 2030-01-03
    [ "$(recoveries)" -eq 1 ]
    recovered 2030-01-01 2030-01-02
    run_on 2030-01-04
    [ "$(sent)" -eq 2 ]
}

@test "expiry-reminder:遺失通知送不出去時保留第一次發生時間" {
    sed -i 's/^SYSLOG_PORT=.*/SYSLOG_PORT=5599/' "$D/expiry-reminder.conf"
    run_on 2030-01-01
    [ "$(sent)" -eq 0 ]
    sed -i 's/^SYSLOG_PORT=.*/SYSLOG_PORT=5515/' "$D/expiry-reminder.conf"
    run_on 2030-01-02
    [ "$(list_errors)" -eq 1 ]
    items 'later-item|2030-06-01'
    run_on 2030-01-03
    recovered 2030-01-01 2030-01-03
    [ "$(sent)" -eq 2 ]
}

@test "expiry-reminder:遺失通知還沒送出就恢復，仍寄含兩個時間的恢復通知" {
    sed -i 's/^SYSLOG_PORT=.*/SYSLOG_PORT=5599/' "$D/expiry-reminder.conf"
    run_on 2030-01-01
    sed -i 's/^SYSLOG_PORT=.*/SYSLOG_PORT=5515/' "$D/expiry-reminder.conf"
    items 'later-item|2030-06-01'
    run_on 2030-01-02
    recovered 2030-01-01 2030-01-02
    [ "$(sent)" -eq 1 ]
}

@test "expiry-reminder:恢復通知未送出時清單又遺失，先補恢復通知再報新的遺失" {
    run_on 2030-01-01
    items 'later-item|2030-06-01'
    sed -i 's/^SYSLOG_PORT=.*/SYSLOG_PORT=5599/' "$D/expiry-reminder.conf"
    run_on 2030-01-02
    rm "$D/expiry-items.conf"
    sed -i 's/^SYSLOG_PORT=.*/SYSLOG_PORT=5515/' "$D/expiry-reminder.conf"
    run_on 2030-01-03
    recovered 2030-01-01 2030-01-02
    [ "$(list_errors)" -eq 2 ]
    [ "$(sent)" -eq 3 ]
}

@test "expiry-reminder:恢復通知送不出去期間清單再遺失，併成同一次，恢復時間用最後一次" {
    run_on 2030-01-01
    items 'later-item|2030-06-01'
    sed -i 's/^SYSLOG_PORT=.*/SYSLOG_PORT=5599/' "$D/expiry-reminder.conf"
    run_on 2030-01-02
    rm "$D/expiry-items.conf"
    run_on 2030-01-03
    items 'later-item|2030-06-01'
    sed -i 's/^SYSLOG_PORT=.*/SYSLOG_PORT=5515/' "$D/expiry-reminder.conf"
    run_on 2030-01-04
    recovered 2030-01-01 2030-01-04
    [ "$(recoveries)" -eq 1 ]
    [ "$(sent)" -eq 2 ]
}

@test "expiry-reminder:剩 30 天寄一封 Err,同一天和隔天重跑不再寄" {
    items 'example-item|2030-01-31'
    run_on 2030-01-01
    [ "$status" -eq 0 ]
    grep -q '^<27>.* expiry-reminder: example-item expires on 2030-01-31 (30 days left)\.$' "$S/syslog"
    [ "$(sent)" -eq 1 ]
    run_on 2030-01-01
    run_on 2030-01-02
    [ "$(sent)" -eq 1 ]
}

@test "expiry-reminder:剩 31 天不寄、已過期不寄" {
    items 'example-item|2030-02-01' 'other-item|2029-12-31'
    run_on 2030-01-01
    [ "$status" -eq 0 ]
    [ "$(sent)" -eq 0 ]
}

@test "expiry-reminder:30 天寄過後，剩 15 天再寄一封，重跑不再寄" {
    items 'example-item|2030-01-31'
    run_on 2030-01-01
    run_on 2030-01-15
    [ "$(sent)" -eq 1 ]
    run_on 2030-01-16
    grep -q '^<27>.* expiry-reminder: example-item expires on 2030-01-31 (15 days left)\.$' "$S/syslog"
    [ "$(sent)" -eq 2 ]
    run_on 2030-01-16
    run_on 2030-01-20
    [ "$(sent)" -eq 2 ]
}

@test "expiry-reminder:漏跑時剩 29 天補寄 30 天那封，只寄一次" {
    items 'example-item|2030-01-31'
    run_on 2030-01-02
    grep -q 'expiry-reminder: example-item expires on 2030-01-31 (29 days left)\.$' "$S/syslog"
    [ "$(sent)" -eq 1 ]
    run_on 2030-01-03
    [ "$(sent)" -eq 1 ]
}

@test "expiry-reminder:第一次看到時只剩 10 天，只寄一封" {
    items 'example-item|2030-01-11'
    run_on 2030-01-01
    grep -q 'expiry-reminder: example-item expires on 2030-01-11 (10 days left)\.$' "$S/syslog"
    [ "$(sent)" -eq 1 ]
    run_on 2030-01-02
    [ "$(sent)" -eq 1 ]
}

@test "expiry-reminder:到期日改了重新計算" {
    items 'example-item|2030-01-31'
    run_on 2030-01-01
    [ "$(sent)" -eq 1 ]
    items 'example-item|2030-02-10'
    run_on 2030-01-05
    [ "$(sent)" -eq 1 ]
    run_on 2030-01-11
    grep -q 'expiry-reminder: example-item expires on 2030-02-10 (30 days left)\.$' "$S/syslog"
    [ "$(sent)" -eq 2 ]
}

@test "expiry-reminder:寄過後那一行暫時無效或移除，改回原樣不再寄" {
    items 'example-item|2030-01-31'
    run_on 2030-01-01
    [ "$(sent)" -eq 1 ]
    items '#example-item|2030-01-31'
    run_on 2030-01-02
    [ "$(list_errors)" -eq 1 ]
    items 'example-item|2030-01-31'
    run_on 2030-01-03
    [ "$(sent)" -eq 3 ]
    [ "$(recoveries)" -eq 1 ]
    items 'other-item|2030-06-01'
    run_on 2030-01-04
    items 'example-item|2030-01-31'
    run_on 2030-01-05
    [ "$(sent)" -eq 3 ]
}

@test "expiry-reminder:多個項目各自計算" {
    items 'example-item|2030-01-31' 'other-item|2030-01-16' 'later-item|2030-06-01'
    run_on 2030-01-01
    grep -q 'example-item expires on 2030-01-31 (30 days left)' "$S/syslog"
    grep -q 'other-item expires on 2030-01-16 (15 days left)' "$S/syslog"
    [ "$(sent)" -eq 2 ]
}

@test "expiry-reminder:格式錯誤的行不影響其他項目，也不寄 Err" {
    printf '%s\n' '# comment' '' 'bad-item|2030-13-45' 'no-date' 'example-item|2030-01-31' > "$D/expiry-items.conf"
    printf 'last-item|2030-01-16' >> "$D/expiry-items.conf"
    run_on 2030-01-01
    [ "$status" -eq 0 ]
    grep -q 'example-item expires on 2030-01-31 (30 days left)' "$S/syslog"
    grep -q 'last-item expires on 2030-01-16 (15 days left)' "$S/syslog"
    ! grep -q '^<27>.*bad-item' "$S/syslog" || false
    ! grep -q '^<27>.*no-date' "$S/syslog"
}

@test "expiry-reminder:送不出去時不記錄，下次執行再寄" {
    items 'example-item|2030-01-31'
    sed -i 's/^SYSLOG_PORT=.*/SYSLOG_PORT=5599/' "$D/expiry-reminder.conf"
    run_on 2030-01-01
    [ "$(sent)" -eq 0 ]
    sed -i 's/^SYSLOG_PORT=.*/SYSLOG_PORT=5515/' "$D/expiry-reminder.conf"
    run_on 2030-01-02
    grep -q 'example-item expires on 2030-01-31 (29 days left)' "$S/syslog"
    [ "$(sent)" -eq 1 ]
}

@test "expiry-reminder:同時執行兩次只寄一封" {
    items 'example-item|2030-01-31'
    printf '#!/bin/bash\nsleep 1\necho test-host\n' > "$S/bin/hostname"
    chmod +x "$S/bin/hostname"
    PATH="$S/bin:$PATH" EXPIRY_TODAY=2030-01-01 bash "$D/expiry-reminder.sh" & P1=$!
    PATH="$S/bin:$PATH" EXPIRY_TODAY=2030-01-01 bash "$D/expiry-reminder.sh" & P2=$!
    wait "$P1" "$P2"
    sleep 0.3
    [ "$(sent)" -eq 1 ]
}

@test "expiry-reminder:寄出後中途被中斷，下次不重複寄已寄的" {
    items 'example-item|2030-01-31' 'other-item|2030-01-16'
    cat > "$S/bin/hostname" <<STUB
#!/bin/bash
echo x >> "$S/hostname.calls"
if [ "\$(wc -l < "$S/hostname.calls")" -eq 2 ]; then pkill -9 -f "$D/expiry-reminder.sh"; sleep 1; fi
echo test-host
STUB
    chmod +x "$S/bin/hostname"
    PATH="$S/bin:$PATH" EXPIRY_TODAY=2030-01-01 bash "$D/expiry-reminder.sh" || true
    sleep 0.3
    [ "$(sent)" -eq 1 ]
    run_on 2030-01-01
    [ "$(sent)" -eq 2 ]
    grep -q 'example-item expires on 2030-01-31 (30 days left)' "$S/syslog"
    grep -q 'other-item expires on 2030-01-16 (15 days left)' "$S/syslog"
}

@test "expiry-reminder:送出紀錄讀不到時不寄" {
    items 'example-item|2030-01-31'
    printf 'example-item|2030-01-31|30\n' > "$D/expiry-reminder.state"
    printf '#!/bin/bash\nexit 2\n' > "$S/bin/grep"
    chmod +x "$S/bin/grep"
    PATH="$S/bin:$PATH" EXPIRY_TODAY=2030-01-01 run bash "$D/expiry-reminder.sh"
    sleep 0.3
    [ "$status" -ne 0 ]
    [ "$(sent)" -eq 0 ]
}

@test "expiry-reminder:送出紀錄寫不進去時不寄" {
    items 'example-item|2030-01-31'
    ln -s /dev/full "$D/expiry-reminder.state"
    run_on 2030-01-01
    [ "$status" -ne 0 ]
    [ "$(sent)" -eq 0 ]
}

@test "expiry-reminder:送出紀錄只剩少量空間時不寄" {
    items 'example-item|2030-01-31'
    head -c 1023 /dev/zero | tr '\0' '\n' > "$D/expiry-reminder.state"
    EXPIRY_TODAY=2030-01-01 run bash -c 'trap "" XFSZ; ulimit -f 1; exec bash "$0"' "$D/expiry-reminder.sh"
    sleep 0.3
    [ "$status" -ne 0 ]
    [ "$(sent)" -eq 0 ]
}

install_setup() {
    I="${BATS_TEST_DIRNAME}/../install-expiry-reminder.sh"
    L="$D/expiry-items.conf"
    F="$S/share/expiry-items.conf"
    mkdir "$S/share"
    export EXPIRY_CRONTAB="$S/crontab"
    printf '0 3 * * * /bin/true\n* * * * * /bin/true #nas_setup-mail-pause\n' > "$EXPIRY_CRONTAB"
    cat > "$S/bin/crontab" <<'CRON'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$S/crontab.calls"
CRON
    chmod +x "$S/bin/crontab"
    export S PATH="$S/bin:$PATH"
}

@test "install-expiry-reminder:新安裝建立空清單連結，排程只送一次 Err" {
    cp "$D/expiry-reminder.conf" "$S/local.conf"
    install_setup
    run bash "$I" "$D" 192.0.2.10 "$F"
    [ "$status" -eq 0 ]
    [ "$(readlink "$L")" = "$F" ]
    [ -f "$F" ]
    [ ! -s "$F" ]
    cp "$S/local.conf" "$D/expiry-reminder.conf"
    run_on 2030-01-01
    [ "$(list_errors)" -eq 1 ]
    run_on 2030-01-02
    [ "$(sent)" -eq 1 ]
}

@test "install-expiry-reminder:搬移舊清單並設為 600，重跑保留內容與單一排程" {
    install_setup
    printf '# example\nexample-item|2030-01-31' > "$L"
    chmod 644 "$L"
    cp "$L" "$S/original"
    for attempt in 1 2; do
        run bash "$I" "$D" 192.0.2.10 "$F"
        [ "$status" -eq 0 ]
        [ "$(readlink "$L")" = "$F" ]
        cmp "$S/original" "$F"
        [ "$(stat -c %a "$F")" = 600 ]
        [ "$(grep -c '#nas_setup-expiry-reminder$' "$EXPIRY_CRONTAB")" -eq 1 ]
    done
}

@test "install-expiry-reminder:重建後直接連結已還原的清單" {
    install_setup
    printf 'example-item|2030-01-31\n' > "$F"
    run bash "$I" "$D" 192.0.2.10 "$F"
    [ "$status" -eq 0 ]
    [ "$(readlink "$L")" = "$F" ]
    grep -qx 'example-item|2030-01-31' "$L"
}

@test "install-expiry-reminder:兩份清單不同時提示先合併且不修改任何檔案，合併後可安裝" {
    install_setup
    items 'old-item|2030-01-31'
    printf 'other-item|2030-02-01\n' > "$F"
    printf 'original\n' > "$D/expiry-reminder.sh"
    cp -R "$D" "$S/before"
    cp "$F" "$S/shared.before"
    cp "$EXPIRY_CRONTAB" "$S/cron.before"
    run bash "$I" "$D" 192.0.2.10 "$F"
    [ "$status" -ne 0 ]
    [[ "$output" =~ 不同|差異|[Dd]iffer|[Cc]onflict ]]
    [[ "$output" =~ 合併|[Mm]erge ]]
    [ ! -L "$L" ]
    diff -r "$S/before" "$D"
    cmp "$S/shared.before" "$F"
    cmp "$S/cron.before" "$EXPIRY_CRONTAB"
    [ ! -e "$S/crontab.calls" ]
    cat "$L" >> "$F"
    cp "$F" "$L"
    run bash "$I" "$D" 192.0.2.10 "$F"
    [ "$status" -eq 0 ]
    [ "$(readlink "$L")" = "$F" ]
    grep -qx 'old-item|2030-01-31' "$L"
    grep -qx 'other-item|2030-02-01' "$L"
}

@test "install-expiry-reminder:拒絕相對路徑與不存在的上層目錄，目錄補齊後可安裝" {
    install_setup
    cd "$S"
    run bash "$I" "$D" 192.0.2.10 share/expiry-items.conf
    [ "$status" -ne 0 ]
    run bash "$I" "$D" 192.0.2.10 "$S/missing/expiry-items.conf"
    [ "$status" -ne 0 ]
    [ ! -e "$S/missing" ]
    mkdir "$S/missing"
    run bash "$I" "$D" 192.0.2.10 "$S/missing/expiry-items.conf"
    [ "$status" -eq 0 ]
}

@test "install-expiry-reminder:第三參數在安裝目錄內就拒絕" {
    install_setup
    items 'example-item|2030-01-31'
    cp "$L" "$S/original"
    for name in expiry-items.conf expiry-reminder.conf expiry-reminder.empty; do
        run bash "$I" "$D" 192.0.2.10 "$D/$name"
        [ "$status" -ne 0 ]
        cmp "$S/original" "$L"
        [ ! -L "$L" ]
    done
}

@test "install-expiry-reminder:搬移後建立符號連結失敗仍保有完整舊清單" {
    install_setup
    items 'example-item|2030-01-31'
    cp "$L" "$S/original"
    printf '#!/bin/bash\n[ "$1" != -s ] || exit 1\nexec /bin/ln "$@"\n' > "$S/bin/ln"
    chmod +x "$S/bin/ln"
    run bash "$I" "$D" 192.0.2.10 "$F"
    [ "$status" -ne 0 ]
    cmp "$S/original" "$L"
    cmp "$S/original" "$F"
}

@test "install-expiry-reminder:建立連結失敗仍保有完整舊清單" {
    install_setup
    items 'example-item|2030-01-31' 'other-item|2030-02-01'
    cp "$L" "$S/original"
    printf '#!/bin/bash\ntouch "$S/ln.called"\nexit 1\n' > "$S/bin/ln"
    chmod +x "$S/bin/ln"
    run bash "$I" "$D" 192.0.2.10 "$F"
    [ "$status" -ne 0 ]
    [ -e "$S/ln.called" ]
    cmp -s "$S/original" "$L" || cmp "$S/original" "$F"
}

@test "install-expiry-reminder:省略第三參數保留斷掉的連結，不建立空的目標檔" {
    install_setup
    ln -s "$F" "$L"
    run bash "$I" "$D" 192.0.2.10
    [ "$status" -eq 0 ]
    [ "$(readlink "$L")" = "$F" ]
    [ ! -e "$F" ]
}

@test "install-expiry-reminder:重跑只有一條排程，保留其他排程與到期項目" {
    install_setup
    T="$S/inst"
    run bash "$I" "$T" 192.0.2.10
    [ "$status" -eq 0 ]
    [ -x "$T/expiry-reminder.sh" ] || [ -f "$T/expiry-reminder.sh" ]
    grep -qx 'SYSLOG_HOST=192.0.2.10' "$T/expiry-reminder.conf"
    [ -f "$T/expiry-items.conf" ]
    printf 'example-item|2030-01-01\n' > "$T/expiry-items.conf"
    printf 'example-item|2030-01-01|30\n' > "$T/expiry-reminder.state"
    run bash "$I" "$T" 192.0.2.10
    [ "$status" -eq 0 ]
    [ "$(grep -c '#nas_setup-expiry-reminder$' "$EXPIRY_CRONTAB")" -eq 1 ]
    grep -q "^[0-9]* [0-9]* \* \* \* /bin/bash $T/expiry-reminder.sh .*#nas_setup-expiry-reminder\$" "$EXPIRY_CRONTAB"
    grep -qx '0 3 \* \* \* /bin/true' "$EXPIRY_CRONTAB"
    grep -q '#nas_setup-mail-pause$' "$EXPIRY_CRONTAB"
    grep -qx 'example-item|2030-01-01' "$T/expiry-items.conf"
    grep -qx 'example-item|2030-01-01|30' "$T/expiry-reminder.state"
    [ -s "$S/crontab.calls" ]
    [ "$(sent)" -eq 0 ]
}

@test "install-expiry-reminder:缺少參數時失敗" {
    install_setup
    run bash "$I" "$S/inst"
    [ "$status" -ne 0 ]
    [ "$(grep -c 'nas_setup-expiry-reminder' "$EXPIRY_CRONTAB")" -eq 0 ]
}
