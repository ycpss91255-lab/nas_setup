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
    disable) rm -f "$T/enabled" ;;
esac
SH
    printf '#!/bin/sh\n' > "$T/bin/pam-auth-update"; cp "$T/bin/pam-auth-update" "$T/bin/sss_cache"
    chmod +x "$T/bin/"*
}
teardown() { rm -rf "$T"; }

do_install() {
    echo SECRETPW > "$T/bindpw"
    bash -c 'source /repo/ldap/install-sssd-ldap.sh; nas_reachable() { :; }; STAMP="$1"
        install_tool --from-deploy --yes --nas 192.0.2.10 --domain example.com --allow-groups lab-admins \
            --sudo-groups lab-admins --bind-dn uid=ldap-reader,ou=people,dc=example,dc=com --bind-pw-file "$T/bindpw"' _ "$1"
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
