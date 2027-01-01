#!/usr/bin/env bats

load helper

setup() {
    common_setup
    S=/repo/onboard/upgrade-host.sh
    cd "$T"
    export TMPDIR=$T
    stub sleep
    stub date 'if [[ $1 == +%s ]]; then
        n=$(cat "$T/clock" 2>/dev/null || echo 0)
        echo $((n+100)) > "$T/clock"
        echo "$n"
    else /bin/date "$@"; fi'
    stub ssh 'env >> "$T/log/env"
        cmd=${!#}
        case "$cmd" in
            *"systemctl is-active"*)
                if [[ -e lost ]]; then rm lost; exit 255; fi
                if [[ -s queue ]]; then
                    head -1 queue | tr "|" "\\n"
                    sed -i 1d queue
                else echo result=; fi ;;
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
            *".part"*) [[ $cmd == *"$T/vault"* ]] || exit 2; exec bash -c "$cmd" ;;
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
    ! grep -rF 's3crEt$%#' "$T"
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
    stub timeout 'shift; if [[ ! -e dropped ]]; then touch dropped; exit 255; fi; exec "$@"'
    invoke
    [ "$status" -eq 0 ]
    [[ $output == *暫時連不上* ]]
    ! calls | grep 'sudo -S'
    [ ! -e launched ]
}

@test "running 但 unit 連續三分鐘未執行" {
    cat active.row > queue
    for i in 1 2 3 4 5; do sed 's/unit=active/unit=inactive/' active.row >> queue; done
    cat done.row >> queue
    invoke
    [ "$status" -eq 1 ]
    [[ $output == *服務* ]]
}

@test "停在 finish 重新傳檔接續，不跑 plan 和 prepare" {
    echo 'result=stopped|phase=finish|target=26.04|reason=測試原因|unit=inactive' > queue
    cat done.row >> queue
    invoke
    [ "$status" -eq 0 ]
    [[ $output == *測試原因* ]]
    calls | grep 'tar -'
    ! calls | grep -E 'auto.sh (plan|prepare)'
    [ -e launched ]
}

@test "已完成同版本只印報告" {
    cp done.row queue
    invoke
    [ "$status" -eq 0 ]
    [[ $output == *測試報告* ]]
    ! calls | grep 'sudo -S'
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
    run bash "$S" <<< $'box\n\n\n\ntest\n'
    [[ $output == *主機*版本*LDAP*備份*密碼*第一次連線* ]]
}

@test "確認前不備份" {
    run bash "$S" <<< $'box\n\n\n\ntest\nno\n'
    [[ $output == *計畫*要開始嗎* ]]
    ! calls | grep 'auto.sh prepare'
}

@test "連續斷線十五分鐘才停止追蹤" {
    cp active.row queue
    stub timeout 'exit 255'
    invoke
    [ "$status" -eq 5 ]
    [[ $output == *螢幕* && $output == *繼續* ]]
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
    ! calls | grep 'sudo -S'
}

@test "驗證成功後才改名，備份權限 600" {
    invoke --backup-to "vault:$T/vault"
    [ "$status" -eq 0 ]
    [ -e launched ]
    [ "$(stat -c %a vault/backup-test.tar.gz)" = 600 ]
    [ "$(<vault/backup-test.tar.gz)" = archive ]
    [ ! -e vault/backup-test.tar.gz.part ]
}
