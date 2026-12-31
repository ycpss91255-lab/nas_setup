#!/usr/bin/env bats

CHECK=/usr/local/sbin/ldap-offline-key-check
PROFILE=/usr/share/pam-configs/ldap-offline-key
CACHE=/var/lib/sss/db/cache_example.com.ldb
STAMPS=/var/lib/ldap-offline-key

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"; mkdir "$T/bin" "$T/sys"; export T
    export PATH="$T/bin:$PATH"
    cp -a /etc/pam.d/common-account "$T/sys/common-account"
    sed -i "/ldap-offline-key-check/d" /etc/pam.d/common-account
    [ ! -e /etc/sssd ] || cp -a /etc/sssd "$T/sys/sssd"
    rm -rf /etc/sssd; mkdir -p /etc/sssd/conf.d
    [ ! -e "$CACHE" ] || cp -a "$CACHE" "$T/sys/cache"
    mkdir -p "$(dirname "$CACHE")"; echo x > "$CACHE"
    cat > "$T/bin/pam-auth-update" <<'SH'
#!/bin/sh
echo "$*" >> "$T/pam.log"
case "$*" in
    *--enable*ldap-offline-key*)
        [ -e "$T/pam-broken" ] && exit 0
        if [ -e "$T/pam-order" ]; then
            printf '%s\n' "account required pam_exec.so quiet /usr/local/sbin/ldap-offline-key-check" "account [success=1 default=ignore] pam_succeed_if.so quiet service != sshd" >> /etc/pam.d/common-account
            exit 0
        fi
        [ -e "$T/pam-old" ] || printf '%s\n' "account [success=2 default=ignore] pam_localuser.so" "account [success=1 default=ignore] pam_succeed_if.so quiet service != sshd" >> /etc/pam.d/common-account
        echo "account required pam_exec.so quiet /usr/local/sbin/ldap-offline-key-check" >> /etc/pam.d/common-account ;;
    *--remove*ldap-offline-key*)
        [ -x /usr/local/sbin/ldap-offline-key-check ] && echo check-present >> "$T/pam.log"
        [ -e "$T/pam-broken" ] || sed -i -e '/ldap-offline-key-check/d' -e '/service != sshd/d' -e '/success=2 default=ignore\] pam_localuser/d' /etc/pam.d/common-account ;;
esac
SH
    cat > "$T/bin/ldapsearch" <<'SH'
#!/bin/bash
echo "$*" >> "$T/ldapsearch.log"
[ ! -e "$T/ldapsearch.hook" ] || sh "$T/ldapsearch.hook"
env | grep '^LDAPTLS_' | sort > "$T/ldapsearch.env"
while [ $# -gt 0 ]; do
    if [ "$1" = -y ]; then cp "$2" "$T/pw.captured"; stat -c %a "$2" > "$T/pw.mode"; echo "$2" > "$T/pw.path"; fi
    shift
done
if [ -e "$T/ldapsearch.out" ]; then cat "$T/ldapsearch.out"; else echo "dn: uid=alice,ou=people,dc=example,dc=com"; fi
exit "$(cat "$T/ldapsearch.rc" 2>/dev/null || echo 0)"
SH
    cat > "$T/bin/ldbsearch" <<'SH'
#!/bin/sh
echo "$*" >> "$T/ldbsearch.log"
[ ! -e "$T/ldbsearch.out" ] || cat "$T/ldbsearch.out"
exit "$(cat "$T/ldbsearch.rc" 2>/dev/null || echo 0)"
SH
    printf '#!/bin/sh\necho "$*" >> "$T/logger.log"\n' > "$T/bin/logger"
    chmod +x "$T/bin/"*
    conf 30
}

teardown() {
    [ -f /.dockerenv ] || return 0
    cp -a "$T/sys/common-account" /etc/pam.d/common-account
    rm -f "$CHECK" "$PROFILE" "$CACHE"
    rm -rf "$STAMPS" /tmp/stamp-target
    rm -rf /etc/sssd
    [ ! -e "$T/sys/sssd" ] || cp -a "$T/sys/sssd" /etc/sssd
    [ ! -e "$T/sys/cache" ] || cp -a "$T/sys/cache" "$CACHE"
    rm -rf "$T"
}

conf() {
    local days="$1" cache="${2:-true}" extra="${3:-}"
    {
        printf '[sssd]\nservices = nss, pam\ndomains = example.com\n\n[pam]\n'
        [ "$days" = none ] || printf 'offline_credentials_expiration = %s\n' "$days"
        printf 'pam_initgroups_scheme = always\n\n[domain/example.com]\n'
        printf 'ldap_uri = ldaps://192.0.2.10:636\nldap_search_base = dc=example,dc=com\n'
        printf 'ldap_default_bind_dn = uid=ldap-reader,ou=people,dc=example,dc=com\n'
        printf 'ldap_default_authtok_type = password\nldap_default_authtok = SECRET pw=1\nldap_tls_reqcert = allow\n'
        [ "$cache" = none ] || printf 'cache_credentials = %s\n' "$cache"
        [ -z "$extra" ] || printf '%s\n' "$extra"
    } > /etc/sssd/sssd.conf
}

