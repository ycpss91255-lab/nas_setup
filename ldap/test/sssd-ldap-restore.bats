#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"; mkdir "$T/bin"; export T
    export PATH="$T/bin:$PATH"
    rm -rf /etc/sssd /var/lib/install-sssd-ldap /etc/sudoers.d/90-ldap-groups /etc/nsswitch.conf.bak-*
    printf 'passwd:         files\ngroup:          files\nshadow:         files\nhosts:          files dns\n' > /etc/nsswitch.conf
    cat > "$T/bin/apt-get" <<'SH'
#!/bin/sh
case "$*" in *libnss-sss*) grep -q sss /etc/nsswitch.conf || sed -i -E 's/^((passwd|group|shadow):.*)$/\1 sss/' /etc/nsswitch.conf ;; esac
SH
    cat > "$T/bin/ldapsearch" <<'SH'
#!/bin/sh
printf 'dn: cn=lab-admins\ncn: lab-admins\n\n'
SH
    cat > "$T/bin/systemctl" <<'SH'
#!/bin/sh
echo "$*" >> "$T/systemctl.log"
case "$1" in
    is-enabled) [ -e "$T/enabled" ] && echo enabled || { echo disabled; exit 1; } ;;
    cat) exit 1 ;;
    enable) : > "$T/enabled" ;;
    is-active) [ "${STILL:-}" != nobus ] || exit 1; if [ "${STILL:-}" = active ]; then echo active; else echo inactive; exit 3; fi ;;
    disable) [ "${STILL:-}" = enabled ] || rm -f "$T/enabled"; [ -z "${STILL:-}" ] ;;
esac
SH
    printf '#!/bin/sh\n' > "$T/bin/sss_cache"
    cp -a /etc/pam.d/common-account "$T/common-account"
    sed -i '/ldap-offline-key-check/d' /etc/pam.d/common-account
    cat > "$T/bin/pam-auth-update" <<'SH'
#!/bin/sh
case "$*" in
    *--enable*ldap-offline-key*) sed -i '/ldap-offline-key-check/d' /etc/pam.d/common-account; printf 'account [success=2 default=ignore] pam_localuser.so # ldap-offline-key-check\naccount [success=1 default=ignore] pam_succeed_if.so quiet service != sshd # ldap-offline-key-check\naccount required pam_exec.so quiet /usr/local/sbin/ldap-offline-key-check\n' >> /etc/pam.d/common-account ;;
    *--remove*ldap-offline-key*) sed -i '/ldap-offline-key-check/d' /etc/pam.d/common-account ;;
esac
SH
    chmod +x "$T/bin/"*
}
teardown() {
    [ -f /.dockerenv ] || return 0
    cp -a "$T/common-account" /etc/pam.d/common-account
    rm -f /usr/local/sbin/ldap-offline-key-check /usr/share/pam-configs/ldap-offline-key
    rm -rf "$T"
}

do_install() {
    echo SECRETPW > "$T/bindpw"; printf 'ca\n' > "$T/ca.pem"
    bash -c 'source /repo/ldap/install-sssd-ldap.sh; nas_reachable() { :; }; NAS_LDAP_CA="$T/ca.pem"; verify_tls_cacert() { :; }; STAMP="$1"
        install_tool --from-deploy --yes --nas 192.0.2.10 --domain example.com --allow-groups lab-admins \
            --sudo-groups lab-admins --bind-dn uid=reader,ou=people,dc=example,dc=com --bind-pw-file "$T/bindpw"' _ "$1"
}
do_remove() { bash /repo/ldap/remove-sssd-ldap.sh here; }
leaked() { grep -rl SECRETPW /etc/sssd /var/lib/install-sssd-ldap 2>/dev/null; }

@test "備份失敗就停止,不能覆寫原檔" {
    mkdir -p /etc/sssd; echo '# original' > /etc/sssd/sssd.conf
    printf '#!/bin/sh\necho "cp: No space left on device" >&2; exit 1\n' > "$T/bin/cp"; chmod +x "$T/bin/cp"
    run do_install 1
    [ "$status" -ne 0 ]
    [ "$(cat /etc/sssd/sssd.conf)" = "# original" ]
}

