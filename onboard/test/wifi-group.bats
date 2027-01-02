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
    if [ -f /etc/sssd/sssd.conf ]; then cp -a /etc/sssd/sssd.conf "$T/sssd.conf.orig"; fi
    if [ -d /etc/sssd/conf.d ]; then mv /etc/sssd/conf.d "$T/conf.d.orig"; fi
    setup_done
}
teardown() {
    setup_ok || return 0
    restore "$T/sudoers.orig" /etc/sudoers
    rm -f /etc/sudoers.d/90-test /etc/ssh/sshd_config.d/05-test.conf
    if [ -f "$T/sssd.conf.orig" ]; then restore "$T/sssd.conf.orig" /etc/sssd/sssd.conf; else rm -f /etc/sssd/sssd.conf; fi
    rm -rf /etc/sssd/conf.d
    if [ -d "$T/conf.d.orig" ]; then mv "$T/conf.d.orig" /etc/sssd/conf.d; fi
    userdel -r opsadmin 2>/dev/null || true
    groupdel "$W" 2>/dev/null || true
    common_teardown
}
a() { bash /repo/onboard/verify.sh audit --admin opsadmin --subnet 192.0.2.0/24 "$@"; }
v() { bash /repo/onboard/verify.sh here --admin opsadmin --subnet 192.0.2.0/24 \
        --skip hostname,admin,tailscale,timesync,apthold,language,ldap,folders,docker,sysclean,rootless,syslog,hostaudit,monitor "$@"; }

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

@test "wifi:onboard.sh 設定檔的 WIFI_GROUP 結尾有空白時仍阻擋 ALLOW 含 Wi-Fi 群組" {
    ssh-keygen -q -t ed25519 -N '' -f "$T/key"
    printf 'NAS=192.0.2.10\nLDAP_DOMAIN=example.org\nSUBNET=192.0.2.0/24\nADMIN_USER=opsadmin\nADMIN_PUBKEY=%s/key.pub\nWIFI_GROUP=guest-wifi \nCLASS_cluster_ALLOW=grp-a,guest-wifi\nCLASS_cluster_SUDO=grp-a\n' "$T" > "$T/onboard.conf"
    run bash /repo/onboard/onboard.sh here --config "$T/onboard.conf" --class cluster --name node-01 --dry-run
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"CLASS_cluster_ALLOW"*"Wi-Fi 群組 guest-wifi。"* ]]
}

@test "wifi:onboard.sh 設定檔的 WIFI_GROUP 結尾有空白時仍阻擋 SUDO 含 Wi-Fi 群組" {
    ssh-keygen -q -t ed25519 -N '' -f "$T/key"
    printf 'NAS=192.0.2.10\nLDAP_DOMAIN=example.org\nSUBNET=192.0.2.0/24\nADMIN_USER=opsadmin\nADMIN_PUBKEY=%s/key.pub\nWIFI_GROUP=guest-wifi \nCLASS_cluster_ALLOW=grp-a\nCLASS_cluster_SUDO=guest-wifi\n' "$T" > "$T/onboard.conf"
    run bash /repo/onboard/onboard.sh here --config "$T/onboard.conf" --class cluster --name node-01 --dry-run
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"CLASS_cluster_SUDO"*"Wi-Fi 群組 guest-wifi。"* ]]
}

@test "wifi:onboard.sh 設定檔的 WIFI_GROUP 開頭有空白時仍阻擋 ALLOW 含 Wi-Fi 群組" {
    ssh-keygen -q -t ed25519 -N '' -f "$T/key"
    printf 'NAS=192.0.2.10\nLDAP_DOMAIN=example.org\nSUBNET=192.0.2.0/24\nADMIN_USER=opsadmin\nADMIN_PUBKEY=%s/key.pub\nWIFI_GROUP= guest-wifi\nCLASS_cluster_ALLOW=grp-a,guest-wifi\nCLASS_cluster_SUDO=grp-a\n' "$T" > "$T/onboard.conf"
    run bash /repo/onboard/onboard.sh here --config "$T/onboard.conf" --class cluster --name node-01 --dry-run
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"CLASS_cluster_ALLOW"*"Wi-Fi 群組 guest-wifi。"* ]]
}

@test "wifi:onboard.sh 設定檔的 WIFI_GROUP 開頭有空白時仍阻擋 SUDO 含 Wi-Fi 群組" {
    ssh-keygen -q -t ed25519 -N '' -f "$T/key"
    printf 'NAS=192.0.2.10\nLDAP_DOMAIN=example.org\nSUBNET=192.0.2.0/24\nADMIN_USER=opsadmin\nADMIN_PUBKEY=%s/key.pub\nWIFI_GROUP= guest-wifi\nCLASS_cluster_ALLOW=grp-a\nCLASS_cluster_SUDO=guest-wifi\n' "$T" > "$T/onboard.conf"
    run bash /repo/onboard/onboard.sh here --config "$T/onboard.conf" --class cluster --name node-01 --dry-run
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"CLASS_cluster_SUDO"*"Wi-Fi 群組 guest-wifi。"* ]]
}

