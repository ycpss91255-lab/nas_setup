#!/usr/bin/env bats

load helper

setup() {
    common_setup
    export RU_ROOT="$T/root" RU_TEST_FAST=1 SUDO_USER=admin
    R=$RU_ROOT
    export D=$R/var/lib/onboard/release-upgrade
    A=$D-auto
    U=$R/etc/systemd/system/onboard-release-upgrade-auto.service
    export B=$R/proc/sys/kernel/random/boot_id
    S=$T/src/onboard/release-upgrade-auto.sh
    mkdir -p "$D" "${B%/*}" "${S%/*}" "$R/etc/apt/sources.list.d" "$R/etc/rsyslog.d"
    cp /repo/onboard/release-upgrade-auto.sh "$S"
    echo old > "$B"
    echo '5.00 4.00' > "$R/proc/uptime"
    echo VERSION_ID=24.04 > "$R/etc/os-release"
    stub id 'echo 0'
    stub sync
    stub uname 'if [[ $1 == -m ]]; then echo x86_64; else echo 6.8; fi'
    stub dpkg
    stub getent "echo test:x"
    stub do-release-upgrade 'echo "New release 26.04.1 LTS available."'
    stub systemctl 'case "$*" in
      "is-enabled systemd-networkd.service") if [[ -e $T/noise ]]; then echo masked; else echo disabled; fi; exit 1 ;;
      is-active*auto*) echo inactive; exit 3 ;;
      is-active*) if [[ -e $T/glitch ]]; then rm "$T/glitch"; exit 1; fi
        echo inactive; exit 3 ;;
      reboot) if [[ ! -e $T/hung ]]; then echo "boot-$BASHPID" > "$B"; rm -f "$T/need"; fi ;;
    esac'
    cat > "${S%/*}/release-upgrade.sh" <<'EOF'
echo "ru $*" >> "$T/log/calls"
[[ -z ${SUDO_USER:-} ]] || exit 2
case $1 in
    check)
        echo "  OK   沒有其他使用者互動登入"
        echo "  OK   沒有額外的 rootful 容器"
        if [[ -s $T/ng ]]; then echo "  NG   $(cat "$T/ng")"; exit 1; fi
        if [[ -e $T/need ]]; then echo "  NG   請先重開機"; exit 1; fi ;;
    backup) echo archive > "$D/backup-test.tar.gz"; sha256sum "$D/backup-test.tar.gz" ;;
    start) [[ ! -e $T/early ]] || exit 1
        cp "$B" "$D/upgrade.boot-id"
        echo VERSION_ID=26.04 > "$RU_ROOT/etc/os-release"
        echo 0 > "$D/upgrade.rc" ;;
    update) if [[ -f $T/pending ]]; then rm "$T/ng" "$T/pending"; touch "$T/need"; fi ;;
    wait-apt|precheck)
        if [[ -f $T/login-$1 ]]; then echo "沒有其他使用者互動登入" > "$T/ng"; fi
        if [[ $1 == precheck && -e $T/error ]]; then
            echo "錯誤:第一行"
            echo "錯誤:最後一行 /home/private/test 10.1.2.3"
            exit 1
        fi
        if [[ $1 == precheck ]] && [[ -e $T/bad ]]; then echo '  NG   LDAP 帳號 private'; exit 1; fi ;;
esac
if [[ -f $T/fail && $(cat "$T/fail") == "$1" ]]; then touch "$T/failed"; exit 1; fi
EOF
    for tool in host-audit host-noise; do
        printf '%s\n' 'echo "$0 $*" >> "$T/log/calls"' '[[ $1 != check || -e $T/noise ]]' > "${S%/*}/$tool.sh"
    done
    setup_done
}

teardown() { common_teardown; }
invoke() { run bash "$S" "$@"; }
prepare_auto() {
    invoke prepare --to 26.04 --ldap-user private
    echo "$output"
    [ "$status" -eq 0 ]
    invoke launch
    [ "$status" -eq 0 ]
}
drive() { invoke run; }
at_phase() { [ "$(cat "$A/phase")" = "$1" ]; }

