#!/usr/bin/env bats

load helper

setup() {
    common_setup
    wipe_net
    stub systemctl
    stub logger
    dummy_ifaces
    script=/repo/jump/corp-ssh.sh
    main="$R/etc/ssh/sshd_config"
    drop="$main.d/50-operator.conf"
    mkdir -p "$main.d"
    echo "Include $main.d/*.conf" > "$main"
    cat > "$drop" <<'TXT'
Match User operator
    AuthenticationMethods publickey
    PasswordAuthentication no
Match User operator Address *,!192.0.2.0/24
    DenyUsers operator
Match User *,!operator Address *,!192.0.2.0/24
    DenyUsers *
Match all
    AllowTcpForwarding no
    PermitTunnel no
TXT
    cp "$drop" "$T/original"
    cat > "$R/etc/lab-corp-ssh.conf" <<'TXT'
CORP_IF=corp0
CORP_SSH_NETS=198.51.100.0/25,203.0.113.0/28
ADMIN_USER=operator
LAB_NET=192.0.2.0/24
SSHD_DROPIN=/etc/ssh/sshd_config.d/50-operator.conf
TXT
    cat > "$R/etc/nftables.d/lab-guard.nft" <<'TXT'
table inet lab_guard
delete table inet lab_guard
table inet lab_guard {
    chain input {
        type filter hook input priority filter - 10; policy accept;
        iifname "corp0" ct state established,related accept
        iifname "corp0" counter drop
    }
    chain forward {
        type filter hook forward priority filter; policy accept;
        iifname "corp0" drop
    }
}
table inet lab_split {
    chain other {
        tcp dport 22 drop
    }
}
TXT
    nft -f "$R/etc/nftables.d/lab-guard.nft"
    nft list ruleset > "$T/before"
    unchanged > "$T/others"
    sshd -t -f "$main"
}

teardown() { common_teardown; }

unchanged() {
    nft list chain inet lab_guard forward
    nft list table inet lab_split
    cat "$R/etc/nftables.d/lab-guard.nft"
}

effective() {
    sshd -T -f "$main" -C "user=$1,addr=$2,host=x,laddr=203.0.113.2,lport=22"
}

@test "重複開放只新增一條規則，限管理者從指定網段登入，關閉後完整還原" {
    effective operator 192.0.2.8 > "$T/lab"
    effective operator 198.51.100.8 | grep -Fx 'denyusers operator'
    "$script" allow
    "$script" allow
    nft list chain inet lab_guard input > "$T/input"
    [ "$(grep -c 'comment "corp-ssh"' "$T/input")" = 1 ]
    grep -F 'iifname "corp0" ip saddr { 198.51.100.0/25, 203.0.113.0/28 } tcp dport 22 ct state new accept comment "corp-ssh"' "$T/input"
    diff "$T/others" <(unchanged)
    diff "$T/lab" <(effective operator 192.0.2.8)
    for addr in 198.51.100.8 203.0.113.8; do
        effective operator "$addr" > "$T/result"
        ! grep '^denyusers ' "$T/result"
        grep -Fx 'authenticationmethods publickey' "$T/result"
        grep -Fx 'allowtcpforwarding no' "$T/result"
        effective guest "$addr" | grep -Fx 'denyusers *'
    done
    effective operator 198.51.100.200 | grep -Fx 'denyusers operator'
    "$script" deny
    "$script" deny
    diff "$T/before" <(nft list ruleset)
    cmp "$T/original" "$drop"
    calls | grep -Fx 'systemctl reload ssh'
    [ "$(calls | grep -c '^logger -t lab-corp-ssh -p authpriv.notice .*allow')" = 2 ]
    [ "$(calls | grep -c '^logger -t lab-corp-ssh -p authpriv.notice .*deny')" = 2 ]
}

@test "狀態分層顯示，規則消失時提示關閉" {
    run "$script" status
    [ "$status" = 0 ]
    [[ "$output" == *nft*deny*sshd*deny*corp0* ]]
    "$script" allow
    run "$script" status
    [ "$status" = 0 ]
    [[ "$output" == *nft*allow*sshd*allow* ]]
    nft flush chain inet lab_guard input
    run "$script" status
    [ "$status" != 0 ]
    [[ "$output" == *不一致*deny* ]]
}

@test "已開放時驗證失敗也會關閉兩層" {
    "$script" allow
    echo InvalidDirective >> "$main"
    run "$script" allow
    [ "$status" != 0 ]
    diff "$T/before" <(nft list ruleset)
    cmp "$T/original" "$drop"
}

