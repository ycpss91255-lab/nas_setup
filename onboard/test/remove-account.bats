#!/usr/bin/env bats

load helper

setup() {
    common_setup
    mkdir -p "$T/onb"
    cp /repo/onboard/remove-account.sh "$T/onb/" 2>/dev/null || true
    printf '#!/bin/bash\necho "admin-account.sh $*" >> %s/log/calls\nexit "$(cat %s/admin-rc 2>/dev/null || echo 0)"\n' "$T" "$T" > "$T/onb/admin-account.sh"
    rules=/etc/audit/rules.d/50-nas-audit.rules
    plugin=/etc/audit/plugins.d/syslog.conf
    unit=/etc/systemd/system/test-dgx.service
    mkdir -p /etc/audit/{plugins.d,rules.d} /etc/systemd/system /etc/cron.d
    for file in "$rules" "$plugin" /etc/crontab; do
        if [ -f "$file" ]; then cp "$file" "$T/"; fi
    done
    rm -f "$rules"
    stub host-audit.sh 'exit "$(cat "$T/audit-rc" 2>/dev/null || echo 0)"'
    cp "$T/bin/host-audit.sh" "$T/onb/"
    stub pkill 'exit 1'
    useradd -m -s /bin/bash installer
    printf '#!/bin/bash\nif [ "$1 $2" = "passwd ldapuser" ]; then echo "ldapuser:*:20001:20001::/home/ldapuser:/bin/bash"; exit 0; fi\nexec /usr/bin/getent "$@"\n' > "$T/bin/getent"; chmod +x "$T/bin/getent"
    setup_done
}
teardown() {
    setup_ok || return 0
    userdel -r installer 2>/dev/null || true
    userdel localonly 2>/dev/null || true
    userdel -r dgx 2>/dev/null || true
    rm -f "$unit" "$unit.d/test.conf" /etc/cron.d/test-dgx /var/spool/cron/crontabs/installer
    rmdir "$unit.d" 2>/dev/null || true
    for file in "$rules" "$plugin" /etc/crontab; do
        rm -f "$file"
        if [ -f "$T/${file##*/}" ]; then restore "$T/${file##*/}" "$file"; fi
    done
    common_teardown
}
r() { bash "$T/onb/remove-account.sh" here --admin opsadmin --subnet 192.0.2.0/24 "$@"; }

@test "remove-account:管理帳號和 LDAP 帳號都確認過,先結束程序再連同家目錄刪除" {
    run r --user installer --ldap-user ldapuser
    echo "$output"
    [ "$status" -eq 0 ]
    ! id installer 2>/dev/null || false
    [ ! -e /home/installer ]
    calls | grep -qx 'admin-account.sh check --user opsadmin --subnet 192.0.2.0/24'
    calls | grep -qx 'pkill -KILL -u installer'
    ! calls | grep -q host-audit.sh || false
}

@test "remove-account:管理帳號檢查沒過時不刪,停下說明" {
    echo 1 > "$T/admin-rc"
    run r --user installer --ldap-user ldapuser
    echo "$output"
    [ "$status" -ne 0 ]
    id installer
    [ -d /home/installer ]
    [[ "$output" == *"沒有刪"* ]]
    ! calls | grep -q pkill || false
}

@test "remove-account:查不到 LDAP 帳號時不刪" {
    run r --user installer --ldap-user nosuch-ldap
    echo "$output"
    [ "$status" -ne 0 ]
    id installer
    [[ "$output" == *"nosuch-ldap"* ]]
}

@test "remove-account:沒給 --ldap-user 時不刪" {
    run r --user installer
    [ "$status" -ne 0 ]
    id installer
}

@test "remove-account:不刪管理帳號、root 和系統帳號" {
    for u in opsadmin root daemon; do
        run r --user "$u" --ldap-user ldapuser
        [ "$status" -ne 0 ]
    done
    id daemon
}

@test "remove-account:帳號已經不在時不做事,結束碼 0" {
    run r --user ghost-user --ldap-user ldapuser
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"已經沒有"* ]]
    ! calls | grep -q pkill || false
}

@test "remove-account:LDAP 檢查帳號只是本機帳號時不算 LDAP 查得到,不刪" {
    useradd -M localonly
    run r --user installer --ldap-user localonly
    echo "$output"
    [ "$status" -ne 0 ]
    id installer
    [[ "$output" == *"沒有刪"* ]]
    ! calls | grep -q pkill || false
}

@test "remove-account:userdel 刪不掉家目錄時算失敗,不說已刪除" {
    stub userdel '/usr/sbin/userdel "${@: -1}"; echo "userdel: error removing directory" >&2; exit 12'
    run r --user installer --ldap-user ldapuser
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" != *"已刪除"* ]]
    rm -rf /home/installer
}

@test "remove-account:帳號已經合併成 LDAP 帳號(不在 /etc/passwd)時不用刪,結束碼 0" {
    run r --user ldapuser --ldap-user ldapuser
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"不是本機帳號"* ]]
    ! calls | grep -q pkill || false
}