@test "sudo 群組不在可登入的群組裡時停止，不寫任何檔案" {
    printf '#!/bin/sh\nprintf "dn: cn=lab-admins\\ncn: lab-admins\\n\\ndn: cn=lab-users\\ncn: lab-users\\n\\n"\n' > "$T/bin/ldapsearch"
    cp /etc/nsswitch.conf "$T/nsswitch"; echo SECRETPW > "$T/bindpw"; printf 'ca\n' > "$T/ca.pem"
    run bash -c 'source /repo/ldap/install-sssd-ldap.sh; nas_reachable() { :; }; NAS_LDAP_CA="$T/ca.pem"; verify_tls_cacert() { :; }
        install_tool --from-deploy --yes --nas 192.0.2.10 --domain example.com --allow-groups lab-users \
            --sudo-groups lab-admins --bind-dn uid=reader,ou=people,dc=example,dc=com --bind-pw-file "$T/bindpw"'
    [ "$status" -ne 0 ]
    [[ "$output" == *"--allow-groups"* ]]
    cmp /etc/nsswitch.conf "$T/nsswitch"
    [ ! -e /etc/sssd/sssd.conf ]
    [ ! -e /etc/sudoers.d/90-ldap-groups ]
    [ ! -e /var/lib/install-sssd-ldap ]
    [ ! -e /usr/local/sbin/ldap-offline-key-check ]
}

@test "重跑安裝不能把自己寫的 sssd.conf 當成原檔備份" {
    do_install 1; do_install 2
    run ls /etc/sssd
    [ "$output" = "sssd.conf" ]
}

@test "安裝兩次再移除,不留下查詢帳號密碼" {
    do_install 1; do_install 2
    [ -n "$(leaked)" ]
    run do_remove
    [ "$status" -eq 0 ]
    [ -z "$(leaked)" ]
}

@test "舊版安裝留下的密碼備份,移除時也要刪掉" {
    do_install 1
    cp -a /etc/sssd/sssd.conf /etc/sssd/sssd.conf.bak-sssd-ldap-0
    echo /etc/sssd/sssd.conf.bak-sssd-ldap-0 >> /var/lib/install-sssd-ldap/state
    run do_remove
    [ "$status" -eq 0 ]
    [ -z "$(leaked)" ]
}

own_sssd() {
    mkdir -p /etc/sssd; printf '[sssd]\ndomains = other.example\n' > /etc/sssd/sssd.conf
    sed -i -E 's/^((passwd|group|shadow):.*)$/\1 sss/' /etc/nsswitch.conf
}

@test "沒有安裝紀錄、sssd.conf 也不是本工具寫的,移除不能動它" {
    own_sssd
    run do_remove
    [ "$status" -eq 0 ]
    grep -q other.example /etc/sssd/sssd.conf
    grep -q '^passwd:.*sss' /etc/nsswitch.conf
    [ ! -e "$T/systemctl.log" ]
}

@test "沒有安裝紀錄但 sssd.conf 是本工具寫的,照樣移除" {
    do_install 1; rm -rf /var/lib/install-sssd-ldap
    run do_remove
    [ "$status" -eq 0 ]
    [ ! -e /etc/sssd/sssd.conf ]
    [ "$(grep -c sss /etc/nsswitch.conf)" -eq 0 ]
}

@test "安裝前就有 sssd 設定,移除後要還原並重新啟用" {
    own_sssd; : > "$T/enabled"
    do_install 1; do_install 2
    grep -q example.com /etc/sssd/sssd.conf
    run do_remove
    [ "$status" -eq 0 ]
    [ "$(cat /etc/sssd/sssd.conf)" = "$(printf '[sssd]\ndomains = other.example')" ]
    grep -q '^passwd:.*sss' /etc/nsswitch.conf
    [ -e "$T/enabled" ]
    [ -z "$(leaked)" ]
}

@test "安裝前的 sssd 沒有啟用,移除後不要啟用" {
    own_sssd
    do_install 1
    run do_remove
    [ "$status" -eq 0 ]
    [ ! -e "$T/enabled" ]
}

@test "原本沒有 sssd,移除後 nsswitch 沒有 sss" {
    cp /etc/nsswitch.conf "$T/before"
    do_install 1
    grep -q '^passwd:.*sss' /etc/nsswitch.conf
    do_remove
    cmp /etc/nsswitch.conf "$T/before"
}

@test "安裝後別的套件對 nsswitch 的修改,移除後要留著" {
    do_install 1
    sed -i 's/^hosts:.*/hosts:          files mdns4_minimal dns/' /etc/nsswitch.conf
    run do_remove
    [ "$status" -eq 0 ]
    grep -q '^hosts:.*mdns4_minimal' /etc/nsswitch.conf
    [ "$(grep -c sss /etc/nsswitch.conf)" -eq 0 ]
}