@test "plan 比對架構、新版與已安裝版本，不建立狀態" {
    invoke plan --to 28.04
    [ "$status" -eq 1 ]
    [[ $output == *26.04* ]]
    invoke plan --to 24.04
    [ "$status" -eq 4 ]
    stub uname 'echo aarch64'
    invoke plan --to 26.04
    [ "$status" -eq 1 ]
    [ ! -e "$A" ]
}

@test "兩次重開、跨開機接續、移除 unit、報告和權限" {
    touch "$T/need" "$T/noise" "$R/etc/rsyslog.d/40-nas-audit-filter.conf" "$R/etc/test.dpkg-dist"
    echo 'Enabled: no' > "$R/etc/apt/sources.list.d/extra.sources"
    prepare_auto
    grep 'ExecStart=.*release-upgrade-auto.sh run' "$U"
    [ "$(stat -c %a "$A/repo")" = 700 ]
    drive
    at_phase rebooted1
    drive
    at_phase rebooted2
    drive
    [ "$status" -eq 0 ]
    [ "$(cat "$A/result")" = "done" ]
    [ ! -e "$A/repo" ]
    [ ! -e "$U" ]
    [ "$(calls | grep -c '^systemctl reboot')" -eq 2 ]
    calls | grep 'ru precheck --stage update'
    calls | grep 'ru precheck --ldap-user private'
    calls | grep 'host-noise.sh here'
    calls | grep 'systemctl is-enabled systemd-networkd.service'
    if calls | grep 'host-noise.sh check'; then false; fi
    calls | grep -Fx "sync -f $A"
    if calls | grep '^sync ' | grep -Fvx "sync -f $A"; then false; fi
    calls | grep 'host-audit.sh here'
    [ "$(stat -c %a "$A/run.log")" = 600 ]
    for word in 24.04 26.04 6.8 停機 test.dpkg-dist extra.sources verify.sh; do
        grep "$word" "$A/report.txt"
    done
    if grep private "$A/report.txt"; then false; fi
}

@test "不需第一次重開，查詢失敗後重試，未套用 noise 就跳過" {
    prepare_auto
    touch "$T/glitch"
    drive
    at_phase rebooted2
    drive
    [ "$status" -eq 0 ]
    [ "$(calls | grep -c '^systemctl reboot')" -eq 1 ]
    if calls | grep 'host-noise.sh here'; then false; fi
    [ "$(calls | grep -c 'is-active .*onboard-release-upgrade$')" -ge 2 ]
}

@test "兩次重開都拒絕登入、容器、使用者 session 內的 sudo 長工作與 precheck NG" {
    prepare_auto
    touch "$T/need"
    for p in reboot1 reboot2; do
        echo "$p" > "$A/phase"
        if [[ $p == reboot2 ]]; then
            echo VERSION_ID=26.04 > "$R/etc/os-release"
            echo 0 > "$D/upgrade.rc"
        fi
        for label in '沒有其他使用者互動登入' '沒有額外的 rootful 容器'; do
            echo "$label" > "$T/ng"
            drive
            [ "$status" -eq 1 ]
            grep "$label" "$A/reason"
        done
        rm "$T/ng"
        mkdir -p "$R/proc/555"
        echo '0::/user.slice/user-1001.slice/session-7.scope' > "$R/proc/555/cgroup"
        echo 'Uid: 0' > "$R/proc/555/status"
        echo python > "$R/proc/555/comm"
        drive
        [ "$status" -eq 1 ]
        rm -r "$R/proc/555"
        touch "$T/bad"
        drive
        [ "$status" -eq 1 ]
        at_phase "$p"
        grep LDAP "$A/report.txt"
        if grep private "$A/report.txt"; then false; fi
        rm "$T/bad"
    done
    if calls | grep 'systemctl reboot'; then false; fi
}

