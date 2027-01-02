#!/usr/bin/env bats

load helper

setup() {
    SETUP_DONE=""
    [ -f "${FLEET_DOCKERENV:-/.dockerenv}" ] || skip "只在測試容器裡執行"
    common_setup
    mkdir -p "$T/hosts"
    cat > "$T/bin/ssh" <<STUB
#!/bin/bash
echo "ssh \$*" >> "$T/log/calls"
h=""
for a in "\$@"; do n="\${a#*@}"; [ -f "$T/hosts/\$n" ] && { h="\$n"; break; }; done
[ -n "\$h" ] || { echo "ssh: Could not resolve hostname" >&2; exit 255; }
case "\$*" in
    *"id -u"*) cat "$T/hosts/\$h.uid" 2>/dev/null || echo 0 ;;
    *) cat > /dev/null; cat "$T/hosts/\$h" ;;
esac
STUB
    chmod +x "$T/bin/ssh"
    cp -a /etc/sudoers "$T/sudoers.orig"
    cp -a /etc/fstab "$T/fstab.orig"
    cp -a /etc/subuid "$T/subuid.orig" 2>/dev/null || true
    cp -a /etc/subgid "$T/subgid.orig" 2>/dev/null || true
    rm -f /etc/sudoers.d/90-fleet
    SETUP_DONE=1
}
restore() { [ -f "$T/$1.orig" ] && cat "$T/$1.orig" > "/etc/$1"; }
teardown() {
    [ "${SETUP_DONE:-}" = 1 ] && [ -n "${T:-}" ] && [ -d "$T" ] || return 0
    restore sudoers || true
    restore fstab || true
    rm -f /etc/sudoers.d/90-fleet /etc/ssh/sshd_config.d/10-test.conf /etc/ssh/sshd_config.d/50-admin-user.conf /etc/sssd/sssd.conf /etc/rsyslog.d/90-nas-syslog.conf
    restore subuid || rm -f /etc/subuid
    restore subgid || rm -f /etc/subgid
    rm -rf /home/old-admin
    userdel -r admin-user 2>/dev/null || true
    userdel -r bob 2>/dev/null || true
    common_teardown
}

f() { bash /repo/onboard/fleet.sh "$@"; }
std() { f --hosts "$1" --admin admin-user --subnet 192.0.2.0/24 "${@:2}"; }

fx() {
    local h="$1"; shift
    declare -A v=(
        [begin]=1 [end]=1 [os]="Ubuntu 24.04 LTS" [users]="admin-user" [admin_uid]=5000 [admin_groups]="admin-user,docker,sudo"
        [sshd_in]=publickey [sshd_out]=deny [sudo_nopasswd]="" [sudo_missing]=""
        [sssd]=active [allow_groups]="grp-a,grp-b" [mounts]="/mnt/nas/homes"
        [rsyslog]="active 192.0.2.10" [time]="chrony 192.0.2.10" [exporters]=9100 [failed]=""
        [subid_orphans]="" [home_orphans]="" [dropin_sha]=aaaa1111 [keys_sha]=bbbb2222
    )
    local kv
    for kv in "$@"; do v["${kv%%=*}"]="${kv#*=}"; done
    : > "$T/hosts/$h"
    for kv in "${!v[@]}"; do printf 'FLEET:%s=%s\n' "$kv" "${v[$kv]}" >> "$T/hosts/$h"; done
}

@test "fleet:--help 結束碼 0" {
    run f --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"--hosts"* ]]
}

@test "fleet:缺 --hosts 時停止" {
    run f --admin admin-user --subnet 192.0.2.0/24
    [ "$status" -ne 0 ]
    [[ "$output" == *"--hosts"* ]]
}

@test "fleet:每台都一樣時結束碼 0,印出總表與每台都相同的項目" {
    fx host-a; fx host-b
    run std host-a,host-b
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"| 主機 |"* ]]
    grep -q '^| host-a |' <<< "$output"
    grep -q '^| host-b |' <<< "$output"
    [[ "$output" == *"每台都相同的項目"* ]]
    grep -q 'authorized_keys.*bbbb2222' <<< "$output"
    grep -q 'drop-in.*aaaa1111' <<< "$output"
    [[ "$output" == *"沒有偏差"* ]]
}

