#!/usr/bin/env bats

load helper

DEST=/etc/ssl/nas-ldap-ca.pem

setup() {
    common_setup
    SETUP_DONE=1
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
    ca=""; name=""
    while [ $# -gt 0 ]; do case "$1" in -CAfile) ca="$2"; shift 2 ;; -verify_hostname|-verify_ip) name="$2"; shift 2 ;; *) shift ;; esac; done
    cert="${S_CLIENT_CERT:-$T/server.pem}"
    cat "$cert"
    if "$REAL_OPENSSL" verify -CAfile "$ca" -verify_hostname "$name" "$cert" >/dev/null 2>&1; then echo "Verify return code: 0 (ok)"; exit 0; fi
    echo "Verify return code: 21 (unable to verify the first certificate)"; exit 1
fi
exec "$REAL_OPENSSL" "$@"
STUB
    chmod +x "$T/bin/openssl"
    stub update-ca-certificates
    stub sss_cache
    stub systemctl '[ "$1 $2" = "restart sssd" ] && [ -e "$T/restart-fail" ] && { n=$(cat "$T/restart-fail"); echo $((n-1)) > "$T/restart-fail"; [ "$n" -gt 0 ] && exit 1; }; exit 0'
    stub ldapsearch 'echo "LDAPTLS_CACERT=$LDAPTLS_CACERT LDAPTLS_REQCERT=$LDAPTLS_REQCERT LDAPNOINIT=${LDAPNOINIT-}" >> '"$T"'/log/env; exit "$(cat '"$T"'/ldaprc 2>/dev/null || echo 32)"'
    stub getent '[ "$1" = ahosts ] && { echo "192.0.2.10 STREAM nas.example.org"; exit 0; }; [ -e "$T/lookup-fail" ] && exit 2; exit 0'
    stub sssctl 'if [ -e "$T/offline" ]; then echo "Online status: Offline"; else echo "Online status: Online"; fi'
    stub ss 'echo "0 0 192.0.2.21:50000 ${SS_PEER:-192.0.2.10}:636 users:((\"sssd_be\",pid=1,fd=1))"'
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
    printf '#\nBASE dc=example,dc=org\nTLS_CACERT\t/etc/ssl/certs/ca-certificates.crt' > /etc/ldap/ldap.conf
    cp /etc/sssd/sssd.conf "$T/sssd.orig"; cp /etc/ldap/ldap.conf "$T/ldap.orig"
}

teardown() {
    [ -n "${SETUP_DONE:-}" ] || return 0
    rm -rf /etc/sssd /etc/ldap "$DEST" /var/lib/install-ldap-ca
    common_teardown
}

mkca() {
    mkdir -p "$1"
    "$REAL_OPENSSL" req -x509 -newkey rsa:2048 -nodes -days 3650 -keyout "$1/ca.key" -out "$1/ca.pem" -subj "/CN=test CA $(basename "$1")" \
        -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
}

ica() { LDAPNOINIT=1 bash /repo/ldap/install-ldap-ca.sh "$@"; }
val() { awk -F' = ' -v k="$1" '$1 == k {print $2}' /etc/sssd/sssd.conf; }
unchanged() { cmp /etc/sssd/sssd.conf "$T/sssd.orig" && cmp /etc/ldap/ldap.conf "$T/ldap.orig" && [ ! -e "$DEST" ]; }

@test "install-ldap-ca:放好 CA、sssd 改成 hard 並指定 CA,其他設定不變" {
    run ica install --ca "$T/ca/ca.pem"
    echo "$output"
    [ "$status" -eq 0 ]
    cmp "$T/ca/ca.pem" "$DEST"
    [ "$(stat -c '%a %U' "$DEST")" = "644 root" ]
    ! calls | grep -q '^update-ca-certificates' || false
    [ "$(val ldap_tls_reqcert)" = hard ]
    [ "$(val ldap_tls_cacert)" = "$DEST" ]
    [ "$(val offline_credentials_expiration)" = 30 ]
    [ "$(val simple_allow_groups)" = grp-a,grp-b ]
    [ "$(grep -c '^ldap_tls_' /etc/sssd/sssd.conf)" -eq 2 ]
    ! grep -q 'allow = encrypted' /etc/sssd/sssd.conf || false
    [ "$(stat -c %a /etc/sssd/sssd.conf)" = 600 ]
    ls /var/lib/install-ldap-ca/backup-*/_etc_sssd_sssd.conf >/dev/null
    calls | grep -q '^sss_cache -E'
    calls | grep -q '^systemctl restart sssd'
}

@test "install-ldap-ca:ldap.conf 只信任這張 CA 並要求驗證,沒有結尾換行也不會接到上一行" {
    ica install --ca "$T/ca/ca.pem"
    cat /etc/ldap/ldap.conf
    [ "$(grep -c '^TLS_CACERT' /etc/ldap/ldap.conf)" -eq 1 ]
    grep -qE "^TLS_CACERT[[:space:]]+$DEST\$" /etc/ldap/ldap.conf
    grep -qxE 'TLS_REQCERT[[:space:]]+demand' /etc/ldap/ldap.conf
    grep -qx 'BASE dc=example,dc=org' /etc/ldap/ldap.conf
}

@test "install-ldap-ca:沒有 ldap.conf 時不建立(避免和套件的設定檔衝突)" {
    rm /etc/ldap/ldap.conf
    run ica install --ca "$T/ca/ca.pem"
    [ "$status" -eq 0 ]
    [ ! -e /etc/ldap/ldap.conf ]
}

@test "install-ldap-ca:改之前用這張 CA 檢查 sssd 連的名稱,ldapsearch 不受環境變數影響" {
    ica install --ca "$T/ca/ca.pem"
    calls | grep -q -- 's_client -connect nas.example.org:636 .*-verify_hostname nas.example.org'
    calls | grep -q -- '-verify_return_error'
    grep -q "LDAPTLS_REQCERT=demand LDAPNOINIT=\$" "$T/log/env"
    grep -q "LDAPTLS_CACERT=.*ca.pem" "$T/log/env"
}

@test "install-ldap-ca:CA 不是簽 NAS 憑證的那張時不修改任何東西" {
    run ica install --ca "$T/other/ca.pem"
    echo "$output"
    [ "$status" -ne 0 ]
    unchanged
    ! calls | grep -q '^systemctl restart'
}

@test "install-ldap-ca:NAS 憑證的名稱不符時不修改任何東西" {
    sed -i 's|ldaps://nas.example.org|ldaps://other.example.org|' /etc/sssd/sssd.conf; cp /etc/sssd/sssd.conf "$T/sssd.orig"
    run ica install --ca "$T/ca/ca.pem"
    [ "$status" -ne 0 ]
    unchanged
}

@test "install-ldap-ca:ldapsearch 沒有收到 LDAP 回應時不修改任何東西" {
    for rc in 255 124 127 1; do
        echo "$rc" > "$T/ldaprc"
        run ica install --ca "$T/ca/ca.pem"
        [ "$status" -ne 0 ]
        unchanged
    done
}

@test "install-ldap-ca:改完 sssd 不是 Online 時改回原本的設定" {
    touch "$T/offline"
    run ica install --ca "$T/ca/ca.pem"
    echo "$output"
    [ "$status" -ne 0 ]
    unchanged
    [ "$(calls | grep -c '^systemctl restart sssd')" -eq 2 ]
    [[ "$output" == *改回* ]]
}

@test "install-ldap-ca:查不到帳號時改回" {
    touch "$T/lookup-fail"
    run ica install --ca "$T/ca/ca.pem" --check-user someone
    [ "$status" -ne 0 ]
    unchanged
}

@test "install-ldap-ca:sssd_be 連的不是 NAS 時改回" {
    SS_PEER=198.51.100.9 run ica install --ca "$T/ca/ca.pem"
    [ "$status" -ne 0 ]
    unchanged
}

@test "install-ldap-ca:重新啟動 sssd 失敗時也改回並再啟動一次" {
    echo 1 > "$T/restart-fail"
    run ica install --ca "$T/ca/ca.pem"
    echo "$output"
    [ "$status" -ne 0 ]
    unchanged
    [ "$(calls | grep -c '^systemctl restart sssd')" -eq 2 ]
}

@test "install-ldap-ca:有多個 domain 或 conf.d 也設 TLS 時停止" {
    printf '\n[domain/second]\nldap_tls_reqcert = never\n' >> /etc/sssd/sssd.conf; cp /etc/sssd/sssd.conf "$T/sssd.orig"
    run ica install --ca "$T/ca/ca.pem"
    [ "$status" -ne 0 ]
    unchanged
    sed -i '/^\[domain\/second\]/,$d' /etc/sssd/sssd.conf; cp /etc/sssd/sssd.conf "$T/sssd.orig"
    mkdir -p /etc/sssd/conf.d; printf '[domain/example.org]\nldap_tls_reqcert = never\n' > /etc/sssd/conf.d/50.conf
    run ica install --ca "$T/ca/ca.pem"
    [ "$status" -ne 0 ]
    unchanged
}

@test "install-ldap-ca:sssd.conf 沒有 ldap_uri 時停止,不用 --nas 代替" {
    sed -i '/^ldap_uri/d' /etc/sssd/sssd.conf; cp /etc/sssd/sssd.conf "$T/sssd.orig"
    run ica install --ca "$T/ca/ca.pem" --nas nas.example.org
    [ "$status" -ne 0 ]
    unchanged
}

@test "install-ldap-ca:CA 檔含私鑰或多張憑證、不是 CA 時停止" {
    cat "$T/ca/ca.pem" "$T/ca/ca.key" > "$T/withkey.pem"
    cat "$T/ca/ca.pem" "$T/other/ca.pem" > "$T/two.pem"
    for f in "$T/withkey.pem" "$T/two.pem" "$T/server.pem" "$T/nothing.pem"; do
        run ica install --ca "$f"
        [ "$status" -ne 0 ]
        unchanged
    done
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

@test "install-ldap-ca:還沒裝 sssd 時只放 CA,用 --nas 檢查" {
    rm -rf /etc/sssd
    run ica install --ca "$T/ca/ca.pem" --nas nas.example.org
    echo "$output"
    [ "$status" -eq 0 ]
    cmp "$T/ca/ca.pem" "$DEST"
    calls | grep -q -- '-connect nas.example.org:636'
    ! calls | grep -q '^systemctl restart'
}

@test "install-ldap-ca:還沒裝 sssd 又沒給 --nas 時停止" {
    rm -rf /etc/sssd
    run ica install --ca "$T/ca/ca.pem"
    [ "$status" -ne 0 ]
    [ ! -e "$DEST" ]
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

@test "install-ldap-ca check:NAS 憑證不是這張 CA 簽的時列為問題" {
    ica install --ca "$T/ca/ca.pem"
    cp "$T/other/ca.pem" "$DEST"
    run ica check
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

@test "install-ldap-ca check:sssd 離線時列為問題" {
    ica install --ca "$T/ca/ca.pem"
    touch "$T/offline"
    run ica check
    [ "$status" -ne 0 ]
    [[ "${lines[-1]}" == *Online* ]]
}

@test "install-ldap-ca remove:改回 allow、拿掉 CA、ldap.conf 還原" {
    ica install --ca "$T/ca/ca.pem"
    run ica remove
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(val ldap_tls_reqcert)" = allow ]
    ! grep -q '^ldap_tls_cacert' /etc/sssd/sssd.conf || false
    cmp /etc/ldap/ldap.conf "$T/ldap.orig"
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

@test "install-ldap-ca:新舊兩張 CA 放在同一個檔案,兩張都安裝" {
    cat "$T/other/ca.pem" "$T/ca/ca.pem" > "$T/both.pem"
    run ica install --ca "$T/both.pem"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(grep -c 'BEGIN CERTIFICATE' "$DEST")" -eq 2 ]
    cmp "$T/both.pem" "$DEST"
    "$REAL_OPENSSL" verify -CAfile "$DEST" "$T/server.pem"
}

@test "install-ldap-ca:兩張之中有不是 CA 的憑證時不修改任何東西" {
    cat "$T/ca/ca.pem" "$T/server.pem" > "$T/mix.pem"
    run ica install --ca "$T/mix.pem"
    [ "$status" -ne 0 ]
    unchanged
}

@test "install-ldap-ca:超過兩張憑證時不修改任何東西" {
    mkca "$T/third"
    cat "$T/ca/ca.pem" "$T/other/ca.pem" "$T/third/ca.pem" > "$T/three.pem"
    run ica install --ca "$T/three.pem"
    [ "$status" -ne 0 ]
    unchanged
}

@test "install-ldap-ca:check 檢查檔案裡每一張 CA 的到期日" {
    "$REAL_OPENSSL" req -x509 -newkey rsa:2048 -nodes -days 10 -keyout "$T/short.key" -out "$T/short.pem" -subj /CN=short \
        -addext "basicConstraints=critical,CA:TRUE" 2>/dev/null
    cat "$T/ca/ca.pem" "$T/short.pem" > "$T/both.pem"
    ica install --ca "$T/both.pem"
    run ica check
    echo "$output"
    [ "$status" -ne 0 ]
}