@test "wifi:onboard.sh 把 Wi-Fi 群組交給 verify" {
    grep -q -- '--wifi-group' /repo/onboard/onboard.sh
}

@test "wifi:verify 沒有 sssd.conf 時不檢查網域" {
    rm -f /etc/sssd/sssd.conf
    mkdir -p /etc/sssd/conf.d
    printf '[domain/x]\naccess_provider = permit\n' > /etc/sssd/conf.d/10-test.conf
    chmod 600 /etc/sssd/conf.d/10-test.conf
    run a
    [ "$status" -eq 0 ]
}

@test "wifi:verify sssd.conf 存在但沒有網域時列為問題" {
    mkdir -p /etc/sssd
    printf '[sssd]\ndomains = x\n' > /etc/sssd/sssd.conf
    run a
    [ "$status" -ne 0 ]
    grep -q 'NG.*網域' <<< "$output"
}

@test "wifi:verify sssd 未指定 access_provider 或使用 ldap、permit 列為問題" {
    mkdir -p /etc/sssd
    for provider in '' 'access_provider = ldap' 'access_provider = permit'; do
        printf '[domain/x]\n%s\nsimple_allow_groups = grp-a\n' "$provider" > /etc/sssd/sssd.conf
        run a
        echo "$provider $output"
        [ "$status" -ne 0 ]
        grep -q 'NG.*domain/x' <<< "$output"
    done
}

@test "wifi:verify sssd simple 的兩份允許清單都空白時列為問題" {
    mkdir -p /etc/sssd
    printf '[domain/x]\naccess_provider = simple\nsimple_allow_groups =  \nsimple_allow_users =\n' > /etc/sssd/sssd.conf
    run a
    [ "$status" -ne 0 ]
    grep -q 'NG.*domain/x' <<< "$output"
}

@test "wifi:verify sssd 逐一檢查網域,只允許使用者或群組都可通過" {
    mkdir -p /etc/sssd
    printf '[domain/x]\naccess_provider = simple\nsimple_allow_groups = grp-a\n[domain/y]\naccess_provider = simple\n' > /etc/sssd/sssd.conf
    run a
    [ "$status" -ne 0 ]
    grep -q 'NG.*domain/y' <<< "$output"
    ! grep -q 'NG.*domain/x' <<< "$output" || false
    printf 'simple_allow_users = alice\n' >> /etc/sssd/sssd.conf
    run a
    [ "$status" -eq 0 ]
}

@test "wifi:verify sssd conf.d 把 access_provider 改成 permit 列為問題" {
    mkdir -p /etc/sssd/conf.d
    printf '[domain/x]\naccess_provider = simple\nsimple_allow_groups = grp-a\n' > /etc/sssd/sssd.conf
    printf '[domain/x]\naccess_provider = permit\n' > /etc/sssd/conf.d/10-test.conf
    chmod 600 /etc/sssd/conf.d/10-test.conf
    run a
    [ "$status" -ne 0 ]
    grep -q 'NG.*domain/x' <<< "$output"
}

@test "wifi:verify sssd conf.d 依檔名順序補齊主檔並略過隱藏檔" {
    mkdir -p /etc/sssd/conf.d
    printf '[domain/x]\nsimple_allow_groups = grp-a\n' > /etc/sssd/sssd.conf
    printf '[domain/x]\naccess_provider = simple\n' > /etc/sssd/conf.d/20-test.conf
    chmod 600 /etc/sssd/conf.d/20-test.conf
    printf '[domain/x]\naccess_provider = permit\n' > /etc/sssd/conf.d/10-test.conf
    chmod 600 /etc/sssd/conf.d/10-test.conf
    printf '[domain/hidden]\naccess_provider = permit\n' > /etc/sssd/conf.d/.hidden.conf
    chmod 600 /etc/sssd/conf.d/.hidden.conf
    run a
    [ "$status" -eq 0 ]
}

@test "wifi:verify sssd conf.d 加入 Wi-Fi 群組列為問題,後面的清單可以覆蓋" {
    mkdir -p /etc/sssd/conf.d
    printf '[domain/x]\naccess_provider = simple\nsimple_allow_groups = grp-a\n' > /etc/sssd/sssd.conf
    printf '[domain/x]\nsimple_allow_groups = grp-a, %s\n' "$W" > /etc/sssd/conf.d/10-test.conf
    chmod 600 /etc/sssd/conf.d/10-test.conf
    run a
    [ "$status" -ne 0 ]
    grep -q "NG.*$W.*sssd" <<< "$output"
    printf '[domain/x]\nsimple_allow_groups = grp-b\n' > /etc/sssd/conf.d/20-test.conf
    chmod 600 /etc/sssd/conf.d/20-test.conf
    run a
    [ "$status" -eq 0 ]
}

