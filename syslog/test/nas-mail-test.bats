#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"; export S
    export PATH="$S:$PATH"
    cat > "$S/ssh" <<'F'
#!/bin/sh
printf '%s\n' "$*" > "$S/args"
cat > "$S/stdin"
[ -n "${FAKE_OUT:-}" ] && printf '%b' "$FAKE_OUT"
exit "${FAKE_RC:-0}"
F
    chmod +x "$S/ssh"
    T=/repo/syslog/nas-mail-test.sh
}
teardown() { rm -rf "$S"; }

@test "nas-mail-test.sh:--help 顯示中文用法" {
    run bash "$T" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *用法* ]]
}

@test "nas-mail-test.sh:沒給 --nas 回傳 2" {
    run bash "$T"
    [ "$status" -eq 2 ]
}

@test "nas-mail-test.sh:不認得的參數回傳 2" {
    run bash "$T" --nas n --bogus
    [ "$status" -eq 2 ]
}

@test "nas-mail-test.sh:寄出成功時結束碼 0 並顯示收件者" {
    FAKE_OUT='SENDER a@example.com\nTO b@example.com\nRESULT 200\n' run bash "$T" --nas n
    [ "$status" -eq 0 ]
    [[ "$output" == *成功*b@example.com* ]]
}

@test "nas-mail-test.sh:NAS 回報失敗時結束碼 1" {
    FAKE_OUT='SENDER a@example.com\nTO b@example.com\nRESULT 500\n' run bash "$T" --nas n
    [ "$status" -eq 1 ]
    [[ "$output" == *失敗* ]]
}

@test "nas-mail-test.sh:找不到寄件者時結束碼 1" {
    FAKE_OUT='ERROR no-sender\n' run bash "$T" --nas n
    [ "$status" -eq 1 ]
    [[ "$output" == *寄件者* ]]
}

@test "nas-mail-test.sh:沒有結果行視為失敗" {
    FAKE_OUT='SENDER a@example.com\n' run bash "$T" --nas n
    [ "$status" -eq 1 ]
}

@test "nas-mail-test.sh:SSH 連不到 NAS 回傳 3" {
    FAKE_RC=255 run bash "$T" --nas n
    [ "$status" -eq 3 ]
}

@test "nas-mail-test.sh:--to 傳給 NAS 端" {
    FAKE_OUT='SENDER a@example.com\nTO c@example.com\nRESULT 200\n' run bash "$T" --nas n --to c@example.com
    [ "$status" -eq 0 ]
    grep -q -- '--to c@example.com' "$S/args"
}

@test "nas-mail-test.sh:--to 格式不對回傳 2,不連 NAS" {
    run bash "$T" --nas n --to 'x;rm'
    [ "$status" -eq 2 ]
    [ ! -e "$S/args" ]
}

@test "nas-mail-test.sh:--dry-run 只檢查不寄信" {
    FAKE_OUT='SENDER a@example.com\nTO b@example.com\nCHECKED\n' run bash "$T" --nas n --dry-run
    [ "$status" -eq 0 ]
    grep -q -- '--dry-run' "$S/args"
    [[ "$output" == *沒有寄出* ]]
}

@test "nas-mail-test.sh:NAS 端多印的內容不會出現在輸出(不洩漏 secret)" {
    FAKE_OUT='{"secret":"s3cr3tvalue"}\nSENDER a@example.com\nsecret=s3cr3tvalue\nTO b@example.com\nRESULT 200\n' run bash "$T" --nas n
    [ "$status" -eq 0 ]
    [[ "$output" != *s3cr3tvalue* ]]
}

@test "nas-mail-test.sh:NAS 端程式語法正確" {
    python3 - "$T" <<'P'
import sys
src = open(sys.argv[1]).read()
py = src.split("<<'PY'\n", 1)[1].split("\nPY\n", 1)[0]
compile(py, "remote", "exec")
P
}