@test "fleet:root 登入時不用 sudo,用 stdin 送收集腳本" {
    fx host-a
    run std host-a
    [ "$status" -eq 0 ]
    calls | grep -q 'host-a bash -s'
    ! calls | grep -q sudo || false
}

@test "fleet:不是 root 時由目標的 sudo 詢問密碼,命令列沒有密碼" {
    fx host-a; echo 1000 > "$T/hosts/host-a.uid"
    run std host-a --login admin-user
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep -q 'admin-user@host-a sudo bash -c'
    ! calls | grep -Eqi 'sudo -S|password|passwd' || false
}

@test "fleet:單台的偏差列進偏差清單,結束碼 2" {
    fx host-a
    fx host-b users="admin-user,bob" sudo_nopasswd="/etc/sudoers.d/90-bad:admin-user ALL=(ALL) NOPASSWD: ALL" \
        sudo_missing="ghost" subid_orphans="/etc/subuid:old-admin" home_orphans="/home/old-admin" \
        sshd_out=publickey sssd=inactive exporters="" failed="fwupd-refresh.service"
    run std host-a,host-b
    echo "$output"
    [ "$status" -eq 2 ]
    [[ "$output" == *"偏差清單"* ]]
    dev="$(sed -n '/偏差清單/,$p' <<< "$output" | grep '^- ')"
    grep -q 'host-b.*bob' <<< "$dev"
    grep -q 'host-b.*NOPASSWD' <<< "$dev"
    grep -q 'host-b.*ghost' <<< "$dev"
    grep -q 'host-b.*old-admin' <<< "$dev"
    grep -q 'host-b.*/home/old-admin' <<< "$dev"
    grep -q 'host-b.*網段外' <<< "$dev"
    grep -q 'host-b.*sssd' <<< "$dev"
    grep -q 'host-b.*9100' <<< "$dev"
    grep -q 'host-b.*fwupd-refresh' <<< "$dev"
    ! grep -q 'host-a' <<< "$dev" || false
}

@test "fleet:authorized_keys 不同的主機列為偏差,不列在每台都相同" {
    fx host-a; fx host-b; fx host-c keys_sha=cccc3333
    run std host-a,host-b,host-c
    echo "$output"
    [ "$status" -eq 2 ]
    same="$(sed -n '/每台都相同的項目/,/偏差清單/p' <<< "$output")"
    ! grep -q 'authorized_keys' <<< "$same" || false
    grep -q 'drop-in' <<< "$same"
    dev="$(sed -n '/偏差清單/,$p' <<< "$output")"
    grep -q 'host-c.*authorized_keys' <<< "$dev"
    ! grep -q 'host-a.*authorized_keys' <<< "$dev" || false
}

@test "fleet:沒有管理帳號、網段內接受密碼列為偏差" {
    fx host-a admin_uid="" sshd_in=password keys_sha="" dropin_sha=""
    run std host-a
    echo "$output"
    [ "$status" -eq 2 ]
    grep -q 'host-a.*沒有管理帳號' <<< "$output"
    grep -q 'host-a.*網段內' <<< "$output"
}

