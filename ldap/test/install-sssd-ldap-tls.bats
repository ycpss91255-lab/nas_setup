#!/usr/bin/env bats

load helper

setup() {
    common_setup
    stub ldapsearch 'echo "LDAPTLS_CACERT=${LDAPTLS_CACERT-<unset>} LDAPTLS_REQCERT=$LDAPTLS_REQCERT" >> "$T/log/env"'
    printf 'x\n' > "$T/ca.pem"
}
teardown() { common_teardown; }

src() {
    bash -c 'source /repo/ldap/install-sssd-ldap.sh; SSSD_CONF="$T/sssd.conf"; STATE_FILE="$T/state"; backup() { :; }; chown() { :; }; install() { :; }; '"$1"
}

@test "install-sssd-ldap:--tls-reqcert 接受 hard" {
    run src 'parse_opts --from-deploy --tls-reqcert hard; echo "$TLS_REQCERT"'
    [ "$status" -eq 0 ]
    [ "${lines[-1]}" = hard ]
}

@test "install-sssd-ldap:--tls-cacert 寫進 sssd.conf" {
    run src 'parse_opts --from-deploy --tls-reqcert hard --tls-cacert "$T/ca.pem"; set_domain example.org; LDAP_HOST=nas.example.org; write_sssd_conf'
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx "ldap_tls_cacert = $T/ca.pem" "$T/sssd.conf"
    grep -qx 'ldap_tls_reqcert = hard' "$T/sssd.conf"
}

@test "install-sssd-ldap:沒給 --tls-cacert 時 sssd.conf 沒有 ldap_tls_cacert" {
    src 'parse_opts --from-deploy; set_domain example.org; LDAP_HOST=nas.example.org; write_sssd_conf'
    ! grep -q '^ldap_tls_cacert' "$T/sssd.conf" || false
    grep -qx 'ldap_tls_reqcert = allow' "$T/sssd.conf"
}

@test "install-sssd-ldap:--tls-cacert 的檔案不存在時停止" {
    run src 'parse_opts --from-deploy --tls-cacert "$T/none.pem"; check_tls_cacert'
    [ "$status" -ne 0 ]
}

@test "install-sssd-ldap:查詢 NAS 時用 --tls-cacert 的 CA" {
    src 'parse_opts --from-deploy --tls-reqcert hard --tls-cacert "$T/ca.pem"; LDAP_HOST=nas.example.org; ldap_query_as uid=r pw -b dc=x'
    grep -qx "LDAPTLS_CACERT=$T/ca.pem LDAPTLS_REQCERT=hard" "$T/log/env"
}

@test "install-sssd-ldap:沒給 --tls-cacert 時不設 LDAPTLS_CACERT" {
    src 'parse_opts --from-deploy; LDAP_HOST=nas.example.org; ldap_query_as uid=r pw -b dc=x'
    grep -qx "LDAPTLS_CACERT=<unset> LDAPTLS_REQCERT=allow" "$T/log/env"
}

@test "install-sssd-ldap:deploy 模式不接受 --tls-cacert(路徑是目標機器上的)" {
    run src 'parse_opts --tls-cacert /nonexistent/ca.pem; deploy_tool --tls-cacert /nonexistent/ca.pem'
    [ "$status" -ne 0 ]
    [[ "$output" == *install-ldap-ca.sh* ]]
}

@test "install-sssd-ldap:已裝 LDAP CA 而沒給 --tls-reqcert 時沿用 hard 與 CA" {
    run src 'NAS_LDAP_CA="$T/ca.pem"; parse_opts --from-deploy; keep_tls; echo "$TLS_REQCERT $TLS_CACERT"'
    echo "$output"
    [ "${lines[-1]}" = "hard $T/ca.pem" ]
}

@test "install-sssd-ldap:有給 --tls-reqcert 時照給的值" {
    run src 'NAS_LDAP_CA="$T/ca.pem"; parse_opts --from-deploy --tls-reqcert allow; keep_tls; echo "$TLS_REQCERT ${TLS_CACERT:-none}"'
    [ "${lines[-1]}" = "allow none" ]
}
