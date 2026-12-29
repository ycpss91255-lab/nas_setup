#!/usr/bin/env bats

load helper

not() { ! "$@"; }

D=/etc/ssh/sshd_config.d
TODAY="$(date +%Y%m%d)"

setup() {
    common_setup
    stub systemctl
    for f in passwd group shadow gshadow subuid subgid; do touch "/etc/$f"; cp -a "/etc/$f" "$T/$f.orig"; done
    groupadd -g 5001 old-admin
    useradd -m -u 5001 -g 5001 -G sudo -s /bin/bash old-admin
    echo 'old-admin:Old-Pass-1' | chpasswd
    install -d -m0700 -o old-admin -g old-admin /home/old-admin/.ssh
    ssh-keygen -q -t ed25519 -N '' -C old-key -f "$T/key"
    install -m0600 -o old-admin -g old-admin "$T/key.pub" /home/old-admin/.ssh/authorized_keys
    printf 'Match User old-admin\n    AuthenticationMethods publickey\n    PasswordAuthentication no\n    KbdInteractiveAuthentication no\nMatch User old-admin Address *,!192.0.2.0/24\n    DenyUsers old-admin\n' > "$D/50-old-admin.conf"
    printf 'old-admin:100000:65536\nold-adminx:200000:65536\n' >> /etc/subuid
    printf 'old-admin:100000:65536\nold-adminx:200000:65536\n' >> /etc/subgid
    printf 'old-admin ALL=(ALL) NOPASSWD: /usr/bin/true\nold-adminx ALL=(ALL) NOPASSWD: /usr/bin/true\n' > /etc/sudoers.d/90-test
    chmod 0440 /etc/sudoers.d/90-test
    getent shadow old-admin | cut -d: -f2 > "$T/hash"
    [ -d /var/spool/cron/crontabs ] || touch "$T/no-crontabs"
    cp -a /etc/ssh/sshd_config "$T/sshd_config.orig"
    SETUP_DONE=1
    setup_done
}
teardown() {
    [ "${SETUP_DONE:-}" = 1 ] && [ -n "${T:-}" ] && [ -d "$T" ] || return 0
    pkill -KILL -u 5001 2>/dev/null || true
    userdel -r admin-user 2>/dev/null || true
    userdel -r old-admin 2>/dev/null || true
    groupdel admin-user 2>/dev/null || true
    groupdel old-admin 2>/dev/null || true
    rm -rf /home/old-admin /home/admin-user
    rm -f /var/spool/cron/crontabs/old-admin /var/spool/cron/crontabs/admin-user
    [ ! -e "$T/no-crontabs" ] || rm -rf /var/spool/cron/crontabs
    rm -f "$D"/50-old-admin.conf* "$D"/50-admin-user.conf* "$D/10-test.conf" /etc/sudoers.d/90-test* /etc/*.bak-"$TODAY"
    if [ -f "$T/sshd_config.orig" ]; then cat "$T/sshd_config.orig" > /etc/ssh/sshd_config; fi
    for f in passwd group shadow gshadow subuid subgid; do [ -f "$T/$f.orig" ] && cat "$T/$f.orig" > "/etc/$f"; done
    common_teardown
}
s() { bash /repo/onboard/admin-rename.sh "$@"; }
ren() { s here --from old-admin --to admin-user --subnet 192.0.2.0/24 "$@"; }
eff() { /usr/sbin/sshd -T -C "user=$1,host=h,addr=$2" | grep -i "^$3 "; }

@test "admin-rename:改名後 UID/GID、群組、家目錄、key 與密碼 hash 都保留" {
    run ren
    echo "$output"
    [ "$status" -eq 0 ]
    not id old-admin 2>/dev/null
    [ "$(id -u admin-user)" = 5001 ]
    [ "$(id -g admin-user)" = 5001 ]
    [ "$(getent group 5001 | cut -d: -f1)" = admin-user ]
    id -nG admin-user | grep -qw sudo
    [ "$(getent passwd admin-user | cut -d: -f6)" = /home/admin-user ]
    [ ! -e /home/old-admin ]
    [ "$(stat -c '%a %U' /home/admin-user/.ssh/authorized_keys)" = "600 admin-user" ]
    grep -qF "$(cut -d' ' -f2 "$T/key.pub")" /home/admin-user/.ssh/authorized_keys
    [ "$(getent shadow admin-user | cut -d: -f2)" = "$(cat "$T/hash")" ]
}

@test "admin-rename:sshd drop-in 換成新名稱，只接受 key 與網段內，並重新載入" {
    run ren
    [ "$status" -eq 0 ]
    [ ! -e "$D/50-old-admin.conf" ]
    [ -f "$D/50-admin-user.conf" ]
    not grep -q old-admin "$D/50-admin-user.conf"
    eff admin-user 192.0.2.5 authenticationmethods | grep -qx 'authenticationmethods publickey'
    eff admin-user 192.0.2.5 passwordauthentication | grep -qx 'passwordauthentication no'
    not eff admin-user 192.0.2.5 denyusers
    eff admin-user 198.51.100.5 denyusers | grep -qw admin-user
    calls | grep -q reload
}

@test "admin-rename:sudoers、subuid、subgid 的舊名稱換成新名稱，名稱相近的不動" {
    run ren
    [ "$status" -eq 0 ]
    grep -qx 'admin-user:100000:65536' /etc/subuid
    grep -qx 'admin-user:100000:65536' /etc/subgid
    not grep -q '^old-admin:' /etc/subuid /etc/subgid
    grep -qx 'old-adminx:200000:65536' /etc/subuid
    grep -q '^admin-user ALL=' /etc/sudoers.d/90-test
    not grep -q '^old-admin ALL=' /etc/sudoers.d/90-test
    grep -q '^old-adminx ALL=' /etc/sudoers.d/90-test
    visudo -c >/dev/null
}

@test "admin-rename:crontab 跟著改名" {
    install -d -m1730 /var/spool/cron/crontabs
    printf '* * * * * true\n' > /var/spool/cron/crontabs/old-admin
    run ren
    [ "$status" -eq 0 ]
    [ -f /var/spool/cron/crontabs/admin-user ]
    [ ! -e /var/spool/cron/crontabs/old-admin ]
}

@test "admin-rename:舊帳號有執行中的程序時先停止再改名" {
    setsid runuser -u old-admin -- sleep 300 </dev/null >/dev/null 2>&1 &
    sleep 0.5
    pgrep -u 5001 >/dev/null
    run ren
    echo "$output"
    [ "$status" -eq 0 ]
    not pgrep -u 5001 >/dev/null
    [ "$(id -nu 5001)" = admin-user ]
}

@test "admin-rename:用要改名的帳號本人 sudo 執行時拒絕，不改任何東西" {
    SUDO_USER=old-admin run ren
    [ "$status" -ne 0 ]
    id old-admin
    [ -e "$D/50-old-admin.conf" ]
}

@test "admin-rename:新名稱已經是另一個帳號時拒絕" {
    useradd -u 5009 admin-user
    run ren
    [ "$status" -ne 0 ]
    id old-admin
    [ "$(id -u admin-user)" = 5009 ]
}

@test "admin-rename:改前留備份" {
    run ren
    [ "$status" -eq 0 ]
    grep -q '^old-admin:' "/etc/passwd.bak-$TODAY"
    grep -q '^old-admin:' "/etc/subuid.bak-$TODAY"
    [ -f "$D/50-old-admin.conf.bak-$TODAY" ]
    grep -q '^old-admin ALL=' "/etc/sudoers.d/90-test.bak-$TODAY"
}

@test "admin-rename:可以重複執行" {
    ren
    run ren
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(id -u admin-user)" = 5001 ]
    [ -f "$D/50-admin-user.conf" ]
}

@test "admin-rename:中斷後重跑會補做還沒清掉的舊名稱" {
    usermod -l admin-user old-admin
    run ren
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(getent group 5001 | cut -d: -f1)" = admin-user ]
    [ "$(getent passwd admin-user | cut -d: -f6)" = /home/admin-user ]
    [ ! -e "$D/50-old-admin.conf" ]
    grep -qx 'admin-user:100000:65536' /etc/subuid
    grep -q '^admin-user ALL=' /etc/sudoers.d/90-test
}

@test "admin-rename:--dry-run 不改任何東西" {
    run ren --dry-run
    [ "$status" -eq 0 ]
    id old-admin
    not id admin-user 2>/dev/null
    [ -e "$D/50-old-admin.conf" ]
    [ ! -e "$D/50-admin-user.conf" ]
    grep -q '^old-admin:' /etc/subuid
}

@test "admin-rename:sshd -t 失敗時還原 drop-in,不改帳號" {
    printf 'BogusOption yes\n' > "$D/10-test.conf"
    run ren
    [ "$status" -ne 0 ]
    id old-admin
    [ -e "$D/50-old-admin.conf" ]
    [ ! -e "$D/50-admin-user.conf" ]
    [ -z "$(calls | grep reload)" ]
}

@test "admin-rename:check 改名前失敗、改名後成功" {
    run s check --from old-admin --to admin-user --subnet 192.0.2.0/24
    [ "$status" -ne 0 ]
    ren
    run s check --from old-admin --to admin-user --subnet 192.0.2.0/24
    echo "$output"
    [ "$status" -eq 0 ]
    printf 'old-admin ALL=(ALL) NOPASSWD: /usr/bin/true\n' > /etc/sudoers.d/90-test
    run s check --from old-admin --to admin-user --subnet 192.0.2.0/24
    [ "$status" -ne 0 ]
}

@test "admin-rename:參數不合規則時拒絕" {
    run s here --from old-admin --to 'bad name' --subnet 192.0.2.0/24
    [ "$status" -ne 0 ]
    run s here --from old-admin --to old-admin --subnet 192.0.2.0/24
    [ "$status" -ne 0 ]
    run s here --from old-admin --to admin-user --subnet 192.0.2.5/24
    [ "$status" -ne 0 ]
    id old-admin
}

@test "admin-rename:sudoers 只換使用者欄位、Runas、Defaults:使用者、User_Alias,指令路徑不動" {
    printf '%s\n' 'Defaults:old-admin !lecture' 'User_Alias ADM = old-admin, bob' 'alice ALL=(old-admin) /opt/old-admin/bin/run' 'old-admin ALL=(ALL) /opt/old-admin/bin/run' > /etc/sudoers.d/90-test
    chmod 0440 /etc/sudoers.d/90-test
    run ren
    echo "$output"; cat /etc/sudoers.d/90-test
    [ "$status" -eq 0 ]
    grep -qx 'Defaults:admin-user !lecture' /etc/sudoers.d/90-test
    grep -qx 'User_Alias ADM = admin-user, bob' /etc/sudoers.d/90-test
    grep -qx 'alice ALL=(admin-user) /opt/old-admin/bin/run' /etc/sudoers.d/90-test
    grep -qx 'admin-user ALL=(ALL) /opt/old-admin/bin/run' /etc/sudoers.d/90-test
}

@test "admin-rename:%群組 只在主要群組被改名時才換" {
    printf '%s\n' '%old-admin ALL=(ALL) ALL' > /etc/sudoers.d/90-test
    run ren
    [ "$status" -eq 0 ]
    grep -qx '%admin-user ALL=(ALL) ALL' /etc/sudoers.d/90-test
}

@test "admin-rename:同名的群組不是主要群組時,%群組 不換" {
    usermod -g users old-admin
    useradd -u 5011 bob-x
    gpasswd -a bob-x old-admin >/dev/null
    printf '%s\n' '%old-admin ALL=(ALL) ALL' 'old-admin ALL=(ALL) ALL' > /etc/sudoers.d/90-test
    run ren
    echo "$output"
    userdel bob-x
    [ "$status" -eq 0 ]
    getent group old-admin
    grep -qx '%old-admin ALL=(ALL) ALL' /etc/sudoers.d/90-test
    grep -qx 'admin-user ALL=(ALL) ALL' /etc/sudoers.d/90-test
}

@test "admin-rename:usermod 失敗時舊帳號的 drop-in 還在" {
    stub usermod 'exit 1'
    run ren
    [ "$status" -ne 0 ]
    id old-admin
    [ -e "$D/50-old-admin.conf" ]
    eff old-admin 192.0.2.5 authenticationmethods | grep -qx 'authenticationmethods publickey'
    eff old-admin 198.51.100.5 denyusers | grep -qw old-admin
}

@test "admin-rename:sudoers 新內容檢查失敗時不改帳號,sudoers 不變" {
    cp -a /etc/sudoers.d/90-test "$T/sudoers.before"
    printf '#!/bin/bash\nn=$(cat %s/vn 2>/dev/null || echo 0); echo $((n+1)) > %s/vn\n[ "$n" -ge 1 ] && exit 1\nexec /usr/sbin/visudo "$@"\n' "$T" "$T" > "$T/bin/visudo"; chmod +x "$T/bin/visudo"
    run ren
    echo "$output"
    [ "$status" -ne 0 ]
    id old-admin
    not id admin-user 2>/dev/null
    cmp /etc/sudoers.d/90-test "$T/sudoers.before"
}

@test "admin-rename:setup 跳過時 teardown 不動真實檔案(#259)" {
    install -d -m1730 /var/spool/cron/crontabs
    printf 'sentinel\n' > /var/spool/cron/crontabs/sentinel
    sums="$(sha256sum /etc/passwd /etc/shadow /etc/group /etc/subuid /etc/subgid /etc/sudoers.d/90-test "$D/50-old-admin.conf")"
    ( unset T SETUP_DONE; teardown ) || true
    [ "$(sha256sum /etc/passwd /etc/shadow /etc/group /etc/subuid /etc/subgid /etc/sudoers.d/90-test "$D/50-old-admin.conf")" = "$sums" ]
    id old-admin
    [ -d /home/old-admin ]
    [ -e /var/spool/cron/crontabs/sentinel ]
}

@test "admin-rename:寫入新 drop-in 後立刻 reload,之後失敗時執行中的 sshd 已經限制新名稱" {
    stub groupmod 'exit 1'
    run ren
    echo "$output"
    [ "$status" -ne 0 ]
    calls | grep -q 'systemctl reload'
}

@test "admin-rename:reload 失敗後重跑會再 reload" {
    stub systemctl 'exit 1'
    run ren
    [ "$status" -ne 0 ]
    stub systemctl
    : > "$T/log/calls"
    run ren
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep -q 'systemctl reload'
}

@test "admin-rename:新名稱的群組已經存在時，改名前就停止" {
    groupadd -g 5020 admin-user
    run ren
    echo "$output"
    [ "$status" -ne 0 ]
    id old-admin
    [ -e "$D/50-old-admin.conf" ]
}

@test "admin-rename:新名稱已經有 crontab 時，改名前就停止" {
    install -d -m1730 /var/spool/cron/crontabs
    printf '* * * * * true\n' > /var/spool/cron/crontabs/old-admin
    printf '* * * * * false\n' > /var/spool/cron/crontabs/admin-user
    run ren
    echo "$output"
    [ "$status" -ne 0 ]
    id old-admin
}

@test "admin-rename:root 與系統帳號拒絕" {
    run s here --from root --to admin-user --subnet 192.0.2.0/24 --dry-run
    echo "$output"
    [ "$status" -ne 0 ]
    run s here --from daemon --to admin-user --subnet 192.0.2.0/24 --dry-run
    [ "$status" -ne 0 ]
    id root
}

@test "admin-rename:AllowUsers 只有舊名稱時，改名前就停止" {
    printf 'AllowUsers someone old-admin\n' > "$D/10-test.conf"
    run ren
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *AllowUsers* ]]
    id old-admin
    [ -e "$D/50-old-admin.conf" ]
}

@test "admin-rename:check 發現新名稱被 AllowUsers 擋掉" {
    ren
    printf 'AllowUsers someone\n' > "$D/10-test.conf"
    run s check --from old-admin --to admin-user --subnet 192.0.2.0/24
    echo "$output"
    [ "$status" -ne 0 ]
}

@test "admin-rename:sshd_config 沒有 Include 時，改名前就停止" {
    sed -i '/^Include/d' /etc/ssh/sshd_config
    run ren
    [ "$status" -ne 0 ]
    [[ "$output" == *Include* ]]
    id old-admin
}

@test "admin-rename:sudoers 逗號後有空白、User_Alias 用冒號串接、指令參數的括號" {
    printf '%s\n' 'alice, old-admin ALL=(ALL) ALL' 'Defaults:alice, old-admin !lecture' 'User_Alias A1 = bob : A2 = old-admin' 'bob ALL=(ALL) /bin/echo (old-admin)' > /etc/sudoers.d/90-test
    chmod 0440 /etc/sudoers.d/90-test
    run ren
    echo "$output"; cat /etc/sudoers.d/90-test
    [ "$status" -eq 0 ]
    grep -qx 'alice, admin-user ALL=(ALL) ALL' /etc/sudoers.d/90-test
    grep -qx 'Defaults:alice, admin-user !lecture' /etc/sudoers.d/90-test
    grep -qx 'User_Alias A1 = bob : A2 = admin-user' /etc/sudoers.d/90-test
    grep -qxF 'bob ALL=(ALL) /bin/echo (old-admin)' /etc/sudoers.d/90-test
}