@test "fleet:--ignore-users 的帳號不算多出的本機帳號" {
    fx host-a users="admin-user,vendor"
    run std host-a --ignore-users vendor
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "fleet:可登入群組和 --allow-groups 不同時列為偏差" {
    fx host-a; fx host-b allow_groups="grp-a"
    run std host-a,host-b --allow-groups grp-b,grp-a
    echo "$output"
    [ "$status" -eq 2 ]
    dev="$(sed -n '/偏差清單/,$p' <<< "$output" | grep '^- ')"
    grep -q 'host-b.*可登入群組' <<< "$dev"
    ! grep -q 'host-a' <<< "$dev" || false
}

@test "fleet:--config 與 主機:類別 讀 CLASS_<類別>_ALLOW、SUBNET、ADMIN_USER" {
    fx host-a; fx host-b allow_groups="grp-a"
    printf 'SUBNET=192.0.2.0/24\nADMIN_USER=admin-user\nNAS=192.0.2.10\nCLASS_cluster_ALLOW=grp-a,grp-b\nCLASS_jump_ALLOW=grp-a\n' > "$T/onboard.conf"
    run f --config "$T/onboard.conf" --hosts host-a:cluster,host-b:jump
    echo "$output"
    [ "$status" -eq 0 ]
    run f --config "$T/onboard.conf" --hosts host-a:cluster,host-b:cluster
    [ "$status" -eq 2 ]
    grep -q 'host-b.*可登入群組' <<< "$output"
}

@test "fleet:--config 讀得進 onboard.conf.example(含 CLASS_field_OFFLINE_DAYS 這種有底線的鍵)" {
    fx host-a
    run f --config /repo/onboard/onboard.conf.example --hosts host-a:field
    echo "$output"
    ! grep -q '格式不對' <<< "$output" || false
    [ "$status" -eq 0 ] || [ "$status" -eq 2 ]
}

@test "fleet:--nas 時校時來源與 syslog 轉送要是 NAS" {
    fx host-a time="chrony 198.51.100.5" rsyslog="active 198.51.100.5"
    run std host-a --nas 192.0.2.10
    echo "$output"
    [ "$status" -eq 2 ]
    grep -q 'host-a.*校時' <<< "$output"
    grep -q 'host-a.*syslog' <<< "$output"
}

@test "fleet:連不上的主機標示出來,結束碼 3" {
    fx host-a
    run std host-a,host-x
    echo "$output"
    [ "$status" -eq 3 ]
    grep -q '^| host-x | 連不上' <<< "$output"
    grep -q '^| host-a |' <<< "$output"
}

@test "fleet:--ssh-opt、--identity 傳給 ssh" {
    fx host-a
    run std host-a --ssh-opt StrictHostKeyChecking=no --identity /k/id
    [ "$status" -eq 0 ]
    calls | grep -q -- '-o StrictHostKeyChecking=no'
    calls | grep -q -- '-i /k/id'
}

@test "fleet:--dry-run 只印出要執行的指令,不連線" {
    run std host-a,host-b --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"host-a"* ]]
    [ -z "$(calls)" ]
}

@test "fleet:值裡的 | 不會弄壞表格" {
    fx host-a failed="a|b.service"
    run std host-a
    grep -q 'a\\|b.service' <<< "$output"
}

@test "fleet here:在本機收集,偏差項目照實輸出" {
    stub systemctl 'case "$*" in *--failed*) echo "fwupd-refresh.service loaded failed failed x";; is-active*) echo active;; esac'
    stub chronyc 'echo "^* 192.0.2.10 3 6 377 1 +1us[+1us] +/- 1ms"'
    stub ss 'echo "LISTEN 0 4096 *:9100 *:*"'
    stub findmnt 'echo "/mnt/nas/homes"'
    useradd -m -u 5000 -s /bin/bash -G sudo admin-user
    useradd -m -u 1001 -s /bin/bash bob
    mkdir -p /home/admin-user/.ssh /home/old-admin /etc/sssd /etc/rsyslog.d
    echo 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeFakeFakeFakeFakeFakeFakeFakeFakeFakeFake test' > /home/admin-user/.ssh/authorized_keys
    printf 'Match User admin-user\n    AuthenticationMethods publickey\n    PasswordAuthentication no\n    KbdInteractiveAuthentication no\nMatch User admin-user Address *,!192.0.2.0/24\n    DenyUsers admin-user\n' > /etc/ssh/sshd_config.d/50-admin-user.conf
    printf '[domain/x]\nsimple_allow_groups = grp-a,grp-b\n' > /etc/sssd/sssd.conf
    printf '*.* action(type="omfwd" target="192.0.2.10" port="514" protocol="tcp")\n' > /etc/rsyslog.d/90-nas-syslog.conf
    printf 'admin-user ALL=(ALL) NOPASSWD: ALL\nghost ALL=(ALL) ALL\n' > /etc/sudoers.d/90-fleet
    echo 'old-admin:100000:65536' >> /etc/subuid
    echo 'old-admin:100000:65536' >> /etc/subgid
    run f here --admin admin-user --subnet 192.0.2.0/24
    echo "$output"
    [ "$status" -eq 0 ]
    grep -Eq '^FLEET:users=(.*,)?admin-user,bob(,.*)?$' <<< "$output"
    grep -qx 'FLEET:admin_uid=5000' <<< "$output"
    grep -q '^FLEET:admin_groups=.*sudo' <<< "$output"
    grep -qx 'FLEET:sshd_in=publickey' <<< "$output"
    grep -qx 'FLEET:sshd_out=deny' <<< "$output"
    grep -q '^FLEET:sudo_nopasswd=.*90-fleet' <<< "$output"
    grep -qx 'FLEET:sudo_missing=%admin,ghost' <<< "$output"
    grep -qx 'FLEET:allow_groups=grp-a,grp-b' <<< "$output"
    grep -qx 'FLEET:mounts=/mnt/nas/homes' <<< "$output"
    grep -qx 'FLEET:rsyslog=active 192.0.2.10' <<< "$output"
    grep -qx 'FLEET:time=chrony 192.0.2.10' <<< "$output"
    grep -qx 'FLEET:exporters=9100' <<< "$output"
    grep -qx 'FLEET:failed=fwupd-refresh.service' <<< "$output"
    grep -q '^FLEET:subid_orphans=.*old-admin' <<< "$output"
    grep -qx 'FLEET:home_orphans=/home/old-admin' <<< "$output"
    grep -qx "FLEET:keys_sha=$(sha256sum /home/admin-user/.ssh/authorized_keys | cut -c1-64)" <<< "$output"
    grep -qx "FLEET:dropin_sha=$(sha256sum /etc/ssh/sshd_config.d/50-admin-user.conf | cut -c1-64)" <<< "$output"
}