@test "wifi:verify sssd 略過 0644 片段後主檔仍允許 Wi-Fi 群組時列為問題" {
    mkdir -p /etc/sssd/conf.d
    printf '[domain/x]\naccess_provider = simple\nsimple_allow_groups = %s\n' "$W" > /etc/sssd/sssd.conf
    printf '[domain/x]\nsimple_allow_groups = grp-a\n' > /etc/sssd/conf.d/10-test.conf
    chmod 644 /etc/sssd/conf.d/10-test.conf
    run a
    [ "$status" -ne 0 ]
    grep -q "NG.*$W.*sssd" <<< "$output"
}

@test "wifi:verify sssd 只有 0644 片段指定 access_provider 時列為問題" {
    mkdir -p /etc/sssd/conf.d
    printf '[domain/x]\nsimple_allow_groups = grp-a\n' > /etc/sssd/sssd.conf
    printf '[domain/x]\naccess_provider = simple\n' > /etc/sssd/conf.d/10-test.conf
    chmod 644 /etc/sssd/conf.d/10-test.conf
    run a
    [ "$status" -ne 0 ]
    grep -q 'NG.*domain/x' <<< "$output"
}

@test "wifi:verify sssd simple_allow_groups 的 Wi-Fi 群組帶網域也列為問題" {
    mkdir -p /etc/sssd
    printf '[domain/x]\naccess_provider = simple\nsimple_allow_groups = %s@x\n' "$W" > /etc/sssd/sssd.conf
    run a
    [ "$status" -ne 0 ]
    grep -q "NG.*$W.*sssd" <<< "$output"
}

@test "wifi:verify 沒有任何地方含 Wi-Fi 群組時通過" {
    mkdir -p /etc/sssd
    printf '[domain/x]\naccess_provider = simple\nsimple_allow_groups = grp-a, grp-b\n' > /etc/sssd/sssd.conf
    run v
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"*"$W"* ]]
}

