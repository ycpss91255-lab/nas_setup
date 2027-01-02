#!/usr/bin/env bats

load helper

setup() {
    common_setup
    cp -a /etc/sudoers "$T/sudoers.orig"
    printf 'root ALL=(ALL:ALL) ALL\n%%sudo ALL=(ALL:ALL) ALL\n@includedir /etc/sudoers.d\n' > /etc/sudoers
    rm -f /etc/sudoers.d/90-test /etc/ssh/sshd_config.d/50-opsadmin.conf /etc/ssh/sshd_config.d/05-test.conf
    useradd -m -s /bin/bash opsadmin
    setup_done
}
teardown() {
    setup_ok || return 0
    rm -f /run/docker.sock /run/verify-acl.*
    restore "$T/sudoers.orig" /etc/sudoers
    rm -f /etc/sudoers.d/90-test /etc/ssh/sshd_config.d/50-opsadmin.conf /etc/ssh/sshd_config.d/05-test.conf
    if [ -e "$T/rsyslog.orig" ]; then restore "$T/rsyslog.orig" /etc/rsyslog.d/90-nas-syslog.conf; elif [ -e "$T/rsyslog.made" ]; then rm -f /etc/rsyslog.d/90-nas-syslog.conf; fi
    userdel -r opsadmin 2>/dev/null || true
    userdel -r olduser 2>/dev/null || true
    userdel -r keptuser 2>/dev/null || true
    common_teardown
}
a() { bash /repo/onboard/verify.sh audit --admin opsadmin --subnet 192.0.2.0/24 "$@"; }

@test "verify audit:乾淨的設定通過" {
    run a
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "verify audit:NOPASSWD 列為問題" {
    printf 'opsadmin ALL=(ALL) NOPASSWD: ALL\n' > /etc/sudoers.d/90-test
    run a
    [ "$status" -ne 0 ]
    [[ "$output" == *"NOPASSWD"* ]]
}

@test "verify audit:sudoers 指向不存在的帳號列為問題" {
    printf 'ghostuser ALL=(ALL) ALL\n' > /etc/sudoers.d/90-test
    run a
    [ "$status" -ne 0 ]
    [[ "$output" == *"ghostuser"* ]]
}

@test "verify audit:sudoers 指向不是管理用的帳號或群組列為問題" {
    useradd -m olduser
    printf 'olduser ALL=(ALL) ALL\n%%users ALL=(ALL) ALL\n' > /etc/sudoers.d/90-test
    run a
    [ "$status" -ne 0 ]
    [[ "$output" == *"olduser"* ]]
    [[ "$output" == *"%users"* ]]
}

@test "verify audit:設定的 sudo 群組不算問題" {
    groupadd -f lab-sudo
    printf '%%lab-sudo ALL=(ALL:ALL) ALL\n' > /etc/sudoers.d/90-test
    run a --sudo-groups lab-sudo
    groupdel lab-sudo
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "verify audit:本機帳號有密碼且 SSH 接受密碼時列為問題" {
    useradd -m -s /bin/bash olduser
    echo 'olduser:Pw-123456' | chpasswd
    run a
    [ "$status" -ne 0 ]
    [[ "$output" == *"olduser"* ]]
}

@test "verify audit:--password-login-ok 列出的本機帳號可以用密碼登入，不算問題但會列出" {
    useradd -m -s /bin/bash keptuser
    echo 'keptuser:Pw-123456' | chpasswd
    run a --password-login-ok keptuser
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"keptuser"* ]]
}

@test "verify audit:只有 owner 同意的帳號能用密碼登入時，不顯示「沒有可以用密碼 SSH 登入的本機帳號」" {
    useradd -m -s /bin/bash keptuser
    echo 'keptuser:Pw-123456' | chpasswd
    run a --password-login-ok keptuser
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" != *"沒有可以用密碼 SSH 登入的本機帳號"* ]]
}

@test "verify audit:--password-login-ok 只放行列出的帳號" {
    useradd -m -s /bin/bash keptuser
    useradd -m -s /bin/bash olduser
    echo 'keptuser:Pw-123456' | chpasswd
    echo 'olduser:Pw-123456' | chpasswd
    run a --password-login-ok keptuser
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"olduser"* ]]
}