@test "fleet here:只讀,不改檔案" {
    stub systemctl; stub chronyc; stub ss; stub findmnt
    useradd -m -u 5000 -s /bin/bash admin-user
    touch "$T/mark"; sleep 1
    run f here --admin admin-user --subnet 192.0.2.0/24
    [ "$status" -eq 0 ]
    [ -z "$(find /etc /home /var /root -xdev -newer "$T/mark" 2>/dev/null)" ]
}

@test "fleet:不是 root 而且有終端機時用 ssh -t,sudo 的提示看得到,回來的 \\r 會去掉" {
    fx host-a
    echo 1000 > "$T/hosts/host-a.uid"
    cat > "$T/bin/ssh" <<STUB
#!/bin/bash
echo "ssh \$*" >> "$T/log/calls"
h=""
for a in "\$@"; do n="\${a#*@}"; [ -f "$T/hosts/\$n" ] && { h="\$n"; break; }; done
case "\$*" in
    *"id -u"*) cat "$T/hosts/\$h.uid" ;;
    "-t "*) printf '[sudo] password for alice: '; sleep 0.2; printf '\\r\\n'; sed 's/\$/\r/' "$T/hosts/\$h" ;;
    *) exit 1 ;;
esac
STUB
    chmod +x "$T/bin/ssh"
    run script -qec "bash /repo/onboard/fleet.sh --hosts host-a --admin admin-user --subnet 192.0.2.0/24 --login alice" /dev/null </dev/null
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"[sudo] password for alice:"* ]]
    [[ "$output" == *"沒有偏差"* ]]
    calls | grep -q -- '-t .*alice@host-a sudo bash -c'
}

@test "fleet here:NAS 資料夾是 automount,先觸發再用 findmnt -T 檢查" {
    stub systemctl; stub chronyc; stub ss
    stub findmnt 'case "$*" in *"-T /mnt/nas/homes"*) echo "/mnt/nas/homes 192.0.2.10:/homes nfs4";; *-T*) exit 1;; *) exit 0;; esac'
    useradd -m -u 5000 -s /bin/bash admin-user
    printf '# BEGIN nas-folders\n192.0.2.10:/homes /mnt/nas/homes nfs4 _netdev,x-systemd.automount 0 0\n192.0.2.10:/share /mnt/nas/share nfs4 _netdev,x-systemd.automount 0 0\n# END nas-folders\n' >> /etc/fstab
    run f here --admin admin-user --subnet 192.0.2.0/24
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'FLEET:mounts=/mnt/nas/homes' <<< "$output"
    grep -qx 'FLEET:mounts_missing=/mnt/nas/share' <<< "$output"
}

