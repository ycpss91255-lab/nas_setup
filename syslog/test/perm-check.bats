#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"
    D="$S/nas/perm-check"
    mkdir -p "$D" "$S/bin" "$S/files"
    cp "${BATS_TEST_DIRNAME}/../perm-check.sh" "$D/" 2>/dev/null || true
    printf 'SYSLOG_HOST=127.0.0.1\nSYSLOG_PORT=5516\n' > "$D/perm-check.conf"
    : > "$S/syslog"
    python3 -c '
import socket, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", 5516)); s.listen(5)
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

items() { printf '%s\n' "$@" > "$D/perm-items.conf"; }

file() {
    printf 'data\n' > "$S/files/$1"
    chmod "$2" "$S/files/$1"
}

check() {
    run bash "$D/perm-check.sh"
    sleep 0.3
}

sent() { grep -c 'perm-check: ' "$S/syslog" || true; }

@test "perm-check:權限過寬記一筆 Warning,不含路徑，檔案不變" {
    file a 664
    items "example-item|640|$S/files/a"
    before="$(stat -c '%a %Y %Z %i' "$S/files/a")"
    check
    [ "$status" -eq 0 ]
    grep -q '^<28>.* perm-check: example-item mode 664 is wider than 640\.$' "$S/syslog"
    [ "$(sent)" -eq 1 ]
    ! grep -qF "$S/files" "$S/syslog" || false
    [ "$(stat -c '%a %Y %Z %i' "$S/files/a")" = "$before" ]
    [ "$(cat "$S/files/a")" = data ]
    check
    [ "$(sent)" -eq 2 ]
}

@test "perm-check:符合或更嚴不記錄" {
    file a 640
    file b 600
    file c 400
    items '# comment' '' "a-item|640|$S/files/a" "b-item|640|$S/files/b" "c-item|0640|$S/files/c"
    check
    [ "$status" -eq 0 ]
    [ "$(sent)" -eq 0 ]
}

@test "perm-check:數字較小但多了位元仍算過寬" {
    file a 604
    items "example-item|640|$S/files/a"
    check
    grep -q 'example-item mode 604 is wider than 640\.$' "$S/syslog"
}

@test "perm-check:symlink 看指向的檔案" {
    file a 600
    ln -s "$S/files/a" "$S/files/link"
    items "example-item|640|$S/files/link"
    check
    [ "$status" -eq 0 ]
    [ "$(sent)" -eq 0 ]
    chmod 664 "$S/files/a"
    check
    grep -q 'example-item mode 664 is wider than 640\.$' "$S/syslog"
}

@test "perm-check:找不到檔案或格式錯誤各記一筆，後面照查" {
    file a 664
    items "gone-item|640|$S/files/gone" 'bad-item|999|/x' 'no-path|640' "example-item|640|$S/files/a"
    check
    [ "$status" -eq 0 ]
    grep -q '^<28>.* perm-check: cannot check gone-item\.$' "$S/syslog"
    grep -q '^<28>.* perm-check: invalid entry on line 2\.$' "$S/syslog"
    grep -q '^<28>.* perm-check: invalid entry on line 3\.$' "$S/syslog"
    grep -q 'example-item mode 664 is wider than 640\.$' "$S/syslog"
    [ "$(sent)" -eq 4 ]
}

@test "perm-check:最後一行沒有換行也會查" {
    file a 664
    printf 'example-item|640|%s' "$S/files/a" > "$D/perm-items.conf"
    check
    [ "$(sent)" -eq 1 ]
}

@test "perm-check:送不出去時結束碼非 0" {
    file a 664
    items "example-item|640|$S/files/a"
    sed -i 's/^SYSLOG_PORT=.*/SYSLOG_PORT=5598/' "$D/perm-check.conf"
    check
    [ "$status" -ne 0 ]
}

@test "perm-check:沒有 timeout 指令時也送得出去" {
    file a 664
    items "example-item|640|$S/files/a"
    for c in bash sed date hostname stat dirname; do ln -s "$(command -v "$c")" "$S/bin/$c"; done
    PATH="$S/bin" run "$S/bin/bash" "$D/perm-check.sh"
    sleep 0.3
    [ "$status" -eq 0 ]
    grep -q '^<28>.* perm-check: example-item mode 664 is wider than 640\.$' "$S/syslog"
}

install_setup() {
    I="${BATS_TEST_DIRNAME}/../install-perm-check.sh"
    export PERM_CRONTAB="$S/crontab"
    printf '0 3 * * * /bin/true\n0 9 * * * /bin/true #nas_setup-expiry-reminder\n' > "$PERM_CRONTAB"
    cat > "$S/bin/crontab" <<'CRON'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$S/crontab.calls"
CRON
    chmod +x "$S/bin/crontab"
    export S PATH="$S/bin:$PATH"
}

