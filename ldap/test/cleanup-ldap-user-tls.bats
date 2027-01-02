#!/usr/bin/env bats

load helper

setup() {
    common_setup
    stub ldapsearch 'echo "LDAPTLS_CACERT=${LDAPTLS_CACERT-<unset>} LDAPTLS_REQCERT=$LDAPTLS_REQCERT" >> "$T/log/env"'
    printf 'x\n' > "$T/ca.pem"
}
teardown() { common_teardown; }

src() { bash -c 'source /repo/ldap/cleanup-ldap-user.sh; '"$1"; }

@test "cleanup-ldap-user:查詢 NAS 時用 hard 與實驗室 CA" {
    LDAPTLS_CACERT="$T/ca.pem" src 'LDAP_HOST=nas.example.org; ldap_query_as uid=r pw -b dc=x'
    grep -qx "LDAPTLS_CACERT=$T/ca.pem LDAPTLS_REQCERT=hard" "$T/log/env"
}

@test "cleanup-ldap-user:沒有實驗室 CA 時停止" {
    LDAPTLS_CACERT="$T/none.pem" run src 'check_lab_ca'
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$T/none.pem"* ]]
}

@test "cleanup-ldap-user:不接受 never、allow、try" {
    for m in never allow try; do
        run bash /repo/ldap/cleanup-ldap-user.sh --tls-reqcert "$m"
        [ "$status" -ne 0 ]
        [[ "$output" == *--tls-reqcert* ]]
    done
}