@test "fleet:fstab 有但沒有掛載的 NAS 資料夾列為偏差" {
    fx host-a mounts_missing=/mnt/nas/share
    run std host-a
    echo "$output"
    [ "$status" -eq 2 ]
    grep -q 'host-a.*/mnt/nas/share' <<< "$(sed -n '/偏差清單/,$p' <<< "$output")"
}

sshd_box() {
    stub systemctl; stub chronyc; stub ss; stub findmnt
    useradd -m -u 5000 -s /bin/bash -G sudo admin-user
    printf 'Match User admin-user\n    AuthenticationMethods publickey\n    PasswordAuthentication no\n    KbdInteractiveAuthentication no\nMatch User admin-user Address *,!192.0.2.0/24\n    DenyUsers admin-user\n' > /etc/ssh/sshd_config.d/50-admin-user.conf
}
sshd_in() {
    printf '%s\n' "$@" > /etc/ssh/sshd_config.d/10-test.conf
    f here --admin admin-user --subnet 192.0.2.0/24 | sed -n 's/^FLEET:sshd_in=//p'
}

@test "fleet here:AllowUsers/DenyUsers 照 sshd 的 * ? 萬用字元比對" {
    sshd_box
    [ "$(sshd_in 'AllowUsers adm*')" = publickey ]
    [ "$(sshd_in 'AllowUsers admin?user')" = publickey ]
    [ "$(sshd_in 'AllowUsers adm*@192.0.2.0/24')" = publickey ]
    [ "$(sshd_in 'AllowUsers admin.user')" = deny ]
    [ "$(sshd_in 'AllowUsers adm')" = deny ]
    [ "$(sshd_in 'DenyUsers admin?user')" = deny ]
}

@test "fleet here:AllowGroups/DenyGroups 也照管理帳號的群組判斷" {
    sshd_box
    [ "$(sshd_in 'AllowGroups s*')" = publickey ]
    [ "$(sshd_in 'AllowGroups nobody-group')" = deny ]
    [ "$(sshd_in 'AllowGroups su.o')" = deny ]
    [ "$(sshd_in 'DenyGroups sudo')" = deny ]
}

@test "fleet here:admin 群組不存在時 %admin 也算不存在的群組" {
    sshd_box
    ! getent group admin || false
    run f here --admin admin-user --subnet 192.0.2.0/24
    grep -q '^FLEET:sudo_missing=.*%admin' <<< "$output"
    groupadd admin
    run f here --admin admin-user --subnet 192.0.2.0/24
    groupdel admin
    ! grep -q '^FLEET:sudo_missing=.*%admin' <<< "$output" || false
}

@test "fleet here:含空白的群組名(反斜線或雙引號)不會被切斷" {
    sshd_box
    printf '%%lab\\ users ALL=(ALL) ALL\n"%%lab people" ALL=(ALL) ALL\n' > /etc/sudoers.d/90-fleet
    run f here --admin admin-user --subnet 192.0.2.0/24
    echo "$output"
    line="$(grep '^FLEET:sudo_missing=' <<< "$output")"
    [[ "$line" == *"%lab users"* ]]
    [[ "$line" == *"%lab people"* ]]
    [[ "$line" != *'%lab\'* ]]
    [[ "$line" != *'"'* ]]
}

@test "fleet:setup 因為不在容器裡跳過時,teardown 不動真實的檔案" {
    echo '# fleet-sentinel' >> /etc/sudoers
    echo '# fleet-sentinel' >> /etc/fstab
    useradd -M -s /usr/sbin/nologin bob
    mkdir -p /home/old-admin
    before="$(sha256sum /etc/sudoers /etc/fstab /etc/subuid /etc/subgid 2>/dev/null)"
    ( unset T SETUP_DONE; FLEET_DOCKERENV=/nonexistent-dockerenv; setup ) || true
    ( unset T SETUP_DONE; teardown ) || true
    [ "$(sha256sum /etc/sudoers /etc/fstab /etc/subuid /etc/subgid 2>/dev/null)" = "$before" ]
    getent passwd bob
    [ -d /home/old-admin ]
}

@test "fleet:類別打錯時連線前就停止,結束碼 1" {
    fx host-a
    printf 'SUBNET=192.0.2.0/24\nADMIN_USER=admin-user\nCLASS_gpu_ALLOW=grp-a\n' > "$T/onboard.conf"
    run f --config "$T/onboard.conf" --hosts host-a:gpuu
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"gpuu"* ]]
    [ -z "$(calls)" ]
    run f --config "$T/onboard.conf" --hosts host-a:gpuu --dry-run
    [ "$status" -eq 1 ]
}

