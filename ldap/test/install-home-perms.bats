#!/usr/bin/env bats

setup() {
    unset T
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"
    R=/var/lib/nas-home-perms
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
    rm -rf "$R" /home/ldapu /home/ldapo /home/ldapa /home/localu /home/ldapl /var/lib/extrausers "$T"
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
    ! grep -q nas-home-perms /etc/pam.d/common-session || false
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

restore_homes() { run bash /repo/ldap/install-home-perms.sh remove --restore-perms; }

@test "remove 後仍能還原登入新建的家目錄" {
    inst
    login ldapu
    run bash /repo/ldap/install-home-perms.sh remove
    [ "$status" -eq 0 ]
    [[ "$output" == *"remove --restore-perms"* ]]
    [ "$(stat -c '%a %u' "$R")" = "700 0" ]
    [ -s "$R/6001" ]
    [ "$(stat -c %a "$R/6001")" = 600 ]
    [ "$(mode /home/ldapu)" = "750 ldapu lab-admins-x" ]
    restore_homes
    [ "$status" -eq 0 ]
    [ "$(mode /home/ldapu)" = "700 ldapu lab-everyone" ]
    [ ! -e "$R/6001" ]
}

@test "還原第一次的權限、群組、具名與 default ACL,沒有記錄的不動" {
    install -d -m 2755 -o 6001 -g 5000 /home/ldapu
    install -d -m 750 -o 6002 -g 5001 /home/ldapo
    setfacl -m u:ldapo:rx,d:u:ldapo:rwx /home/ldapu
    getfacl -cpn /home/ldapu > "$T/acl"
    inst
    cp "$R/6001" "$T/first"
    chgrp 5000 /home/ldapu
    chmod 700 /home/ldapu
    bash /repo/ldap/install-home-perms.sh apply
    cmp "$T/first" "$R/6001"
    restore_homes
    [ "$status" -eq 0 ]
    [ "$(mode /home/ldapu)" = "2755 ldapu lab-everyone" ]
    getfacl -cpn /home/ldapu | cmp "$T/acl" -
    [ "$(mode /home/ldapo)" = "750 ldapo lab-admins-x" ]
    [ ! -e "$R/6001" ]
}

@test "記錄寫不進去時登入成功,apply 失敗且 ACL 保留" {
    inst
    touch "$R"
    login ldapu
    [ "$(mode /home/ldapu)" = "700 ldapu lab-everyone" ]
    setfacl -m d:u:ldapo:rwx /home/ldapu
    run bash /repo/ldap/install-home-perms.sh apply
    [ "$status" -eq 1 ]
    [ "$(mode /home/ldapu)" = "700 ldapu lab-everyone" ]
    getfacl -cp /home/ldapu | grep -q '^default:user:ldapo:rwx'
}

@test "還原先移除登入程式,逐筆跳過變動的家目錄,保留已消失的記錄" {
    inst
    login ldapu
    login ldapo
    login ldapa
    rm -rf /home/ldapo
    chmod 700 /home/ldapu
    restore_homes
    [ "$status" -eq 1 ]
    [[ "$output" == *"/home/ldapu"* ]]
    [ ! -e /usr/local/sbin/nas-home-perms ]
    ! grep -q nas-home-perms /etc/pam.d/common-session || false
    [ -s "$R/6001" ]
    [ -s "$R/6002" ]
    [ "$(mode /home/ldapa)" = "700 ldapa lab-everyone" ]
    [ "$(mode /home/ldapu)" = "700 ldapu lab-admins-x" ]
    chmod 750 /home/ldapu
    for change in owner group link path file acl; do
        case "$change" in
            owner) chown 6002 /home/ldapu ;;
            group) chgrp 5002 /home/ldapu ;;
            link) mv /home/ldapu "$T/home"; ln -s "$T/home" /home/ldapu ;;
            path) sed -i 's|/home/ldapu|/home/other|' /var/lib/extrausers/passwd ;;
            file) mv /home/ldapu "$T/home"; install -m750 -o6001 -g5001 /dev/null /home/ldapu ;;
            acl) setfacl -m d:u:ldapo:rwx /home/ldapu ;;
        esac
        restore_homes
        [ "$status" -eq 1 ]
        [ -s "$R/6001" ]
        case "$change" in
            owner) chown 6001 /home/ldapu ;;
            group) chgrp 5001 /home/ldapu ;;
            link|file) rm /home/ldapu; mv "$T/home" /home/ldapu ;;
            path) sed -i 's|/home/other|/home/ldapu|' /var/lib/extrausers/passwd ;;
            acl) setfacl -k /home/ldapu ;;
        esac
    done
    restore_homes
    [ "$status" -eq 0 ]
    [ "$(mode /home/ldapu)" = "700 ldapu lab-everyone" ]
}

