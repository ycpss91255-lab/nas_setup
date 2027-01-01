#!/usr/bin/env bats

load helper

setup() {
    common_setup
    S=/repo/onboard/upgrade-host.sh
    cd "$T" || return 1
    export TMPDIR=$T
    stub sleep
    stub date 'if [[ $1 == +%s ]]; then
        n=$(cat "$T/clock" 2>/dev/null || echo 0)
        echo $((n+100)) > "$T/clock"
        echo "$n"
    else /bin/date "$@"; fi'
    stub ssh 'env >> "$T/log/env"
        [[ $1 == -T ]] || exit 2
        cmd=${!#}
        case "$cmd" in
            admin@box|box)
                if [[ -e cancel && $* == *-MNf* ]]; then kill -INT "$PPID"; fi
                exit 0 ;;
            "sh -c "*) sh -n -c "$cmd" || exit 2 ;;
            *) exit 2 ;;
        esac
        case "$cmd" in
            *"systemctl is-active"*)
                if [[ -e lost ]]; then rm lost; exit 255; fi
                if [[ -d state ]]; then
                    cmd=${cmd//\/var\/lib\/onboard\/release-upgrade-auto/$T/state}
                    exec sh -c "$cmd"
                fi
                row=$(head -1 queue)
                sed -i 1d queue
                [[ $row != lost ]] || exit 255
                echo boot=old
                echo unit=inactive
                echo "$row" | tr "|" "\n"
                if [[ $row != *partial* ]]; then echo complete=1; fi ;;
            *"mktemp -d"*) echo /tmp/tmp.ABCD ;;
            *"tar -"*) cat >/dev/null ;;
            *"sudo -S"*)
                IFS= read -r pw || exit 1
                if [[ -e wrong ]]; then echo "sudo: authentication failure" >&2; exit 1; fi
                case "$cmd" in
                    *plan*) echo 計畫 ;;
                    *prepare*) echo "$(printf archive | sha256sum | cut -d" " -f1)  /var/lib/onboard/release-upgrade/backup-test.tar.gz" ;;
                    *launch*) touch launched ;;
                    *cat*) if [[ -f corrupt ]]; then printf damaged; else printf archive; fi ;;
                esac ;;
            *".part"*) [[ $cmd == *"$T/vault"* ]] || exit 2; exec sh -c "$cmd" ;;
            *report.txt*) echo 測試報告 ;;
        esac
        exit 0'
    echo 'result=done|target=26.04|phase=done|unit=inactive' > done.row
    echo 'result=running|phase=upgrade|target=26.04|unit=active' > active.row
    echo result= > queue
    cat done.row >> queue
    setup_done
}

teardown() { common_teardown; }
invoke() {
    run bash -x "$S" --host admin@box --yes --to 26.04 --ldap-user '' --backup-to '' "$@" <<< 's3crEt$%#'
}

@test "密碼只在輸入，追蹤完成存報告" {
    invoke
    [ "$status" -eq 0 ]
    [ -e launched ]
    [[ $output != *'s3crEt$%#'* ]]
    run grep -rF 's3crEt$%#' "$T"
    [ "$status" -eq 1 ]
    grep 人操作 upgrade-report-box-*.txt
    grep 腳本 upgrade-report-box-*.txt
    calls | grep BatchMode=yes
}

@test "錯密碼只試一次，拒絕不安全的密碼檔" {
    touch wrong
    invoke
    [ "$status" -eq 1 ]
    [[ $output == *密碼* ]]
    [ "$(calls | grep -c 'sudo -S')" -eq 1 ]
    echo test > pw
    chmod 644 pw
    invoke --password-file pw
    [ "$status" -eq 1 ]
    [ "$(calls | grep -c 'sudo -S')" -eq 1 ]
}

@test "直接追蹤，短暫斷線不重做" {
    cat active.row done.row > queue
    stub timeout 'shift; if [[ " $* " != *" -S "* && ! -e dropped ]]; then touch dropped; exit 255; fi; exec "$@"'
    invoke
    [ "$status" -eq 0 ]
    [[ $output == *暫時連不上* ]]
    if calls | grep 'sudo -S'; then false; fi
    [ ! -e launched ]
}

