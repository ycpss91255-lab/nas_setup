#!/usr/bin/env bats

CHECK=/usr/local/sbin/ldap-offline-key-check
PROFILE=/usr/share/pam-configs/ldap-offline-key

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"; mkdir "$T/bin"; export T
    export PATH="$T/bin:$PATH"
    cp -a /etc/pam.d/common-account "$T/common-account"
    sed -i "/ldap-offline-key-check/d" /etc/pam.d/common-account
    [ ! -e /etc/sssd/sssd.conf ] || cp -a /etc/sssd/sssd.conf "$T/sssd.conf.orig"
    mkdir -p /etc/sssd /usr/local/bin
    cat > "$T/bin/pam-auth-update" <<'SH'
#!/bin/sh
echo "$*" >> "$T/pam.log"
case "$*" in
    *--enable*ldap-offline-key*) [ -e "$T/pam-broken" ] || echo "account required pam_exec.so quiet /usr/local/sbin/ldap-offline-key-check" >> /etc/pam.d/common-account ;;
    *--remove*ldap-offline-key*) [ -e "$T/pam-broken" ] || sed -i '/ldap-offline-key-check/d' /etc/pam.d/common-account ;;
esac
SH
    chmod +x "$T/bin/pam-auth-update"
    for c in ldapsearch ldbsearch logger; do
        printf '#!/bin/sh\necho "$*" >> %s/%s.log\n[ ! -e %s/%s.out ] || cat %s/%s.out\nexit $(cat %s/%s.rc 2>/dev/null || echo 0)\n' \
            "$T" "$c" "$T" "$c" "$T" "$c" "$T" "$c" > "/usr/local/bin/$c"
        chmod +x "/usr/local/bin/$c"
    done
    conf 30
}

teardown() {
    [ -f /.dockerenv ] || return 0
    cp -a "$T/common-account" /etc/pam.d/common-account
    rm -f /usr/local/bin/ldapsearch /usr/local/bin/ldbsearch /usr/local/bin/logger "$CHECK" "$PROFILE"
    if [ -e "$T/sssd.conf.orig" ]; then cp -a "$T/sssd.conf.orig" /etc/sssd/sssd.conf; else rm -f /etc/sssd/sssd.conf; fi
    rm -rf "$T"
}

conf() {
    {
        printf '[sssd]\nservices = nss, pam\ndomains = example.com\n\n[pam]\n'
        [ "$1" = none ] || printf 'offline_credentials_expiration = %s\n' "$1"
        printf 'pam_initgroups_scheme = always\n\n[domain/example.com]\n'
        printf 'ldap_uri = ldaps://192.0.2.10:636\nldap_search_base = dc=example,dc=com\n'
        printf 'ldap_default_bind_dn = uid=ldap-reader,ou=people,dc=example,dc=com\n'
        printf 'ldap_default_authtok_type = password\nldap_default_authtok = SECRET pw=1\nldap_tls_reqcert = allow\n'
    } > /etc/sssd/sssd.conf
}

write_check() { bash -c 'source /repo/ldap/install-sssd-ldap.sh; write_key_check'; }
offline() { echo 255 > "$T/ldapsearch.rc"; }
last_online() { printf 'dn: name=alice@example.com,cn=users,cn=example.com,cn=sysdb\nlastOnlineAuth: %s\n' "$(( $(date +%s) - $1 ))" > "$T/ldbsearch.out"; }
key_login() { PAM_SERVICE="${2:-sshd}" PAM_USER="${1:-alice}" PAM_TYPE=account "$CHECK"; }

@test "安裝時寫入檢查程式並加進 PAM account,本機帳號跳過" {
    run write_check
    echo "$output"
    [ "$status" -eq 0 ]
    [ -x "$CHECK" ]
    grep -q 'pam_localuser.so' "$PROFILE"
    grep -q "pam_exec.so quiet $CHECK" "$PROFILE"
    grep -q 'Account-Type: Additional' "$PROFILE"
    grep -q "$CHECK" /etc/pam.d/common-account
}

@test "PAM 沒有加進去時安裝失敗" {
    : > "$T/pam-broken"
    run write_check
    [ "$status" -ne 0 ]
}

@test "連得到 NAS 時不檢查期限" {
    write_check
    last_online $((400 * 86400))
    run key_login
    [ "$status" -eq 0 ]
    grep -q -- '-H ldaps://192.0.2.10:636' "$T/ldapsearch.log"
    grep -q -- '-D uid=ldap-reader,ou=people,dc=example,dc=com' "$T/ldapsearch.log"
    [ -z "$(grep 'SECRET' "$T/ldapsearch.log")" ]
}

@test "連不到 NAS 時，和密碼同一條規則：上次線上登入後 30 天內可以，超過就拒絕" {
    write_check; offline
    last_online $((30 * 86400 - 600))
    run key_login
    [ "$status" -eq 0 ]
    last_online $((30 * 86400 + 600))
    run key_login
    [ "$status" -ne 0 ]
    grep -q 'alice' "$T/logger.log"
}

@test "期限天數讀 sssd.conf 的 offline_credentials_expiration" {
    write_check; offline; conf 7
    last_online $((6 * 86400))
    run key_login
    [ "$status" -eq 0 ]
    last_online $((8 * 86400))
    run key_login
    [ "$status" -ne 0 ]
}

@test "sssd.conf 沒設期限時和密碼一樣沒有期限" {
    write_check; offline; conf none
    last_online $((400 * 86400))
    run key_login
    [ "$status" -eq 0 ]
}

@test "連不到 NAS、快取裡沒有線上登入紀錄時拒絕" {
    write_check; offline
    printf 'dn: name=alice@example.com,cn=users,cn=example.com,cn=sysdb\n' > "$T/ldbsearch.out"
    run key_login
    [ "$status" -ne 0 ]
}

@test "連不到 NAS、讀不到快取時拒絕" {
    write_check; offline
    echo 1 > "$T/ldbsearch.rc"
    run key_login
    [ "$status" -ne 0 ]
}

@test "只檢查 sshd" {
    write_check; offline
    last_online $((400 * 86400))
    run key_login alice sudo
    [ "$status" -eq 0 ]
    run key_login alice sshd
    [ "$status" -ne 0 ]
}

@test "查快取用的是 sssd 的網域與使用者名稱" {
    write_check; offline
    last_online 60
    run key_login
    [ "$status" -eq 0 ]
    grep -q 'cache_example.com.ldb' "$T/ldbsearch.log"
    grep -q '(name=alice@example.com)' "$T/ldbsearch.log"
    grep -q 'lastOnlineAuth' "$T/ldbsearch.log"
}

@test "使用者名稱不正確時拒絕" {
    write_check
    run key_login 'a*b'
    [ "$status" -ne 0 ]
}

remove_check() { bash -c 'source /repo/ldap/remove-sssd-ldap.sh; remove_key_check'; }

@test "移除時先停用 PAM 設定，再刪檢查程式" {
    write_check
    run remove_check
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$CHECK" ]
    [ ! -e "$PROFILE" ]
    [ -z "$(grep ldap-offline-key-check /etc/pam.d/common-account)" ]
    grep -q -- '--remove ldap-offline-key' "$T/pam.log"
}

@test "PAM 設定停用失敗時停止，檢查程式留著" {
    write_check
    : > "$T/pam-broken"
    run remove_check
    [ "$status" -ne 0 ]
    [ -x "$CHECK" ]
}

@test "沒裝過時移除不做事" {
    run remove_check
    [ "$status" -eq 0 ]
    [ ! -e "$T/pam.log" ]
}