write_check() {
    bash -c 'source /repo/ldap/install-sssd-ldap.sh; write_key_check' || return
    sed -i -e "s|^PATH=|PATH=$T/bin:|" -e "s/in PATH|LC_ALL|/in PATH|T|LC_ALL|/" "$CHECK"
}
offline() { echo 255 > "$T/ldapsearch.rc"; }
last_online() { printf 'dn: name=alice@example.com,cn=users,cn=example.com,cn=sysdb\nlastOnlineAuth: %s\n' "$(( $(date +%s) - $1 ))" > "$T/ldbsearch.out"; }
key_login() { PAM_SERVICE="${2:-sshd}" PAM_USER="${1:-alice}" PAM_TYPE=account "$CHECK"; }
D=86400
key_online_at() { mkdir -p -m 700 "$STAMPS"; echo "$(( $(date +%s) - $2 ))" > "$STAMPS/$1"; chmod 600 "$STAMPS/$1"; }
no_password_login() { printf 'dn: name=alice@example.com,cn=users,cn=example.com,cn=sysdb\n' > "$T/ldbsearch.out"; }

@test "安裝時寫入檢查程式並加進 PAM account,本機帳號與非 sshd 都在 PAM 層跳過" {
    run write_check
    echo "$output"
    [ "$status" -eq 0 ]
    [ -x "$CHECK" ]
    [ "$(stat -c %a "$PROFILE")" = 644 ]
    grep -q 'Account-Type: Additional' "$PROFILE"
    [ "$(grep -A3 '^Account:' "$PROFILE" | sed -n 2p | tr -s '\t ' ' ')" = " [success=2 default=ignore] pam_localuser.so" ]
    [ "$(grep -A3 '^Account:' "$PROFILE" | sed -n 3p | tr -s '\t ' ' ')" = " [success=1 default=ignore] pam_succeed_if.so quiet service != sshd" ]
    [ "$(grep -A3 '^Account:' "$PROFILE" | sed -n 4p | tr -s '\t ' ' ')" = " required pam_exec.so quiet $CHECK" ]
    grep -q "$CHECK" /etc/pam.d/common-account
}

@test "common-account 裡沒有先略過非 sshd 的那一行時安裝失敗" {
    : > "$T/pam-old"
    run write_check
    [ "$status" -ne 0 ]
}

@test "common-account 裡三行順序不對時安裝失敗" {
    : > "$T/pam-order"
    run write_check
    [ "$status" -ne 0 ]
    grep -q -- '--remove ldap-offline-key' "$T/pam.log"
}

@test "PAM 沒有加進去時安裝失敗" {
    : > "$T/pam-broken"
    run write_check
    [ "$status" -ne 0 ]
}

@test "連得到 NAS 時不檢查期限，用 sssd.conf 的查詢帳號，密碼只放在權限 600 的暫存檔、用完就刪" {
    write_check
    last_online $((400 * D))
    run key_login
    [ "$status" -eq 0 ]
    grep -q -- '-H ldaps://192.0.2.10:636' "$T/ldapsearch.log"
    grep -q '(uid=alice)' "$T/ldapsearch.log"
    grep -q -- '-D uid=ldap-reader,ou=people,dc=example,dc=com' "$T/ldapsearch.log"
    [ -z "$(grep 'SECRET' "$T/ldapsearch.log")" ]
    [ "$(cat "$T/pw.captured")" = "SECRET pw=1" ]
    [ "$(cat "$T/pw.mode")" = 600 ]
    [ ! -e "$(cat "$T/pw.path")" ]
}

@test "連得到 NAS 但 NAS 上已經沒有這個帳號時拒絕" {
    write_check
    last_online 60
    : > "$T/ldapsearch.out"
    run key_login
    [ "$status" -ne 0 ]
}

@test "TLS 設定照 sssd.conf;沒設 CA 時不蓋掉系統預設" {
    write_check
    run key_login
    [ "$(cat "$T/ldapsearch.env")" = "LDAPTLS_REQCERT=allow" ]
    conf 30 true $'ldap_tls_cacert = /etc/ssl/lab-ca.pem'
    sed -i 's/^ldap_tls_reqcert = allow$/ldap_tls_reqcert = demand/' /etc/sssd/sssd.conf
    run key_login
    [ "$(cat "$T/ldapsearch.env")" = $'LDAPTLS_CACERT=/etc/ssl/lab-ca.pem\nLDAPTLS_REQCERT=demand' ]
}