@test "boot ID 未變重做 gate，重開未發生就停下" {
    prepare_auto
    echo rebooted1 > "$A/phase"
    cp "$B" "$A/boot-id"
    touch "$T/hung" "$T/need"
    drive
    at_phase reboot1
    [ "$(cat "$A/result")" = stopped ]
    calls | grep 'systemctl reboot'
    if calls | grep 'ru start'; then false; fi
}

@test "finish、reboot2、postcheck、cleanup 失敗從原階段接續" {
    prepare_auto
    for pair in finish:finish reboot2:precheck postcheck:postcheck cleanup:cleanup; do
        echo "${pair#*:}" > "$T/fail"
        drive
        if [[ ${pair%:*} == postcheck ]]; then at_phase rebooted2; drive; fi
        [ "$status" -eq 1 ]
        at_phase "${pair%:*}"
        [ "$(cat "$A/result")" = stopped ]
        invoke prepare --to 26.04
        [[ $output == *接續* ]]
        at_phase "${pair%:*}"
    done
    rm "$T/fail"
    drive
    at_phase "done"
    [ "$(calls | grep -c 'ru start')" -eq 1 ]
    [ "$(calls | grep -c 'ru update')" -eq 1 ]
    [ "$(calls | grep -c 'ru backup')" -eq 1 ]
}

@test "已換版本但缺 rc 或 audit 不乾淨，不能重開、完成或放棄" {
    prepare_auto
    echo upgrade > "$A/phase"
    echo VERSION_ID=26.04 > "$R/etc/os-release"
    drive
    grep '套件只裝了一半' "$A/reason"
    invoke abort
    [ "$status" -eq 1 ]
    echo 0 > "$D/upgrade.rc"
    stub dpkg 'echo broken'
    drive
    [ "$status" -eq 1 ]
    if calls | grep 'systemctl reboot'; then false; fi
}

@test "中斷且舊版要先 check 全過，started 後不再強制備份" {
    prepare_auto
    echo upgrade > "$A/phase"
    touch "$A/started" "$D/upgrade.boot-id"
    touch -d "25 hours ago" "$D/backup-test.tar.gz"
    echo '沒有鎖定套件' > "$T/ng"
    drive
    grep 升級中斷 "$A/reason"
    rm "$T/ng"
    echo 1 > "$D/upgrade.rc"
    drive
    at_phase rebooted2
    [ "$(calls | grep -c '^ru backup --force')" -eq 1 ]
    calls | grep '^ru backup$'
}

@test "第一次啟動前重做過期備份，啟動前失敗可重試" {
    prepare_auto
    touch -d "25 hours ago" "$D/backup-test.tar.gz"
    touch "$T/early"
    drive
    at_phase upgrade
    [ ! -e "$A/started" ]
    [ "$(calls | grep -c '^ru backup --force')" -eq 2 ]
    rm "$T/early"
    drive
    at_phase rebooted2
}

@test "待更新套件最多退回兩次" {
    prepare_auto
    for _ in 1 2 3; do
        echo upgrade > "$A/phase"
        echo '沒有待更新套件' > "$T/ng"
        drive
        [ "$status" -eq 1 ]
    done
    [ "$(calls | grep -c 'ru update')" -eq 2 ]
}

@test "放棄前檢查舊版套件狀態" {
    prepare_auto
    stub dpkg 'echo broken'
    invoke abort
    [ "$status" -eq 1 ]
    stub dpkg
    stub getent "echo test:x"
    invoke abort
    [ "$status" -eq 0 ]
    [ "$(cat "$A/result")" = aborted ]
    calls | grep 'ru abort'
    calls | grep 'systemctl reset-failed onboard-release-upgrade-auto.service onboard-release-upgrade.service'
}

