#!/usr/bin/env bats

load helper

setup() {
    common_setup
    stub systemctl
    ssh-keygen -q -t ed25519 -N '' -C test-key -f "$T/key"
    cp -a /etc/ssh/sshd_config "$T/sshd_config.orig"
    setup_done
}
teardown() {
    setup_ok || return 0
    userdel -r opsadmin 2>/dev/null || true
    groupdel docker 2>/dev/null || true
    rm -f /etc/ssh/sshd_config.d/50-opsadmin.conf* /etc/ssh/sshd_config.d/10-test.conf
    restore "$T/sshd_config.orig" /etc/ssh/sshd_config
    common_teardown
}
s() { bash /repo/onboard/admin-account.sh "$@"; }
eff() { /usr/sbin/sshd -T -C "user=$1,host=h,addr=$2" | grep -i "^$3 "; }

@test "admin-account:建立帳號,UID 從 5000 起,在 sudo 群組" {
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24
    [ "$status" -eq 0 ]
    [ "$(id -u opsadmin)" -ge 5000 ]
    [ "$(id -g opsadmin)" = "$(id -u opsadmin)" ]
    id -nG opsadmin | grep -qw sudo
}

@test "admin-account:--uid 指定編號,已被使用時拒絕" {
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24 --uid 0
    [ "$status" -ne 0 ]
    useradd -u 5100 other5100
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24 --uid 5100
    userdel other5100
    [ "$status" -ne 0 ]
    ! id opsadmin 2>/dev/null
}

@test "admin-account:有 docker 群組時加入" {
    groupadd docker
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24
    [ "$status" -eq 0 ]
    id -nG opsadmin | grep -qw docker
}

@test "admin-account:authorized_keys 權限正確,重跑不重複" {
    s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24
    s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24
    f=/home/opsadmin/.ssh/authorized_keys
    [ "$(stat -c '%a %U' "$f")" = "600 opsadmin" ]
    [ "$(stat -c '%a %U' /home/opsadmin/.ssh)" = "700 opsadmin" ]
    [ "$(grep -c "$(cut -d' ' -f2 "$T/key.pub")" "$f")" -eq 1 ]
}

@test "admin-account:sshd 只接受 key,只接受網段內的連線" {
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24
    [ "$status" -eq 0 ]
    eff opsadmin 192.0.2.5 authenticationmethods | grep -qx 'authenticationmethods publickey'
    eff opsadmin 192.0.2.5 passwordauthentication | grep -qx 'passwordauthentication no'
    ! eff opsadmin 192.0.2.5 denyusers || false
    eff opsadmin 198.51.100.5 denyusers | grep -qw opsadmin
}

@test "admin-account:其他帳號的 sshd 設定不受影響" {
    before="$(/usr/sbin/sshd -T -C user=someone,host=h,addr=192.0.2.5)"
    s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24
    [ "$(/usr/sbin/sshd -T -C user=someone,host=h,addr=192.0.2.5)" = "$before" ]
}

@test "admin-account:sshd_config 沒有 Include 時停止,不建帳號" {
    sed -i '/^Include/d' /etc/ssh/sshd_config
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24
    [ "$status" -ne 0 ]
    [[ "$output" == *"Include"* ]]
    ! id opsadmin 2>/dev/null
}

@test "admin-account:sshd 設定有錯時還原 drop-in" {
    printf 'Match User opsadmin\n    PasswordAuthentication no\n' > /etc/ssh/sshd_config.d/50-opsadmin.conf
    printf 'BogusOption yes\n' > /etc/ssh/sshd_config.d/10-test.conf
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24
    [ "$status" -ne 0 ]
    [ "$(cat /etc/ssh/sshd_config.d/50-opsadmin.conf)" = "$(printf 'Match User opsadmin\n    PasswordAuthentication no')" ]
    ! calls | grep -q reload
}

@test "admin-account:參數不合規則時拒絕" {
    run s here --user 'bad name' --pubkey "$T/key.pub" --subnet 192.0.2.0/24
    [ "$status" -ne 0 ]
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0
    [ "$status" -ne 0 ]
    printf 'not a key\n' > "$T/bad.pub"
    run s here --user opsadmin --pubkey "$T/bad.pub" --subnet 192.0.2.0/24
    [ "$status" -ne 0 ]
}

