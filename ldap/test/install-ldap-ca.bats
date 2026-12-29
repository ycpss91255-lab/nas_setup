#!/usr/bin/env bats

load helper

DEST=/usr/local/share/ca-certificates/nas-ldap-ca.crt

setup() {
    common_setup
    export REAL_OPENSSL; REAL_OPENSSL="$(command -v openssl)"
    mkca "$T/ca"
    mkca "$T/other"
    "$REAL_OPENSSL" req -newkey rsa:2048 -nodes -keyout "$T/server.key" -out "$T/server.csr" -subj /CN=nas.example.org 2>/dev/null
    printf 'subjectAltName=DNS:nas.example.org\n' > "$T/ext"
    "$REAL_OPENSSL" x509 -req -in "$T/server.csr" -CA "$T/ca/ca.pem" -CAkey "$T/ca/ca.key" -CAcreateserial -days 400 -extfile "$T/ext" -out "$T/server.pem" 2>/dev/null
    cat > "$T/bin/openssl" <<'STUB'
#!/bin/bash
if [ "$1" = s_client ]; then
    echo "openssl $*" >> "$T/log/calls"
    cat "${S_CLIENT_CERT:-$T/server.pem}"
    if [ "${S_CLIENT:-ok}" = ok ]; then echo "Verify return code: 0 (ok)"; exit 0; fi
    echo "Verify return code: 21 (unable to verify the first certificate)"; exit 1
fi
exec "$REAL_OPENSSL" "$@"
STUB
    chmod +x "$T/bin/openssl"
    stub update-ca-certificates
    stub sss_cache
    stub systemctl
    stub ldapsearch 'echo "LDAPTLS_CACERT=$LDAPTLS_CACERT LDAPTLS_REQCERT=$LDAPTLS_REQCERT" >> "$T/log/env"; exit "${LDAPSEARCH_RC:-32}"'
    stub getent 'exit 0'
    stub sssctl '[ "$1" = domain-list ] && { echo example.org; exit 0; }; if [ -e "$T/offline" ] || grep -q "^ldap_tls_cacert = /nope" /etc/sssd/sssd.conf; then echo "Online status: Offline"; else echo "Online status: Online"; fi'
    stub ss 'echo "0 0 192.0.2.21:50000 192.0.2.10:636 users:((\"sssd_be\",pid=1,fd=1))"'
    stub sleep
    mkdir -p /etc/sssd /etc/ldap
    cat > /etc/sssd/sssd.conf <<'CONF'
[sssd]
domains = example.org

[domain/example.org]
id_provider = ldap
simple_allow_groups = grp-a,grp-b
ldap_uri = ldaps://nas.example.org:636
# allow = encrypted, server certificate not verified (see --tls-reqcert).
ldap_tls_reqcert = allow
offline_credentials_expiration = 30
CONF
    chmod 600 /etc/sssd/sssd.conf
    printf '#\nBASE dc=example,dc=org\nTLS_CACERT\t/etc/ssl/certs/ca-certificates.crt\n' > /etc/ldap/ldap.conf
    cp /etc/sssd/sssd.conf "$T/sssd.orig"; cp /etc/ldap/ldap.conf "$T/ldap.orig"
}

teardown() {
    rm -rf /etc/sssd /etc/ldap "$DEST" /etc/sssd.conf.bak-* 
    common_teardown
}

mkca() {
    mkdir -p "$1"
    "$REAL_OPENSSL" req -x509 -newkey rsa:2048 -nodes -days 3650 -keyout "$1/ca.key" -out "$1/ca.pem" -subj "/CN=test CA $(basename "$1")" \
        -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
}

ica() { bash /repo/ldap/install-ldap-ca.sh "$@"; }
val() { awk -F' = ' -v k="$1" '$1 == k {print $2}' /etc/sssd/sssd.conf; }