@test "ldap:// 加 ldap_id_use_start_tls 時用 StartTLS" {
    conf 30 true 'ldap_id_use_start_tls = true'
    sed -i 's|^ldap_uri = .*|ldap_uri = ldap://192.0.2.10|' /etc/sssd/sssd.conf
    write_check
    run key_login
    [ "$status" -eq 0 ]
    grep -q -- '-ZZ' "$T/ldapsearch.log"
}

@test "連不到 NAS 時，和密碼同一條規則：上次線上登入後 30 天內可以，超過就拒絕" {
    write_check; offline
    last_online $((30 * D - 60))
    run key_login
    [ "$status" -eq 0 ]
    last_online $((30 * D + 2))
    run key_login
    [ "$status" -ne 0 ]
    grep -q 'alice' "$T/logger.log"
}

@test "期限天數讀 sssd.conf 的 offline_credentials_expiration" {
    write_check; offline; conf 7
    last_online $((6 * D))
    run key_login
    [ "$status" -eq 0 ]
    last_online $((8 * D))
    run key_login
    [ "$status" -ne 0 ]
}

@test "/etc/sssd/conf.d 的設定蓋過 sssd.conf,和 sssd 一樣" {
    write_check; offline
    printf '[pam]\noffline_credentials_expiration = 7\n' > /etc/sssd/conf.d/50-short.conf
    chmod 600 /etc/sssd/conf.d/50-short.conf
    last_online $((8 * D))
    run key_login
    [ "$status" -ne 0 ]
}

@test "/etc/sssd/conf.d 裡 sssd 不會讀的檔案(權限太寬)也不讀" {
    write_check; offline
    printf '[pam]\noffline_credentials_expiration = 7\n' > /etc/sssd/conf.d/50-short.conf
    chmod 644 /etc/sssd/conf.d/50-short.conf
    last_online $((8 * D))
    run key_login
    [ "$status" -eq 0 ]
}

@test "檢查程式不吃呼叫端帶進來的 BASH_ENV、LDAPCONF" {
    write_check
    printf 'touch %s/bashenv-ran\n' "$T" > "$T/bashenv"
    printf '#!/bin/bash\nenv > %s/ldapsearch.fullenv\necho "dn: x"\n' "$T" > "$T/bin/ldapsearch"
    BASH_ENV="$T/bashenv" LDAPCONF=/x PAM_SERVICE=sshd PAM_USER=alice "$CHECK"
    [ ! -e "$T/bashenv-ran" ]
    [ -s "$T/ldapsearch.fullenv" ]
    ! grep -q '^LDAPCONF=' "$T/ldapsearch.fullenv"
}

@test "天數有前導零時拒絕(sssd 會當八進位)" {
    write_check; offline; conf 010
    last_online 60
    run key_login
    [ "$status" -ne 0 ]
}

@test "LDAP 回報連線以外的錯誤時拒絕，不當成離線" {
    write_check
    last_online 60
    echo 32 > "$T/ldapsearch.rc"
    run key_login
    [ "$status" -ne 0 ]
    for rc in 49 245 251; do
        echo "$rc" > "$T/ldapsearch.rc"
        run key_login
        [ "$status" -eq 0 ]
    done
}

@test "取不到現在時間時拒絕" {
    write_check; offline
    last_online $((40 * D))
    last_online 60
    for body in 'echo bad' 'exit 1' 'echo 1700000000; exit 1'; do
        printf '#!/bin/sh\n%s\n' "$body" > "$T/bin/date"; chmod +x "$T/bin/date"
        run key_login
        [ "$status" -ne 0 ]
    done
}

@test "天數格式不對時拒絕" {
    write_check; offline; conf '30 # days'
    last_online 60
    run key_login
    [ "$status" -ne 0 ]
}

@test "區段標題後面有註解也讀得到" {
    write_check; offline; conf 7
    sed -i 's/^\[pam\]$/[pam] # login/' /etc/sssd/sssd.conf
    last_online $((8 * D))
    run key_login
    [ "$status" -ne 0 ]
}

@test "沒設期限時和密碼一樣不過期，但仍要有線上密碼登入紀錄" {
    write_check; offline; conf none
    last_online $((400 * D))
    run key_login
    [ "$status" -eq 0 ]
    printf 'dn: name=alice@example.com,cn=users,cn=example.com,cn=sysdb\n' > "$T/ldbsearch.out"
    run key_login
    [ "$status" -ne 0 ]
}

@test "關閉密碼快取時，和密碼一樣連不到 NAS 就不能登入" {
    write_check; offline; conf 30 false
    last_online 60
    run key_login
    [ "$status" -ne 0 ]
    conf 30 none
    run key_login
    [ "$status" -ne 0 ]
}