@test "排除自身 session、sshd 與 rootless docker，保留 user service 工作和 cron" {
    stub getent 'echo local:x'
    mkdir -p "$R/proc"/{self,111,112,113}
    echo '0::/user.slice/user-1000.slice/session-2.scope' > "$R/proc/self/cgroup"
    cp "$R/proc/self/cgroup" "$R/proc/111/cgroup"
    echo bash > "$R/proc/111/comm"
    echo '0::/user.slice/user-1000.slice/session-3.scope' > "$R/proc/112/cgroup"
    echo sshd-session > "$R/proc/112/comm"
    echo '0::/user.slice/user-1000.slice/user@1000.service/app.slice/docker.service' > "$R/proc/113/cgroup"
    echo dockerd > "$R/proc/113/comm"
    invoke plan --to 26.04
    [ "$status" -eq 0 ]
    for unit in run-abc.service tmux-spawn-123.scope vte-spawn-123.scope; do
        echo "0::/user.slice/user-1000.slice/user@1000.service/app.slice/$unit" > "$R/proc/113/cgroup"
        invoke plan --to 26.04
        [ "$status" -eq 1 ]
        [[ $output == *local*dockerd* ]]
    done
    echo '0::/system.slice/cron.service' > "$R/proc/113/cgroup"
    echo 'Uid: 70000' > "$R/proc/113/status"
    invoke plan --to 26.04
    [ "$status" -eq 1 ]
}

@test "停在 update 後接續，第二次重開失敗重做 gate，不會重跑升級" {
    prepare_auto
    echo update > "$T/fail"
    drive
    at_phase update
    [ "$(cat "$A/result")" = stopped ]
    rm "$T/fail"
    touch "$T/hung"
    drive
    at_phase reboot2
    [ "$(cat "$A/result")" = stopped ]
    rm "$T/hung"
    drive
    at_phase rebooted2
    drive
    at_phase "done"
    [ "$(calls | grep -c 'ru start')" -eq 1 ]
    [ "$(calls | grep -c 'ru precheck')" -eq 2 ]
    invoke status
    [[ $output == result=done*phase=done*reason=*seconds=* ]]
}

@test "服務已在執行，launch 不換副本，abort 被拒絕" {
    prepare_auto
    : > "$T/log/calls"
    stub systemctl 'echo active'
    echo old > "$A/repo/onboard/version"
    invoke launch
    [ "$status" -eq 0 ]
    [ -e "$A/repo/onboard/version" ]
    invoke abort
    [ "$status" -eq 1 ]
    if calls | grep 'systemctl start'; then false; fi
}

@test "服務查詢短暫失敗且版本仍在變更，等服務結束才處理" {
    prepare_auto
    echo upgrade > "$A/phase"
    touch "$A/started"
    stub systemctl 'if [[ $* == "is-active onboard-release-upgrade" ]]; then
        if [[ ! -f $T/once ]]; then touch "$T/once"; echo active
        elif [[ ! -f $T/twice ]]; then touch "$T/twice"; exit 1
        else echo 0 > "$D/upgrade.rc"; echo VERSION_ID=26.04 > "$RU_ROOT/etc/os-release"; echo inactive; exit 3; fi
    elif [[ $1 == reboot ]]; then echo new > "$B"; fi'
    drive
    at_phase rebooted2
    if calls | grep 'ru start'; then false; fi
}

@test "stopped 寫入失敗保留原狀態並清除暫存檔" {
    prepare_auto
    echo update > "$T/fail"
    for key in phase result times; do
        [ -s "$A/$key" ]
        cp "$A/$key" "$T/$key"
    done
    for tool in cat chmod mv; do
        rm -f "$T/failed"
        stub "$tool" 'if [[ -e $T/failed && ( $# == 0 || $* == *".state."* ) ]]; then exit 1; fi
            exec "/usr/bin/${0##*/}" "$@"'
        drive
        [ "$status" -eq 1 ]
        [ -e "$T/failed" ]
        rm "$T/bin/$tool"
        for key in phase result times; do cmp "$A/$key" "$T/$key"; done
        [ -z "$(find "$A" -name ".state.*")" ]
    done
}