@test "remove-account:一併刪掉這個帳號在 /tmp 留下的上線暫存目錄" {
    d="$(mktemp -d /tmp/onboard.XXXXXX)"; : > "$d/bind"; chown -R installer "$d"
    o="$(mktemp -d /tmp/onboard.XXXXXX)"
    stub systemctl 'exit 0'
    run r --user installer --ldap-user ldapuser
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$d" ]
    [ -d "$o" ]
    rm -rf "$o"
}

@test "remove-account:正在執行的上線(systemd 的 onboard-*)用到的暫存目錄不刪" {
    d="$(mktemp -d /tmp/onboard.XXXXXX)"; chown installer "$d"
    stub systemctl "case \"\$*\" in *list-units*) echo 'onboard-t1.service loaded active running x' ;; *ExecStart*) echo '{ path=/bin/bash ; argv[]=/bin/bash $d/onboard/onboard.sh here ; }' ;; esac"
    run r --user installer --ldap-user ldapuser
    echo "$output"
    [ "$status" -eq 0 ]
    [ -d "$d" ]
    rm -rf "$d"
}

@test "remove-account:查不到 systemd 的狀態時,不刪 /tmp/onboard.*" {
    d="$(mktemp -d /tmp/onboard.XXXXXX)"; chown installer "$d"
    stub systemctl 'exit 1'
    run r --user installer --ldap-user ldapuser
    echo "$output"
    [ "$status" -eq 0 ]
    [ -d "$d" ]
    rm -rf "$d"
}

blocked() {
    run r --user "$1" --ldap-user ldapuser
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"沒有刪"* && "$output" == *"$2"* ]]
    id "$1"
    ! calls | grep -q pkill || false
}

@test "remove-account:服務使用 dgx 時列出單元,不結束程序也不刪" {
    useradd -m dgx
    printf '[Service]\nUser=dgx\n' > "$unit"
    blocked dgx test-dgx.service
}

@test "remove-account:dgx-dashboard-service-user 和它的家目錄不影響刪除 dgx" {
    useradd -m dgx
    printf '[Service]\nUser=dgx-dashboard-service-user\nWorkingDirectory=/home/dgx-dashboard-service-user\n' > "$unit"
    run r --user dgx --ldap-user ldapuser
    [ "$status" -eq 0 ]
    ! id dgx 2>/dev/null || false
}

@test "remove-account:服務只用到名稱相近的路徑時可以刪" {
    printf '[Service]\nExecStart=/data/home/installer/job /home/installer2/job /home/installer-old/job /home/installer+old/job /srv/cache-/home/installer/job /srv/cache+/home/installer/job /home/installer@old/job\n' > "$unit"
    run r --user installer --ldap-user ldapuser
    [ "$status" -eq 0 ]
    ! id installer 2>/dev/null || false
}

@test "remove-account:服務 drop-in 指定帳號時不刪" {
    mkdir -p "$unit.d"
    printf '[Service]\nUser = installer\n' > "$unit.d/test.conf"
    blocked installer test-dgx.service.d/test.conf
}

@test "remove-account:服務使用 UID、群組或家目錄時不刪" {
    for setting in "User=$(id -u installer)" Group=installer "Group=$(id -g installer)" \
        'ExecStartPre=/bin/sh /home/installer/start' WorkingDirectory=/home/installer EnvironmentFile=-/home/installer/env \
        ExecStart=+/home/installer/job 'ExecStart=/bin/sh -c "cat </home/installer/in"' 'ExecStart=/bin/sh -c "cat x>/home/installer/out;"' \
        'ExecStart=/usr/bin/tar -C/home/installer -cf /tmp/a.tar data' WorkingDirectory=/home/./installer WorkingDirectory=/home//installer/job \
        'ExecStart=/usr/bin/tar -xC/home/installer -f /tmp/a.tar' ExecStart=+-/home/installer/job 'ExecStart=/bin/sh /srv/../home/installer/job' Wants=worker@installer.service "Requires=a.service worker@$(id -u installer).socket" 'ExecStart=/bin/sh -c "cd ${D:-/home/installer}"'; do
        printf '[Service]\n%s\n' "$setting" > "$unit"
        blocked installer test-dgx.service
    done
}

@test "remove-account:啟用中的範本服務以帳號名稱當實例時不刪，別的實例不影響" {
    wants=/etc/systemd/system/test-dgx.target.wants
    mkdir -p "$wants"
    printf '[Service]\nUser=%%i\n' > /etc/systemd/system/test-dgx@.service
    ln -s /etc/systemd/system/test-dgx@.service "$wants/test-dgx@installer.service"
    blocked installer "$wants/test-dgx@installer.service"
    mv "$wants/test-dgx@installer.service" "$wants/test-dgx@installer2.service"
    run r --user installer --ldap-user ldapuser
    rm -rf "$wants" /etc/systemd/system/test-dgx@.service
    [ "$status" -eq 0 ]
}