@test "連不到 NAS、快取裡沒有線上登入紀錄時拒絕" {
    write_check; offline
    printf 'dn: name=alice@example.com,cn=users,cn=example.com,cn=sysdb\n' > "$T/ldbsearch.out"
    run key_login
    [ "$status" -ne 0 ]
}

@test "連不到 NAS、讀不到快取時拒絕" {
    write_check; offline
    last_online 60
    echo 1 > "$T/ldbsearch.rc"
    run key_login
    [ "$status" -ne 0 ]
}

@test "連不到 NAS、快取檔不存在時拒絕，不去建立它" {
    write_check; offline
    last_online 60
    rm -f "$CACHE"
    run key_login
    [ "$status" -ne 0 ]
    [ ! -e "$T/ldbsearch.log" ]
}

@test "讀不到 sssd.conf 時拒絕" {
    write_check; offline
    rm -f /etc/sssd/sssd.conf
    run key_login
    [ "$status" -ne 0 ]
}

@test "直接被其他服務呼叫時不檢查" {
    write_check; offline
    last_online $((400 * D))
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
    grep -q "$CACHE" "$T/ldbsearch.log"
    grep -q '(name=alice@example.com)' "$T/ldbsearch.log"
    grep -q 'lastOnlineAuth' "$T/ldbsearch.log"
}

@test "網域不分大小寫時用小寫名稱查快取" {
    conf 30 true 'case_sensitive = false'
    write_check; offline
    last_online 60
    run key_login Alice
    [ "$status" -eq 0 ]
    grep -q '(name=alice@example.com)' "$T/ldbsearch.log"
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
    grep -qx check-present "$T/pam.log"
}

@test "PAM 設定停用失敗時停止，檢查程式留著" {
    write_check
    : > "$T/pam-broken"
    run remove_check
    [ "$status" -ne 0 ]
    [ -x "$CHECK" ]
}

@test "檔案都不見了但 PAM 還留著設定時，移除仍會停用它" {
    write_check
    rm -f "$CHECK" "$PROFILE"
    run remove_check
    [ "$status" -eq 0 ]
    [ -z "$(grep ldap-offline-key-check /etc/pam.d/common-account)" ]
}

@test "沒裝過時移除不做事" {
    run remove_check
    [ "$status" -eq 0 ]
    [ ! -e "$T/pam.log" ]
}

@test "移除整套設定時，公鑰期限停用失敗就在停掉 sssd 之前停止" {
    write_check
    sed -i '1i # Managed by install-sssd-ldap.sh (test).' /etc/sssd/sssd.conf
    printf '#!/bin/sh\necho "$*" >> "$T/systemctl.log"\n' > "$T/bin/systemctl"; chmod +x "$T/bin/systemctl"
    : > "$T/pam-broken"
    run bash /repo/ldap/remove-sssd-ldap.sh here
    echo "$output"
    [ "$status" -ne 0 ]
    [ -z "$(grep disable "$T/systemctl.log" 2>/dev/null)" ]
    [ -e /etc/sssd/sssd.conf ]
}

@test "查詢帳號或搜尋基底設定不完整、不支援時，不送出查詢並拒絕" {
    write_check
    last_online 60
    for edit in 's/^ldap_default_authtok = .*/ldap_default_authtok =/' \
                's/^ldap_default_authtok_type = .*/ldap_default_authtok_type = obfuscated_password/' \
                '/^ldap_default_bind_dn/d' \
                's/^ldap_default_bind_dn = .*/ldap_default_bind_dn =/' \
                '/^ldap_search_base/d' \
                's/^ldap_search_base = \(.*\)/ldap_search_base = \1?sub?(objectClass=*)/' \
                '/^ldap_uri/d'; do
        conf 30
        sed -i "$edit" /etc/sssd/sssd.conf
        run key_login
        [ "$status" -ne 0 ]
    done
    [ ! -e "$T/ldapsearch.log" ]
}

@test "列不出 /etc/sssd/conf.d 時拒絕" {
    write_check; offline
    last_online 60
    printf '#!/bin/sh\nexit 1\n' > "$T/bin/find"; chmod +x "$T/bin/find"
    run key_login
    [ "$status" -ne 0 ]
}

@test "StartTLS 連不到 NAS 時(ldapsearch 回 1)照離線規則" {
    conf 30 true 'ldap_id_use_start_tls = true'
    sed -i 's|^ldap_uri = .*|ldap_uri = ldap://192.0.2.10|' /etc/sssd/sssd.conf
    write_check
    echo 1 > "$T/ldapsearch.rc"
    last_online 60
    run key_login
    [ "$status" -eq 0 ]
}

