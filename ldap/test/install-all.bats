#!/usr/bin/env bats

load helper

setup() {
    common_setup
    mkdir -p "$T/w/ldap" "$T/w/syslog" "$T/w/monitor/client"
    cp /repo/ldap/install-all.sh "$T/w/ldap/"
    for f in ldap/{install,remove}-{sssd-ldap,nas-folders} ldap/fix-local-uid ldap/install-docker-access \
             syslog/{install,remove}-syslog monitor/client/{install,remove}-node-exporter; do
        cat > "$T/w/$f.sh" <<'SH'
name="${0##*/}"
echo "$name $*" >> "$T/log/steps"
dirname "$INSTALL_ALL_SECRETS" >> "$T/log/dirs"
if [ -f "$INSTALL_ALL_SECRETS/host-b" ]; then
    echo "$name $(cat "$INSTALL_ALL_SECRETS/host-a") $(cat "$INSTALL_ALL_SECRETS/host-b")" >> "$T/log/passwords"
fi
[ "$name" != "${FAIL:-}" ]
SH
    done
}
teardown() { common_teardown; }
ia() {
    printf 'pw\n' | bash "$T/w/ldap/install-all.sh" --from 6 --password-stdin -y --scan-user reader --nas 192.0.2.10 \
        --host opsadmin@192.0.2.21 --ldap-admin labadm --personal homes:nas-home --no-syslog --no-monitor "$@"
}

@test "install-all:第 6 步預設拿掉 LDAP 群組的 rootful ACL(#64)" {
    run ia
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^install-docker-access.sh .*--remove' "$T/log/steps"
    grep -q -- '--host labadm@192.0.2.21' "$T/log/steps"
}

@test "install-all:CFG_DOCKER_ACCESS=1 才用舊做法安裝" {
    sed -i 's/^CFG_DOCKER_ACCESS=[a-z0-9]*/CFG_DOCKER_ACCESS=1/' "$T/w/ldap/install-all.sh"
    run ia
    [ "$status" -eq 0 ]
    grep -q '^install-docker-access.sh ' "$T/log/steps"
    ! grep -q -- '--remove' "$T/log/steps" || false
}

@test "install-all:--no-docker-access 不做第 6 步" {
    run ia --from 5 --no-docker-access
    ! grep -q '^install-docker-access.sh' "$T/log/steps" 2>/dev/null || false
}

remove_all() {
    printf 'local\n\nldap\n' | bash "$T/w/ldap/install-all.sh" remove --host ops@a,admin@b --ldap-admin alice -y --password-stdin "$@"
}