@test "remove-account:範本的計時器、UID 實例也算，範本沒用到實例名稱時不算" {
    sys=/etc/systemd/system
    wants=$sys/test-dgx.target.wants
    mkdir -p "$wants"
    printf '[Service]\nUser=%%i\n' > $sys/test-dgx@.service
    printf '[Timer]\nOnCalendar=daily\n' > $sys/test-dgx@.timer
    for name in test-dgx@installer.timer "test-dgx@$(id -u installer).service"; do
        ln -s "$sys/test-dgx@.${name##*.}" "$wants/$name"
        blocked installer "$wants/$name"
        rm "$wants/$name"
    done
    printf '[Service]\nUser=nobody\nExecStart=/bin/true\n' > $sys/test-dgx@.service
    ln -s $sys/test-dgx@.service "$wants/test-dgx@installer.service"
    run r --user installer --ldap-user ldapuser
    rm -rf "$wants" $sys/test-dgx@.service $sys/test-dgx@.timer
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "remove-account:實例自己的 drop-in 用到實例名稱也算，socket 和 path 一樣" {
    sys=/etc/systemd/system
    printf '[Service]\nUser=nobody\nExecStart=/bin/true\n' > $sys/test-dgx@.service
    mkdir -p $sys/test-dgx@installer.service.d
    printf '[Service]\nUser=%%i\n' > $sys/test-dgx@installer.service.d/user.conf
    blocked installer test-dgx@installer.service.d
    rm -r $sys/test-dgx@installer.service.d
    printf '[Service]\nUser=%%i\n' > $sys/test-dgx@.service
    for t in socket path; do
        ln -s /dev/null $sys/test-dgx@installer.$t
        blocked installer test-dgx@installer.$t
        rm $sys/test-dgx@installer.$t
    done
    rm $sys/test-dgx@.service
}

@test "remove-account:上線流程自己的 onboard- 服務不算依賴" {
    printf '[Service]\nUser=installer\n' > /etc/systemd/system/onboard-test.service
    ln -s onboard-test.service /etc/systemd/system/onboard-test@installer.service
    run r --user installer --ldap-user ldapuser
    rm -f /etc/systemd/system/onboard-test.service /etc/systemd/system/onboard-test@installer.service
    [ "$status" -eq 0 ]
}

@test "remove-account:cron.d 和系統 crontab 指定帳號時不刪" {
    echo '0 2 * * * installer /bin/true' > /etc/cron.d/test-dgx
    blocked installer /etc/cron.d/test-dgx
    rm /etc/cron.d/test-dgx
    echo '@reboot installer /bin/true' > /etc/crontab
    blocked installer /etc/crontab
}

@test "remove-account:個人 crontab 有排程時不刪,只有註解和環境設定時可刪" {
    mkdir -p /var/spool/cron/crontabs
    file=/var/spool/cron/crontabs/installer
    echo '@daily /bin/true' > "$file"
    blocked installer "$file"
    printf '  # @daily /bin/true\nMAILTO=root\n' > "$file"
    run r --user installer --ldap-user ldapuser
    [ "$status" -eq 0 ]
    ! id installer 2>/dev/null || false
}

enable_audit() {
    touch "$rules"
    echo "active = $1" > "$plugin"
}

@test "remove-account:刪除後才更新稽核規則" {
    enable_audit yes
    stub userdel 'exec /usr/sbin/userdel "$@"'
    run r --user installer --ldap-user ldapuser
    [ "$status" -eq 0 ]
    [ "$(calls | tail -n 2)" = $'userdel -r installer\nhost-audit.sh here' ]
}

@test "remove-account:舊位置的轉送設定是關閉時也保留 --no-forward" {
    enable_audit no
    mkdir -p /etc/audisp/plugins.d
    mv "$plugin" /etc/audisp/plugins.d/syslog.conf
    run r --user installer --ldap-user ldapuser
    rm -rf /etc/audisp
    [ "$status" -eq 0 ]
    calls | grep -qx 'host-audit.sh here --no-forward'
}

@test "remove-account:更新稽核規則時保留 --no-forward" {
    enable_audit no
    run r --user installer --ldap-user ldapuser
    [ "$status" -eq 0 ]
    calls | grep -qx 'host-audit.sh here --no-forward'
}

@test "remove-account:稽核更新失敗時說明帳號已刪,重跑時補更新" {
    enable_audit yes
    echo 1 > "$T/audit-rc"
    run r --user installer --ldap-user ldapuser
    [ "$status" -ne 0 ]
    [[ "$output" == *"已刪"* && "$output" == *"host-audit.sh here"* ]]
    [[ "$output" == *"--from cleanup"* && "$output" != *"$T/onb/host-audit.sh"* ]]
    ! id installer 2>/dev/null || false
    rm "$T/audit-rc"
    run r --user installer --ldap-user ldapuser
    [ "$status" -eq 0 ]
    [ "$(calls | grep -cx 'host-audit.sh here')" -eq 2 ]
}

@test "remove-account:只剩 LDAP 同名帳號時也更新稽核規則" {
    enable_audit no
    run r --user ldapuser --ldap-user ldapuser
    [ "$status" -eq 0 ]
    calls | grep -qx 'host-audit.sh here --no-forward'
}
