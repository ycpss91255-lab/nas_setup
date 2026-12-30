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
    printf 'pw\n' | bash "$T/w/ldap/install-all.sh" --from 6 --password-stdin -y --nas 192.0.2.10 \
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
