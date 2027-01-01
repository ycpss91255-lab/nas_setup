#!/usr/bin/env bats

setup() {
    unset T
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"
    cp -a /var/lib/pam "$T/pam.orig"
    for f in /etc/pam.d/common-session /etc/nsswitch.conf /etc/group /etc/passwd /etc/shadow /etc/gshadow; do cp -a "$f" "$T/$(basename "$f").orig"; done
    groupadd -g 5000 lab-everyone
    groupadd -g 5001 lab-admins-x
    groupadd -g 5002 lab-other
    mkdir -p /var/lib/extrausers
    cat > /var/lib/extrausers/passwd <<'P'
ldapu:x:6001:5000::/home/ldapu:/bin/bash
ldapo:x:6002:5000::/home/ldapo:/bin/bash
ldapa:x:6003:5000::/home/ldapa:/bin/bash
ldapn:x:6004:5000::/mnt/elsewhere/ldapn:/bin/bash
P
    cut -d: -f1 /var/lib/extrausers/passwd | sed 's/$/:*:19000:0:99999:7:::/' > /var/lib/extrausers/shadow
    : > /var/lib/extrausers/group
    sed -i 's/^lab-admins-x:x:5001:$/lab-admins-x:x:5001:ldapa/; s/^lab-other:x:5002:$/lab-other:x:5002:ldapo/' /etc/group
    sed -i -E 's/^(passwd|group|shadow):.*/& extrausers/' /etc/nsswitch.conf
    useradd -M -d /home/localu -s /bin/bash localu
    install -d -m 0755 -o localu -g localu /home/localu
}
teardown() {
    [ -f /.dockerenv ] && [ -n "${T:-}" ] && [ -d "$T/pam.orig" ] || return 0
    [ ! -s "$T/sshd.pid" ] || kill "$(cat "$T/sshd.pid")" 2>/dev/null || true
    rm -rf /var/lib/pam && cp -a "$T/pam.orig" /var/lib/pam
    for f in common-session nsswitch.conf group passwd shadow gshadow; do
        case "$f" in common-session) d=/etc/pam.d ;; *) d=/etc ;; esac
        cp -a "$T/$f.orig" "$d/$f"
    done
    rm -rf /home/ldapu /home/ldapo /home/ldapa /home/localu /home/ldapl /var/lib/extrausers "$T"
    rm -f /etc/nas-home-perms.conf /usr/local/sbin/nas-home-perms /usr/share/pam-configs/nas-home-perms
}
inst() { bash /repo/ldap/install-home-perms.sh install --admin-group lab-admins-x --yes; }
mode() { stat -c '%a %U %G' "$1"; }
login() { su - "$1" -c true </dev/null; }

@test "install-home-perms:第一次登入建的家目錄是 0750、群組是管理員群組" {
    run inst
    [ "$status" -eq 0 ]
    grep -q 'pam_mkhomedir.so umask=0077' /etc/pam.d/common-session
    grep -q 'nas-home-perms' /etc/pam.d/common-session
    [ ! -e /home/ldapu ]
    login ldapu
    [ "$(mode /home/ldapu)" = "750 ldapu lab-admins-x" ]
}

@test "install-home-perms:pam_exec 的 type=open_session 位於 quiet 和 seteuid 之間" {
    inst
    for f in /etc/pam.d/common-session /usr/share/pam-configs/nas-home-perms; do
        grep -E '^[^#]*pam_exec\.so[[:space:]].*/usr/local/sbin/nas-home-perms([[:space:]]|$)' "$f" |
            grep -Eq 'pam_exec\.so[[:space:]]+quiet[[:space:]]+type=open_session[[:space:]]+seteuid[[:space:]]'
    done
}

@test "install-home-perms:同主要群組的一般使用者進不去，管理員群組列得出內容" {
    inst
    login ldapu
    su ldapu -c 'touch ~/f'
    run su ldapo -c 'ls /home/ldapu' </dev/null
    [ "$status" -ne 0 ]
    run su ldapa -c 'ls /home/ldapu' </dev/null
    [ "$status" -eq 0 ]
    [ "$output" = f ]
    run su ldapa -c 'touch /home/ldapu/by-admin' </dev/null
    [ "$status" -ne 0 ]
    run su ldapo -c 'touch /home/ldapu/by-other' </dev/null
    [ "$status" -ne 0 ]
}

