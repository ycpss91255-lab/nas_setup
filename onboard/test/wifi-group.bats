#!/usr/bin/env bats

load helper

wifi_group() { sed -n 's/^[[:space:]]*WIFI_GROUP:[[:space:]]*"\([^"]*\)".*/\1/p' /repo/radius/compose.yaml; }
has_group() { tr ',' '\n' <<< "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -qixF -- "$2"; }

setup() {
    common_setup
    W="$(wifi_group)"
    cp -a /etc/sudoers "$T/sudoers.orig"
    printf 'root ALL=(ALL:ALL) ALL\n%%sudo ALL=(ALL:ALL) ALL\n@includedir /etc/sudoers.d\n' > /etc/sudoers
    rm -f /etc/sudoers.d/90-test /etc/ssh/sshd_config.d/05-test.conf
    useradd -m -s /bin/bash opsadmin
    stub systemctl
    setup_done
}
teardown() {
    setup_ok || return 0
    restore "$T/sudoers.orig" /etc/sudoers
    rm -f /etc/sudoers.d/90-test /etc/ssh/sshd_config.d/05-test.conf
    rm -rf /etc/sssd
    userdel -r opsadmin 2>/dev/null || true
    groupdel "$W" 2>/dev/null || true
    common_teardown
}
v() { bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 \
        --skip hostname,admin,tailscale,timesync,ldap,folders,docker,rootless,syslog,hostaudit,servermode,monitor "$@"; }

@test "wifi:compose 有 WIFI_GROUP" {
    [ -n "$W" ]
}

@test "wifi:onboard.conf.example 的類別 ALLOW、SUDO 不含 Wi-Fi 群組" {
    local line k val
    while IFS= read -r line; do
        [[ "$line" =~ ^(CLASS_[a-z0-9]+_(ALLOW|SUDO|DOCKER_GROUP))=(.*)$ ]] || continue
        k="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[3]}"
        if has_group "$val" "$W"; then echo "$k 含 $W"; return 1; fi
    done < /repo/onboard/onboard.conf.example
}

@test "wifi:onboard.conf.example 的 WIFI_GROUP 和 compose 一樣" {
    grep -qx "WIFI_GROUP=$W" /repo/onboard/onboard.conf.example
}

@test "wifi:LDAP 帳號用 docker 的預設群組不是 Wi-Fi 群組" {
    run sed -n 's/^DEFAULT_GROUP="\(.*\)"$/\1/p' /repo/ldap/install-docker-access.sh
    [ -n "$output" ]
    ! has_group "$output" "$W"
}

@test "wifi:onboard.sh 類別 ALLOW 含 Wi-Fi 群組時停下" {
    ssh-keygen -q -t ed25519 -N '' -f "$T/key"
    printf 'NAS=192.0.2.10\nLDAP_DOMAIN=example.org\nSUBNET=192.0.2.0/24\nADMIN_USER=opsadmin\nADMIN_PUBKEY=%s/key.pub\nCLASS_cluster_ALLOW=grp-a,%s\nCLASS_cluster_SUDO=grp-a\n' "$T" "$W" > "$T/onboard.conf"
    run bash /repo/onboard/onboard.sh here --config "$T/onboard.conf" --class cluster --name node-01 --dry-run
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"CLASS_cluster_ALLOW"* ]]
    [[ "$output" == *"$W"* ]]
    [[ "$output" == *"Wi-Fi"* ]]
}

@test "wifi:onboard.sh 類別 SUDO 含 Wi-Fi 群組(大小寫不同)時停下" {
    ssh-keygen -q -t ed25519 -N '' -f "$T/key"
    printf 'NAS=192.0.2.10\nLDAP_DOMAIN=example.org\nSUBNET=192.0.2.0/24\nADMIN_USER=opsadmin\nADMIN_PUBKEY=%s/key.pub\nCLASS_cluster_ALLOW=grp-a\nCLASS_cluster_SUDO=%s\n' "$T" "${W^^}" > "$T/onboard.conf"
    run bash /repo/onboard/onboard.sh here --config "$T/onboard.conf" --class cluster --name node-01 --dry-run
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"CLASS_cluster_SUDO"* ]]
}

@test "wifi:onboard.sh 用設定檔的 WIFI_GROUP" {
    ssh-keygen -q -t ed25519 -N '' -f "$T/key"
    printf 'NAS=192.0.2.10\nLDAP_DOMAIN=example.org\nSUBNET=192.0.2.0/24\nADMIN_USER=opsadmin\nADMIN_PUBKEY=%s/key.pub\nWIFI_GROUP=guest-wifi\nCLASS_cluster_ALLOW=grp-a,guest-wifi\nCLASS_cluster_SUDO=grp-a\n' "$T" > "$T/onboard.conf"
    run bash /repo/onboard/onboard.sh here --config "$T/onboard.conf" --class cluster --name node-01 --dry-run
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"guest-wifi"* ]]
}

@test "wifi:onboard.sh 把 Wi-Fi 群組交給 verify" {
    grep -q -- '--wifi-group' /repo/onboard/onboard.sh
}

@test "wifi:verify 沒有任何地方含 Wi-Fi 群組時通過" {
    mkdir -p /etc/sssd
    printf '[domain/x]\nsimple_allow_groups = grp-a, grp-b\n' > /etc/sssd/sssd.conf
    run v
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"*"$W"* ]]
}