@test "verify audit:只能用 key 的本機帳號不算問題" {
    echo 'opsadmin:Pw-123456' | chpasswd
    printf 'Match User opsadmin\n    AuthenticationMethods publickey\n    PasswordAuthentication no\n    KbdInteractiveAuthentication no\n' > /etc/ssh/sshd_config.d/50-opsadmin.conf
    run a
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "verify:可登入群組和類別不同時列為問題" {
    mkdir -p /etc/sssd
    printf '[domain/x]\nsimple_allow_groups = grp-a, grp-b\n' > /etc/sssd/sssd.conf
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --allow-groups grp-a \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,folders,docker,dockergc,rootless,syslog,hostaudit,monitor,audit
    rm -rf /etc/sssd
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"grp-a"* ]]
}

@test "verify:可登入群組和類別相同時通過" {
    mkdir -p /etc/sssd
    printf '[domain/x]\nsimple_allow_groups = grp-b,grp-a\n' > /etc/sssd/sssd.conf
    stub systemctl
    stub getent 'exit 0'
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --allow-groups grp-a,grp-b \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,folders,docker,dockergc,rootless,syslog,hostaudit,monitor,audit
    rm -rf /etc/sssd
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "verify:多個網域時以設定檔裡的第一個網域比對可登入群組" {
    mkdir -p /etc/sssd
    stub systemctl
    stub getent 'exit 0'
    for order in 'z y x w' 'w x y z' 'b a' 'a b' 'lab office' 'office lab'; do
        : > /etc/sssd/sssd.conf
        for d in $order; do printf '[domain/%s]\nsimple_allow_groups = grp-%s\n' "$d" "$d" >> /etc/sssd/sssd.conf; done
        run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --allow-groups "grp-${order%% *}" \
            --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,folders,docker,dockergc,rootless,syslog,hostaudit,monitor,audit
        echo "$order: $output"
        [ "$status" -eq 0 ]
    done
    rm -rf /etc/sssd
}

@test "verify:conf.d 覆蓋後可登入群組和類別不同時列為問題" {
    mkdir -p /etc/sssd/conf.d
    printf '[domain/x]\nsimple_allow_groups = grp-a,grp-b\n' > /etc/sssd/sssd.conf
    printf '[domain/x]\nsimple_allow_groups = grp-c\n' > /etc/sssd/conf.d/10-test.conf
    chmod 600 /etc/sssd/conf.d/10-test.conf
    stub systemctl
    stub getent 'exit 0'
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --allow-groups grp-a,grp-b \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,folders,docker,dockergc,rootless,syslog,hostaudit,monitor,audit
    rm -rf /etc/sssd
    echo "$output"
    [ "$status" -ne 0 ]
    grep -q 'NG.*可登入群組' <<< "$output"
}

@test "verify:conf.d 覆蓋後可登入群組和類別相同時通過" {
    mkdir -p /etc/sssd/conf.d
    printf '[domain/x]\nsimple_allow_groups = grp-c\n' > /etc/sssd/sssd.conf
    printf '[domain/x]\nsimple_allow_groups = grp-a,grp-b\n' > /etc/sssd/conf.d/10-test.conf
    chmod 600 /etc/sssd/conf.d/10-test.conf
    stub systemctl
    stub getent 'exit 0'
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --allow-groups grp-a,grp-b \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,folders,docker,dockergc,rootless,syslog,hostaudit,monitor,audit
    rm -rf /etc/sssd
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "verify:不該有共用資料夾卻還有時列為問題" {
    printf 'personal homes nas-home\nshared share nas-share\n' > /etc/nas-folders.conf
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --no-shared \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,ldap,docker,dockergc,rootless,syslog,hostaudit,monitor,audit
    rm -f /etc/nas-folders.conf
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"共用資料夾"* ]]
}

@test "verify audit:網段外的連線接受密碼時也列為問題" {
    useradd -m -s /bin/bash olduser
    echo 'olduser:Pw-123456' | chpasswd
    printf 'PasswordAuthentication no\nMatch Address 198.51.100.0/24\n    PasswordAuthentication yes\n' > /etc/ssh/sshd_config.d/05-test.conf
    run a
    rm -f /etc/ssh/sshd_config.d/05-test.conf
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"olduser"* ]]
}

@test "verify audit:Defaults !authenticate 列為問題" {
    printf 'Defaults !authenticate\n' > /etc/sudoers.d/90-test
    run a
    [ "$status" -ne 0 ]
    [[ "$output" == *"authenticate"* ]]
}