@test "天數大到 sssd 會溢位時拒絕" {
    write_check; offline; conf 24856
    last_online 60
    run key_login
    [ "$status" -ne 0 ]
    conf 24855
    run key_login
    [ "$status" -eq 0 ]
}

@test "conf.d 裡擁有者讀不到或有特殊權限位元的檔案不讀" {
    write_check; offline
    printf '[pam]\noffline_credentials_expiration = 7\n' > /etc/sssd/conf.d/50-short.conf
    last_online $((8 * D))
    for m in 0200 4600; do
        chmod "$m" /etc/sssd/conf.d/50-short.conf
        run key_login
        [ "$status" -eq 0 ]
    done
}

@test "連得到 NAS、公鑰登入通過時記下時間(root 擁有，目錄 700、檔案 600)" {
    write_check
    last_online $((400 * D))
    before="$(date +%s)"
    run key_login
    [ "$status" -eq 0 ]
    [ -f "$STAMPS/alice" ]
    [ "$(stat -c '%a %u' "$STAMPS")" = "700 0" ]
    [ "$(stat -c '%a %u' "$STAMPS/alice")" = "600 0" ]
    v="$(cat "$STAMPS/alice")"
    [ "$v" -ge "$before" ] && [ "$v" -le "$(date +%s)" ]
}

@test "連得到 NAS 但 NAS 上已經沒有這個帳號時不記時間" {
    write_check
    : > "$T/ldapsearch.out"
    run key_login
    [ "$status" -ne 0 ]
    [ ! -e "$STAMPS/alice" ]
}

@test "線上公鑰登入後斷線，從沒用密碼登入過也能在 30 天內登入" {
    write_check
    no_password_login
    run key_login
    [ "$status" -eq 0 ]
    offline
    run key_login
    [ "$status" -eq 0 ]
}

@test "連不到 NAS 時，上次線上公鑰登入後 30 天內可以，超過就拒絕" {
    write_check; offline
    last_online $((400 * D))
    key_online_at alice $((30 * D - 60))
    run key_login
    [ "$status" -eq 0 ]
    key_online_at alice $((30 * D + 2))
    run key_login
    [ "$status" -ne 0 ]
    no_password_login
    run key_login
    [ "$status" -ne 0 ]
}

@test "連不到 NAS 時取線上密碼登入和線上公鑰登入裡比較新的那個" {
    write_check; offline
    last_online 60
    key_online_at alice $((400 * D))
    run key_login
    [ "$status" -eq 0 ]
}

@test "離線登入不更新公鑰登入時間" {
    write_check; offline
    last_online $((400 * D))
    key_online_at alice $((29 * D))
    old="$(cat "$STAMPS/alice")"
    run key_login
    [ "$status" -eq 0 ]
    [ "$(cat "$STAMPS/alice")" = "$old" ]
}

@test "時間檔內容不對、不是 root 擁有或是連結時不採用" {
    write_check; offline
    last_online $((400 * D))
    key_online_at alice 60
    echo abc > "$STAMPS/alice"
    run key_login
    [ "$status" -ne 0 ]
    key_online_at alice 60
    chown 65534 "$STAMPS/alice"
    run key_login
    [ "$status" -ne 0 ]
    echo "$(( $(date +%s) - 60 ))" > /tmp/stamp-target
    rm -f "$STAMPS/alice"; ln -s /tmp/stamp-target "$STAMPS/alice"
    run key_login
    [ "$status" -ne 0 ]
}

@test "使用者名稱不正確時不會寫到目錄外面" {
    write_check
    for n in .. . ../alice 'a/b' -alice; do
        run key_login "$n"
        [ "$status" -ne 0 ]
    done
    [ ! -e /var/lib/alice ]
    [ ! -e "$STAMPS/.." ] || [ -d "$STAMPS/.." ]
    [ -z "$(find "$STAMPS" -mindepth 1 2>/dev/null)" ]
}

@test "時間檔是連結時不會寫到連結指向的地方" {
    write_check
    mkdir -p -m 700 "$STAMPS"
    echo keep > /tmp/stamp-target
    ln -s /tmp/stamp-target "$STAMPS/alice"
    run key_login
    [ "$status" -eq 0 ]
    [ "$(cat /tmp/stamp-target)" = keep ]
}

@test "時間目錄是連結或權限不對時不寫入" {
    write_check
    mkdir -p /tmp/stamp-target
    ln -s /tmp/stamp-target "$STAMPS"
    run key_login
    [ "$status" -eq 0 ]
    [ ! -e /tmp/stamp-target/alice ]
    rm -f "$STAMPS"; mkdir -m 755 "$STAMPS"
    run key_login
    [ "$status" -eq 0 ]
    [ ! -e "$STAMPS/alice" ]
}

@test "移除時一起刪掉公鑰登入時間" {
    write_check
    key_online_at alice 60
    run remove_check
    [ "$status" -eq 0 ]
    [ ! -e "$STAMPS" ]
}