@test "舊版的安裝紀錄也能移除乾淨" {
    do_install 1
    cp -a /etc/nsswitch.conf /etc/nsswitch.conf.bak-sssd-ldap-0
    echo /etc/nsswitch.conf.bak-sssd-ldap-0 > /var/lib/install-sssd-ldap/state
    run do_remove
    [ "$status" -eq 0 ]
    [ "$(grep -c sss /etc/nsswitch.conf)" -eq 0 ]
    [ ! -e /etc/sssd/sssd.conf ]
    [ ! -e /var/lib/install-sssd-ldap ]
}

precheck() {
    bash -c 'source /repo/ldap/remove-sssd-ldap.sh
        WORK="$T"; echo pw > "$T/pw.0"; T_HOST=(node); T_USER=(""); T_SHOW=(admin@node); T_ROOT=(0)
        r_open() { :; }
        r_ssh() { shift; su nobody -s /bin/bash -c "$*"; }
        r_ssh_in() { shift; bash -c "$*"; }
        precheck 0 && echo OK || echo "NO $REASON"'
}

@test "移除到一半(只剩安裝紀錄)時,非 root 登入也要能再移除" {
    do_install 1; rm -f /etc/sssd/sssd.conf
    run precheck
    [[ "$output" == *OK* ]]
}

@test "遠端檢查:不是本工具的 sssd.conf 列為不用移除" {
    own_sssd
    run precheck
    [[ "$output" == *"NO "*"不需要移除"* ]]
}

@test "還原後 sssd 啟動失敗,再移除一次也不能刪掉原本的設定" {
    own_sssd; : > "$T/enabled"
    do_install 1
    cp "$T/bin/systemctl" "$T/bin/systemctl.ok"
    sed -i 's/^    enable) .*/    enable) exit 1 ;;/' "$T/bin/systemctl"
    run do_remove
    [ "$status" -ne 0 ]
    mv "$T/bin/systemctl.ok" "$T/bin/systemctl"
    run do_remove
    [ "$status" -eq 0 ]
    grep -q other.example /etc/sssd/sssd.conf
    [ -e "$T/enabled" ]
    [ ! -e /var/lib/install-sssd-ldap ]
}

@test "安裝後管理員自己換掉的 sssd.conf,移除時連同服務與 nsswitch 都保留" {
    do_install 1
    echo '# admin' > /etc/sssd/sssd.conf
    run do_remove
    [ "$status" -eq 0 ]
    [ "$(cat /etc/sssd/sssd.conf)" = "# admin" ]
    [[ "$output" == *"保留"* ]]
    [ -e "$T/enabled" ]
    grep -q '^passwd:.*sss' /etc/nsswitch.conf
    [ ! -e /etc/sudoers.d/90-ldap-groups ]
}

@test "移除後不留下 nsswitch 的備份檔" {
    do_install 1
    run do_remove
    [ "$status" -eq 0 ]
    [ "$(ls /etc | grep -c 'nsswitch.conf.bak-sssd-ldap')" -eq 0 ]
}

disable_failed() {
    do_install 1
    cp /etc/sssd/sssd.conf "$T/conf"
    cp /etc/nsswitch.conf "$T/nss"
    cp /var/lib/install-sssd-ldap/state "$T/state"
    STILL="$1" run do_remove
    [ "$status" -ne 0 ]
    grep -qx 'disable --now sssd' "$T/systemctl.log"
    cmp "$T/conf" /etc/sssd/sssd.conf
    cmp "$T/nss" /etc/nsswitch.conf
    cmp "$T/state" /var/lib/install-sssd-ldap/state
}

@test "停用失敗且 sssd 還在執行時停止並保留設定和紀錄" {
    disable_failed active
}

@test "停用失敗且 sssd 仍為 enabled 時停止並保留設定和紀錄" {
    disable_failed enabled
}

@test "停用失敗又問不到 systemd 狀態時停止並保留設定和紀錄" {
    disable_failed nobus
}

fail_restore() {
    own_sssd; : > "$T/enabled"
    do_install 1
    cp "$T/bin/systemctl" "$T/bin/systemctl.ok"
    sed -i 's/^    enable) .*/    enable) exit 1 ;;/' "$T/bin/systemctl"
    run do_remove
    [ "$status" -ne 0 ]
    mv "$T/bin/systemctl.ok" "$T/bin/systemctl"
    rm -f "$T/enabled"
}

@test "還原後啟動失敗，管理員再換掉設定時，重跑移除不啟用 sssd" {
    fail_restore
    echo admin > /etc/sssd/sssd.conf
    run do_remove
    [ "$status" -eq 0 ]
    [ ! -e "$T/enabled" ]
    [ "$(cat /etc/sssd/sssd.conf)" = admin ]
}