@test "verify audit:User_Alias 展開後檢查" {
    printf 'User_Alias OPS = opsadmin, ghostuser\nOPS ALL=(ALL) ALL\n' > /etc/sudoers.d/90-test
    run a
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"ghostuser"* ]]
}

@test "verify audit:跟著 #include 與 @includedir 讀" {
    mkdir -p "$T/inc"
    printf 'ghostuser ALL=(ALL) ALL\n' > "$T/inc/extra"
    printf '#includedir %s/inc\n' "$T" >> /etc/sudoers
    run a
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"ghostuser"* ]]
}

@test "verify:個人與共用資料夾都不掛時,沒有 NAS 資料夾算通過" {
    stub findmnt 'exit 1'
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --no-folders \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,ldap,docker,dockergc,rootless,syslog,hostaudit,monitor,audit
    echo "$output"
    [ "$status" -eq 0 ]
}

folders_here() {
    stub findmnt 'while [ $# -gt 0 ] && [ "$1" != -M ]; do shift; done; grep "^$2 " "$T/live" | cut -d" " -f2- | grep .'
    stub getent 'case "$2" in nas|nas-old) echo "192.0.2.10 STREAM $2" ;; other) echo "192.0.2.99 STREAM $2" ;; multi) printf "192.0.2.10 STREAM multi\n192.0.2.99 STREAM multi\n" ;; *) exit 2 ;; esac'
    cp -a /etc/fstab "$T/fstab.orig"
    printf '# BEGIN nas-folders\n' > /etc/fstab
    for f in "$@"; do printf '%s:/%s /mnt/nas/%s nfs4 nofail 0 0\n' "${FROM:-nas}" "${f%=*}" "${f#*=}" >> /etc/fstab; done
    printf '# END nas-folders\n' >> /etc/fstab
    [ -e "$T/live" ] || sed -n 's|^\([^ ]*\) \(/mnt/nas/[^ ]*\) .*|\2 \1 rw,addr=192.0.2.10|p' /etc/fstab > "$T/live"
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --nas nas --folders homes,lab-share,public-share \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,ldap,docker,dockergc,rootless,syslog,hostaudit,monitor,audit
    cat "$T/fstab.orig" > /etc/fstab
    echo "$output"
}

@test "verify:應該掛的 NAS 資料夾都有時通過" {
    folders_here homes lab-share public-share
    [ "$status" -eq 0 ]
}

@test "verify:應該掛的 NAS 資料夾缺少時逐一列為問題" {
    folders_here homes lab-share-old
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG   /etc/fstab 沒有 NAS 資料夾 lab-share"* ]]
    [[ "$output" == *"NG   /etc/fstab 沒有 NAS 資料夾 public-share"* ]]
    [[ "$output" != *"沒有 NAS 資料夾 homes"* ]]
}