@test "remove 反序使用 LDAP 和本機密碼,預設不還原 docker 權限" {
    run remove_all
    [ "$status" -eq 0 ]
    [[ "$output" == *"不還原已拿掉的 rootful docker 權限"* ]]
    [ "$(cat "$T/log/steps")" = "remove-node-exporter.sh --host alice@a,alice@b
remove-syslog.sh --host alice@a,alice@b --yes
remove-nas-folders.sh --host alice@a,alice@b --yes
fix-local-uid.sh restore --host alice@a,alice@b --yes
remove-sssd-ldap.sh --host ops@a,admin@b --yes" ]
    [ "$(cat "$T/log/passwords")" = "remove-node-exporter.sh ldap ldap
remove-syslog.sh ldap ldap
remove-nas-folders.sh ldap ldap
fix-local-uid.sh ldap ldap
remove-sssd-ldap.sh local local" ]
    while read -r dir; do [ ! -e "$dir" ]; done < "$T/log/dirs"
}

@test "remove 第 6 步只在曾授權時執行,可跳過監控和 syslog" {
    sed -i 's/^CFG_DOCKER_ACCESS=remove/CFG_DOCKER_ACCESS=1/' "$T/w/ldap/install-all.sh"
    run remove_all --from 6 --no-monitor --no-syslog
    [ "$status" -eq 0 ]
    [ "$(head -1 "$T/log/steps")" = "install-docker-access.sh --remove --host alice@a,alice@b --yes" ]
    [ "$(wc -l < "$T/log/steps")" -eq 4 ]
    ! grep -Eq 'syslog|exporter' "$T/log/steps" || false
}

@test "remove --from 往下執行,不能指定跳過的步驟" {
    for n in 4 5 6; do
        run remove_all --from "$n" --no-monitor --no-syslog
        [ "$status" -ne 0 ]
        [[ "$output" == *"--from $n"* ]]
    done
    run remove_all --from 3
    [ "$status" -eq 0 ]
    [ "$(cut -d' ' -f1 "$T/log/steps" | xargs)" = "remove-nas-folders.sh fix-local-uid.sh remove-sssd-ldap.sh" ]
}

@test "remove --from 1 只讀每台本機密碼" {
    run bash "$T/w/ldap/install-all.sh" remove --from 1 --host ops@a,admin@b -y --password-stdin <<< $'one\ntwo'
    [ "$status" -eq 0 ]
    [ "$(cat "$T/log/passwords")" = "remove-sssd-ldap.sh one two" ]
}

@test "remove 第 5 步失敗就停止並刪除密碼" {
    export FAIL=remove-node-exporter.sh
    run remove_all
    [ "$status" -ne 0 ]
    [[ "$output" == *"remove --from 5"* ]]
    [ "$(cut -d' ' -f1 "$T/log/steps")" = "$FAIL" ]
    [ ! -e "$(cat "$T/log/dirs")" ]
}

@test "remove 拒絕安裝參數,開始前檢查所有要用的腳本" {
    for opt in nas domain scan-user allow-groups sudo-groups personal shared tls-reqcert merge-to-ldap timezone; do
        run remove_all "--$opt" allow
        [ "$status" -ne 0 ]
        [[ "$output" == *"--$opt"* ]]
    done
    rm "$T/w/ldap/remove-sssd-ldap.sh"
    run remove_all
    [ "$status" -ne 0 ]
    [[ "$output" == *remove-sssd-ldap.sh* ]]
    [ ! -e "$T/log/steps" ]
}

@test "remove 沒給 --host 時不用 CFG_HOSTS" {
    sed -i 's/^CFG_HOSTS=""/CFG_HOSTS="ops@a"/' "$T/w/ldap/install-all.sh"
    run bash "$T/w/ldap/install-all.sh" remove --from 1 -y --password-stdin <<< pw
    [ "$status" -ne 0 ]
    [[ "$output" == *--host* ]]
    [ ! -e "$T/log/steps" ]
}

@test "安裝順序維持 1 到 6" {
    run bash "$T/w/ldap/install-all.sh" --host ops@a --ldap-admin alice --nas nas --domain example.com \
        --scan-user reader --allow-groups g --sudo-groups g -y --password-stdin <<< $'bind\nlocal\nldap'
    [ "$status" -eq 0 ]
    [ "$(cut -d' ' -f1 "$T/log/steps" | xargs)" = "install-sssd-ldap.sh fix-local-uid.sh install-nas-folders.sh install-syslog.sh install-node-exporter.sh install-docker-access.sh" ]
}

first_step() {
    bash "$T/w/ldap/install-all.sh" --nas 192.0.2.10 --domain example.com -y \
        --host opsadmin@192.0.2.21 --ldap-admin labadm --allow-groups g --sudo-groups g \
        --no-syslog --no-monitor "$@"
}

@test "install-all:沒有終端機又缺查詢帳號時提示 --scan-user，任何步驟都不執行" {
    run first_step </dev/null
    [ "$status" -ne 0 ]
    [[ "$output" == *--scan-user* ]]
    [ ! -s "$T/log/steps" ]
}

@test "install-all:--password-stdin 缺查詢帳號時提示 --scan-user，任何步驟都不執行" {
    export -f first_step
    run env SHELL=/bin/bash timeout 10 script -qec "first_step --password-stdin" /dev/null <<< $'a\nb\nc'
    [ "$status" -ne 0 ]
    [ "$status" -ne 124 ]
    [[ "$output" == *--scan-user* ]]
    [ ! -s "$T/log/steps" ]
}

@test "install-all:有終端機時詢問查詢帳號並傳給第 1 步" {
    sed -i 's/^    flush_stdin$/    :/' "$T/w/ldap/install-all.sh"
    export -f first_step
    run env SHELL=/bin/bash timeout 10 script -qec first_step /dev/null <<< $'reader\na\nb\nc'
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *查詢帳號* ]]
    grep -q '^install-sssd-ldap.sh .*--nas reader@192\.0\.2\.10 ' "$T/log/steps"
}

@test "install-all:CFG_SCAN_USER 可提供第 1 步查詢帳號" {
    sed -i 's/^CFG_SCAN_USER=.*/CFG_SCAN_USER="reader"/' "$T/w/ldap/install-all.sh"
    run first_step --password-stdin <<< $'a\nb\nc'
    [ "$status" -eq 0 ]
    grep -q '^install-sssd-ldap.sh .*--nas reader@192\.0\.2\.10 ' "$T/log/steps"
}
