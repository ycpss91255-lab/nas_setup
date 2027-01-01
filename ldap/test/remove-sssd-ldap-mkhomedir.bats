#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"; mkdir "$T/bin"; export PATH="$T/bin:$PATH"
    printf '#!/bin/sh\ncase "$1" in is-active) echo inactive; exit 3 ;; is-enabled) echo disabled; exit 1 ;; esac\n' > "$T/bin/systemctl"; chmod +x "$T/bin/systemctl"
    mkdir -p /etc/sssd /var/lib/install-sssd-ldap
    echo '# Managed by install-sssd-ldap.sh (x).' > /etc/sssd/sssd.conf
    DEBIAN_FRONTEND=noninteractive pam-auth-update --enable mkhomedir
    grep -q pam_mkhomedir /etc/pam.d/common-session
}
teardown() { rm -rf "$T" /usr/share/pam-configs/nas-home-perms /usr/local/sbin/nas-home-perms /etc/nas-home-perms.conf; }

@test "安裝腳本啟用的 mkhomedir,移除後真的停用" {
    echo mkhomedir_enabled_by_us=1 > /var/lib/install-sssd-ldap/state
    run bash /repo/ldap/remove-sssd-ldap.sh here
    [ "$status" -eq 0 ]
    [ "$(grep -c pam_mkhomedir /etc/pam.d/common-session)" -eq 0 ]
}

@test "原本就啟用的 mkhomedir 不動" {
    : > /var/lib/install-sssd-ldap/state
    run bash /repo/ldap/remove-sssd-ldap.sh here
    [ "$status" -eq 0 ]
    grep -q pam_mkhomedir /etc/pam.d/common-session
}

@test "停用失敗時回報失敗並保留安裝紀錄,可以再跑一次" {
    echo mkhomedir_enabled_by_us=1 > /var/lib/install-sssd-ldap/state
    printf '#!/bin/sh\nexit 1\n' > "$T/bin/pam-auth-update"; chmod +x "$T/bin/pam-auth-update"
    run bash /repo/ldap/remove-sssd-ldap.sh here
    [ "$status" -ne 0 ]
    grep -q mkhomedir_enabled_by_us=1 /var/lib/install-sssd-ldap/state
}

@test "有 nas-home-perms 時，移除 LDAP 一起拿掉它，系統 mkhomedir 也停得掉" {
    echo mkhomedir_enabled_by_us=1 > /var/lib/install-sssd-ldap/state
    bash /repo/ldap/install-home-perms.sh install --admin-group root --yes
    grep -q 'pam_mkhomedir.so umask=0077' /etc/pam.d/common-session
    run bash /repo/ldap/remove-sssd-ldap.sh here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(grep -c pam_mkhomedir /etc/pam.d/common-session)" -eq 0 ]
    [ ! -e /usr/share/pam-configs/nas-home-perms ]
}

@test "沒有 LDAP 安裝紀錄時，nas-home-perms 一樣會被拿掉" {
    rm -f /var/lib/install-sssd-ldap/state /etc/sssd/sssd.conf
    bash /repo/ldap/install-home-perms.sh install --admin-group root --yes
    run bash /repo/ldap/remove-sssd-ldap.sh here
    [ "$status" -eq 0 ]
    ! grep -q nas-home-perms /etc/pam.d/common-session || false
    [ ! -e /usr/share/pam-configs/nas-home-perms ]
}

session_read_error() {
    export T PATTERN="$1"
    cat > "$T/bin/grep" <<'SH'
#!/bin/sh
case "$*" in
    *"$PATTERN"*"/etc/pam.d/common-session"*) touch "$T/read-error"; exit 2 ;;
esac
exec /usr/bin/grep "$@"
SH
    chmod +x "$T/bin/grep"
    echo mkhomedir_enabled_by_us=1 > /var/lib/install-sssd-ldap/state
    run bash /repo/ldap/remove-sssd-ldap.sh here
    [ -e "$T/read-error" ]
    [ "$status" -ne 0 ]
    [ -f /var/lib/install-sssd-ldap/state ]
}

@test "確認停用 mkhomedir 時 common-session 讀取出錯就停止" {
    session_read_error pam_mkhomedir
}

@test "確認停用 nas-home-perms 時 common-session 讀取出錯就停止" {
    bash /repo/ldap/install-home-perms.sh install --admin-group root --yes
    session_read_error nas-home-perms
}