@test "verify:--folders 是空的時照常檢查" {
    stub findmnt 'exit 1'
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --no-folders --folders '' \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,ldap,docker,dockergc,rootless,syslog,hostaudit,monitor,audit
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "verify:掛載點名稱對、來源是別的 NAS 資料夾時列為缺少" {
    folders_here homes old-share=lab-share public-share
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG   /etc/fstab 沒有 NAS 資料夾 lab-share"* ]]
}

@test "verify:fstab 的來源是另一台 NAS 時列為問題" {
    FROM=other folders_here homes lab-share public-share
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG   /etc/fstab 的 /mnt/nas/homes 來源是 other,不是設定的 NAS nas"* ]]
}

@test "verify:fstab 用同一台 NAS 的另一個名稱時通過" {
    FROM=nas-old folders_here homes lab-share public-share
    [ "$status" -eq 0 ]
}

@test "verify:實際掛載用同一台 NAS 的舊名稱時通過" {
    for f in homes lab-share public-share; do echo "/mnt/nas/$f nas-gone:/$f rw,addr=192.0.2.10"; done > "$T/live"
    folders_here homes lab-share public-share
    [ "$status" -eq 0 ]
}

@test "verify:實際掛載是別的資料夾或別台 NAS 時列為問題" {
    printf '/mnt/nas/homes nas:/homes rw,addr=192.0.2.99\n/mnt/nas/lab-share nas:/old-share rw,addr=192.0.2.10\n/mnt/nas/public-share nas:/public-share rw,addr=192.0.2.10\n' > "$T/live"
    folders_here homes lab-share public-share
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG   /mnt/nas/homes 實際掛載的是 nas:/homes(192.0.2.99)"* ]]
    [[ "$output" == *"NG   /mnt/nas/lab-share 實際掛載的是 nas:/old-share(192.0.2.10)"* ]]
    [[ "$output" == *"OK   已掛載 /mnt/nas/public-share"* ]]
}

@test "verify:fstab 來源有多個位址,實際掛在設定以外的 NAS 時列為問題" {
    for f in homes lab-share public-share; do echo "/mnt/nas/$f multi:/$f rw,addr=192.0.2.99"; done > "$T/live"
    FROM=multi folders_here homes lab-share public-share
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG   /mnt/nas/homes 實際掛載的是 multi:/homes(192.0.2.99)"* ]]
}

@test "verify:查不到 fstab 來源的位址時說明無法核對" {
    FROM=nas-gone folders_here homes lab-share public-share
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG   查不到 nas-gone 的位址,無法核對 /mnt/nas/homes 的來源"* ]]
    [[ "$output" != *"不是設定的 NAS"* ]]
}

@test "verify:fstab 有列但沒有掛載時列為問題" {
    : > "$T/live"
    folders_here homes lab-share public-share
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG   沒有掛載 /mnt/nas/homes"* ]]
}

@test "verify:monitor 與 GPU exporter 的埠沒有回應時列為問題" {
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --gpu-exporter \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,ldap,folders,docker,dockergc,rootless,syslog,hostaudit,audit
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"9100"* ]]
    [[ "$output" == *"9835"* ]]
}

@test "verify:monitor 跳過時不檢查 9100" {
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,ldap,folders,docker,dockergc,rootless,syslog,hostaudit,audit,monitor
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "verify audit:乾淨的 User_Alias 通過,別名裡的 !名稱 是排除不是授權" {
    printf 'User_Alias OPS = opsadmin, !ghostuser\nOPS ALL=(ALL:ALL) ALL\nRunas_Alias RA = root\nHost_Alias HA = localhost\nCmnd_Alias CA = /bin/true\n' > /etc/sudoers.d/90-test
    run a
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "verify audit:跟著有引號、含空白路徑的 @include 讀" {
    mkdir -p "$T/in c"
    printf 'ghostuser ALL=(ALL) ALL\n' > "$T/in c/extra"
    printf '@include "%s/in c/extra"\n' "$T" >> /etc/sudoers
    run a
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"ghostuser"* ]]
}

@test "verify:rootless 用 install-rootless-docker.sh check 的結果,NG 列為問題" {
    mkdir -p "$T/v/onboard" "$T/v/ldap"
    cp /repo/onboard/verify.sh "$T/v/onboard/"
    printf '#!/bin/bash\necho "$*" > %s/log/rcheck\necho "  OK   有 rootlesskit"\necho "  NG   rootful socket 還有 ACL"\nexit 1\n' "$T" > "$T/v/ldap/install-rootless-docker.sh"
    run bash "$T/v/onboard/verify.sh" here --admin opsadmin --subnet 192.0.2.0/24 --ldap-user rlcheck \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,ldap,folders,docker,dockergc,syslog,hostaudit,monitor,audit
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"OK   rootless:有 rootlesskit"* ]]
    [[ "$output" == *"NG   rootless:rootful socket 還有 ACL"* ]]
    [ "$(cat "$T/log/rcheck")" = "check --user rlcheck" ]
}

@test "verify:--rootless no 時有 rootless 設定列為問題" {
    mkdir -p /usr/local/sbin; : > /usr/local/sbin/lab-rootless-docker
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --rootless no \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,ldap,folders,docker,dockergc,syslog,hostaudit,monitor,audit
    rm -f /usr/local/sbin/lab-rootless-docker
    [ "$status" -ne 0 ]
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --rootless no \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,ldap,folders,docker,dockergc,syslog,hostaudit,monitor,audit
    [ "$status" -eq 0 ]
}

@test "verify:docker socket 所在的 /run 支援 POSIX ACL" {
    local probe
    probe="$(mktemp /run/verify-acl.XXXXXX)"
    run setfacl -m g:4242:rw "$probe"
    rm -f "$probe"
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "verify:--docker 預設是 remove,socket 有額外群組 ACL 時列為問題" {
    perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Type=>SOCK_STREAM(),Local=>shift,Listen=>1) or die $!' /run/docker.sock
    setfacl -m g:4242:rw /run/docker.sock
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,ldap,folders,rootless,syslog,hostaudit,monitor,audit
    rm -f /run/docker.sock
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"ACL"* ]]
    [[ "$output" == *"驗證結果"* ]]
}