@test "admin-account:--dry-run 不建帳號" {
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24 --dry-run
    [ "$status" -eq 0 ]
    ! id opsadmin 2>/dev/null || false
    [ ! -e /etc/ssh/sshd_config.d/50-opsadmin.conf ]
}

@test "admin-account:check 設定正確時成功,沒有帳號時失敗" {
    run s check --user opsadmin --subnet 192.0.2.0/24
    [ "$status" -ne 0 ]
    s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24
    run s check --user opsadmin --subnet 192.0.2.0/24
    [ "$status" -eq 0 ]
}

@test "admin-account:全域 AllowUsers 擋掉管理帳號時失敗" {
    printf 'AllowUsers someone\n' > /etc/ssh/sshd_config.d/10-test.conf
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"AllowUsers"* ]]
}

@test "admin-account:AllowUsers 有包含管理帳號時通過" {
    printf 'AllowUsers someone opsadmin\n' > /etc/ssh/sshd_config.d/10-test.conf
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "admin-account:AllowGroups 不含管理帳號的群組時失敗" {
    printf 'AllowGroups nobodygroup\n' > /etc/ssh/sshd_config.d/10-test.conf
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24
    [ "$status" -ne 0 ]
    [[ "$output" == *"AllowGroups"* ]]
}

@test "admin-account:DenyGroups 擋到管理帳號的群組時失敗" {
    printf 'DenyGroups sudo\n' > /etc/ssh/sshd_config.d/10-test.conf
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24
    [ "$status" -ne 0 ]
    [[ "$output" == *"DenyGroups"* ]]
}

@test "admin-account:DenyUsers 只有名稱相近的帳號時不算擋到" {
    printf 'DenyUsers opsadmin-old\n' > /etc/ssh/sshd_config.d/10-test.conf
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "admin-account:網段不是網路位址或是 /0 時拒絕" {
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.5/24
    [ "$status" -ne 0 ]
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 0.0.0.0/0
    [ "$status" -ne 0 ]
}

@test "admin-account:sshd -t 失敗時還原成這次執行前的內容,不是更早的備份" {
    printf 'Match User opsadmin\n    PasswordAuthentication no\n' > /etc/ssh/sshd_config.d/50-opsadmin.conf
    printf 'old\n' > "/etc/ssh/sshd_config.d/50-opsadmin.conf.bak-$(date +%Y%m%d)"
    printf '#!/bin/bash\nif [ "$1" = -t ]; then n=$(cat %s/n 2>/dev/null || echo 0); echo $((n+1)) > %s/n; [ "$n" -ge 1 ] && exit 1; fi\nexec /usr/sbin/sshd "$@"\n' "$T" "$T" > "$T/bin/sshd"; chmod +x "$T/bin/sshd"
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24
    [ "$status" -ne 0 ]
    [ "$(cat /etc/ssh/sshd_config.d/50-opsadmin.conf)" = "$(printf 'Match User opsadmin\n    PasswordAuthentication no')" ]
}

ok_with() {
    printf '%s\n' "$1" > /etc/ssh/sshd_config.d/10-test.conf
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24
    echo "$1 -> $status: $output"
}

@test "admin-account:AllowUsers/AllowGroups 大小寫不同時擋到(sshd 分大小寫)" {
    ok_with 'AllowUsers OPSADMIN'; [ "$status" -ne 0 ]
    userdel -r opsadmin 2>/dev/null || true; groupdel opsadmin 2>/dev/null || true
    ok_with 'AllowGroups SUDO'; [ "$status" -ne 0 ]
}

@test "admin-account:user@host 的 host 不是網段內的位址時擋到" {
    ok_with 'AllowUsers opsadmin@203.0.113.5'; [ "$status" -ne 0 ]
    userdel -r opsadmin 2>/dev/null || true; groupdel opsadmin 2>/dev/null || true
    ok_with 'AllowUsers opsadmin@127.0.0.1'; [ "$status" -ne 0 ]
}

@test "admin-account:user@CIDR 包含網段內的位址時通過" {
    ok_with 'AllowUsers opsadmin@192.0.2.0/24'; [ "$status" -eq 0 ]
}

@test "admin-account:AllowGroups 不處理 @,整串比對" {
    ok_with 'AllowGroups sudo@203.0.113.5'; [ "$status" -ne 0 ]
}

@test "admin-account:DenyUsers user@網段外的位址不算擋到" {
    ok_with 'DenyUsers opsadmin@203.0.113.5'; [ "$status" -eq 0 ]
}

@test "admin-account:萬用字元 * 與 ? 比對" {
    ok_with 'AllowUsers ops*'; [ "$status" -eq 0 ]
    userdel -r opsadmin 2>/dev/null || true; groupdel opsadmin 2>/dev/null || true
    ok_with 'AllowUsers opsadmi?'; [ "$status" -eq 0 ]
    userdel -r opsadmin 2>/dev/null || true; groupdel opsadmin 2>/dev/null || true
    ok_with 'DenyUsers op?admin'; [ "$status" -ne 0 ]
}

@test "admin-account:AllowUsers 開頭是 ! 的樣式不會比對到" {
    ok_with 'AllowUsers !nobody'; [ "$status" -ne 0 ]
}

@test "admin-account:user@名稱 只比對位址,不比對主機名稱" {
    ok_with 'AllowUsers opsadmin@onboard-check'; [ "$status" -ne 0 ]
}

@test "admin-account:說明用中性描述" {
    run s --help
    [[ "$output" == *"本機管理帳號"* ]]
    [[ "$output" != *"共用"* ]]
}

@test "admin-account:--password-file 時帳號還沒有密碼就用檔案設定,不需要終端機" {
    printf 'Adm1n-pw-x9\n' > "$T/apw"; chmod 600 "$T/apw"
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24 --password-file "$T/apw" < /dev/null
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(passwd -S opsadmin | awk '{print $2}')" = P ]
    [[ "$output" != *"Adm1n-pw-x9"* ]]
}

@test "admin-account:--password-file 權限不是 600 時停止,不建立帳號" {
    printf 'Adm1n-pw-x9\n' > "$T/apw"; chmod 644 "$T/apw"
    run s here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24 --password-file "$T/apw"
    [ "$status" -ne 0 ]
    ! id opsadmin 2>/dev/null || false
}

@test "管理公鑰逐把比對指紋，缺一把時驗證列出 NG" {
    args=(--user opsadmin --subnet 192.0.2.0/24)
    s here "${args[@]}" --pubkey "$T/key.pub"
    ssh-keygen -q -t ed25519 -N '' -f "$T/second"
    fp="$(ssh-keygen -lf "$T/second.pub" | awk '{print $2}')"
    cat "$T/key.pub" "$T/second.pub" > "$T/all"
    run s check "${args[@]}" --pubkey "$T/all"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$fp"* ]]
    run bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 --admin-pubkey "$T/all" \
        --skip tailscale,apthold,ldap,folders,docker,rootless,syslog,hostaudit,monitor,audit
    [ "$status" -ne 0 ]
    [[ "$output" == *NG*"$fp"* ]]
    sed 's/$/ changed/' "$T/second.pub" >> /home/opsadmin/.ssh/authorized_keys
    s check "${args[@]}" --pubkey "$T/all"
}

@test "admin-account:標準輸入雜湊只設定一次，拒絕格式錯誤和混用密碼檔" {
    args=(here --user opsadmin --pubkey "$T/key.pub" --subnet 192.0.2.0/24 --password-hash-stdin)
    hash="$(printf 'example\n' | openssl passwd -6 -stdin)"
    run s "${args[@]}" <<< invalid-secret
    [ "$status" -ne 0 ]
    [[ "$output" != *invalid-secret* ]]
    touch "$T/pw"; chmod 600 "$T/pw"
    run s "${args[@]}" --password-file "$T/pw" <<< "$hash"
    [ "$status" -ne 0 ]
    ! id opsadmin || false
    run s "${args[@]}" <<< "$hash"
    [ "$status" -eq 0 ]
    [[ "$output" != *"$hash"* ]]
    run s "${args[@]}" <<< "$(printf 'different\n' | openssl passwd -6 -stdin)"
    [ "$status" -eq 0 ]
    [ "$(getent shadow opsadmin | cut -d: -f2)" = "$hash" ]
}