@test "running 但 unit 連續三分鐘未執行" {
    cat active.row > queue
    for _ in 1 2 3 4 5; do sed 's/unit=active/unit=inactive/' active.row >> queue; done
    cat done.row >> queue
    invoke
    [ "$status" -eq 1 ]
    [[ $output == *服務* ]]
    [ -z "$(find . -name 'upgrade-report-*')" ]
}

@test "停在 finish 重新傳檔接續，不跑 plan 和 prepare" {
    echo 'result=stopped|phase=finish|target=26.04|reason=測試原因|unit=inactive' > queue
    cat done.row >> queue
    invoke
    [ "$status" -eq 0 ]
    [[ $output == *測試原因* ]]
    calls | grep 'tar -'
    if calls | grep -E 'auto.sh (plan|prepare)'; then false; fi
    [ -e launched ]
}

@test "已完成同版本只印報告" {
    cp done.row queue
    invoke
    [ "$status" -eq 0 ]
    [[ $output == *測試報告* ]]
    if calls | grep 'sudo -S'; then false; fi
}

@test "備份雜湊不同時不啟動" {
    touch corrupt
    invoke --backup-to "vault:$T/vault"
    [ "$status" -eq 1 ]
    calls | grep '.part'
    [ -d vault ]
    [ ! -e vault/backup-test.tar.gz ]
    [ ! -e launched ]
}

@test "第一次連線前問完資料，計畫後只確認一次" {
    stub ssh 'echo 第一次連線 >&2; exit 255'
    run bash "$S" <<< $'box\nadmin\n\n\n\ntest\n'
    [[ $output == *主機*管理帳號*版本*LDAP*備份*密碼*第一次連線* ]]
}

@test "確認前不備份" {
    run bash "$S" <<< $'box\nadmin\n\n\n\ntest\nno\n'
    [[ $output == *計畫*要開始嗎* ]]
    if calls | grep 'auto.sh prepare'; then false; fi
}

@test "連續斷線十五分鐘才停止追蹤" {
    cp active.row queue
    stub timeout 'shift; if [[ " $* " == *" -S "* ]]; then exec "$@"; fi; exit 255'
    invoke
    [ "$status" -eq 5 ]
    [[ $output == *螢幕* && $output == *繼續* ]]
    [ -z "$(find . -name 'upgrade-report-*')" ]
    grep '15 分鐘.*服務停止.*不存報告' /repo/onboard/README.md
    grep '管理者自己的其他 SSH 登入.*tmux' /repo/onboard/README.md
}

@test "備份未完成重做 prepare，停下存報告" {
    echo 'result=running|phase=prepare|target=26.04|unit=inactive' > queue
    echo 'result=stopped|phase=update|reason=檢查失敗|unit=inactive' >> queue
    invoke
    [ "$status" -eq 1 ]
    [[ $output == *檢查失敗* ]]
    calls | grep 'auto.sh prepare'
    grep 測試報告 upgrade-report-box-*.txt
}

@test "接續拒絕變更目標版本" {
    echo 'result=stopped|phase=finish|target=24.04|unit=inactive' > queue
    invoke
    [ "$status" -eq 1 ]
    if calls | grep 'sudo -S'; then false; fi
}

@test "驗證成功後才改名，備份權限 600" {
    mkdir vault
    echo stale > vault/backup-test.tar.gz.part
    invoke --backup-to "vault:$T/vault"
    [ "$status" -eq 0 ]
    [ -e launched ]
    [ "$(stat -c %a vault/backup-test.tar.gz)" = 600 ]
    [ "$(cat vault/backup-test.tar.gz)" = archive ]
    [ ! -e vault/backup-test.tar.gz.part ]
}

@test "狀態讀不到與斷線共用十五分鐘，不重做 plan 或下載報告" {
    cp active.row queue
    for _ in 1 2; do
        echo lost
        echo 'result= |phase=upgrade|unit=active'
        echo 'result=running|phase=upgrade|unit='
        echo 'result=running|phase=upgrade|unit=active|partial'
        echo 'result=|has_phase=1'
    done >> queue
    cat done.row >> queue
    invoke
    [ "$status" -eq 5 ]
    [[ $output == *暫時連不上*狀態讀不到* ]]
    [ "$(cat queue)" = "$(cat done.row)" ]
    if calls | grep -E 'sudo -S|report.txt'; then false; fi
}