@test "verify:rootful socket 的群組不是 docker 時列為問題" {
    perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Type=>SOCK_STREAM(),Local=>shift,Listen=>1) or die $!' /run/docker.sock
    chown root:root /run/docker.sock; chmod 660 /run/docker.sock
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,ldap,folders,rootless,syslog,hostaudit,monitor,audit
    rm -f /run/docker.sock
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"root:root"* ]]
    [[ "$output" == *"驗證結果"* ]]
}

@test "verify:LDAP 範圍的帳號在本機 docker 群組時列為問題" {
    perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Type=>SOCK_STREAM(),Local=>shift,Listen=>1) or die $!' /run/docker.sock
    getent group docker >/dev/null || groupadd docker
    chown root:docker /run/docker.sock; chmod 660 /run/docker.sock
    useradd -M -u 1000009 vldap
    usermod -aG docker vldap
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,ldap,folders,rootless,syslog,hostaudit,monitor,audit
    rm -f /run/docker.sock; userdel vldap
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"vldap"* ]]
}

@test "verify:docker remove 在 getfacl 不能用時列 NG(#242 B-H2)" {
    perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Type=>SOCK_STREAM(),Local=>shift,Listen=>1) or die $!' /run/docker.sock
    getent group docker >/dev/null || groupadd docker
    chown root:docker /run/docker.sock; chmod 660 /run/docker.sock
    stub getfacl 'exit 1'
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,ldap,folders,rootless,syslog,hostaudit,monitor,audit
    rm -f /run/docker.sock
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"getfacl"* ]]
}

@test "verify --ldap-ca:sssd 還是 allow 時列為問題" {
    mkdir -p /etc/sssd
    printf '[domain/x]\nldap_uri = ldaps://nas.example.org:636\nldap_tls_reqcert = allow\n' > /etc/sssd/sssd.conf
    stub systemctl
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --ldap-ca \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,folders,docker,dockergc,rootless,syslog,hostaudit,monitor,audit
    rm -rf /etc/sssd
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"allow"* ]]
}

@test "verify:沒有 --ldap-ca 時不檢查 LDAP 憑證" {
    mkdir -p /etc/sssd
    printf '[domain/x]\nldap_uri = ldaps://nas.example.org:636\nldap_tls_reqcert = allow\n' > /etc/sssd/sssd.conf
    stub systemctl
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,folders,docker,dockergc,rootless,syslog,hostaudit,monitor,audit
    rm -rf /etc/sssd
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" != *"憑證"* ]]
}

@test "verify:syslog 測試訊息用會轉送到 NAS 的 facility(auth.notice)" {
    mkdir -p /etc/rsyslog.d
    if [ -e /etc/rsyslog.d/90-nas-syslog.conf ]; then cp -a /etc/rsyslog.d/90-nas-syslog.conf "$T/rsyslog.orig"; else touch "$T/rsyslog.made"; fi
    printf '# test\n' > /etc/rsyslog.d/90-nas-syslog.conf
    stub systemctl 'exit 0'
    stub logger 'exit 0'
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,ldap,folders,docker,dockergc,rootless,hostaudit,monitor,audit
    echo "$output"
    [ "$status" -eq 0 ]
    line="$(calls | grep '^logger ')"
    [[ "$line" == "logger -p auth.notice -t onboard-verify "* ]]
}

vdocker() {
    perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Type=>SOCK_STREAM(),Local=>shift,Listen=>1) or die $!' /run/docker.sock
    getent group docker >/dev/null || groupadd docker
    chown root:docker /run/docker.sock; chmod 660 /run/docker.sock
    cp -a /etc/group "$T/group.orig"
}
vdocker_run() {
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,ldap,folders,rootless,syslog,hostaudit,monitor,audit
    rm -f /run/docker.sock; cat "$T/group.orig" > /etc/group; rm -rf /etc/sssd
    echo "$output"
}
add_ghost() {
    sed -i 's/^\(docker:[^:]*:[^:]*:\)\(.*\)$/\1\2,ghostmember/; s/^\(docker:[^:]*:[^:]*:\),/\1/' /etc/group
}