@test "還原 ACL 失敗時保留記錄,修好可以重跑" {
    install -d -m 0755 -o 6001 -g 5000 /home/ldapu
    setfacl -m d:u:ldapo:rwx /home/ldapu
    inst
    cat > "$T/setfacl" <<'FAIL'
#!/bin/bash
[ ! -e /etc/nas-home-perms.conf ] && [ ! -e /usr/local/sbin/nas-home-perms ] && [ ! -e /usr/share/pam-configs/nas-home-perms ] && touch "$0.called"
exit 1
FAIL
    chmod +x "$T/setfacl"
    PATH="$T:$PATH" restore_homes
    [ -e "$T/setfacl.called" ]
    [ "$status" -eq 1 ]
    [ -s "$R/6001" ]
    [ "$(mode /home/ldapu)" = "700 ldapu lab-everyone" ]
    restore_homes
    [ "$status" -eq 0 ]
    getfacl -cp /home/ldapu | grep -q '^default:user:ldapo:rwx'
    [ ! -e "$R/6001" ]
}

@test "寫入記錄失敗會記 log,登入程式仍回傳成功" {
    inst
    install -d -m 755 -o 6001 -g 5000 /home/ldapu
    touch "$R"
    sed "s|^PATH=|PATH=$T:|" /usr/local/sbin/nas-home-perms > "$T/hook"
    printf '#!/bin/bash\necho "$*" > "%s/log"\n' "$T" > "$T/logger"
    chmod +x "$T/logger"
    run env PAM_TYPE=open_session PAM_USER=ldapu bash "$T/hook"
    [ "$status" -eq 0 ]
    grep -q 'ldapu.*記錄' "$T/log"
    [ "$(mode /home/ldapu)" = "755 ldapu lab-everyone" ]
}

@test "install 換管理員群組且家目錄重建後,還原新目錄的權限" {
    inst
    login ldapu
    grep -qx '700 5000 5001' "$R/6001"
    rm -rf /home/ldapu
    install -d -m 755 -o 6001 -g 5000 /home/ldapu
    bash /repo/ldap/install-home-perms.sh install --admin-group lab-other --yes
    [ "$(mode /home/ldapu)" = "750 ldapu lab-other" ]
    grep -qx '755 5000 5002' "$R/6001"
    restore_homes
    [ "$status" -eq 0 ]
    [ "$(mode /home/ldapu)" = "755 ldapu lab-everyone" ]
}

@test "apply 家目錄路徑改變後,記錄新路徑和權限" {
    inst
    login ldapu
    grep -qx /home/ldapu "$R/6001"
    sed -i 's|/home/ldapu:|/home/ldapl:|' /var/lib/extrausers/passwd
    install -d -m 755 -o 6001 -g 5000 /home/ldapl
    bash /repo/ldap/install-home-perms.sh apply
    [ "$(mode /home/ldapl)" = "750 ldapu lab-admins-x" ]
    grep -qx /home/ldapl "$R/6001"
    restore_homes
    [ "$status" -eq 0 ]
    [ "$(mode /home/ldapl)" = "755 ldapu lab-everyone" ]
    [ "$(mode /home/ldapu)" = "750 ldapu lab-admins-x" ]
}

@test "登入時主要群組改變,還原到新的主要群組" {
    inst
    login ldapu
    grep -qx '700 5000 5001' "$R/6001"
    sed -i 's/:6001:5000:/:6001:5002:/' /var/lib/extrausers/passwd
    chgrp 5002 /home/ldapu
    chmod 755 /home/ldapu
    login ldapu
    [ "$(mode /home/ldapu)" = "750 ldapu lab-admins-x" ]
    grep -qx '755 5002 5001' "$R/6001"
    restore_homes
    [ "$status" -eq 0 ]
    [ "$(mode /home/ldapu)" = "755 ldapu lab-other" ]
}

