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
    items 'example-item|2030-01-31'
    run_on 2030-01-03
    [ "$(sent)" -eq 1 ]
    items 'other-item|2030-06-01'
    run_on 2030-01-04
    items 'example-item|2030-01-31'
    run_on 2030-01-05
    [ "$(sent)" -eq 1 ]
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
    export EXPIRY_CRONTAB="$S/crontab"
    printf '0 3 * * * /bin/true\n* * * * * /bin/true #nas_setup-mail-pause\n' > "$EXPIRY_CRONTAB"
    cat > "$S/bin/crontab" <<'CRON'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$S/crontab.calls"
CRON
    chmod +x "$S/bin/crontab"
    export S PATH="$S/bin:$PATH"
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