@test "wifi:verify sssd simple_allow_groups 含 Wi-Fi 群組列為問題" {
    mkdir -p /etc/sssd
    printf '[domain/x]\naccess_provider = simple\nsimple_allow_groups = grp-a, %s\n' "$W" > /etc/sssd/sssd.conf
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

@test "wifi:verify sshd AllowGroups 萬用字元或等號命中 Wi-Fi 群組列為問題" {
    for rule in 'AllowGroups lab-*' 'AllowGroups lab-wif?' "AllowGroups=$W"; do
        printf '%s\n' "$rule" > /etc/ssh/sshd_config.d/05-test.conf
        run a
        echo "$rule $output"
        [ "$status" -ne 0 ]
        grep -q "NG.*$W.*AllowGroups" <<< "$output"
    done
}

@test "wifi:verify sshd AllowGroups 樣式不符合 Wi-Fi 群組時通過" {
    for rule in 'AllowGroups lab-[wx]ifi' 'AllowGroups lab-*x'; do
        printf '%s\n' "$rule" > /etc/ssh/sshd_config.d/05-test.conf
        run a
        echo "$rule $output"
        [ "$status" -eq 0 ]
    done
}

@test "wifi:verify sshd Include 檔案的 Match 區塊含 Wi-Fi 群組列為問題" {
    printf 'Include %s/extra.conf\n' "$T" > /etc/ssh/sshd_config.d/05-test.conf
    printf 'Match Address 203.0.113.0/24\n    AllowGroups %s\n' "$W" > "$T/extra.conf"
    run a
    [ "$status" -ne 0 ]
    grep -q "NG.*$W.*AllowGroups" <<< "$output"
}

@test "wifi:verify sshd 設定檔的 AllowGroups domain users 是兩個群組" {
    printf 'AllowGroups domain users\n' > /etc/ssh/sshd_config.d/05-test.conf
    run a
    [ "$status" -eq 0 ]
}

@test "wifi:verify sshd -T 的 allowgroups domain users 是一個群組" {
    stub sshd 'echo "allowgroups domain users"'
    run a
    [ "$status" -ne 0 ]
    grep -q 'NG.*Domain Users.*AllowGroups' <<< "$output"
}

@test "wifi:verify sshd AllowGroups 排除 Wi-Fi 群組不算問題" {
    printf 'AllowGroups !%s\n' "$W" > /etc/ssh/sshd_config.d/05-test.conf
    run a
    [ "$status" -eq 0 ]
}

@test "wifi:verify sudoers 排除、註解與執行身分不算授權給 Wi-Fi 群組" {
    for rule in "ALL, !%$W ALL=(ALL) ALL" "ALL, ! %$W ALL=(ALL) ALL" \
        "## %$W ALL=(ALL) ALL" "User_Alias A = opsadmin # %$W" \
        "Runas_Alias RA = %$W" "bob ALL=(%$W) ALL"; do
        printf '%s\n' "$rule" > /etc/sudoers.d/90-test
        run a
        echo "$rule $output"
        [[ "$output" == *"Wi-Fi 群組 $W 沒有"* ]]
        ! grep -q "NG.*Wi-Fi 群組 $W.*sudoers" <<< "$output" || false
    done
}

@test "wifi:verify sudoers User_Alias 含 Wi-Fi 群組列為問題" {
    printf 'User_Alias WIFIU = opsadmin, %%%s\nWIFIU ALL=(ALL) ALL\n' "$W" > /etc/sudoers.d/90-test
    run a --sudo-groups "$W"
    [ "$status" -ne 0 ]
    grep -q "NG.*Wi-Fi 群組 $W.*sudoers" <<< "$output"
}

@test "wifi:verify sudoers 同一行的多個 User_Alias 含 Wi-Fi 群組列為問題" {
    for rule in "User_Alias A=bob:B=%$W" "User_Alias A=%$W:B=bob" "User_Alias A = bob : B = %:$W"; do
        printf '%s\nB ALL=(ALL) ALL\n' "$rule" > /etc/sudoers.d/90-test
        run a --sudo-groups "$W"
        echo "$rule $output"
        [ "$status" -ne 0 ]
        grep -q "NG.*Wi-Fi 群組 $W.*sudoers" <<< "$output"
    done
}

@test "wifi:verify sudoers 含 Wi-Fi 群組列為問題" {
    printf '%%%s ALL=(ALL:ALL) ALL\n' "$W" > /etc/sudoers.d/90-test
    run v --sudo-groups "$W"
    echo "$output"
    [ "$status" -ne 0 ]
    grep -q "NG.*Wi-Fi 群組 $W.*sudoers" <<< "$output"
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
    printf '[domain/x]\naccess_provider = simple\nsimple_allow_groups = grp-a, guest-wifi\n' > /etc/sssd/sssd.conf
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
    printf '[domain/x]\naccess_provider = simple\nsimple_allow_groups = grp-a, Domain Users\n' > /etc/sssd/sssd.conf
    run v
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"Domain Users"*"sssd"* ]]
}

@test "wifi:verify sshd AllowGroups 含所有人都有的群組列為問題" {
    stub sshd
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

@test "device:verify 未設定設備群組時不檢查" {
    printf 'AllowGroups example-group\n' > /etc/ssh/sshd_config.d/05-test.conf
    run a
    [ "$status" -eq 0 ]
    [[ "$output" != *"設備群組"* ]]
}

@test "device:verify 設備群組沒有主機權限時通過" {
    run a --device-group example-group
    [ "$status" -eq 0 ]
    grep -q 'OK.*設備群組 example-group.*docker' <<< "$output"
}

@test "device:verify simple_allow_groups 含設備群組列為問題" {
    mkdir -p /etc/sssd
    printf '[domain/x]\naccess_provider = simple\nsimple_allow_groups = grp-a, example-group\n' > /etc/sssd/sssd.conf
    run a --device-group example-group
    [ "$status" -ne 0 ]
    grep -q 'NG.*設備群組 example-group.*simple_allow_groups' <<< "$output"
}

@test "device:verify AllowGroups 含設備群組列為問題" {
    printf 'AllowGroups grp-a example-group\n' > /etc/ssh/sshd_config.d/05-test.conf
    run a --device-group example-group
    [ "$status" -ne 0 ]
    grep -q 'NG.*設備群組 example-group.*AllowGroups' <<< "$output"
}

@test "device:verify sudoers 含設備群組列為問題" {
    printf '%%example-group ALL=(ALL:ALL) ALL\n' > /etc/sudoers.d/90-test
    run a --device-group example-group --sudo-groups example-group
    [ "$status" -ne 0 ]
    grep -q 'NG.*設備群組 example-group.*sudoers' <<< "$output"
}

@test "device:verify docker socket 的 ACL 含設備群組列為問題" {
    stub getfacl 'printf "user::rw-\ngroup:example-group:rw-\n"'
    run a --device-group example-group
    [ "$status" -ne 0 ]
    grep -q 'NG.*設備群組 example-group.*docker socket' <<< "$output"
}