@test "時間檔權限不是 600、目錄不是 root 擁有的 700 時離線不採用" {
    write_check; offline
    last_online $((400 * D))
    key_online_at alice 60
    chmod 644 "$STAMPS/alice"
    run key_login
    [ "$status" -ne 0 ]
    chmod 600 "$STAMPS/alice"; chmod 755 "$STAMPS"
    run key_login
    [ "$status" -ne 0 ]
    chmod 700 "$STAMPS"; chown 65534 "$STAMPS"
    run key_login
    [ "$status" -ne 0 ]
    chown 0 "$STAMPS"
    run key_login
    [ "$status" -eq 0 ]
}

groups_of() {
    printf '%s\n' "$@" > "$T/groups"
    cat > "$T/bin/getent" <<'SH'
#!/bin/bash
echo "$*" >> "$T/getent.log"
sss=0
if [ "${1:-}" = -s ]; then [ "$2" = sss ] && sss=1; shift 2; fi
db="$1"; shift
[ -e "$T/groups" ] || exit 2
gid() { echo $((2000 + $(grep -nxF -- "$1" "$T/groups" | head -n1 | cut -d: -f1))); }
case "$db" in
    passwd)
        [ "${1,,}" = alice ] || exit 2
        if [ -e "$T/unresolved-primary" ]; then p=2998; else p="$(gid "$(head -n1 "$T/groups")")"; fi
        echo "alice:*:1000:$p:Alice:/home/alice:/bin/bash" ;;
    initgroups)
        printf '%-21s' "$1"
        [ "${1,,}" = alice ] || { echo; exit 0; }
        [ ! -e "$T/initgroups-name-only" ] || { echo; exit 0; }
        if [ -e "$T/unresolved-primary" ]; then printf ' 2998'; else printf ' %s' "$(gid "$(head -n1 "$T/groups")")"; fi
        tail -n +2 "$T/groups" | while IFS= read -r g; do printf ' %s' "$(gid "$g")"; done
        [ ! -e "$T/unresolved" ] || printf ' 2999'
        if [ "$sss" = 0 ] && [ -e "$T/local-groups" ]; then
            n=0; while IFS= read -r g; do n=$((n + 1)); printf ' %s' $((3000 + n)); done < "$T/local-groups"
        fi
        echo ;;
    group)
        rc=0
        for k in "$@"; do
            n=$((k - 2000))
            if [ "$n" -ge 1 ] && g="$(sed -n "${n}p" "$T/groups")" && [ -n "$g" ]; then echo "$g:*:$k:alice"
            elif [ "$sss" = 0 ] && [ -e "$T/local-groups" ] && [ "$k" -gt 3000 ] && g="$(sed -n "$((k - 3000))p" "$T/local-groups")" && [ -n "$g" ]; then echo "$g:x:$k:alice"
            else rc=2; fi
        done
        exit "$rc" ;;
    *) exit 2 ;;
esac
SH
    chmod +x "$T/bin/getent"
}
local_groups() { printf '%s\n' "$@" > "$T/local-groups"; }

@test "連得到 NAS、但不在可登入群組(pam_sss 會拒絕)時不記時間" {
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_groups = group-admins, group-users')"
    groups_of "All Staff" group-wifi
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ ! -e "$STAMPS/alice" ]
}

@test "連得到 NAS、在可登入群組時記時間;群組名稱有空白也比對得到" {
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_groups = group-admins, All Staff')"
    groups_of group-wifi "All Staff"
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ -f "$STAMPS/alice" ]
}

@test "simple_allow_users 有這個人時記時間" {
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_groups = group-admins\nsimple_allow_users = alice')"
    groups_of group-wifi
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ -f "$STAMPS/alice" ]
}

@test "在 simple_deny_groups 裡時不記時間" {
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_groups = group-users\nsimple_deny_groups = group-blocked')"
    groups_of group-users group-blocked
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ ! -e "$STAMPS/alice" ]
}

@test "access_provider 是檢查程式判斷不了的種類時不記時間" {
    conf 30 true "access_provider = ldap"
    groups_of group-users
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ ! -e "$STAMPS/alice" ]
}

@test "查不到群組時不記時間" {
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_groups = group-users')"
    groups_of group-users
    rm -f "$T/groups"
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ ! -e "$STAMPS/alice" ]
}

@test "只有本機群組和可登入群組同名時不記時間(sssd 只看 NAS 上的群組)" {
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_groups = group-users')"
    groups_of group-wifi
    local_groups group-users
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ ! -e "$STAMPS/alice" ]
}

@test "有拒絕群組、但有群組查不到名稱時不記時間" {
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_groups = group-users\nsimple_deny_groups = group-blocked')"
    groups_of group-wifi group-users
    : > "$T/unresolved"
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ ! -e "$STAMPS/alice" ]
}