sudo_here() {
    sshd_box
    useradd -M -s /usr/sbin/nologin bob
    printf '%s\n' "$@" > /etc/sudoers.d/90-fleet
    visudo -c -f /etc/sudoers.d/90-fleet >/dev/null
    f here --admin admin-user --subnet 192.0.2.0/24
}

@test "fleet here:#uid 寫法的 sudoers 規則會檢查 NOPASSWD 與不存在的 uid" {
    out="$(sudo_here '#5000 ALL=(ALL) NOPASSWD: ALL' '#5999 ALL=(ALL) ALL')"
    echo "$out"
    grep -q '^FLEET:sudo_nopasswd=.*#5000' <<< "$out"
    grep -q '^FLEET:sudo_missing=.*#5999' <<< "$out"
    ! grep -q '^FLEET:sudo_missing=.*#5000' <<< "$out" || false
}

@test "fleet here:逗號後有空白的帳號清單每個名字都檢查" {
    out="$(sudo_here 'bob, ghost2 ALL=(ALL) ALL')"
    echo "$out"
    grep -q '^FLEET:sudo_missing=.*ghost2' <<< "$out"
}

@test "fleet here:Defaults 的 ! 後面有空白也算 !authenticate" {
    out="$(sudo_here 'Defaults:bob ! authenticate')"
    echo "$out"
    grep -q '^FLEET:sudo_nopasswd=.*authenticate' <<< "$out"
}

@test "fleet here:以反斜線結尾的註解不會吃掉下一行" {
    out="$(sudo_here '# note \' 'bob ALL=(ALL) NOPASSWD: ALL')"
    echo "$out"
    grep -q '^FLEET:sudo_nopasswd=.*bob ALL' <<< "$out"
}

@test "fleet:--nas 是名稱時,用解析出來的位址比對校時來源與 syslog 轉送" {
    stub getent 'case "$*" in "ahostsv4 nas.example.test") echo "192.0.2.10      STREAM nas.example.test";; *) exec /usr/bin/getent "$@";; esac'
    fx host-a time="chrony 192.0.2.10" rsyslog="active 192.0.2.10"
    fx host-b time="chrony 192.0.2.10" rsyslog="active nas.example.test"
    run std host-a,host-b --nas nas.example.test
    echo "$output"
    [ "$status" -eq 0 ]
    fx host-a time="chrony 192.0.2.10,198.51.100.5"
    run std host-a --nas nas.example.test
    [ "$status" -eq 2 ]
    grep -q 'host-a.*校時' <<< "$output"
}

@test "fleet here:chrony 只算已選用或可合併的來源(^* ^+)" {
    stub systemctl; stub ss; stub findmnt
    stub chronyc 'printf "%s\n" "MS Name/IP address Stratum" "^? 198.51.100.7 0 6 0 - +0ns[+0ns] +/- 0ns" "^x 203.0.113.9 2 6 377 1 +1us[+1us] +/- 1ms" "^* 192.0.2.10 3 6 377 1 +1us[+1us] +/- 1ms" "^+ 192.0.2.11 3 6 377 1 +1us[+1us] +/- 1ms"'
    useradd -m -u 5000 -s /bin/bash admin-user
    run f here --admin admin-user --subnet 192.0.2.0/24
    echo "$output"
    grep -qx 'FLEET:time=chrony 192.0.2.10,192.0.2.11' <<< "$output"
    stub chronyc 'echo "^? 192.0.2.10 0 6 0 - +0ns[+0ns] +/- 0ns"'
    run f here --admin admin-user --subnet 192.0.2.0/24
    grep -qx 'FLEET:time=' <<< "$output"
}

