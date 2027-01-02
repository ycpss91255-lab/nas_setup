#!/usr/bin/env bats

load helper

setup() {
    common_setup
    stub systemctl
    ssh-keygen -q -t ed25519 -N '' -C field-key -f "$T/key"
    ssh-keygen -q -t ed25519 -N '' -C other-key -f "$T/other"
    ssh-keygen -q -t ed25519 -N '' -C admin-key -f "$T/admin"
    cp -a /etc/ssh/sshd_config "$T/sshd_config.orig"
    bash /repo/onboard/admin-account.sh here --user opsadmin --pubkey "$T/admin.pub" --subnet 192.0.2.0/24 >/dev/null 2>&1
    setup_done
}
teardown() {
    setup_ok || return 0
    for u in fieldop opsadmin acme-admin acme-dep oldadm olddep admin wheel; do userdel -r "$u" 2>/dev/null || true; done
    groupdel docker 2>/dev/null || true
    for u in fieldop acme-admin acme-dep oldadm olddep admin wheel; do groupdel "$u" 2>/dev/null || true; done
    rm -f /var/lib/systemd/linger/fieldop /etc/ssh/sshd_config.d/*field-account* /var/lib/systemd/linger/acme-dep /var/lib/systemd/linger/olddep /etc/ssh/sshd_config.d/50-opsadmin.conf* /etc/ssh/sshd_config.d/10-test.conf
    restore "$T/sshd_config.orig" /etc/ssh/sshd_config
    common_teardown
}
s() { local c="$1"; shift; bash /repo/onboard/field-account.sh "$c" --role "${ROLE:-admin}" "$@"; }
new() { s add --user fieldop --pubkey "$T/key.pub" "$@"; }
eff() { /usr/sbin/sshd -T -C "user=$1,host=h,addr=$2" | grep -i "^$3 "; }
DROP=/etc/ssh/sshd_config.d/60-field-account-fieldop.conf
snapshot() {
    cat /etc/passwd /etc/group /etc/shadow /etc/gshadow /etc/subuid /etc/subgid
    ls /home /etc/ssh/sshd_config.d
    /usr/sbin/sshd -T -C user=opsadmin,host=h,addr=192.0.2.5
    /usr/sbin/sshd -T -C user=opsadmin,host=h,addr=198.51.100.5
    cat /home/opsadmin/.ssh/authorized_keys
}

@test "field-account admin:建立本機帳號,有 sudo 與 docker,和管理帳號一致" {
    groupadd docker
    usermod -aG docker opsadmin
    run new
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(id -u fieldop)" -ge 5000 ]
    [ "$(id -nG fieldop | tr ' ' '\n' | grep -vx fieldop | sort)" = "$(id -nG opsadmin | tr ' ' '\n' | grep -vx opsadmin | sort)" ]
    [ "$(getent passwd fieldop | cut -d: -f5)" = lab-field-admin ]
}

@test "field-account admin:只收自己的 key,任何網段都可以" {
    new
    for a in 192.0.2.5 198.51.100.5 203.0.113.7; do
        eff fieldop "$a" authenticationmethods | grep -qx 'authenticationmethods publickey'
        eff fieldop "$a" passwordauthentication | grep -qx 'passwordauthentication no'
        eff fieldop "$a" authorizedkeysfile | grep -qx 'authorizedkeysfile .ssh/authorized_keys'
        ! eff fieldop "$a" denyusers || false
    done
    [ "$(cat /home/fieldop/.ssh/authorized_keys)" = "$(cat "$T/key.pub")" ]
    [ "$(stat -c '%a %U' /home/fieldop/.ssh/authorized_keys)" = "600 fieldop" ]
}

@test "field-account admin:重跑換 key,舊 key 不留" {
    new
    s add --user fieldop --pubkey "$T/other.pub"
    [ "$(cat /home/fieldop/.ssh/authorized_keys)" = "$(cat "$T/other.pub")" ]
}

@test "field-account admin:不改管理帳號與其他帳號的 sshd 設定" {
    probe="$(/usr/sbin/sshd -T -C user=someone,host=h,addr=198.51.100.5)"
    new
    [ "$(/usr/sbin/sshd -T -C user=someone,host=h,addr=198.51.100.5)" = "$probe" ]
    eff opsadmin 198.51.100.5 denyusers | grep -qw opsadmin
    [ "$(cat /home/opsadmin/.ssh/authorized_keys)" = "$(cat "$T/admin.pub")" ]
}

@test "field-account admin:名稱是別人的帳號時拒絕,什麼都不改" {
    before="$(snapshot)"
    for u in opsadmin root; do
        run s add --user "$u" --pubkey "$T/key.pub"
        [ "$status" -ne 0 ]
    done
    [ "$(snapshot)" = "$before" ]
}

@test "field-account admin:名稱是目錄帳號時拒絕" {
    stub getent 'if [ "$1 $2" = "passwd fieldop" ]; then echo "fieldop:x:1000001:1000001::/home/fieldop:/bin/bash"; exit 0; fi; exec /usr/bin/getent "$@"'
    run new
    [ "$status" -ne 0 ]
    [[ "$output" == *"目錄帳號"* ]]
    [ ! -e "$DROP" ]
}

@test "field-account admin:sshd 有全域拒絕時停下,不建帳號、不留設定" {
    printf 'DenyUsers fieldop\n' > /etc/ssh/sshd_config.d/10-test.conf
    run new
    [ "$status" -ne 0 ]
    ! id fieldop 2>/dev/null || false
    [ ! -e "$DROP" ]
}

@test "field-account admin:--password-file 設密碼,檔案權限不是 600 時拒絕" {
    printf 'Test-pw-1234\n' > "$T/pw"; chmod 644 "$T/pw"
    run new --password-file "$T/pw"
    [ "$status" -ne 0 ]
    ! id fieldop 2>/dev/null || false
    chmod 600 "$T/pw"
    run new --password-file "$T/pw"
    [ "$status" -eq 0 ]
    [ "$(passwd -S fieldop | awk '{print $2}')" = P ]
    [[ "$output" != *Test-pw-1234* ]]
}

@test "field-account admin:--dry-run 不改任何東西" {
    before="$(snapshot)"
    run new --dry-run
    [ "$status" -eq 0 ]
    [ "$(snapshot)" = "$before" ]
}

@test "field-account admin:check 通過與各種不通過" {
    printf 'Test-pw-1234\n' > "$T/pw"; chmod 600 "$T/pw"
    run s check --user fieldop
    [ "$status" -ne 0 ]
    new --password-file "$T/pw"
    run s check --user fieldop --pubkey "$T/key.pub"
    echo "$output"
    [ "$status" -eq 0 ]
    run s check --user fieldop --pubkey "$T/other.pub"
    [ "$status" -ne 0 ]
    gpasswd -d fieldop sudo
    run s check --user fieldop
    [ "$status" -ne 0 ]
    run s check --user opsadmin
    [ "$status" -ne 0 ]
}

@test "field-account admin:建立後才裝 docker,check 仍和管理帳號的 check 一致,不算失敗" {
    printf 'Test-pw-1234\n' > "$T/pw"; chmod 600 "$T/pw"
    new --password-file "$T/pw"
    groupadd docker
    run s check --user fieldop
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "field-account admin:沒有帳號但家目錄已存在時拒絕,不沿用裡面的檔案" {
    mkdir -p /home/fieldop
    echo 'echo planted' > /home/fieldop/.profile
    run new
    rm -rf /home/fieldop
    [ "$status" -ne 0 ]
    ! id fieldop 2>/dev/null || false
    [ ! -e "$DROP" ]
}

@test "field-account admin:check 在還沒有密碼時不通過" {
    new </dev/null
    run s check --user fieldop
    [ "$status" -ne 0 ]
    [[ "$output" == *"密碼"* ]]
}

@test "field-account admin:remove 後和建立前完全一樣,可以重跑" {
    before="$(snapshot)"
    new
    run s remove --user fieldop
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(snapshot)" = "$before" ]
    run s remove --user fieldop
    [ "$status" -eq 0 ]
}

@test "field-account admin:remove 不動不是它建立的帳號" {
    before="$(snapshot)"
    run s remove --user opsadmin
    [ "$status" -ne 0 ]
    [ "$(snapshot)" = "$before" ]
}

@test "field-account admin:不能用自己的帳號移除自己" {
    new
    SUDO_USER=fieldop run s remove --user fieldop
    [ "$status" -ne 0 ]
    id fieldop
}

remote_stub() {
    stub ssh 'h=""; for a in "$@"; do case "$a" in *host-*) h="$a"; break ;; esac; done
cmd="${@: -1}"
case "$cmd" in
    *mktemp*) echo /tmp/field-account.abc123 ;;
    *"tar -xf"*|"umask 077; cat > "*) cat >/dev/null ;;
    *"sudo -S"*) in="$(cat)"; echo "$h stdin=$in" >> "'"$T"'/log/sudo"; [[ "$h" != *host-b* ]] || exit 1 ;;
esac'
    printf 'sudo-secret\n' > "$T/sudo"; chmod 600 "$T/sudo"
}

@test "field-account admin:多台同時跑,一台失敗不影響其他台,列出總數" {
    remote_stub
    run s add --host host-a --host host-b --host host-c --login opsadmin --sudo-pw-file "$T/sudo" --user fieldop --pubkey "$T/key.pub"
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(grep -c 'stdin=sudo-secret' "$T/log/sudo")" -eq 3 ]
    [[ "$output" == *"共 3 台,成功 2,失敗 1:host-b"* ]]
    ! calls | grep -q sudo-secret || false
    [ "$(calls | grep -c 'rm -rf /tmp/field-account.abc123')" -eq 3 ]
}

@test "field-account admin:多台時沒給 --sudo-pw-file 就停下,不連線" {
    remote_stub
    run s check --host host-a --host host-b --user fieldop
    [ "$status" -ne 0 ]
    [[ "$output" == *"--sudo-pw-file"* ]]
    [ -z "$(calls | grep '^ssh' || true)" ]
}

deploy_stubs() {
    stub loginctl 'mkdir -p /var/lib/systemd/linger; case "$1" in enable-linger) : > "/var/lib/systemd/linger/$2" ;; disable-linger) rm -f "/var/lib/systemd/linger/$2" ;; esac'
    stub dockerd-rootless.sh
    stub docker 'case "$*" in info*) echo "[name=rootless]" ;; esac'
    chmod 755 "$T" "$T/bin"; chmod 777 "$T/log"; : > "$T/log/calls"; chmod 666 "$T/log/calls"
    export ROLE=deploy
}

@test "field-account deploy:無 sudo、不進 docker 群組、linger、rootless docker unit" {
    deploy_stubs
    groupadd docker
    run new
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(id -nG fieldop)" = fieldop ]
    [ "$(getent passwd fieldop | cut -d: -f5)" = lab-field-deploy ]
    [ -e /var/lib/systemd/linger/fieldop ]
    u=/home/fieldop/.config/systemd/user
    grep -qx "ExecStart=$T/bin/dockerd-rootless.sh" "$u/docker.service"
    [ "$(readlink "$u/default.target.wants/docker.service")" = ../docker.service ]
    [ "$(stat -c %U "$u/docker.service")" = fieldop ]
    grep -q '^fieldop:' /etc/subuid
    grep -q '^fieldop:' /etc/subgid
    calls | grep -q "^docker context use rootless"
}

@test "field-account deploy:SSH 只收 key,任何網段,不影響管理帳號" {
    deploy_stubs
    new
    for a in 192.0.2.5 198.51.100.5; do
        eff fieldop "$a" passwordauthentication | grep -qx 'passwordauthentication no'
        ! eff fieldop "$a" denyusers || false
    done
    [ "$(cat /home/fieldop/.ssh/authorized_keys)" = "$(cat "$T/key.pub")" ]
    eff opsadmin 198.51.100.5 denyusers | grep -qw opsadmin
}

@test "field-account deploy:不給 key 也能建立,不接受 --password-file" {
    deploy_stubs
    run s add --user fieldop </dev/null
    [ "$status" -eq 0 ]
    [[ "$output" == *"passwd fieldop"* ]]
    [ ! -s /home/fieldop/.ssh/authorized_keys ]
    printf 'x\n' > "$T/pw"; chmod 600 "$T/pw"
    run s add --user fieldop --password-file "$T/pw"
    [ "$status" -ne 0 ]
}

@test "field-account deploy:check 通過;進了 sudo 或 docker 群組、沒 linger 時不通過" {
    deploy_stubs
    groupadd docker
    new
    run s check --user fieldop --pubkey "$T/key.pub"
    echo "$output"
    [ "$status" -eq 0 ]
    for g in sudo docker; do
        gpasswd -a fieldop "$g"
        run s check --user fieldop
        [ "$status" -ne 0 ]
        gpasswd -d fieldop "$g"
    done
    rm /var/lib/systemd/linger/fieldop
    run s check --user fieldop
    [ "$status" -ne 0 ]
}

@test "field-account deploy:只接受 publickey 一種驗證方式" {
    deploy_stubs
    new
    eff fieldop 198.51.100.5 authenticationmethods | grep -qx 'authenticationmethods publickey'
}

@test "field-account deploy:帳號已在 sudo 或 docker 群組時,重跑 add 不回報成功" {
    deploy_stubs
    groupadd docker
    new
    for g in sudo docker; do
        gpasswd -a fieldop "$g"
        run new
        [ "$status" -ne 0 ]
        [[ "$output" == *"$g"* ]]
        gpasswd -d fieldop "$g"
    done
}

@test "field-account deploy:名稱是 sudo 規則會用到的群組名時拒絕" {
    deploy_stubs
    for u in admin wheel; do
        getent group "$u" >/dev/null && continue
        run s add --user "$u" --pubkey "$T/key.pub"
        echo "$output"
        [ "$status" -ne 0 ]
        ! id "$u" 2>/dev/null || false
        ! getent group "$u" >/dev/null || false
    done
}

@test "field-account:換一組帳號名稱,建新的、移除舊的,新的照常通過" {
    deploy_stubs
    printf 'Test-pw-1234\n' > "$T/pw"; chmod 600 "$T/pw"
    ROLE=admin s add --user oldadm --pubkey "$T/key.pub" --password-file "$T/pw"
    s add --user olddep --pubkey "$T/other.pub"
    ROLE=admin s add --user acme-admin --pubkey "$T/key.pub" --password-file "$T/pw"
    s add --user acme-dep --pubkey "$T/other.pub"
    ROLE=admin s remove --user oldadm
    s remove --user olddep
    ROLE=admin run s check --user acme-admin --pubkey "$T/key.pub"
    echo "$output"
    [ "$status" -eq 0 ]
    run s check --user acme-dep --pubkey "$T/other.pub"
    echo "$output"
    [ "$status" -eq 0 ]
    for u in acme-admin acme-dep; do
        grep -qx "Match User $u" "/etc/ssh/sshd_config.d/60-field-account-$u.conf"
    done
    for u in oldadm olddep; do
        ! id "$u" 2>/dev/null || false
        [ ! -e "/etc/ssh/sshd_config.d/60-field-account-$u.conf" ]
    done
}

@test "field-account deploy:remove 後和建立前完全一樣,關 linger" {
    deploy_stubs
    before="$(snapshot)"
    new
    run s remove --user fieldop
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(snapshot)" = "$before" ]
    [ ! -e /var/lib/systemd/linger/fieldop ]
}

@test "field-account:兩種角色不能互相覆蓋或移除" {
    deploy_stubs
    ROLE=admin new
    run s add --user fieldop --pubkey "$T/key.pub"
    [ "$status" -ne 0 ]
    run s remove --user fieldop
    [ "$status" -ne 0 ]
    id fieldop
}