@test "install-ldap-ca:放好 CA、sssd 改成 hard 並指定 CA,其他設定不變" {
    run ica install --ca "$T/ca/ca.pem"
    echo "$output"
    [ "$status" -eq 0 ]
    cmp "$T/ca/ca.pem" "$DEST"
    [ "$(stat -c '%a %U' "$DEST")" = "644 root" ]
    calls | grep -q '^update-ca-certificates'
    [ "$(val ldap_tls_reqcert)" = hard ]
    [ "$(val ldap_tls_cacert)" = "$DEST" ]
    [ "$(val offline_credentials_expiration)" = 30 ]
    [ "$(val simple_allow_groups)" = grp-a,grp-b ]
    [ "$(grep -c '^ldap_tls_' /etc/sssd/sssd.conf)" -eq 2 ]
    [ "$(stat -c %a /etc/sssd/sssd.conf)" = 600 ]
    ls /etc/sssd/sssd.conf.bak-ldap-ca-* >/dev/null
    calls | grep -q '^sss_cache -E'
    calls | grep -q '^systemctl restart sssd'
}

@test "install-ldap-ca:ldap.conf 用系統的 CA 清單並要求驗證" {
    ica install --ca "$T/ca/ca.pem"
    [ "$(grep -c '^TLS_CACERT' /etc/ldap/ldap.conf)" -eq 1 ]
    grep -qE '^TLS_CACERT[[:space:]]+/etc/ssl/certs/ca-certificates.crt$' /etc/ldap/ldap.conf
    grep -qE '^TLS_REQCERT[[:space:]]+demand$' /etc/ldap/ldap.conf
    grep -q '^BASE dc=example,dc=org$' /etc/ldap/ldap.conf
}

@test "install-ldap-ca:改之前用這張 CA 檢查 sssd 連的名稱(openssl 與 ldapsearch 都要通過)" {
    ica install --ca "$T/ca/ca.pem"
    calls | grep -q -- 's_client -connect nas.example.org:636 .*-verify_hostname nas.example.org'
    calls | grep -q -- '-verify_return_error'
    grep -q "LDAPTLS_CACERT=$T/ca/ca.pem LDAPTLS_REQCERT=demand" "$T/log/env"
}

@test "install-ldap-ca:憑證驗證不過時不修改任何東西" {
    S_CLIENT=bad run ica install --ca "$T/ca/ca.pem"
    echo "$output"
    [ "$status" -ne 0 ]
    cmp /etc/sssd/sssd.conf "$T/sssd.orig"
    cmp /etc/ldap/ldap.conf "$T/ldap.orig"
    [ ! -e "$DEST" ]
    ! calls | grep -q '^systemctl restart'
}

@test "install-ldap-ca:ldapsearch 的 TLS 連不上時不修改任何東西" {
    LDAPSEARCH_RC=255 run ica install --ca "$T/ca/ca.pem"
    [ "$status" -ne 0 ]
    cmp /etc/sssd/sssd.conf "$T/sssd.orig"
    [ ! -e "$DEST" ]
}

@test "install-ldap-ca:改完 sssd 連不上 NAS 時改回原本的設定" {
    touch "$T/offline"
    run ica install --ca "$T/ca/ca.pem"
    echo "$output"
    [ "$status" -ne 0 ]
    cmp /etc/sssd/sssd.conf "$T/sssd.orig"
    cmp /etc/ldap/ldap.conf "$T/ldap.orig"
    [ "$(calls | grep -c '^systemctl restart sssd')" -eq 2 ]
    [[ "$output" == *改回* ]]
}

@test "install-ldap-ca:不是 CA 憑證時停止" {
    run ica install --ca "$T/server.pem"
    [ "$status" -ne 0 ]
    run ica install --ca "$T/nothing.pem"
    [ "$status" -ne 0 ]
    cmp /etc/sssd/sssd.conf "$T/sssd.orig"
}