@test "沒有拒絕群組時，主要群組查不到名稱但在可登入群組仍記時間" {
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_groups = group-users')"
    groups_of group-wifi group-users
    : > "$T/unresolved-primary"
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ -f "$STAMPS/alice" ]
}

@test "授權設定在查詢 NAS 時被移除(讀不到設定)時不記時間" {
    conf 30 true
    printf '[domain/example.com]\naccess_provider = simple\nsimple_allow_groups = group-admins\n' > /etc/sssd/conf.d/50-access.conf
    chmod 600 /etc/sssd/conf.d/50-access.conf
    groups_of group-wifi
    echo 'rm -f /etc/sssd/conf.d/50-access.conf' > "$T/ldapsearch.hook"
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ ! -e "$STAMPS/alice" ]
}

fail_ini_on() {
    local real; real="$(PATH=/usr/bin:/bin command -v awk)"
    printf '#!/bin/bash\nfor a in "$@"; do case "$a" in *%s*) exit 2 ;; esac; done\nexec %s "$@"\n' "$1" "$real" > "$T/bin/awk"
    chmod +x "$T/bin/awk"
}

@test "讀 simple_allow_users、simple_allow_groups、simple_deny_users、simple_deny_groups 失敗時都不記時間" {
    conf 30 true "$(printf 'access_provider = simple\nsimple_deny_groups = group-blocked')"
    groups_of group-users
    write_check
    for k in simple_allow_users simple_allow_groups simple_deny_users simple_deny_groups; do
        fail_ini_on "$k"
        run key_login
        [ "$status" -eq 0 ]
        [ ! -e "$STAMPS/alice" ] || { echo "$k"; false; }
    done
    rm -f "$T/bin/awk"
    run key_login
    [ -f "$STAMPS/alice" ]
}

@test "讀 case_sensitive 或 access_provider 失敗時不記時間" {
    conf 30 true
    groups_of group-users
    write_check
    for k in case_sensitive access_provider; do
        fail_ini_on "$k"
        run key_login
        [ "$status" -eq 0 ]
        [ ! -e "$STAMPS/alice" ] || { echo "$k"; false; }
    done
}

@test "case_sensitive = Preserving 時群組與帳號名稱不分大小寫比對" {
    conf 30 true "$(printf 'case_sensitive = Preserving\naccess_provider = simple\nsimple_allow_groups = Group-Users')"
    groups_of group-users
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ -f "$STAMPS/alice" ]
}

@test "case_sensitive = Preserving 時拒絕群組也不分大小寫" {
    conf 30 true "$(printf 'case_sensitive = preserving\naccess_provider = simple\nsimple_allow_groups = group-users\nsimple_deny_groups = GROUP-BLOCKED')"
    groups_of group-users group-blocked
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ ! -e "$STAMPS/alice" ]
}

@test "已有時間的人被移出可登入群組後再用公鑰嘗試，舊時間不變" {
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_groups = group-users')"
    groups_of group-wifi
    key_online_at alice $((5 * D))
    before="$(cat "$STAMPS/alice")"
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ "$(cat "$STAMPS/alice")" = "$before" ]
}

@test "在 simple_deny_users 裡時不記時間" {
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_groups = group-users\nsimple_deny_users = alice')"
    groups_of group-users
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ ! -e "$STAMPS/alice" ]
}

@test "simple_allow_users 有這個人、但在 simple_deny_groups 裡時不記時間(sssd 拒絕優先)" {
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_users = alice\nsimple_deny_groups = group-blocked')"
    groups_of group-users group-blocked
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ ! -e "$STAMPS/alice" ]
}

@test "simple_deny_users 寫成帳號@網域時也不記時間" {
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_groups = group-users\nsimple_deny_users = alice@example.com')"
    groups_of group-users
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ ! -e "$STAMPS/alice" ]
}

@test "simple_deny_groups 寫成群組@網域時也不記時間" {
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_groups = group-users\nsimple_deny_groups = group-blocked@example.com')"
    groups_of group-users group-blocked
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ ! -e "$STAMPS/alice" ]
}

@test "拒絕清單有看不懂的網域時不記時間" {
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_groups = group-users\nsimple_deny_users = alice@other')"
    groups_of group-users
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ ! -e "$STAMPS/alice" ]
}

@test "simple_allow_users 寫成帳號@網域時記時間" {
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_users = alice@EXAMPLE.COM')"
    groups_of group-wifi
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ -f "$STAMPS/alice" ]
}

