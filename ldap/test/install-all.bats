#!/usr/bin/env bats

load helper

setup() {
    common_setup
    mkdir -p "$T/w/ldap"
    cp /repo/ldap/install-all.sh "$T/w/ldap/"
    for f in install-sssd-ldap.sh fix-local-uid.sh install-nas-folders.sh install-docker-access.sh; do
        printf '#!/bin/bash\necho "%s $*" >> %s/log/steps\n' "$f" "$T" > "$T/w/ldap/$f"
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

@test "install-all:--shared-group 與 CFG_SHARED_GROUPS 傳給第 3 步" {
    run ia --from 3 --no-docker-access --shared-group lab-share:grp-a
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^install-nas-folders.sh .*--shared-group lab-share:grp-a' "$T/log/steps"
    rm "$T/log/steps"
    sed -i 's/^CFG_SHARED_GROUPS=""/CFG_SHARED_GROUPS="lab-share:grp-b,lab-share:grp-c"/' "$T/w/ldap/install-all.sh"
    run ia --from 3 --no-docker-access
    [ "$status" -eq 0 ]
    grep -q '^install-nas-folders.sh .*--shared-group lab-share:grp-b --shared-group lab-share:grp-c' "$T/log/steps"
}