@test "verify:docker 群組有查不到的成員時列 NG,不當成沒有 LDAP 帳號(#242 C-7)" {
    vdocker
    add_ghost
    vdocker_run
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"ghostmember"* ]]
}

@test "verify:docker 群組的 gid 在 sssd 的 LDAP id 範圍內時列 NG,範圍外時通過(#242 C-7)" {
    vdocker
    mkdir -p /etc/sssd
    printf '[domain/x]\nmin_id = 1000000\n' > /etc/sssd/sssd.conf
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,ldap,folders,rootless,syslog,hostaudit,monitor,audit
    echo "$output"
    [ "$status" -eq 0 ]
    printf '[domain/x]\nmin_id = 1\n' > /etc/sssd/sssd.conf
    vdocker_run
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"min_id"* ]]
}

@test "verify:沒有 docker 群組的節點 docker remove 檢查不會中途結束(#242 R2-A1)" {
    cp -a /etc/group "$T/group.orig"; cp -a /etc/gshadow "$T/gshadow.orig" 2>/dev/null || true
    if getent group docker >/dev/null; then groupdel docker; fi
    rm -f /run/docker.sock
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,ldap,folders,rootless,syslog,hostaudit,monitor,audit
    cat "$T/group.orig" > /etc/group; [ ! -e "$T/gshadow.orig" ] || cat "$T/gshadow.orig" > /etc/gshadow
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"驗證結果"* ]]
}

@test "verify:--help 的 --skip 清單在 timesync 後列出 apthold" {
    run bash /repo/onboard/verify.sh --help
    [ "$status" -eq 0 ]
    grep -q -- '--skip .*timesync,apthold,language,ldap' <<< "$output"
}

@test "verify:timesync 後執行 apt-hold check,失敗列為問題,--skip apthold 可略過" {
    mkdir -p "$T/v/onboard"
    cp /repo/onboard/verify.sh "$T/v/onboard/"
    printf 'echo timesync >> "$T/log/steps"\n' > "$T/v/onboard/time-sync.sh"
    printf 'echo "apthold $*" >> "$T/log/steps"\necho fake-hold-error\nexit 1\n' > "$T/v/onboard/apt-hold.sh"
    skip_list=hostname,admin,tailscale,noise,sshdlog,mdns,language,ldap,folders,docker,dockergc,rootless,syslog,hostaudit,monitor,audit
    v=(bash "$T/v/onboard/verify.sh" here --admin opsadmin --subnet 192.0.2.0/24 --nas 192.0.2.10)
    run "${v[@]}" --skip "$skip_list"
    [ "$status" -eq 1 ]
    [[ "$output" == *NG*fake-hold-error* ]]
    [ "$(cat "$T/log/steps")" = $'timesync\napthold check' ]
    : > "$T/log/steps"
    run "${v[@]}" --skip "$skip_list,apthold"
    [ "$status" -eq 0 ]
    [ "$(cat "$T/log/steps")" = timesync ]
}

@test "verify:dockergc 用 docker-gc.sh check 檢查，--skip dockergc 時不檢查" {
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,ldap,folders,docker,rootless,syslog,hostaudit,monitor,audit
    [[ "$output" == *"Docker，不需要清理"* ]]
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 \
        --skip hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,language,ldap,folders,docker,dockergc,rootless,syslog,hostaudit,monitor,audit
    [[ "$output" != *"Docker，不需要清理"* ]]
}

@test "verify:系統語言不是英文時列為問題，--skip language 可略過" {
    mkdir -p "$T/v/onboard"
    cp /repo/onboard/verify.sh "$T/v/onboard/"
    printf 'echo "language $*" >> "$T/log/steps"\necho fake-language-error\nexit 1\n' > "$T/v/onboard/language.sh"
    skip_list=hostname,admin,tailscale,noise,sshdlog,mdns,timesync,apthold,ldap,folders,docker,dockergc,rootless,syslog,hostaudit,monitor,audit
    run bash "$T/v/onboard/verify.sh" here --admin opsadmin --subnet 192.0.2.0/24 --skip "$skip_list"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"fake-language-error"* ]]
    [ "$(cat "$T/log/steps")" = "language check" ]
    run bash "$T/v/onboard/verify.sh" here --admin opsadmin --subnet 192.0.2.0/24 --skip "$skip_list,language"
    [ "$status" -eq 0 ]
}