@test "實際 snapshot 拒絕空白 result、讀取失敗和查詢失敗" {
    mkdir state
    stub systemctl 'echo inactive; exit 3'
    touch state/phase
    echo ' ' > state/result
    run bash "$S" status --host box
    [ "$status" -eq 5 ]
    echo running > state/result
    echo upgrade > state/phase
    for key in reason target backup sha256 phase-start boot-id; do
        mkdir "state/$key"
        run bash "$S" status --host box
        [ "$status" -eq 5 ]
        rmdir "state/$key"
    done
    run bash "$S" status --host box
    [ "$status" -eq 0 ]
    [[ $output == *phase=upgrade* ]]
    stub systemctl 'echo inactive; exit 1'
    run bash "$S" status --host box
    [ "$status" -eq 5 ]
}

@test "重開後停止重計五分鐘，activating 不算停止" {
    cp active.row queue
    for state in inactive:old inactive:old failed:new failed:new failed:new activating:new activating:new activating:new activating:new; do
        echo "result=running|phase=rebooted1|unit=${state%:*}|boot=${state##*:}" >> queue
    done
    cat done.row >> queue
    invoke
    [ "$status" -eq 0 ]
    cp active.row queue
    for _ in 1 2 3 4; do echo 'result=running|phase=upgrade|unit=failed|boot=new' >> queue; done
    invoke
    [ "$status" -eq 1 ]
    [[ $output == *"5 分鐘"* ]]
}

@test "Ctrl-C 在啟動前取消，啟動後停止追蹤" {
    touch cancel
    invoke
    [ "$status" -eq 130 ]
    [[ $output == *已取消,主機上沒有開始升級* ]]
    [ ! -e launched ]
    rm cancel
    stub sleep 'kill -INT "$PPID"'
    echo result= > queue
    cat active.row >> queue
    invoke
    [ "$status" -eq 130 ]
    [ -e launched ]
    [[ $output == *流程仍會繼續* ]]
}

@test "接續顯示與 launch 相同的重開額度" {
    for pair in update:2 reboot1:2 rebooted1:2 upgrade:1 finish:1 reboot2:1 rebooted2:1 postcheck:0; do
        echo "result=stopped|target=26.04|phase=${pair%:*}|boot-id=old" > queue
        cat done.row >> queue
        invoke
        [ "$status" -eq 0 ]
        [[ $output == *"最多還會重開 ${pair#*:} 次"* ]]
    done
}

@test "管理帳號必須指定，不使用 SSH 設定的預設帳號" {
    for value in '' 'a b' '-x' 'a@b'; do
        run bash "$S" --host box --user "$value" --yes < /dev/null
        [ "$status" -eq 1 ]
        [[ $output == *管理帳號* ]]
    done
    run bash "$S" <<< $'box\n\n'
    [ "$status" -eq 1 ]
    [[ $output == *管理帳號* ]]
    run bash "$S" abort --host box <<< ''
    [ "$status" -eq 1 ]
    [[ $output == *管理帳號* ]]
    run bash "$S" --host admin@box --user other --yes < /dev/null
    [ "$status" -eq 1 ]
    [[ $output == *重複* ]]
    if calls | grep '^ssh'; then false; fi
}

@test "指定的管理帳號用在連線與計畫" {
    run bash "$S" --host box --user admin --yes --to 26.04 --ldap-user '' --backup-to '' <<< test
    [ "$status" -eq 0 ]
    calls | grep -- '-MNf admin@box'
    [[ $output == *管理帳號*admin* ]]
    grep -- '--user' /repo/onboard/README.md
}

@test "prepare 只寫了 phase 就中斷時，重跑會重做 prepare" {
    echo 'result=|has_phase=1|phase=prepare|unit=inactive' > queue
    cat done.row >> queue
    invoke
    [ "$status" -eq 0 ]
    calls | grep 'auto.sh prepare'
    [ -e launched ]
}

@test "第一次讀狀態卡住也有時限" {
    stub timeout 'shift; if [[ " $* " == *" -S "* ]]; then exit 124; fi; exec "$@"'
    invoke
    [ "$status" -eq 5 ]
    [[ $output == *暫時連不上* ]]
    if calls | grep 'sudo -S'; then false; fi
}
