#!/usr/bin/env bats

Z=/repo/monitor/zabbix

web_volumes() {
    awk '/^  web:/{w=1; next} /^  [a-z]/{w=0} w && /^      - /{print $2}' "$Z/compose.yaml"
}

@test "ldap.conf 用實驗室 LDAP CA 驗證 NAS 憑證" {
    grep -Fx 'TLS_CACERT /etc/openldap/ldap-ca.pem' "$Z/ldap.conf"
    grep -Fx 'TLS_REQCERT demand' "$Z/ldap.conf"
    run grep -icE '^[[:space:]]*TLS_REQCERT([[:space:]]|$)' "$Z/ldap.conf"
    [ "$output" = 1 ]
}

@test "zabbix-web 唯讀掛入 ldap.conf 與 LDAP CA" {
    web_volumes | grep -Fx '/share/Container/monitor/zabbix/ldap.conf:/etc/openldap/ldap.conf:ro'
    web_volumes | grep -Fx '/share/Container/monitor/zabbix/ldap-ca.pem:/etc/openldap/ldap-ca.pem:ro'
}

@test "provision 預留 LDAP 主機、預設使用 636 並唯讀掛入 LDAP CA" {
    provision="$(awk '/^  provision:/{p=1; next} /^  [a-z]/{p=0} p' "$Z/compose.yaml")"
    grep -Fx '      LDAP_HOST: ""' <<< "$provision"
    grep -Fx '      LDAP_PORT: "636"' <<< "$provision"
    grep -Fx '      - /share/Container/monitor/zabbix/ldap-ca.pem:/run/zabbix/ldap-ca.pem:ro' <<< "$provision"
}