@test "install-home-perms:家目錄裡的檔案權限不動" {
    inst
    login ldapu
    su ldapu -c 'umask 022; touch ~/g'
    [ "$(stat -c %a /home/ldapu/g)" = 644 ]
    bash /repo/ldap/install-home-perms.sh apply
    [ "$(stat -c '%a %G' /home/ldapu/g)" = "644 lab-everyone" ]
}

@test "install-home-perms:改過之後使用者自己 chmod 700,再登入不會被改回" {
    inst
    login ldapu
    su ldapu -c 'chmod 700 ~'
    login ldapu
    [ "$(mode /home/ldapu)" = "700 ldapu lab-admins-x" ]
}

@test "install-home-perms:apply 改現有的 LDAP 家目錄，本機帳號、連結、換過群組的不動" {
    inst
    install -d -m 0750 -o 6001 -g 5000 /home/ldapu
    install -d -m 0700 -o 6002 -g 5002 /home/ldapo
    ln -s /tmp /home/ldapa
    run bash /repo/ldap/install-home-perms.sh apply
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(mode /home/ldapu)" = "750 ldapu lab-admins-x" ]
    [ "$(mode /home/ldapo)" = "700 ldapo lab-other" ]
    [ -L /home/ldapa ]
    [ "$(stat -c '%a %G' /tmp)" = "1777 root" ]
    [ "$(mode /home/localu)" = "755 localu localu" ]
    run bash /repo/ldap/install-home-perms.sh apply
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "install-home-perms:家目錄不在 /home 底下的不動" {
    inst
    mkdir -p /mnt/elsewhere
    install -d -m 0750 -o 6004 -g 5000 /mnt/elsewhere/ldapn
    bash /repo/ldap/install-home-perms.sh apply
    [ "$(stat -c '%a %G' /mnt/elsewhere/ldapn)" = "750 lab-everyone" ]
    rm -rf /mnt/elsewhere
}

@test "install-home-perms:管理員群組查不到時不改，登入照常" {
    bash /repo/ldap/install-home-perms.sh install --admin-group no-such-group --yes
    run login ldapu
    [ "$status" -eq 0 ]
    [ "$(mode /home/ldapu)" = "700 ldapu lab-everyone" ]
}

@test "install-home-perms:群組名稱不合規則就停止，不寫任何設定" {
    run bash /repo/ldap/install-home-perms.sh install --admin-group 'a b' --yes
    [ "$status" -ne 0 ]
    [ ! -e /etc/nas-home-perms.conf ]
    ! grep -q nas-home-perms /etc/pam.d/common-session
}

@test "install-home-perms:remove 拿掉 PAM 設定，改過的家目錄不還原" {
    inst
    login ldapu
    run bash /repo/ldap/install-home-perms.sh remove
    [ "$status" -eq 0 ]
    ! grep -q nas-home-perms /etc/pam.d/common-session || false
    [ ! -e /usr/local/sbin/nas-home-perms ] && [ ! -e /etc/nas-home-perms.conf ] && [ ! -e /usr/share/pam-configs/nas-home-perms ]
    [ "$(mode /home/ldapu)" = "750 ldapu lab-admins-x" ]
}

@test "install-home-perms:install 也會改現有的家目錄" {
    install -d -m 0755 -o 6001 -g 5000 /home/ldapu
    run inst
    [ "$status" -eq 0 ]
    [ "$(mode /home/ldapu)" = "750 ldapu lab-admins-x" ]
}

@test "install-home-perms:家目錄上額外的 ACL 拿掉，其他人進不去" {
    install -d -m 0750 -o 6001 -g 5000 /home/ldapu
    setfacl -m u:ldapo:rx,g:lab-other:rx /home/ldapu
    inst
    run su ldapo -c 'ls /home/ldapu' </dev/null
    [ "$status" -ne 0 ]
    ! getfacl -cp /home/ldapu | grep -qE '^(user|group):[^:]+:' || false
    run su ldapa -c 'ls /home/ldapu' </dev/null
    [ "$status" -eq 0 ]
}

@test "install-home-perms:主要群組就是管理員群組的帳號，自己 chmod 700 後登入不會被改回" {
    sed -i 's/^ldapa:x:6003:5000:/ldapa:x:6003:5001:/' /var/lib/extrausers/passwd
    inst
    login ldapa
    su ldapa -c 'chmod 700 ~'
    login ldapa
    [ "$(stat -c %a /home/ldapa)" = 700 ]
}

@test "install-home-perms:管理員群組查不到時 apply 回報失敗" {
    install -d -m 0750 -o 6001 -g 5000 /home/ldapu
    bash /repo/ldap/install-home-perms.sh install --admin-group no-such-group --yes || true
    run bash /repo/ldap/install-home-perms.sh apply
    [ "$status" -ne 0 ]
    [ "$(mode /home/ldapu)" = "750 ldapu lab-everyone" ]
}

@test "install-home-perms:名稱含點的 LDAP 帳號不會被相近的本機帳號擋掉" {
    printf 'a.b:x:6005:5000::/home/a.b:/bin/bash\n' >> /var/lib/extrausers/passwd
    useradd -M -d /nonexistent axb
    install -d -m 0750 -o 6005 -g 5000 /home/a.b
    inst
    [ "$(stat -c '%a %G' /home/a.b)" = "750 lab-admins-x" ]
    rm -rf /home/a.b
}

@test "install-home-perms:原本有 setgid 的家目錄，改完不留 setgid" {
    install -d -m 2755 -o 6001 -g 5000 /home/ldapu
    inst
    [ "$(mode /home/ldapu)" = "750 ldapu lab-admins-x" ]
}

@test "install-home-perms:群組名稱不能用 - 開頭" {
    run bash /repo/ldap/install-home-perms.sh install --admin-group -x --yes
    [ "$status" -ne 0 ]
    [ ! -e /etc/nas-home-perms.conf ]
}

@test "install-home-perms:0700 加上具名 ACL 的家目錄，改完管理員進得去、其他人進不去" {
    install -d -m 0700 -o 6001 -g 5000 /home/ldapu
    setfacl -m u:ldapo:rx,d:u:ldapo:rwx /home/ldapu
    inst
    run su ldapa -c 'ls /home/ldapu' </dev/null
    [ "$status" -eq 0 ]
    run su ldapo -c 'ls /home/ldapu' </dev/null
    [ "$status" -ne 0 ]
    [ "$(getfacl -cp /home/ldapu | grep -c .)" -eq 3 ]
    [ "$(mode /home/ldapu)" = "750 ldapu lab-admins-x" ]
}

@test "install-home-perms:群組名稱不能是純數字" {
    run bash /repo/ldap/install-home-perms.sh install --admin-group 5001 --yes
    [ "$status" -ne 0 ]
    [ ! -e /etc/nas-home-perms.conf ]
}

@test "install-home-perms:登入名稱是數字時不會被當成 uid 去改別人的家目錄" {
    inst
    install -d -m 0750 -o 6002 -g 5000 /home/ldapo
    PAM_TYPE=open_session PAM_USER=6002 /usr/local/sbin/nas-home-perms
    [ "$(mode /home/ldapo)" = "750 ldapo lab-everyone" ]
}

@test "install-home-perms:改完之後 SSH 公鑰登入照常(StrictModes)" {
    inst
    login ldapu
    ssh-keygen -q -t ed25519 -N '' -f "$T/k"
    install -d -m 700 -o 6001 -g 5000 /home/ldapu/.ssh
    install -m 600 -o 6001 -g 5000 "$T/k.pub" /home/ldapu/.ssh/authorized_keys
    mkdir -p /run/sshd; ssh-keygen -A >/dev/null
    /usr/sbin/sshd -p 2299 -o PasswordAuthentication=no -o PidFile="$T/sshd.pid"
    for _ in $(seq 50); do [ -s "$T/sshd.pid" ] && break; sleep 0.1; done
    run ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i "$T/k" -p 2299 ldapu@127.0.0.1 true
    kill "$(cat "$T/sshd.pid")" 2>/dev/null || true
    [ "$status" -eq 0 ]
}