@test "讀授權設定時設定檔被換掉，不把新舊設定混在一起判斷" {
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_users = bob')"
    cp /etc/sssd/sssd.conf "$T/sssd.conf.new"
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_groups = group-admins')"
    groups_of group-wifi
    write_check
    real="$(PATH=/usr/bin:/bin command -v awk)"
    cat > "$T/bin/awk" <<SH
#!/bin/bash
t=0
for a in "\$@"; do case "\$a" in *simple_allow_users*) t=1 ;; esac; done
$real "\$@"; rc=\$?
if [ "\$t" = 1 ] && [ ! -e "$T/swapped" ]; then
    : > "$T/swapped"; cp "$T/sssd.conf.new" /etc/sssd/sssd.conf.tmp && mv -f /etc/sssd/sssd.conf.tmp /etc/sssd/sssd.conf
fi
exit \$rc
SH
    chmod +x "$T/bin/awk"
    run key_login
    [ "$status" -eq 0 ]
    [ -e "$T/swapped" ]
    [ ! -e "$STAMPS/alice" ]
}

@test "case_sensitive = Preserving 時 simple_allow_users 不分大小寫" {
    conf 30 true "$(printf 'case_sensitive = Preserving\naccess_provider = simple\nsimple_allow_users = Alice')"
    groups_of group-wifi
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ -f "$STAMPS/alice" ]
}

@test "case_sensitive = Preserving 時 simple_deny_users 不分大小寫" {
    conf 30 true "$(printf 'case_sensitive = Preserving\naccess_provider = simple\nsimple_allow_groups = group-users\nsimple_deny_users = ALICE')"
    groups_of group-users
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ ! -e "$STAMPS/alice" ]
}

@test "case_sensitive = Preserving 時用不同大小寫登入，時間記在 NAS 上的帳號名稱" {
    conf 30 true "$(printf 'case_sensitive = Preserving\naccess_provider = simple\nsimple_allow_groups = group-users')"
    groups_of group-users
    write_check
    run key_login Alice
    [ "$status" -eq 0 ]
    [ -f "$STAMPS/alice" ]
    [ ! -e "$STAMPS/Alice" ]
}

@test "查詢 NAS 期間 sssd.conf 被換成別的網域時不記時間" {
    conf 30 true
    sed 's/example\.com/example.net/g' /etc/sssd/sssd.conf > "$T/sssd.conf.new"
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_groups = group-admins')"
    groups_of group-wifi
    echo "cp '$T/sssd.conf.new' /etc/sssd/sssd.conf.tmp && mv -f /etc/sssd/sssd.conf.tmp /etc/sssd/sssd.conf" > "$T/ldapsearch.hook"
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ ! -e "$STAMPS/alice" ]
}

@test "有拒絕群組、initgroups 只回帳號名稱時不記時間" {
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_groups = group-users\nsimple_deny_groups = group-blocked')"
    groups_of group-users group-blocked
    : > "$T/initgroups-name-only"
    write_check
    run key_login
    [ "$status" -eq 0 ]
    [ ! -e "$STAMPS/alice" ]
}

@test "case_sensitive = Preserving 時用不同大小寫離線登入，讀得到 NAS 帳號名稱的時間" {
    conf 30 true "case_sensitive = Preserving"
    groups_of group-users
    write_check
    key_online_at alice $((2 * D))
    no_password_login
    offline
    run key_login Alice
    [ "$status" -eq 0 ]
}

@test "讀授權設定後設定檔被換成拒絕這個人，不記時間" {
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_groups = group-admins')"
    cp /etc/sssd/sssd.conf "$T/sssd.conf.new"
    conf 30 true "$(printf 'access_provider = simple\nsimple_allow_groups = group-wifi')"
    groups_of group-wifi
    write_check
    real="$(PATH=/usr/bin:/bin command -v awk)"
    cat > "$T/bin/awk" <<SH
#!/bin/bash
t=0
for a in "\$@"; do case "\$a" in *simple_allow_users*) t=1 ;; esac; done
$real "\$@"; rc=\$?
if [ "\$t" = 1 ] && [ ! -e "$T/swapped" ]; then
    : > "$T/swapped"; cp "$T/sssd.conf.new" /etc/sssd/sssd.conf.tmp && mv -f /etc/sssd/sssd.conf.tmp /etc/sssd/sssd.conf
fi
exit \$rc
SH
    chmod +x "$T/bin/awk"
    run key_login
    [ "$status" -eq 0 ]
    [ -e "$T/swapped" ]
    [ ! -e "$STAMPS/alice" ]
}

@test "場域主機(期限 0)連不到 NAS 時，上次線上登入 40 天前仍可用公鑰登入" {
    write_check; offline; conf 0
    last_online $((400 * D))
    key_online_at alice $((40 * D))
    run key_login
    echo "$output"
    [ "$status" -eq 0 ]
    no_password_login
    rm -f "$STAMPS/alice"
    run key_login
    [ "$status" -ne 0 ]
}