@test "precheck 或 wait-apt 期間登入會阻止重開" {
    prepare_auto
    echo reboot1 > "$A/phase"
    touch "$T/need"
    for step in precheck wait-apt; do
        touch "$T/login-$step"
        drive
        [ "$status" -eq 1 ]
        at_phase reboot1
        grep 登入 "$A/reason"
        rm "$T/login-$step" "$T/ng"
    done
    if calls | grep '^systemctl reboot'; then false; fi
}

@test "第一次重開後退回 update 又需重開，停在 reboot1 等重新確認" {
    touch "$T/need"
    prepare_auto
    drive
    at_phase rebooted1
    echo '沒有待更新套件' > "$T/ng"
    touch "$T/pending"
    drive
    [ "$status" -eq 1 ]
    at_phase reboot1
    grep -Fx '需要再多重開一次,重跑同一指令並確認後繼續' "$A/reason"
    [ "$(cat "$A/allowed")" = 1 ]
    [ "$(calls | grep -c '^systemctl reboot')" -eq 1 ]
    invoke launch
    [ "$status" -eq 0 ]
    [ "$(cat "$A/allowed")" = 2 ]
    drive
    at_phase rebooted1
    drive
    at_phase rebooted2
    [ "$(cat "$A/allowed")" = 0 ]
}

@test "launch 按階段及 boot_id 計算額度" {
    prepare_auto
    cp "$B" "$A/boot-id"
    for pair in update:2 reboot1:2 rebooted1:2 upgrade:1 finish:1 reboot2:1 rebooted2:1 postcheck:0; do
        echo "${pair%:*}" > "$A/phase"
        invoke launch
        [ "$(cat "$A/allowed")" = "${pair#*:}" ]
    done
    echo new > "$B"
    for n in 1 2; do
        echo rebooted$n > "$A/phase"
        invoke launch
        [ "$(cat "$A/allowed")" -eq "$((2-n))" ]
    done
}

@test "未滿一天沿用備份，已開始且 audit 不乾淨不備份" {
    prepare_auto
    touch -d '22 hours ago' "$D/backup-test.tar.gz"
    touch "$T/early"
    drive
    [ "$(calls | grep -c 'ru backup')" -eq 1 ]
    touch "$A/started"
    touch -d '25 hours ago' "$D/backup-test.tar.gz"
    stub dpkg 'echo broken'
    drive
    [ "$status" -eq 1 ]
    [ "$(calls | grep -c 'ru backup')" -eq 1 ]
    for file in reason report.txt; do
        grep '先看.*log.*sudo dpkg --configure -a.*sudo apt-get -f install.*重跑同一指令' "$A/$file"
    done
}

@test "新流程清除舊升級結果，查詢逾時視為執行中" {
    touch "$D"/{upgrade.rc,upgrade.log,upgrade.boot-id}
    stub timeout 'if [[ $1 == 20 && $2 == systemctl ]]; then echo inactive; exit 124; fi; exec /usr/bin/timeout "$@"'
    invoke prepare --to 26.04
    [ "$status" -eq 1 ]
    calls | grep 'timeout 20 systemctl is-active onboard-release-upgrade'
    for key in rc log boot-id; do [ -e "$D/upgrade.$key" ]; done
    rm "$T/bin/timeout"
    prepare_auto
    for key in rc log boot-id; do [ ! -e "$D/upgrade.$key" ]; done
}

@test "空 rc 是中斷，不退回 update 或重啟升級" {
    prepare_auto
    echo upgrade > "$A/phase"
    touch "$D/upgrade.rc"
    drive
    [ "$status" -eq 1 ]
    grep 升級中斷 "$A/reason"
    echo '沒有待更新套件' > "$T/ng"
    drive
    at_phase upgrade
    if calls | grep -E '^ru (update|start)'; then false; fi
}