@test "fleet:主機名稱或 --login 以 - 開頭時停止,ssh 的目的地前面有 --" {
    fx host-a
    run std -oProxyCommand=x
    [ "$status" -eq 1 ]
    run std host-a --login -oProxyCommand=x
    [ "$status" -eq 1 ]
    [ -z "$(calls)" ]
    run std host-a
    [ "$status" -eq 0 ]
    calls | grep -q -- '-- host-a id -u'
    calls | grep -q -- '-- host-a bash -s'
}

@test "fleet:使用者給的 --ssh-opt 排在預設的 ConnectTimeout 前面" {
    fx host-a
    run std host-a --ssh-opt ConnectTimeout=3
    [ "$status" -eq 0 ]
    calls | grep -q -- '-o ConnectTimeout=3 .*-o ConnectTimeout=10'
}

@test "fleet:重複的主機停止" {
    fx host-a
    run std host-a,host-a
    [ "$status" -eq 1 ]
    [[ "$output" == *"重複"* ]]
    [ -z "$(calls)" ]
}

@test "fleet:--subnet 不接受大於 255、/0、前導 0" {
    for s in 192.0.2.256/24 0.0.0.0/0 192.0.02.0/24; do
        run f --hosts host-a --admin admin-user --subnet "$s"
        echo "$s $status"
        [ "$status" -eq 1 ]
    done
}

multi_ssh() {
    { printf '#!/bin/bash\n'
      cat <<'STUB'
h=""
for a in "$@"; do n="${a#*@}"; [ -f "$T/hosts/$n" ] && { h="$n"; break; }; done
echo "ssh $*" >> "$T/log/calls"
[ -n "$h" ] || { echo "ssh: Could not resolve hostname" >&2; exit 255; }
meet="$h"
STUB
      meet_code
      cat <<'STUB'
case "$*" in
    *"id -u"*) cat "$T/hosts/$h.uid" 2>/dev/null || echo 0 ;;
    *"sudo -S"*)
        IFS= read -r p
        echo "$h" >> "$T/log/sudo"
        [ "$p" = good ] || { echo "MH-ASKEDSorry" >&2; exit 1; }
        if [[ "$*" == *MH-ASKED* ]]; then echo MH-ASKED >&2; else cat "$T/hosts/$h"; fi ;;
    *) [ ! -e "$T/hang" ] || { : > "$T/started"; exec sleep 60; }; cat > /dev/null; cat "$T/hosts/$h" ;;
esac
STUB
    } > "$T/bin/ssh"
    chmod +x "$T/bin/ssh"
}
pty_fleet() {
    local q; q="$(printf '%q ' bash /repo/onboard/fleet.sh --admin admin-user --subnet 192.0.2.0/24 --login alice "${@:2}")"
    run bash -c '{ sleep 2; printf "%s\n" "$1"; sleep 4; } | script -qec "$2" /dev/null' _ "$1" "$q"
}

@test "fleet 多台:同時收集,表格照輸入順序" {
    fx host-a; fx host-b; multi_ssh; mkdir "$T/meet"
    run std host-b,host-a --jobs 2
    echo "$output"
    [ "$status" -eq 0 ]
    [ -e "$T/overlap" ]
    [ "$(grep -oE '^\| host-[ab]' <<< "$output" | tr -d '\n')" = '| host-b| host-a' ]
}