@test "install-perm-check:重跑只有一條排程，保留其他排程與清單" {
    install_setup
    T="$S/inst"
    run bash "$I" "$T" 192.0.2.10
    [ "$status" -eq 0 ]
    grep -qx 'SYSLOG_HOST=192.0.2.10' "$T/perm-check.conf"
    [ -f "$T/perm-items.conf" ]
    [ "$(stat -c %a "$T")" = 700 ]
    printf 'example-item|640|/x\n' > "$T/perm-items.conf"
    run bash "$I" "$T" 192.0.2.10
    [ "$status" -eq 0 ]
    [ "$(grep -c '#nas_setup-perm-check$' "$PERM_CRONTAB")" -eq 1 ]
    grep -q "^0 9 \* \* \* /bin/bash $T/perm-check.sh .*#nas_setup-perm-check\$" "$PERM_CRONTAB"
    grep -qx '0 3 \* \* \* /bin/true' "$PERM_CRONTAB"
    grep -q '#nas_setup-expiry-reminder$' "$PERM_CRONTAB"
    grep -qx 'example-item|640|/x' "$T/perm-items.conf"
    [ -s "$S/crontab.calls" ]
}

@test "install-perm-check:自己放的檔案收成 600,既有目錄權限不改" {
    install_setup
    T="$S/inst"
    mkdir -m 700 "$T"
    for f in perm-check.sh perm-check.conf perm-items.conf; do
        : > "$T/$f"
        chmod 777 "$T/$f"
    done
    run bash "$I" "$T" 192.0.2.10
    [ "$status" -eq 0 ]
    for f in perm-check.sh perm-check.conf perm-items.conf; do
        [ "$(stat -c %a "$T/$f")" = 600 ]
    done
    [ "$(stat -c %a "$T")" = 700 ]
}

@test "install-perm-check:既有目錄群組或其他人有任何權限時不安裝" {
    install_setup
    for mode in 755 775 757 777; do
        T="$S/inst-$mode"
        mkdir -m "$mode" "$T"
        run bash "$I" "$T" 192.0.2.10
        [ "$status" -ne 0 ]
        [ -z "$(ls -A "$T")" ]
        [ "$(stat -c %a "$T")" = "$mode" ]
    done
    [ "$(grep -c 'nas_setup-perm-check' "$PERM_CRONTAB")" -eq 0 ]
    [ ! -e "$S/crontab.calls" ]
}

@test "install-perm-check:既有目錄不是執行者擁有時不安裝" {
    install_setup
    T="$S/inst"
    mkdir -m 700 "$T"
    chown 65534 "$T"
    run bash "$I" "$T" 192.0.2.10
    [ "$status" -ne 0 ]
    [ -z "$(ls -A "$T")" ]
    [ ! -e "$S/crontab.calls" ]
}

@test "install-perm-check:目的檔是 symlink 或別人擁有時不安裝" {
    install_setup
    for f in perm-check.sh perm-check.conf perm-items.conf; do
        T="$S/link-$f"
        mkdir -m 700 "$T"
        printf 'keep\n' > "$S/target-$f"
        chmod 640 "$S/target-$f"
        ln -s "$S/target-$f" "$T/$f"
        run bash "$I" "$T" 192.0.2.10
        [ "$status" -ne 0 ]
        [ "$(cat "$S/target-$f")" = keep ]
        [ "$(stat -c %a "$S/target-$f")" = 640 ]
        T="$S/other-$f"
        mkdir -m 700 "$T"
        : > "$T/$f"
        chown 65534 "$T/$f"
        run bash "$I" "$T" 192.0.2.10
        [ "$status" -ne 0 ]
        [ "$(ls -A "$T")" = "$f" ]
    done
    [ ! -e "$S/crontab.calls" ]
}

@test "install-perm-check:重裝前就開著舊檔的人改不到新檔，清單內容保留" {
    install_setup
    T="$S/inst"
    mkdir -m 700 "$T"
    : > "$T/perm-check.sh"
    : > "$T/perm-check.conf"
    printf 'example-item|640|/x\n' > "$T/perm-items.conf"
    chmod 777 "$T"/perm-*
    exec 7>> "$T/perm-check.sh" 8>> "$T/perm-check.conf" 9>> "$T/perm-items.conf"
    run bash "$I" "$T" 192.0.2.10
    [ "$status" -eq 0 ]
    printf 'tampered\n' >&7
    printf 'tampered\n' >&8
    printf 'tampered\n' >&9
    exec 7>&- 8>&- 9>&-
    cmp "$T/perm-check.sh" "${BATS_TEST_DIRNAME}/../perm-check.sh"
    ! grep -q tampered "$T/perm-check.conf" || false
    [ "$(cat "$T/perm-items.conf")" = 'example-item|640|/x' ]
}

@test "install-perm-check:暫存清單檔是 symlink 時不寫到指向的檔案" {
    install_setup
    T="$S/inst"
    mkdir -m 700 "$T"
    printf 'example-item|640|/x\n' > "$T/perm-items.conf"
    printf 'keep\n' > "$S/target"
    ln -s "$S/target" "$T/perm-items.conf.new"
    run bash "$I" "$T" 192.0.2.10
    [ "$status" -eq 0 ]
    [ "$(cat "$S/target")" = keep ]
    [ ! -L "$T/perm-items.conf" ]
    [ "$(cat "$T/perm-items.conf")" = 'example-item|640|/x' ]
}

@test "install-perm-check:缺少參數時失敗" {
    install_setup
    run bash "$I" "$S/inst"
    [ "$status" -ne 0 ]
    [ "$(grep -c 'nas_setup-perm-check' "$PERM_CRONTAB")" -eq 0 ]
}