@test "只有請先重開機，未開始或失敗後皆退回 reboot1 並保留最後一次額度" {
    prepare_auto
    touch "$T/need"
    for attempt in first retry; do
        echo upgrade > "$A/phase"
        if [[ $attempt == retry ]]; then touch "$A/started"; echo 1 > "$D/upgrade.rc"; fi
        invoke launch
        drive
        at_phase reboot1
        grep '需要再多重開一次' "$A/reason"
        if grep '不要重開' "$A/reason"; then false; fi
    done
    if calls | grep '^systemctl reboot'; then false; fi
}

@test "gate 允許的 NG 不列入原因，僅保留最後一行錯誤並隱藏個資" {
    prepare_auto
    echo reboot1 > "$A/phase"
    touch "$T/need" "$T/error"
    drive
    grep '錯誤:最後一行' "$A/reason"
    if grep -E '請先重開機|第一行|private|10\.1\.2\.3' "$A/reason"; then false; fi
}

@test "兩次都已手動重開就跳過重開" {
    prepare_auto
    echo reboot1 > "$A/phase"
    echo precheck > "$T/fail"
    drive
    at_phase reboot2
    cmp "$B" "$A/finish.boot"
    echo new > "$B"
    drive
    at_phase "done"
    [ "$(calls | grep -c '^ru precheck')" -eq 1 ]
    if calls | grep '^systemctl reboot'; then false; fi
}

@test "升級腳本讀檔不使用 Bash 的空命令替換" {
    run grep -F '$(<' /repo/onboard/{release-upgrade-auto,release-upgrade,upgrade-host}.sh
    [ "$status" -eq 1 ]
}

@test "下載中斷沒有結果檔，檢查全過就重新啟動，需重開則停下" {
    prepare_auto
    echo upgrade > "$A/phase"
    touch "$A/started" "$D/upgrade.boot-id" "$T/need"
    drive
    [ "$status" -eq 1 ]
    at_phase upgrade
    grep 升級中斷 "$A/reason"
    if calls | grep '^ru start'; then false; fi
    rm "$T/need"
    drive
    at_phase rebooted2
    [ "$(calls | grep -c '^ru start')" -eq 1 ]
}

@test "備份滿 23 小時就重做，避免啟動時剛好過期" {
    prepare_auto
    touch -d "23 hours ago" "$D/backup-test.tar.gz"
    drive
    [ "$(calls | grep -c '^ru backup --force')" -eq 2 ]
}

@test "下載中斷沒有結果檔，又有待更新套件時停下，不重新啟動" {
    prepare_auto
    echo upgrade > "$A/phase"
    touch "$A/started" "$D/upgrade.boot-id"
    echo '沒有待更新套件' > "$T/ng"
    drive
    [ "$status" -eq 1 ]
    at_phase upgrade
    grep 升級中斷 "$A/reason"
    if calls | grep -E '^ru (update|start)'; then false; fi
}

@test "中斷後來源已被改過就停下要求放棄，內容相同才重新啟動" {
    prepare_auto
    L=$R/etc/apt/sources.list.d/ubuntu.sources
    for rc in '' 1; do
        echo upgrade > "$A/phase"
        rm -f "$D/upgrade.rc"
        touch "$A/started" "$D/upgrade.boot-id"
        if [[ $rc ]]; then echo "$rc" > "$D/upgrade.rc"; fi
        sleep 0.05
        echo noble > "$L.distUpgrade"
        echo resolute > "$L"
        drive
        [ "$status" -eq 1 ]
        at_phase upgrade
        grep '套件來源.*放棄' "$A/reason"
    done
    if calls | grep '^ru start'; then false; fi
    rm "$L"
    drive
    at_phase upgrade
    grep '套件來源.*放棄' "$A/reason"
    echo noble > "$L"
    drive
    at_phase rebooted2
}
