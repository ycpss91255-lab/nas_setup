#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"; mkdir "$T/bin"; export T PATH="$T/bin:$PATH"
    printf '#!/bin/sh\necho "SSSCTL [$1] [$2]"\n' > "$T/bin/sssctl"
    printf '#!/bin/sh\necho active\n' > "$T/bin/systemctl"; chmod +x "$T/bin/"*
}
teardown() { rm -rf "$T"; }

check() { bash -c 'source /repo/ldap/install-sssd-ldap.sh; SSSD_CONF="$T/sssd.conf"; main check root'; }

@test "check 查 sssd.conf 裡的網域狀態" {
    printf '# Managed by install-sssd-ldap.sh\n[sssd]\nservices = nss, pam\ndomains = example.com\n\n[domain/example.com]\nid_provider = ldap\n' > "$T/sssd.conf"
    run check
    [ "$status" -eq 0 ]
    [[ "$output" == *"SSSCTL [domain-status] [example.com]"* ]]
}

@test "沒有 sssd.conf 時說明沒有,不去查空的網域" {
    run check
    [ "$status" -eq 0 ]
    [[ "$output" != *"SSSCTL"* ]]
}