@test "fleet 多台:一台連不上其他照做,標準輸出只有報告,標準錯誤有重跑指令" {
    fx host-a; fx host-b; multi_ssh
    run bash -c 'bash /repo/onboard/fleet.sh --hosts host-a,host-x,host-b --admin admin-user --subnet 192.0.2.0/24 2> "$T/err"'
    echo "$output"; cat "$T/err"
    [ "$status" -eq 3 ]
    [[ "${lines[0]}" == '# 多台主機一致性稽核'* ]]
    ! grep -q 重跑 <<< "$output" || false
    grep -q '^| host-x | 連不上' <<< "$output"
    grep -q '^| host-b | Ubuntu' <<< "$output"
    [ "$(cat "$(retry_list "$(cat "$T/err")")")" = 'host-x host-x' ]
    grep -A1 只重跑 "$T/err" | grep -q -- '--admin admin-user'
    grep -q '^成功 2 台，失敗 1 台，未執行 0 台' "$T/err"
    grep -q '^host-x .*連不上' "$T/err"
}

@test "fleet --hosts-file:支援類別與 SSH 目標,單台不載入共用模組" {
    fx host-a; fx real-b
    printf 'ADMIN_USER=admin-user\nSUBNET=192.0.2.0/24\nCLASS_gpu_ALLOW=grp-a,grp-b\n' > "$T/conf"
    printf '# x\nhost-a:gpu\nhost-b real-b\n' > "$T/list"
    run f --config "$T/conf" --hosts-file "$T/list"
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep -q -- '-- real-b'
    run std host-a
    [ "$status" -eq 0 ]
    [[ "$output" != *開始* ]]
}

@test "fleet 多台:密碼只問一次,每台都用同一個密碼" {
    fx host-a; fx host-b; echo 1000 > "$T/hosts/host-a.uid"; echo 1000 > "$T/hosts/host-b.uid"; multi_ssh
    printf '#!/bin/bash\nenv >> "%s/log/stty-env"\nexec %s "$@"\n' "$T" "$(command -v stty)" > "$T/bin/stty"
    chmod +x "$T/bin/stty"
    export mh_value=x mh_part=x SUDO_PW=x
    pty_fleet good --hosts host-a,host-b
    echo "$output"
    [ "$status" -eq 0 ]
    [ -s "$T/log/stty-env" ]
    ! grep -Eq '=good$' "$T/log/stty-env" || false
    [ "$(grep -o 'sudo 密碼' <<< "$output" | wc -l)" -eq 1 ]
    grep -q '^| host-b | Ubuntu' <<< "$(tr -d '\r' <<< "$output")"
    ! calls | grep -q good || false
}

@test "fleet 多台:密碼錯誤只試一台,其他不試" {
    fx host-a; fx host-b; fx host-c
    for h in a b c; do echo 1000 > "$T/hosts/host-$h.uid"; done
    multi_ssh
    pty_fleet bad --hosts host-a,host-b,host-c
    echo "$output"
    [ "$status" -eq 3 ]
    [ "$(cat "$T/log/sudo")" = host-a ]
    [[ "$output" == *"host-b:沒有收集"* ]]
    [[ "$output" == *"成功 0 台，失敗 1 台，未執行 2 台"* ]]
}

@test "fleet 多台:全部成功也在標準錯誤列總數,單台不列" {
    fx host-a; fx host-b; multi_ssh
    run bash -c 'bash /repo/onboard/fleet.sh --hosts host-a,host-b --admin admin-user --subnet 192.0.2.0/24 2> "$T/err"'
    echo "$output"; cat "$T/err"
    [ "$status" -eq 0 ]
    grep -q '^成功 2 台，失敗 0 台，未執行 0 台' "$T/err"
    ! grep -q '台，失敗' <<< "$output" || false
    run std host-a
    echo "$output"
    [ "$status" -eq 0 ]
    ! grep -q '台，失敗' <<< "$output" || false
}

@test "fleet 多台:中斷時停下自己的連線,結束碼 130" {
    fx host-a; fx host-b; multi_ssh; : > "$T/hang"
    setsid --fork bash -c 'bash -c "trap - INT; exec bash /repo/onboard/fleet.sh --hosts host-a,host-b --admin admin-user --subnet 192.0.2.0/24" & echo $! > "$T/pid"; wait $!; echo $? > "$T/rc"' > "$T/out" 2>&1 3>&-
    await "$T/started"
    kill -TERM "$(cat "$T/pid")"
    await "$T/rc"; sleep 0.3
    cat "$T/out"
    [ "$(cat "$T/rc")" = 143 ]
    ! pgrep -f '^sleep 60$' || false
}