interrupt_chgrp() {
    install -d -m 0755 -o 6001 -g 5000 /home/ldapu
    setfacl -m d:u:ldapo:rwx /home/ldapu
    inst
    cp "$R/6001" "$T/first"
    ln "$R/6001" "$R/.original"
    cat > "$T/chmod" <<'FAIL'
#!/bin/bash
grep -qx '755 5000 5001 restore' /var/lib/nas-home-perms/6001 || exit 1
exec /usr/bin/chmod "$@"
FAIL
    chmod +x "$T/chmod"
    cat > "$T/chgrp" <<'FAIL'
#!/bin/bash
grep -qx '755 5000 5001 restore' /var/lib/nas-home-perms/6001 || exit 1
[ "$(stat -c '%a %g' /home/ldapu)" = '700 5001' ] || exit 1
/usr/bin/chgrp "$@" || exit 1
kill -9 "$PPID"
FAIL
    chmod +x "$T/chgrp"
    PATH="$T:$PATH" restore_homes
    [ "$status" -ne 0 ]
    cmp "$T/first" "$R/.original"
    [ "$(mode /home/ldapu)" = "700 ldapu lab-everyone" ]
    [ "$(stat -c %a "$R/6001")" = 600 ]
}

@test "chgrp 後中斷,重跑只接受原群組或管理員群組" {
    interrupt_chgrp
    chgrp 5002 /home/ldapu
    restore_homes
    [ "$status" -eq 1 ]
    [ "$(mode /home/ldapu)" = "700 ldapu lab-other" ]
    chgrp 5000 /home/ldapu
    restore_homes
    [ "$status" -eq 0 ]
    [ "$(mode /home/ldapu)" = "755 ldapu lab-everyone" ]
    getfacl -cp /home/ldapu | grep -q '^default:user:ldapo:rwx'
    [ ! -e "$R/6001" ]
}

@test "還原完成但記錄未刪,重跑能處理已還原的 ACL" {
    install -d -m 0755 -o 6001 -g 5000 /home/ldapu
    setfacl -m u:ldapo:rx,d:u:ldapo:rwx /home/ldapu
    getfacl -cpn /home/ldapu > "$T/acl"
    inst
    cat > "$T/rm" <<'FAIL'
#!/bin/bash
[ "$1" != /var/lib/nas-home-perms/6001 ] || exit 1
exec /usr/bin/rm "$@"
FAIL
    chmod +x "$T/rm"
    PATH="$T:$PATH" restore_homes
    [ "$status" -eq 1 ]
    grep -qx '755 5000 5001 restore' "$R/6001"
    getfacl -cpn /home/ldapu | cmp "$T/acl" -
    restore_homes
    [ "$status" -eq 0 ]
    getfacl -cpn /home/ldapu | cmp "$T/acl" -
    [ ! -e "$R/6001" ]
}

@test "還原中斷後重新 install 保留原權限與 ACL,移除還原中標記" {
    interrupt_chgrp
    inst
    cmp "$T/first" "$R/6001"
    [ "$(mode /home/ldapu)" = "750 ldapu lab-admins-x" ]
    sed -i '2s/$/ restore/' "$R/6001"
    chmod 700 /home/ldapu
    inst
    cmp "$T/first" "$R/6001"
    [ "$(mode /home/ldapu)" = "750 ldapu lab-admins-x" ]
    restore_homes
    [ "$status" -eq 0 ]
    [ "$(mode /home/ldapu)" = "755 ldapu lab-everyone" ]
}

@test "install、apply 和登入程式遇到空記錄或不完整記錄會警告並改記現況" {
    install -d -m700 "$R"
    install -d -m755 -o6001 -g5000 /home/ldapu
    : > "$R/6001"
    run inst
    [ "$status" -eq 0 ]
    [[ "$output" == *警告*"$R/6001"* ]]
    grep -qx '755 5000 5001' "$R/6001"
    chgrp 5000 /home/ldapu
    printf '/home/ldapu\n755 5000 5001' > "$R/6001"
    run bash /repo/ldap/install-home-perms.sh apply
    [ "$status" -eq 0 ]
    [[ "$output" == *警告*"$R/6001"* ]]
    grep -qx '750 5000 5001' "$R/6001"
    chgrp 5000 /home/ldapu
    chmod 700 /home/ldapu
    : > "$R/6001"
    sed "s|^PATH=|PATH=$T:|" /usr/local/sbin/nas-home-perms > "$T/hook"
    printf '#!/bin/bash\necho "$*" >> "%s/log"\n' "$T" > "$T/logger"
    chmod +x "$T/logger"
    PAM_TYPE=open_session PAM_USER=ldapu bash "$T/hook"
    grep -q "警告.*$R/6001" "$T/log"
    grep -qx '700 5000 5001' "$R/6001"
    [ "$(mode /home/ldapu)" = "750 ldapu lab-admins-x" ]
}

