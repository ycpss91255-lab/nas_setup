#!/usr/bin/env bats

set_password() {
    printf '%s\n' "$1" > "$S/pw"
    chmod 600 "$S/pw"
    cp "$S/pw" "$S/expected_pw"
}

setup() {
    S="$(mktemp -d)"
    export S PATH="$S:$PATH"
    M="${BATS_TEST_DIRNAME}/../mail-pause.sh"
    cron="$S/etc/config/crontab"
    config="$S/etc/config/syslog_server.conf"
    backups="$S/share/nas-backup"
    state="$S/etc/config/nas_setup-mail-pause.until"
    lock="$S/var/run/nas_setup-mail-pause.lock"
    mkdir -p "$S/bin" "$S/etc/config" "$S/var/run" "$backups"
    printf '[Global]\nalert mail = TRUE\n' > "$config"
    printf '0 3 * * * /bin/true' > "$cron"
    printf 'some content\n' > "$S/etc/rsyslog.conf"
    set_password '  pw secret  '
    : > "$S/log"

    cat > "$S/ssh" <<'SSH'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$@" > "$S/args"
sed -E "
    s@/usr/local/Python3/bin/python3@python3@g
    s@/(sbin|usr/bin|bin)/(setcfg|getcfg|crontab|sed|sh|date)\b@\2@g
    s@/etc/config/@$S/etc/config/@g
    s@/var/run/@$S/var/run/@g
    s@/etc/rsyslog\.conf@$S/etc/rsyslog.conf@g
    s@/etc/init\.d/rsyslog\.sh@$S/bin/rsyslog.sh@g
    s@/share/nas-backup@$S/share/nas-backup@g
" > "$S/stdin"
remote=${!#}
[[ $remote == 'bash -s -- '* ]] || exit 1
read -ra args <<< "${remote#bash -s -- }"
exec bash -s -- "${args[@]}" < "$S/stdin"
SSH

    cat > "$S/sudo" <<'SUDO'
#!/usr/bin/env bash
if [ "$#" -eq 1 ] && [ "$1" = -k ]; then
    rm -f "$S/cached"
    echo sudo-k >> "$S/log"
    exit 0
fi
[ "$1" = -S ] && [ "$2" = -p ] && [ "$3" = '' ] || exit 2
shift 3
if [ -f "$S/cached" ]; then
    echo "sudo $*" >> "$S/log"
    exec "$@"
fi
if IFS= read -r password && [ "$password" = "$(cat "$S/expected_pw")" ]; then
    echo "sudo $*" >> "$S/log"
    exec "$@"
fi
echo sudo-fail >> "$S/log"
exit 1
SUDO

    cat > "$S/setcfg" <<'SETCFG'
#!/bin/sh
[ "$1" = Global ] && [ "$2" = 'alert mail' ] && [ "$4" = -f ] || exit 1
echo "setcfg $3" >> "$S/log"
sed -i "/^\[Global\]$/,/^\[/s/^alert mail = .*/alert mail = $3/" "$5"
SETCFG

    cat > "$S/getcfg" <<'GETCFG'
#!/bin/sh
[ "$1" = Global ] && [ "$2" = 'alert mail' ] && [ "$3" = -f ] || exit 1
sed -n '/^\[Global\]$/,/^\[/s/^alert mail = //p' "$4"
GETCFG

    cat > "$S/crontab" <<'CRON'
#!/bin/sh
echo crontab >> "$S/log"
if [ -e "$S/etc/config/nas_setup-mail-pause.until" ]; then
    echo state-at-load >> "$S/log"
fi
cp "$1" "$S/loaded_crontab" || exit 1
CRON

    cat > "$S/bin/rsyslog.sh" <<'RSYSLOG'
#!/bin/sh
[ "$1" = restart ] || exit 1
echo restart >> "$S/log"
RSYSLOG

    cat > "$S/date" <<'DATE'
#!/bin/sh
if [ "$*" = +%s ] && [ -f "$S/now" ]; then
    cat "$S/now"
elif [ "$*" = +%Y%m%d-%H%M%S ]; then
    echo 20261230-123456
else
    exec /bin/date "$@"
fi
DATE
    chmod +x "$S"/{ssh,sudo,setcfg,getcfg,crontab,date,bin/rsyslog.sh}
}

teardown() { rm -rf "$S"; }

alert_mail() {
    getcfg Global 'alert mail' -f "$config"
}

pause_mail() {
    run bash "$M" pause "$@" --nas nas --password-file "$S/pw"
    [ "$status" -eq 0 ]
}

@test "mail-pause:沒有動作時顯示用法並回傳非零" {
    run bash "$M"
    [ "$status" -ne 0 ]
    ! test -e "$S/args" || false
}

@test "mail-pause:分鐘數超出 1~120 或不是數字就停止" {
    for m in 0 121 abc; do
        run bash "$M" pause "$m" --nas nas --password-file "$S/pw"
        [ "$status" -ne 0 ]
    done
    ! test -e "$S/args" || false
}

@test "mail-pause:密碼檔權限不是 600 就停止" {
    chmod 644 "$S/pw"
    run bash "$M" pause --nas nas --password-file "$S/pw"
    [ "$status" -ne 0 ]
    ! test -e "$S/args" || false
}

@test "mail-pause:pause 預設 30 分鐘" {
    set_password secret
    pause_mail
    [ "$(head -n 1 "$S/args")" = nas ]
    grep -q 'pause 30 ' "$S/args"
}

@test "mail-pause:pause 可指定 120 分鐘" {
    set_password secret
    pause_mail 120
    grep -q 'pause 120 ' "$S/args"
}

@test "mail-pause:pause 保留密碼前後空白且密碼不出現在 ssh 參數" {
    pause_mail 5
    ! grep -q 'pw secret' "$S/args" || false
    ! grep -qx sudo-fail "$S/log" || false
    [ "$(alert_mail)" = FALSE ]
}

@test "mail-pause:保留原排程並另起一行每分鐘檢查到期時間" {
    set_password secret
    pause_mail 5
    [ "$(alert_mail)" = FALSE ]
    grep -Fxq '0 3 * * * /bin/true' "$S/loaded_crontab"
    grep -Eq '^\* \* \* \* \* .*nas_setup-mail-pause' "$S/loaded_crontab"
}

@test "mail-pause:首次暫停載入排程時還沒有狀態檔" {
    pause_mail 5
    ! grep -qx state-at-load "$S/log" || false
    grep -qx crontab "$S/log"
}

@test "mail-pause:先載入排程才關閉寄信" {
    set_password secret
    pause_mail 5
    awk '$0 == "crontab" {loaded=1}
         $0 == "setcfg FALSE" {seen=1; if (!loaded) exit 1}
         END {if (!seen) exit 1}' "$S/log"
}

cron_job() {
    sed -nE '/nas_setup-mail-pause/s/^([^[:space:]]+[[:space:]]+){5}//p' "$S/loaded_crontab" | sed 's/\\%/%/g'
}

@test "mail-pause:到期前一秒不恢復、到期當下恢復並刪除狀態檔" {
    set_password secret
    start=1800000030
    echo "$start" > "$S/now"
    pause_mail 1
    job=$(cron_job)
    [ -n "$job" ]
    echo "$((start + 89))" > "$S/now"
    sh -c "$job"
    [ "$(alert_mail)" = FALSE ]
    [ -f "$state" ]
    : > "$S/log"
    echo "$((start + 90))" > "$S/now"
    sh -c "$job"
    [ "$(alert_mail)" = TRUE ]
    ! test -e "$state" || false
    grep -qx restart "$S/log"
    : > "$S/log"
    sh -c "$job"
    ! grep -q setcfg "$S/log" || false
}

@test "mail-pause:整分開始暫停時於下下分鐘恢復" {
    set_password secret
    start=1800000000
    echo "$start" > "$S/now"
    pause_mail 1
    job=$(cron_job)
    echo "$((start + 119))" > "$S/now"
    sh -c "$job"
    [ "$(alert_mail)" = FALSE ]
    echo "$((start + 120))" > "$S/now"
    sh -c "$job"
    [ "$(alert_mail)" = TRUE ]
}

@test "mail-pause:先暫停 1 分再暫停 5 分，第 1 分鐘到期時仍不寄信" {
    set_password secret
    echo 1800000030 > "$S/now"
    pause_mail 1
    pause_mail 5
    job=$(cron_job)
    echo 1800000120 > "$S/now"
    sh -c "$job"
    [ "$(alert_mail)" = FALSE ]
    [ -f "$state" ]
    echo 1800000360 > "$S/now"
    sh -c "$job"
    [ "$(alert_mail)" = TRUE ]
}

@test "mail-pause:重複暫停只保留一條固定的每分鐘檢查排程" {
    set_password secret
    pause_mail 1
    pause_mail 5
    [ "$(grep -c nas_setup-mail-pause "$cron")" -eq 1 ]
    grep -Fxq '0 3 * * * /bin/true' "$cron"
}

@test "mail-pause:重複暫停只安裝一次排程且內容不變" {
    set_password secret
    pause_mail 1
    first=$(cat "$cron")
    pause_mail 5
    [ "$(grep -cx crontab "$S/log")" -eq 1 ]
    [ "$(cat "$cron")" = "$first" ]
}

@test "mail-pause:排程載入失敗時不留下狀態檔也不關閉寄信" {
    set_password secret
    printf '#!/bin/sh\nexit 1\n' > "$S/crontab"
    cp "$cron" "$S/cron.before"
    run bash "$M" pause 5 --nas nas --password-file "$S/pw"
    [ "$status" -ne 0 ]
    [ "$(alert_mail)" = TRUE ]
    ! test -e "$state" || false
    cmp "$cron" "$S/cron.before"
    ! test -e "$cron.new" || false
}

@test "mail-pause:寫回排程與狀態檔時以新檔替換不原地覆寫" {
    set_password secret
    ln "$cron" "$S/cron.old"
    pause_mail 1
    [ "$(cat "$S/cron.old")" = '0 3 * * * /bin/true' ]
    grep -q '#nas_setup-mail-pause$' "$cron"
    before=$(cat "$state")
    ln "$state" "$S/state.old"
    pause_mail 5
    [ "$(cat "$S/state.old")" = "$before" ]
    [ "$(cat "$state")" != "$before" ]
}

@test "mail-pause:排程載入失敗後下次暫停仍會載入排程" {
    set_password secret
    mv "$S/crontab" "$S/crontab.ok"
    printf '#!/bin/sh\nexit 1\n' > "$S/crontab"
    chmod +x "$S/crontab"
    run bash "$M" pause 5 --nas nas --password-file "$S/pw"
    [ "$status" -ne 0 ]
    mv "$S/crontab.ok" "$S/crontab"
    pause_mail 5
    grep -q '#nas_setup-mail-pause$' "$S/loaded_crontab"
    [ "$(alert_mail)" = FALSE ]
}

@test "mail-pause:到期恢復時 setcfg 失敗就保留狀態檔" {
    set_password secret
    echo 1800000030 > "$S/now"
    pause_mail 1
    job=$(cron_job)
    echo 1800000120 > "$S/now"
    mv "$S/setcfg" "$S/setcfg.ok"
    printf '#!/bin/sh\nexit 1\n' > "$S/setcfg"
    chmod +x "$S/setcfg"
    : > "$S/log"
    sh -c "$job"
    ! grep -qx restart "$S/log" || false
    [ -f "$state" ]
    mv "$S/setcfg.ok" "$S/setcfg"
    sh -c "$job"
    [ "$(alert_mail)" = TRUE ]
    ! test -e "$state" || false
}

@test "mail-pause:自動恢復失敗時保留狀態檔，下一分鐘重試" {
    set_password secret
    echo 1800000030 > "$S/now"
    pause_mail 1
    job=$(cron_job)
    echo 1800000120 > "$S/now"
    printf '#!/bin/sh\nexit 1\n' > "$S/bin/rsyslog.sh"
    sh -c "$job"
    [ -f "$state" ]
    printf '#!/bin/sh\necho restart >> "$S/log"\n' > "$S/bin/rsyslog.sh"
    sh -c "$job"
    [ "$(alert_mail)" = TRUE ]
    ! test -e "$state" || false
}

@test "mail-pause:resume 恢復失敗時保留狀態檔" {
    set_password secret
    pause_mail 5
    printf '#!/bin/sh\nexit 1\n' > "$S/bin/rsyslog.sh"
    run bash "$M" resume --nas nas --password-file "$S/pw"
    [ "$status" -ne 0 ]
    [ -f "$state" ]
}

@test "mail-pause:pause 完成後釋放鎖" {
    set_password secret
    pause_mail 5
    flock -n "$lock" true
}

@test "mail-pause:pause 或 resume 持有鎖時到期檢查不動作" {
    set_password secret
    echo 1800000030 > "$S/now"
    pause_mail 1
    job=$(cron_job)
    echo 1800000120 > "$S/now"
    exec 8<"$lock"
    flock 8
    sh -c "$job"
    [ "$(alert_mail)" = FALSE ]
    [ -f "$state" ]
    exec 8<&-
    sh -c "$job"
    [ "$(alert_mail)" = TRUE ]
    ! test -e "$state" || false
}

@test "mail-pause:到期檢查持有鎖時 pause 等鎖釋放才改狀態檔" {
    set_password secret
    echo 1800000030 > "$S/now"
    pause_mail 1
    before=$(cat "$state")
    exec 8<"$lock"
    flock 8
    bash "$M" pause 5 --nas nas --password-file "$S/pw" > "$S/out" 2>&1 8<&- &
    pid=$!
    sleep 2
    [ "$(cat "$state")" = "$before" ]
    exec 8<&-
    wait "$pid"
    [ "$(cat "$state")" != "$before" ]
}

@test "mail-pause:到期檢查持有鎖時 resume 等鎖釋放才開回寄信" {
    echo 1800000030 > "$S/now"
    pause_mail 1
    exec 8<"$lock"
    flock 8
    bash "$M" resume --nas nas --password-file "$S/pw" > "$S/out" 2>&1 8<&- &
    pid=$!
    sleep 2
    [ -f "$state" ]
    [ "$(alert_mail)" = FALSE ]
    exec 8<&-
    wait "$pid"
    [ "$(alert_mail)" = TRUE ]
    ! test -e "$state" || false
}

@test "mail-pause:resume 執行中到期檢查不動作" {
    echo 1800000030 > "$S/now"
    pause_mail 1
    job=$(cron_job)
    echo 1800000120 > "$S/now"
    printf '%s\n' "$job" > "$S/hook"
    cat > "$S/bin/rsyslog.sh" <<'RSYSLOG'
#!/bin/sh
[ "$1" = restart ] || exit 1
echo restart >> "$S/log"
if [ -f "$S/hook" ]; then
    mv "$S/hook" "$S/hook.run" || exit 1
    sh -c "$(cat "$S/hook.run")"
fi
RSYSLOG
    : > "$S/log"
    run bash "$M" resume --nas nas --password-file "$S/pw"
    [ "$status" -eq 0 ]
    [ -f "$S/hook.run" ]
    [ "$(grep -cx 'setcfg TRUE' "$S/log")" -eq 1 ]
    [ "$(grep -cx restart "$S/log")" -eq 1 ]
    [ "$(alert_mail)" = TRUE ]
    ! test -e "$state" || false
}

@test "mail-pause:到期檢查取得鎖後重讀狀態檔到期時間" {
    set_password secret
    echo 1800000030 > "$S/now"
    pause_mail 1
    job=$(cron_job)
    echo 1800000120 > "$S/now"
    real=$(command -v python3)
    cat > "$S/python3" <<PY
#!/bin/sh
echo 1800000420 > "$state"
exec "$real" "\$@"
PY
    chmod +x "$S/python3"
    sh -c "$job"
    [ "$(alert_mail)" = FALSE ]
    [ "$(cat "$state")" = 1800000420 ]
}

@test "mail-pause:重啟 rsyslog 不會讓背景程序繼承鎖" {
    set_password secret
    echo 1800000030 > "$S/now"
    pause_mail 1
    job=$(cron_job)
    echo 1800000120 > "$S/now"
    cat > "$S/bin/rsyslog.sh" <<'RSYSLOG'
#!/bin/sh
[ "$1" = restart ] || exit 1
echo restart >> "$S/log"
sleep 30 >/dev/null 2>&1 3>&- &
echo $! >> "$S/bg"
RSYSLOG
    sh -c "$job"
    [ "$(alert_mail)" = TRUE ]
    flock -n "$lock" true || { kill $(cat "$S/bg"); false; }
    pause_mail 5
    run bash "$M" resume --nas nas --password-file "$S/pw"
    [ "$status" -eq 0 ]
    flock -n "$lock" true || { kill $(cat "$S/bg"); false; }
    kill $(cat "$S/bg") 2>/dev/null || true
}

@test "mail-pause:已有內容不同的舊排程時換成目前的排程" {
    set_password secret
    printf '0 3 * * * /bin/true\n* * * * * old-job || : #nas_setup-mail-pause\n' > "$cron"
    pause_mail 5
    [ "$(grep -c nas_setup-mail-pause "$S/loaded_crontab")" -eq 1 ]
    ! grep -q old-job "$S/loaded_crontab" || false
    grep -q fcntl "$S/loaded_crontab"
    grep -Fxq '0 3 * * * /bin/true' "$S/loaded_crontab"
    [ "$(cat "$cron")" = "$(cat "$S/loaded_crontab")" ]
}

@test "mail-pause:先單獨執行 sudo -k 再以 sudo -S 驗證密碼" {
    set_password secret
    pause_mail 5
    awk '$0 == "sudo-k" {k=NR} $0 == "sudo true" {t=NR} END {if (!k || !t || k > t) exit 1}' "$S/log"
}

@test "mail-pause:sudo 認證快取仍有效時密碼錯誤也會停止" {
    touch "$S/cached"
    echo different > "$S/expected_pw"
    run bash "$M" pause 5 --nas nas --password-file "$S/pw"
    [ "$status" -ne 0 ]
    [ "$(alert_mail)" = TRUE ]
    [ -z "$(find "$backups" -mindepth 1 -type d)" ]
}

@test "mail-pause:密碼錯誤時不改設定也不建立備份" {
    echo different > "$S/expected_pw"
    run bash "$M" pause 5 --nas nas --password-file "$S/pw"
    [ "$status" -ne 0 ]
    grep -qx sudo-fail "$S/log"
    [ "$(alert_mail)" = TRUE ]
    [ -z "$(find "$backups" -mindepth 1 -type d)" ]
}

@test "mail-pause:備份目錄權限為 700 且檔案權限為 600" {
    set_password secret
    pause_mail 5
    dirs=("$backups"/*/)
    [ "${#dirs[@]}" -eq 1 ]
    [ "$(stat -c %a "${dirs[0]}")" = 700 ]
    for file in syslog_server.conf rsyslog.conf crontab; do
        [ "$(stat -c %a "${dirs[0]}$file")" = 600 ]
    done
}

@test "mail-pause:透過 sudo 執行每個備份指令" {
    set_password secret
    pause_mail 5
    dirs=("$backups"/*/)
    d=${dirs[0]%/}
    grep -Eq "^sudo mktemp -d $backups/syslog-mail-pause-[^ ]+-XXXXXX\$" "$S/log"
    grep -Fxq "sudo chmod 700 $d" "$S/log"
    grep -Fxq "sudo cp $config $S/etc/rsyslog.conf $cron $d/" "$S/log"
    grep -Fxq "sudo chmod 600 $d/syslog_server.conf $d/rsyslog.conf $d/crontab" "$S/log"
}

@test "mail-pause:同一秒內重複暫停會建立不同的備份目錄" {
    set_password secret
    echo 1800000000 > "$S/now"
    pause_mail 5
    pause_mail 5
    dirs=("$backups"/*/)
    [ "${#dirs[@]}" -eq 2 ]
    for d in "${dirs[@]}"; do
        [ -f "${d}crontab" ]
    done
}

@test "mail-pause:resume 開回寄信並刪除狀態檔" {
    set_password secret
    pause_mail 5
    [ "$(alert_mail)" = FALSE ]
    [ -f "$state" ]
    : > "$S/log"
    run bash "$M" resume --nas nas --password-file "$S/pw"
    [ "$status" -eq 0 ]
    [ "$(alert_mail)" = TRUE ]
    ! test -e "$state" || false
    grep -qx restart "$S/log"
}

@test "mail-pause:status 不需要密碼並顯示寄信狀態和排程" {
    run bash "$M" status --nas nas
    [ "$status" -eq 0 ]
    [[ "$output" == *"alert mail"*TRUE* ]]
    [[ "$output" == *沒有暫停* ]]
    ! grep -q 'pw secret' "$S/args" || false
    ! grep -q 'pw secret' "$S/stdin" || false
}