@test "install-ldap-ca:只接受 demand、hard" {
    run ica install --ca "$T/ca/ca.pem" --reqcert allow
    [ "$status" -ne 0 ]
    ica install --ca "$T/ca/ca.pem" --reqcert demand
    [ "$(val ldap_tls_reqcert)" = demand ]
}

@test "install-ldap-ca:重跑不會多出重複的設定" {
    ica install --ca "$T/ca/ca.pem"
    ica install --ca "$T/ca/ca.pem"
    [ "$(grep -c '^ldap_tls_cacert' /etc/sssd/sssd.conf)" -eq 1 ]
    [ "$(grep -c '^ldap_tls_reqcert' /etc/sssd/sssd.conf)" -eq 1 ]
    [ "$(grep -c '^TLS_REQCERT' /etc/ldap/ldap.conf)" -eq 1 ]
}

@test "install-ldap-ca:還沒裝 sssd 時只放 CA 和 ldap.conf,用 --nas 檢查" {
    rm -rf /etc/sssd
    run ica install --ca "$T/ca/ca.pem" --nas nas.example.org
    echo "$output"
    [ "$status" -eq 0 ]
    cmp "$T/ca/ca.pem" "$DEST"
    calls | grep -q -- '-connect nas.example.org:636'
    ! calls | grep -q '^systemctl restart'
    [ ! -e /etc/sssd/sssd.conf ]
}

@test "install-ldap-ca:還沒裝 sssd 又沒給 --nas 時停止" {
    rm -rf /etc/sssd
    run ica install --ca "$T/ca/ca.pem"
    [ "$status" -ne 0 ]
    [ ! -e "$DEST" ]
}

@test "install-ldap-ca:CA 換成別張時 sssd 的檢查會失敗" {
    S_CLIENT=bad run ica install --ca "$T/other/ca.pem"
    [ "$status" -ne 0 ]
}

@test "install-ldap-ca check:設定好且驗證通過" {
    ica install --ca "$T/ca/ca.pem"
    run ica check
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "${lines[-1]}" == *驗證通過* ]]
}

@test "install-ldap-ca check:還是 allow 時列為問題" {
    run ica check
    [ "$status" -ne 0 ]
    [[ "${lines[-1]}" == *allow* ]]
}

@test "install-ldap-ca check:NAS 憑證驗證不過時列為問題" {
    ica install --ca "$T/ca/ca.pem"
    S_CLIENT=bad run ica check
    [ "$status" -ne 0 ]
}

@test "install-ldap-ca check:NAS 憑證 30 天內到期時列為問題" {
    ica install --ca "$T/ca/ca.pem"
    "$REAL_OPENSSL" x509 -req -in "$T/server.csr" -CA "$T/ca/ca.pem" -CAkey "$T/ca/ca.key" -days 10 -extfile "$T/ext" -out "$T/short.pem" 2>/dev/null
    S_CLIENT_CERT="$T/short.pem" run ica check
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "${lines[-1]}" == *到期* ]]
}

@test "install-ldap-ca remove:改回 allow、拿掉 CA" {
    ica install --ca "$T/ca/ca.pem"
    run ica remove
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(val ldap_tls_reqcert)" = allow ]
    ! grep -q '^ldap_tls_cacert' /etc/sssd/sssd.conf
    ! grep -q '^TLS_REQCERT' /etc/ldap/ldap.conf
    [ ! -e "$DEST" ]
    [ "$(val offline_credentials_expiration)" = 30 ]
}

@test "install-ldap-ca、make-ldap-ca:shellcheck 沒有警告、沒有註解行" {
    LC_ALL=C.UTF-8 run shellcheck -S warning /repo/ldap/install-ldap-ca.sh /repo/ldap/make-ldap-ca.sh
    echo "$output"
    [ "$status" -eq 0 ]
    run grep -nE '^\s*#([^!]|$)' /repo/ldap/install-ldap-ca.sh /repo/ldap/make-ldap-ca.sh
    [ "$status" -ne 0 ]
}