step_fixture() {
    mkdir -p "$T/v/onboard"
    cp /repo/onboard/verify.sh "$T/v/onboard/"
    printf 'echo "sshdlog $*" >> "$T/log/steps"\necho "${SSHDLOG_OUT:-sshdlog-ok}"\nexit "${SSHDLOG_RC:-0}"\n' > "$T/v/onboard/sshd-log.sh"
    printf 'echo "mdns $*" >> "$T/log/steps"\necho "${MDNS_OUT:-mdns-ok}"\nexit "${MDNS_RC:-0}"\n' > "$T/v/onboard/mdns.sh"
    printf 'echo "noise $*" >> "$T/log/steps"\necho "${NOISE_OUT:-noise-ok}"\nexit "${NOISE_RC:-0}"\n' > "$T/v/onboard/host-noise.sh"
    steps_skip=hostname,admin,tailscale,timesync,apthold,language,ldap,folders,docker,dockergc,rootless,syslog,hostaudit,monitor,audit
    sv=(bash "$T/v/onboard/verify.sh" here --admin opsadmin --subnet 192.0.2.0/24)
}

@test "verify:noise、sshdlog、mdns 用各自的 check,通過時列 OK" {
    step_fixture
    run "${sv[@]}" --skip "$steps_skip"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat "$T/log/steps")" = $'noise check\nsshdlog check\nmdns check' ]
    [[ "$output" == *"OK"*"sshdlog-ok"* ]]
    [[ "$output" == *"OK"*"mdns-ok"* ]]
}

@test "verify:mdns、sshdlog、noise 的 check 失敗時列 NG" {
    step_fixture
    for s in MDNS SSHDLOG NOISE; do
        run env "${s}_RC=1" "${s}_OUT=fake-$s-error" "${sv[@]}" --skip "$steps_skip"
        echo "$output"
        [ "$status" -ne 0 ]
        grep -q "NG.*fake-$s-error" <<< "$output"
    done
}

@test "verify:--skip noise,sshdlog,mdns 時不呼叫" {
    step_fixture
    : > "$T/log/steps"
    run "${sv[@]}" --skip "$steps_skip,noise,sshdlog,mdns"
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -s "$T/log/steps" ]
}

noise_fixture() {
    export ROOT="$T/root"
    mkdir -p "$ROOT"/etc/{netplan,logrotate.d}
    echo 'network: {renderer: NetworkManager}' > "$ROOT/etc/netplan/main.yaml"
    echo sample | tee "$ROOT/etc/logrotate.d/cloud-init" > "$ROOT/etc/logrotate.d/cloud-init-base"
    stub dpkg-query 'echo " /etc/logrotate.d/cloud-init hash obsolete"'
    stub networkctl
    stub systemctl 'case "$1" in is-active) echo active;; is-enabled) echo "${UNIT_STATE:-masked}";; cat) echo "[Unit]";; esac'
    noise_only=hostname,admin,tailscale,timesync,apthold,language,ldap,folders,docker,dockergc,rootless,syslog,hostaudit,sshdlog,mdns,monitor,audit
    nv=(bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --skip "$noise_only")
}

@test "verify:host-noise check 有待套用的 cloud-init 輪替時列 NG" {
    noise_fixture
    run "${nv[@]}"
    echo "$output"
    [ "$status" -ne 0 ]
    grep -q 'NG.*cloud-init' <<< "$output"
}

@test "verify:host-noise check 有待套用的 networkd 時列 NG" {
    noise_fixture
    rm "$ROOT/etc/logrotate.d/cloud-init"
    run env UNIT_STATE=disabled "${nv[@]}"
    echo "$output"
    [ "$status" -ne 0 ]
    grep -q 'NG.*networkd' <<< "$output"
}

@test "verify:host-noise check 沒有待套用項目時列 OK" {
    noise_fixture
    rm "$ROOT/etc/logrotate.d/cloud-init"
    run "${nv[@]}"
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q 'OK.*host-noise' <<< "$output"
}

@test "verify:--help 的 --skip 清單列出 noise、sshdlog、mdns" {
    run bash /repo/onboard/verify.sh --help
    [ "$status" -eq 0 ]
    grep -q -- '--skip .*hostaudit,noise,sshdlog,mdns,monitor' <<< "$output"
}
