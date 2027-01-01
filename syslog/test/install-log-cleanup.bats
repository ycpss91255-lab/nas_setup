#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"
    export S PATH="$S/bin:$PATH"
    deploy="$BATS_TEST_DIRNAME/../install-log-cleanup.sh"
    cron="$S/etc/config/crontab"
    target="$S/share/log-cleanup"
    marker='#nas_setup-log-cleanup'
    mkdir -p "$S/bin" "$S/etc/config" "$S/share/nas-backup" "$S/share/Container"
    chmod 755 "$S/share"
    printf '%s\n' '0 3 * * * /bin/true' '* * * * * /bin/true #nas_setup-sim-watchdog' > "$cron"
    cp "$cron" "$S/original"
    echo '  dummy admin password  ' > "$S/pw"
    echo wrong > "$S/wrong"
    chmod 600 "$S/pw" "$S/wrong"
    cat > "$S/bin/ssh" <<'EOF'
#!/bin/bash
set -eu
remote=${!#}
[[ $remote == 'bash -s -- '* ]] || exit 1
read -ra args <<< "${remote#bash -s -- }"
sed "
    s@/etc/config@$S/etc/config@g
    s@/share/@$S/share/@g
    s@/usr/bin/crontab@$S/bin/crontab@g
    s@/usr/local/Python3/bin/python3@$S/bin/nas-python@g
" > "$S/stdin"
exec bash -s -- "${args[@]}" < "$S/stdin"
EOF
    cat > "$S/bin/sudo" <<'EOF'
#!/bin/bash
set -eu
echo "$*" >> "$S/sudo.log"
[[ $1 != -k ]] || exit 0
[[ $1 == -S && $2 == -p && $3 == '' ]] || exit 2
shift 3
IFS= read -r password
[[ $password == "$(<"$S/pw")" ]] || exit 1
exec "$@"
EOF
    cat > "$S/bin/crontab" <<'EOF'
#!/bin/bash
cp "$1" "$S/loaded"
EOF
    cat > "$S/bin/nas-python" <<'EOF'
#!/bin/bash
[[ $1 == -I && $2 == "$S/share/log-cleanup/log-cleanup.py" ]] || exit 1
[[ " $* " == *" --dry-run "* ]] || exit 1
echo "$*" >> "$S/runs"
echo '試跑結果 732'
EOF
    cat > "$S/bin/chown" <<'EOF'
#!/bin/bash
echo "$*" >> "$S/chown.log"
EOF
    cat > "$S/bin/id" <<'EOF'
#!/bin/bash
[[ $1 == -u ]] && echo "${FAKE_UID:-1000}" || exec /usr/bin/id "$@"
EOF
    chmod +x "$S"/bin/*
}

teardown() { rm -rf "$S"; }

deploy_action() {
    local action=$1
    shift
    if [ "$action" != check ]; then
        set -- --password-file "${password_file:-$S/pw}" "$@"
    fi
    run bash "$deploy" "$action" --nas 192.0.2.1 "$@"
    echo "$output"
    [ -f "$deploy" ]
}

install_cleanup() {
    deploy_action install --host 192.0.2.2 --days 45 --percent 85
    [ "$status" -eq 0 ]
}

expected_jobs() {
    local command="$S/bin/nas-python -I $target/log-cleanup.py --dir $S/share/syslog --state $target/state/history.json"
    command+=" --host 192.0.2.2 --days 45 --percent 85 --user $(id -un)"
    full="7 * * * * $command $marker"
    space="0-6,8-59 * * * * $command --space-only $marker"
}

@test "安裝、舊版單行升級及重裝保留其他排程，第七分鐘只完整清理" {
    mkdir -m 755 "$S/share/volume"
    mv "$S/share/Container" "$S/share/volume/"
    ln -s volume/Container "$S/share/Container"
    target="$S/share/volume/log-cleanup"
    expected_jobs
    for mode in fresh upgrade reinstall; do
        if [ "$mode" = upgrade ]; then
            cp "$S/original" "$cron"
            echo "$full" >> "$cron"
        fi
        install_cleanup
        cmp "$BATS_TEST_DIRNAME/../log-cleanup.py" "$target/log-cleanup.py"
        [ "$(stat -c %a "$target/log-cleanup.py")" = 755 ]
        [ -d "$target/state" ]
        [ "$(stat -c %a "$target/state")" = 700 ]
        grep -v '#nas_setup-log-cleanup$' "$cron" > "$S/other"
        cmp "$S/original" "$S/other"
        [ "$(grep -c "$marker$" "$cron")" -eq 2 ]
        grep -Fx "$full" "$cron"
        grep -Fx "$space" "$cron"
        cmp "$cron" "$S/loaded"
    done
    grep -Fx -- "-R $(id -un) $target/state" "$S/chown.log"
}

@test "檢查成功時顯示試跑結果，不使用 sudo" {
    install_cleanup
    rm -f "$S/sudo.log"
    deploy_action check
    [ "$status" -eq 0 ]
    [[ $output == *'試跑結果 732'* ]]
    [ "$(wc -l < "$S/runs")" -eq 1 ]
    [[ $(<"$S/runs") != *--space-only* ]]
    [ ! -e "$S/sudo.log" ]
}

reject_jobs() {
    cp "$S/original" "$cron"
    printf '%s\n' "$@" >> "$cron"
    deploy_action check
    [ "$status" -ne 0 ]
}

@test "任一排程缺漏、重複、時間或指令不符時檢查失敗" {
    install_cleanup
    expected_jobs
    for job in "$full" "$space"; do
        reject_jobs "$job"
        reject_jobs "$full" "$space" "$job"
        for changed in "0-59 ${job#* }" "${job/192.0.2.2/192.0.2.3}" "${job/--days 45/--days 46}" \
                       "${job/--percent 85/--percent 86}" "${job/--user /--user other_}"; do
            if [ "$job" = "$full" ]; then
                reject_jobs "$changed" "$space"
            else
                reject_jobs "$full" "$changed"
            fi
        done
    done
    reject_jobs "$full" "${space/ --space-only/}"
    reject_jobs "${full/ $marker/ --space-only $marker}" "$space"
}

@test "未安裝、缺少排程、腳本異動或缺少狀態目錄時檢查失敗" {
    deploy_action check
    [ "$status" -ne 0 ]
    install_cleanup
    rm -f "$S/sudo.log"
    cp "$S/original" "$cron"
    deploy_action check
    [ "$status" -ne 0 ]
    cp "$S/loaded" "$cron"
    echo changed >> "$target/log-cleanup.py"
    deploy_action check
    [ "$status" -ne 0 ]
    cp "$BATS_TEST_DIRNAME/../log-cleanup.py" "$target/log-cleanup.py"
    mv "$target/state" "$S/saved"
    deploy_action check
    [ "$status" -ne 0 ]
    [ ! -e "$S/sudo.log" ]
}

@test "移除腳本、狀態與清理排程，保留其他排程" {
    install_cleanup
    expected_jobs
    grep -Fx "$full" "$cron"
    grep -Fx "$space" "$cron"
    echo '{}' > "$target/state/history.json"
    chmod 775 "$S/share"
    deploy_action remove
    [ "$status" -eq 0 ]
    cmp "$S/original" "$cron"
    cmp "$cron" "$S/loaded"
    [ ! -e "$target/log-cleanup.py" ]
    [ ! -e "$target/state" ]
}

refuse_install() {
    deploy_action install --host 192.0.2.2
    [ "$status" -ne 0 ]
    cmp "$S/original" "$cron"
    [ ! -e "$S/loaded" ]
    [ ! -e "$target" ]
    [ -z "$(ls -A "$S/share/nas-backup")" ]
}

@test "密碼錯誤時不變更排程或安裝檔案" {
    password_file="$S/wrong" refuse_install
    grep -F -- '-S' "$S/sudo.log"
}

@test "安裝前拒絕 UID 為 0 的登入帳號" {
    FAKE_UID=0 refuse_install
    [ ! -e "$S/sudo.log" ]
}

@test "安裝前拒絕群組或其他人可寫、擁有者錯誤的上層目錄" {
    chmod 775 "$S/share"
    refuse_install
    chmod 757 "$S/share"
    refuse_install
    chmod 755 "$S/share"
    /usr/bin/chown 65534 "$S/share"
    refuse_install
}

@test "安裝少了 --host 或位址無效時在連線前拒絕" {
    deploy_action install
    [ "$status" -ne 0 ]
    [[ $output == *--host* ]]
    for address in 127.0.0.1 127.1.2.3 0.0.0.0 256.1.2.3 1.256.2.3 1.2.256.3 1.2.3.256 192.1 2001:db8::1 nas; do
        deploy_action install --host "$address"
        [ "$status" -ne 0 ]
    done
    [ ! -e "$S/stdin" ]
    cmp "$S/original" "$cron"
    [ ! -e "$target" ]
}

@test "清理告警列入白名單，文件說明寄信與儲存池空間不足的影響" {
    readme="$BATS_TEST_DIRNAME/../README.md"
    grep -Fx syslog-cleanup "$BATS_TEST_DIRNAME/../alert-tags.conf"
    sed -n '/^目前的告警來源/,/^直接送 NAS/p' "$readme" | grep '^| .*syslog-cleanup.*| 直接送 NAS |'
    section=$(sed -n '/^## NAS 舊紀錄清理/,/^## 節點端/p' "$readme")
    [[ $section == *'--host <NAS內網IP>'* && ! $section =~ [0-9]+\.[0-9]+\.[0-9]+\.[0-9]+ ]]
    grep -Ei '(警告|warning).*NAS|NAS.*(警告|warning)' <<< "$section" | grep -E '不(會)?(寄|發)'
    [[ $section =~ (儲存池|儲存集區|儲存空間池|[Pp]ool) && $section == *使用率* && $section == *提前刪* ]]
    [[ $section == *每分鐘* && $section =~ 每(小時|個小時|時).*7 && $section == *鎖* ]]
    [[ $section =~ (七|7)[[:space:]]*天 && $section == *恢復* ]]
    grep -F 'Syslog storage: back to normal; space was at or above 90% between 2027-08-01 and 2027-08-20.' <<< "$section"
    [ "$(grep -Ec 'syslog-cleanup.*不(會)?寄恢復信' "$readme")" -eq 0 ]
    [[ $section != *依日期和數字序號* && $section == *修改時間*序號* ]]
}
