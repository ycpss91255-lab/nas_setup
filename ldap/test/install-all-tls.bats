#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"; export T
    mkdir -p "$T/r/ldap" "$T/r/syslog" "$T/r/monitor/client"
    cp /repo/ldap/install-all.sh "$T/r/ldap/"
    for s in ldap/install-sssd-ldap ldap/fix-local-uid ldap/install-nas-folders syslog/install-syslog \
             monitor/client/install-node-exporter ldap/install-docker-access; do
        cat > "$T/r/$s.sh" <<'SH'
#!/bin/bash
echo "STEP $(basename "$0" .sh) $*"
echo "KEYS $(ls "$INSTALL_ALL_SECRETS" | tr '\n' ' ')"
SH
    done
}
teardown() { rm -rf "$T"; }

all() {
    printf 'a\nb\nc\n' | bash "$T/r/ldap/install-all.sh" --scan-user reader --nas 192.0.2.10 --domain example.com \
        --host admin@192.0.2.21 --ldap-admin alice --allow-groups g --sudo-groups g -y --password-stdin "$@"
}

@test "--tls-reqcert 傳給第 1 步" {
    run all --tls-reqcert demand
    [ "$status" -eq 0 ]
    [[ "$(grep 'STEP install-sssd-ldap' <<< "$output")" == *"--tls-reqcert demand"* ]]
    [[ "$(grep 'STEP fix-local-uid' <<< "$output")" != *"--tls-reqcert"* ]]
}

@test "沒給 --tls-reqcert 時不改第 1 步的預設" {
    run all
    [ "$status" -eq 0 ]
    [[ "$output" != *"--tls-reqcert"* ]]
}

@test "--tls-reqcert 值不正確時在問密碼之前就停止" {
    run all --tls-reqcert yes
    [ "$status" -ne 0 ]
    [[ "$output" == *"--tls-reqcert 值不正確"* ]]
    [[ "$output" != *STEP* ]]
}

@test "--tls-reqcert hard 傳給第 1 步" {
    run all --tls-reqcert hard
    echo "$output"
    [[ "$(grep 'STEP install-sssd-ldap' <<< "$output")" == *"--tls-reqcert hard"* ]]
}

@test "--tls-reqcert allow 在問密碼之前就停止" {
    run all --tls-reqcert allow
    [ "$status" -ne 0 ]
    [[ "$output" == *"--tls-reqcert 值不正確"* ]]
    [[ "$output" != *STEP* ]]
}