@test "還原遇到空記錄先停止並列出路徑,沒有記錄時 remove 不說保留記錄" {
    inst
    login ldapu
    : > "$R/6002"
    restore_homes
    [ "$status" -ne 0 ]
    [[ "$output" == *讀不懂*"$R/6002"* ]]
    [ -f "$R/6002" ]
    printf '/home/ldapo\n755 5000 5001\nuser::rwx\n' > "$R/6002"
    restore_homes
    [ "$status" -ne 0 ]
    [[ "$output" == *讀不懂*"$R/6002"* ]]
    [ "$(mode /home/ldapu)" = "750 ldapu lab-admins-x" ]
    rm "$R/6002"
    restore_homes
    [ "$status" -eq 0 ]
    run bash /repo/ldap/install-home-perms.sh remove
    [ "$status" -eq 0 ]
    [[ "$output" != *保留記錄* ]]
    run bash /repo/ldap/install-home-perms.sh --help
    [[ "$output" == *"先執行 remove --restore-perms 再移除 LDAP"* ]]
}

@test "save_home 暫存檔 sync 失敗不改家目錄" {
    inst
    install -d -m755 -o6001 -g5000 /home/ldapu
    sed "s|^PATH=|PATH=$T:|" /usr/local/sbin/nas-home-perms > "$T/hook"
    printf '#!/bin/bash\n[ -s "$1" ] && echo "$1" > "%s/log"\nexit 1\n' "$T" > "$T/sync"
    chmod +x "$T/sync"
    run bash "$T/hook" --all
    [ "$status" -eq 1 ]
    [[ "$(cat "$T/log")" == "$R"/.tmp.* ]]
    [ ! -e "$R/6001" ]
    [ "$(mode /home/ldapu)" = "755 ldapu lab-everyone" ]
}

@test "還原時家目錄不存在就保留記錄,回來後可以還原" {
    install -d -m 0755 -o 6001 -g 5000 /home/ldapu
    inst
    mv /home/ldapu "$T/away"
    restore_homes
    [ "$status" -eq 0 ]
    [[ "$output" == */home/ldapu*不存在*保留記錄* ]]
    grep -qx '755 5000 5001' "$R/6001"
    mv "$T/away" /home/ldapu
    restore_homes
    [ "$status" -eq 0 ]
    [ "$(mode /home/ldapu)" = "755 ldapu lab-everyone" ]
    [ ! -e "$R/6001" ]
}

@test "還原時家目錄已改放 NFS 就跳過" {
    install -d -m 0755 -o 6001 -g 5000 /home/ldapu
    inst
    printf '#!/bin/bash\n[ "$1" != -f ] || { echo nfs; exit; }\nexec /usr/bin/stat "$@"\n' > "$T/stat"
    chmod +x "$T/stat"
    PATH="$T:$PATH" restore_homes
    [ "$status" -eq 1 ]
    [ -s "$R/6001" ]
    [ "$(mode /home/ldapu)" = "750 ldapu lab-admins-x" ]
}

@test "還原 ACL 後才放寬權限,中斷時原主要群組不會多出權限" {
    install -d -m 0700 -o 6001 -g 5000 /home/ldapu
    setfacl -m g::---,u:ldapo:rwx,m::rwx /home/ldapu
    getfacl -cpn /home/ldapu > "$T/acl"
    inst
    cat > "$T/setfacl" <<'FAIL'
#!/bin/bash
[ "$(stat -c %a /home/ldapu)" = 700 ] || touch "${0%/*}/open"
exec /usr/bin/setfacl "$@"
FAIL
    chmod +x "$T/setfacl"
    PATH="$T:$PATH" restore_homes
    [ "$status" -eq 0 ]
    [ ! -e "$T/open" ]
    getfacl -cpn /home/ldapu | cmp "$T/acl" -
}