@test "重新載入失敗時還原" {
    stub systemctl '[[ "$1" != reload ]]'
    run "$script" allow
    [ "$status" != 0 ]
    cmp "$T/original" "$drop"
    diff "$T/before" <(nft list ruleset)
}

@test "設定檔不執行指令且拒絕非法網段" {
    for value in "\$(touch $T/bad)" 198.51.100.0/33 0.0.0.0/0; do
        sed -i "s|^CORP_SSH_NETS=.*|CORP_SSH_NETS=$value|" "$R/etc/lab-corp-ssh.conf"
        run "$script" allow
        [ "$status" != 0 ]
        [ ! -e "$T/bad" ]
    done
}

@test "預覽安裝不寫入檔案也不啟用服務" {
    rm "$R/etc/lab-corp-ssh.conf"
    run "$script" install --dry-run --corp-if corp0 --corp-nets 198.51.100.0/25 --admin-user operator --lab-net 192.0.2.0/24
    [ "$status" = 0 ]
    [[ "$output" == *lab-corp-ssh-reset.service* ]]
    [ ! -e "$R/etc/lab-corp-ssh.conf" ]
    [ ! -e "$R/usr/local/sbin/lab-corp-ssh" ]
    [ -z "$(calls)" ]
}

@test "安裝依帳號選檔，接受指定路徑，拒絕缺檔或管理者條件不唯一" {
    args=(install --corp-if corp0 --corp-nets 198.51.100.0/25 --admin-user root --lab-net 192.0.2.0/24)
    run "$script" "${args[@]}"
    [ "$status" != 0 ]
    cp "$drop" "$main.d/50-root.conf"
    run "$script" "${args[@]}"
    [ "$status" != 0 ]
    sed 's/operator/root/g' "$drop" > "$main.d/50-root.conf"
    "$script" "${args[@]}"
    grep -Fx 'SSHD_DROPIN=/etc/ssh/sshd_config.d/50-root.conf' "$R/etc/lab-corp-ssh.conf"
    grep -E '^Before=.*ssh\.socket' "$R/etc/systemd/system/lab-corp-ssh-reset.service"
    mv "$main.d/50-root.conf" "$main.d/custom.conf"
    args+=(--sshd-dropin /etc/ssh/sshd_config.d/custom.conf)
    "$script" "${args[@]}"
    grep -Fx 'SSHD_DROPIN=/etc/ssh/sshd_config.d/custom.conf' "$R/etc/lab-corp-ssh.conf"
    echo 'Match User root Address *,!192.0.2.0/24' >> "$main.d/custom.conf"
    run "$script" "${args[@]}"
    [ "$status" != 0 ]
}

@test "ssh.service 未啟動時開關都不重新載入" {
    stub systemctl 'if [[ "$1" == is-active ]]; then echo inactive; exit 3; fi'
    "$script" allow
    "$script" deny
    calls | grep '^systemctl is-active'
    ! calls | grep '^systemctl reload'
}

@test "缺少全域禁轉送時開放失敗並還原" {
    sed -i '/^Match all/,$d' "$drop"
    cp "$drop" "$T/original"
    run "$script" allow
    [ "$status" != 0 ]
    cmp "$T/original" "$drop"
    diff "$T/before" <(nft list ruleset)
}

@test "其他使用者未被拒絕時開放失敗並還原" {
    sed -i '/DenyUsers [*]/d' "$drop"
    cp "$drop" "$T/original"
    run "$script" allow
    [ "$status" != 0 ]
    cmp "$T/original" "$drop"
    diff "$T/before" <(nft list ruleset)
}

@test "單一來源網段可重複開放並辨識狀態" {
    sed -i 's|^CORP_SSH_NETS=.*|CORP_SSH_NETS=198.51.100.0/25|' "$R/etc/lab-corp-ssh.conf"
    "$script" allow
    "$script" allow
    nft list chain inet lab_guard input | grep -F 'ip saddr 198.51.100.0/25 tcp dport 22'
    run "$script" status
    [ "$status" = 0 ]
    [[ "$output" == *nft*allow*sshd*allow* ]]
}

@test "遺失備份檔名仍刪除規則並重新載入，保留備份供修復" {
    "$script" allow
    rm "$R/var/lib/lab-corp-ssh/filename"
    : > "$T/log/calls"
    run "$script" deny
    [ "$status" != 0 ]
    calls | grep -Fx 'systemctl reload ssh'
    diff "$T/before" <(nft list ruleset)
    cmp "$T/original" "$R/var/lib/lab-corp-ssh/original"
}
