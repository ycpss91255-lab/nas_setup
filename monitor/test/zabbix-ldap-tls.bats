#!/usr/bin/env bats

Z=/repo/monitor/zabbix

web_volumes() {
    awk '/^  web:/{w=1; next} /^  [a-z]/{w=0} w && /^      - /{print $2}' "$Z/compose.yaml"
}

@test "ldap.conf 用實驗室 LDAP CA 驗證 NAS 憑證" {
    run grep -Ex 'TLS_CACERT[[:space:]]+/etc/openldap/ldap-ca.pem' "$Z/ldap.conf"
    [ "$status" -eq 0 ]
    run grep -Ex 'TLS_REQCERT[[:space:]]+demand' "$Z/ldap.conf"
    [ "$status" -eq 0 ]
    run grep -E '^TLS_REQCERT[[:space:]]+(never|allow|try)' "$Z/ldap.conf"
    [ "$status" -ne 0 ]
}

@test "zabbix-web 唯讀掛入 ldap.conf 與 LDAP CA" {
    run web_volumes
    [ "$status" -eq 0 ]
    [[ "$output" == *"/share/Container/monitor/zabbix/ldap.conf:/etc/openldap/ldap.conf:ro"* ]]
    [[ "$output" == *"/share/Container/monitor/zabbix/ldap-ca.pem:/etc/openldap/ldap-ca.pem:ro"* ]]
}

@test "端對端測試會放一張 LDAP CA,不讓 docker 建成資料夾" {
    run grep -F 'ldap-ca.pem' /repo/monitor/test/zabbix-alert.sh
    [ "$status" -eq 0 ]
}