@test "搬回原設定時中斷，重跑移除會還原並重新啟用" {
    own_sssd; : > "$T/enabled"
    cp /etc/sssd/sssd.conf "$T/orig"
    do_install 1
    printf '#!/bin/sh\ncase "$*" in *bak-sssd-ldap-*" /etc/sssd/sssd.conf") /bin/mv "$@"; exit 1 ;; esac\nexec /bin/mv "$@"\n' > "$T/bin/mv"
    chmod +x "$T/bin/mv"
    run do_remove
    [ "$status" -ne 0 ]
    rm "$T/bin/mv"
    run do_remove
    [ "$status" -eq 0 ]
    cmp "$T/orig" /etc/sssd/sssd.conf
    [ -e "$T/enabled" ]
}

@test "舊版還原到一半的紀錄沒有還原標記時，提示要自己啟用 sssd" {
    fail_restore
    sed -i '/^restored=/d' /var/lib/install-sssd-ldap/state
    run do_remove
    [ "$status" -eq 0 ]
    [[ "$output" == *警告*"systemctl enable --now sssd"* ]]
}

@test "保留管理者的設定時，結語不說 LDAP 使用者已無法登入" {
    do_install 1
    echo admin > /etc/sssd/sssd.conf
    run do_remove
    [ "$status" -eq 0 ]
    [[ "$output" != *已無法登入* ]]
}

@test "sssd.conf 是連到工具設定的符號連結時警告並保留連結、目標、服務和 nsswitch" {
    do_install 1
    mv /etc/sssd/sssd.conf "$T/target"
    ln -s "$T/target" /etc/sssd/sssd.conf
    cp "$T/target" "$T/before"
    cp /etc/nsswitch.conf "$T/nss"
    : > "$T/systemctl.log"
    run do_remove
    [[ "$output" == *警告*sssd.conf* ]]
    [ "$(readlink /etc/sssd/sssd.conf)" = "$T/target" ]
    cmp "$T/before" "$T/target"
    cmp "$T/nss" /etc/nsswitch.conf
    [ -e "$T/enabled" ]
    [ "$(grep -Ec '^(disable|stop|restart|enable|start) .*sssd' "$T/systemctl.log")" -eq 0 ]
}

missing_backup() {
    own_sssd
    do_install 1
    grep -Fxq /etc/sssd/sssd.conf.bak-sssd-ldap-1 /var/lib/install-sssd-ldap/state
    rm /etc/sssd/sssd.conf.bak-sssd-ldap-1
}

@test "紀錄中的 sssd.conf 備份遺失時警告未還原" {
    missing_backup
    run do_remove
    [ "$status" -eq 0 ]
    [ ! -e /var/lib/install-sssd-ldap ]
    [[ "$output" == *警告*備份* ]]
    [[ "$output" =~ (未|沒能|沒有|無法|不能|不會)還原 ]]
}

@test "舊紀錄中的備份遺失時保留原有的 nsswitch sss" {
    missing_backup
    echo /etc/sssd/sssd.conf.bak-sssd-ldap-1 > /var/lib/install-sssd-ldap/state
    cp /etc/nsswitch.conf "$T/nss"
    run do_remove
    [ "$status" -eq 0 ]
    [ ! -e /var/lib/install-sssd-ldap ]
    [[ "$output" == *警告*備份* ]]
    cmp "$T/nss" /etc/nsswitch.conf
}

@test "管理員換掉設定並停用 sssd 後不依 sssd_was_enabled 重新啟用" {
    own_sssd; : > "$T/enabled"
    do_install 1
    grep -qx sssd_was_enabled=1 /var/lib/install-sssd-ldap/state
    echo admin > /etc/sssd/sssd.conf
    rm "$T/enabled"
    run do_remove
    [ "$status" -eq 0 ]
    [ ! -e "$T/enabled" ]
    [ "$(cat /etc/sssd/sssd.conf)" = admin ]
}

@test "原設定是符號連結，還原後啟動失敗，重跑移除會重新啟用 sssd" {
    own_sssd; : > "$T/enabled"
    mv /etc/sssd/sssd.conf /etc/sssd/real.conf; ln -s real.conf /etc/sssd/sssd.conf
    do_install 1
    cp "$T/bin/systemctl" "$T/bin/systemctl.ok"
    sed -i 's/^    enable) .*/    enable) exit 1 ;;/' "$T/bin/systemctl"
    run do_remove
    [ "$status" -ne 0 ]
    mv "$T/bin/systemctl.ok" "$T/bin/systemctl"; rm -f "$T/enabled"
    run do_remove
    [ "$status" -eq 0 ]
    [ "$(readlink /etc/sssd/sssd.conf)" = real.conf ]
    [ -e "$T/enabled" ]
}