@test "wifi:verify sssd simple_allow_groups 含 Wi-Fi 群組列為問題" {
    mkdir -p /etc/sssd
    printf '[domain/x]\nsimple_allow_groups = grp-a, %s\n' "$W" > /etc/sssd/sssd.conf
    run v
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"$W"*"sssd"* ]]
}

@test "wifi:verify sshd AllowGroups 含 Wi-Fi 群組列為問題" {
    printf 'Match Address 192.0.2.0/24\n    AllowGroups grp-a %s\n' "$W" > /etc/ssh/sshd_config.d/05-test.conf
    run v
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"$W"*"AllowGroups"* ]]
}

@test "wifi:verify sudoers 含 Wi-Fi 群組列為問題" {
    printf '%%%s ALL=(ALL:ALL) ALL\n' "$W" > /etc/sudoers.d/90-test
    run v --sudo-groups "$W"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"$W"*"sudoers"* ]]
}

@test "wifi:verify sudoers 用 gid 指到 Wi-Fi 群組也列為問題" {
    groupadd -g 4242 "$W"
    printf '%%#4242 ALL=(ALL:ALL) ALL\n' > /etc/sudoers.d/90-test
    run v
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"$W"*"sudoers"* ]]
}

@test "wifi:verify docker socket 的 ACL 是 Wi-Fi 群組的 gid 列為問題" {
    groupadd -g 4242 "$W"
    stub getfacl 'printf "user::rw-\ngroup::rw-\ngroup:4242:rw-\nmask::rw-\nother::---\n"'
    run v
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"$W"*"docker"* ]]
}

@test "wifi:verify --wifi-group 可以換群組名稱" {
    mkdir -p /etc/sssd
    printf '[domain/x]\nsimple_allow_groups = grp-a, guest-wifi\n' > /etc/sssd/sssd.conf
    run v --wifi-group guest-wifi
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"guest-wifi"* ]]
}

@test "wifi:verify sudoers 用 %: 寫法或 User_Alias 也列為問題" {
    printf 'User_Alias WIFIU = %%:%s\nWIFIU ALL=(ALL) /usr/bin/ls *\n' "$W" > /etc/sudoers.d/90-test
    run v --sudo-groups "$W"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"$W"*"sudoers"* ]]
}

@test "wifi:verify 同時在叢集群組的人不受影響(不用 DenyGroups)" {
    run v
    [ "$status" -eq 0 ]
    ! grep -rqi 'DenyGroups' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/ 2>/dev/null || false
    ! grep -qi 'DenyGroups' /repo/onboard/verify.sh /repo/onboard/onboard.sh
}

@test "wifi:onboard.conf.example 有 EVERYONE_GROUP,類別 ALLOW、SUDO 不含它" {
    local e line
    e="$(sed -n 's/^EVERYONE_GROUP=//p' /repo/onboard/onboard.conf.example)"
    [ -n "$e" ]
    while IFS= read -r line; do
        [[ "$line" =~ ^(CLASS_[a-z0-9]+_(ALLOW|SUDO))=(.*)$ ]] || continue
        if has_group "${BASH_REMATCH[3]}" "$e"; then echo "${BASH_REMATCH[1]} 含 $e"; return 1; fi
    done < /repo/onboard/onboard.conf.example
}

@test "wifi:onboard.sh 類別 ALLOW 含所有人都有的群組時停下" {
    ssh-keygen -q -t ed25519 -N '' -f "$T/key"
    printf 'NAS=192.0.2.10\nLDAP_DOMAIN=example.org\nSUBNET=192.0.2.0/24\nADMIN_USER=opsadmin\nADMIN_PUBKEY=%s/key.pub\nCLASS_cluster_ALLOW=grp-a,domain users\nCLASS_cluster_SUDO=grp-a\n' "$T" > "$T/onboard.conf"
    run bash /repo/onboard/onboard.sh here --config "$T/onboard.conf" --class cluster --name node-01 --dry-run
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"CLASS_cluster_ALLOW"*"Domain Users"* ]]
}

@test "wifi:verify sssd simple_allow_groups 含所有人都有的群組列為問題" {
    mkdir -p /etc/sssd
    printf '[domain/x]\nsimple_allow_groups = grp-a, Domain Users\n' > /etc/sssd/sssd.conf
    run v
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"Domain Users"*"sssd"* ]]
}

@test "wifi:verify sshd AllowGroups 含所有人都有的群組列為問題" {
    printf 'AllowGroups grp-a "domain users"\n' > /etc/ssh/sshd_config.d/05-test.conf
    run v
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"Domain Users"*"AllowGroups"* ]]
}

@test "wifi:verify sudoers 含所有人都有的群組列為問題" {
    printf '%%Domain\\ Users ALL=(ALL:ALL) ALL\n' > /etc/sudoers.d/90-test
    run v --sudo-groups "Domain Users"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"Domain Users"*"sudoers"* ]]
}

@test "wifi:verify 所有人都有的群組只在 docker socket 的 ACL 時不算問題" {
    stub getfacl 'printf "user::rw-\ngroup:Domain Users:rw-\n"'
    run v
    echo "$output"
    [ "$status" -eq 0 ]
}
