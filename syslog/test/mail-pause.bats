#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"; export S
    export PATH="$S:$PATH"
    printf '#!/bin/sh\necho "$@" > "$S/args"\ncat > "$S/stdin"\necho ok\n' > "$S/ssh"; chmod +x "$S/ssh"
    printf 'pw-secret\n' > "$S/pw"; chmod 600 "$S/pw"
    M=/repo/syslog/mail-pause.sh
}
teardown() { rm -rf "$S"; }

@test "mail-pause:沒有動作時顯示用法並回傳非零" {
    run bash "$M"
    [ "$status" -ne 0 ]
    [ ! -e "$S/args" ]
}

@test "mail-pause:分鐘數超出 1~120 或不是數字就停止" {
    for m in 0 121 abc; do
        run bash "$M" pause "$m" --nas nas --password-file "$S/pw"
        [ "$status" -ne 0 ]
    done
    [ ! -e "$S/args" ]
}

@test "mail-pause:pause 預設 30 分鐘、關寄信並排程自動恢復" {
    run bash "$M" pause --nas nas --password-file "$S/pw"
    [ "$status" -eq 0 ]
    [[ "$(cat "$S/args")" == nas*pause*30* ]]
    grep -q 'FALSE' "$S/stdin"
    grep -q 'crontab' "$S/stdin"
    grep -q 'TRUE' "$S/stdin"
    grep -q 'rsyslog.sh restart' "$S/stdin"
    grep -q 'nas-backup' "$S/stdin"
}

@test "mail-pause:pause 可指定 120 分鐘" {
    run bash "$M" pause 120 --nas nas --password-file "$S/pw"
    [ "$status" -eq 0 ]
    [[ "$(cat "$S/args")" == *pause*120* ]]
}

@test "mail-pause:密碼只從 stdin 傳,不在 ssh 參數裡" {
    run bash "$M" pause 5 --nas nas --password-file "$S/pw"
    [ "$status" -eq 0 ]
    ! grep -q pw-secret "$S/args"
    grep -q pw-secret "$S/stdin"
}

@test "mail-pause:resume 開回寄信並移除排程" {
    run bash "$M" resume --nas nas --password-file "$S/pw"
    [ "$status" -eq 0 ]
    [[ "$(cat "$S/args")" == *resume* ]]
    grep -q 'TRUE' "$S/stdin"
    grep -q 'crontab' "$S/stdin"
    grep -q 'rsyslog.sh restart' "$S/stdin"
}

@test "mail-pause:status 不需要密碼" {
    run bash "$M" status --nas nas
    [ "$status" -eq 0 ]
    [[ "$(cat "$S/args")" == *status* ]]
    grep -q 'getcfg' "$S/stdin"
    ! grep -q pw-secret "$S/stdin"
}

@test "mail-pause:密碼檔權限不是 600 就停止" {
    chmod 644 "$S/pw"
    run bash "$M" pause --nas nas --password-file "$S/pw"
    [ "$status" -ne 0 ]
    [ ! -e "$S/args" ]
}

@test "mail-pause:恢復時間進位到下一個整分,暫停至少滿指定分鐘" {
    run bash "$M" pause 1 --nas nas --password-file "$S/pw"
    [ "$status" -eq 0 ]
    grep -q 'now / 60 + minutes + 1' "$S/stdin"
}
