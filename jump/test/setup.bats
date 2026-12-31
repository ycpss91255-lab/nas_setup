#!/usr/bin/env bats

load helper

setup() { common_setup; }
teardown() { common_teardown; }

copy_jump() {
    cp -a /repo/jump "$T/jump"
    printf '#!/bin/bash\necho "mdns-lab $*" >> %s/log/calls\n' "$T" > "$T/jump/mdns-lab.sh"
}

@test "setup:--help 列出 here、check、confirm、remove" {
    run bash /repo/jump/setup.sh --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"here"* && "$output" == *"check"* && "$output" == *"confirm"* && "$output" == *"remove"* ]]
}

@test "setup:here --dry-run 不改任何東西,沒有 mdns-lab.sh 時跳過並提示" {
    dummy_ifaces; host_stubs; applied_routes
    run bash /repo/jump/setup.sh here --config "$CONF" --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"會排 10 分鐘後自動還原"* ]]
    [[ "$output" == *"跳過 corp-ssh"* ]]
    [ -e /repo/jump/mdns-lab.sh ] || [[ "$output" == *"沒有 mdns-lab.sh"* ]]
    [ ! -e "$R/etc/nftables.d/lab-egress.nft" ]
    if calls | grep -qE 'nmcli connection (modify|up)|systemctl enable|systemd-run'; then false; fi
}

@test "setup:here 和 split-routing.sh here 的結果相同,之後呼叫 mdns-lab" {
    dummy_ifaces; host_stubs; applied_routes; copy_jump
    run bash "$T/jump/setup.sh" here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    nft list table inet lab_split | grep -q '"labx0"'
    grep -q '"corp0"' "$R/etc/nftables.d/lab-egress.nft"
    [ -x "$R/usr/local/lib/lab-split/split-routing.sh" ]
    [ -x "$R/usr/local/lib/lab-split/setup.sh" ]
    [ -s "$R/usr/local/lib/lab-split/lib/common.sh" ]
    calls | grep -q "systemd-run --unit=lab-split-rollback --on-active=10min $R/usr/local/lib/lab-split/split-routing.sh remove"
    [ "$(calls | grep '^mdns-lab' | tail -1)" = "mdns-lab here --config $CONF" ]
    run bash "$T/jump/setup.sh" check --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK lab_egress 已載入"* ]]
    calls | grep -q "^mdns-lab check --config $CONF"
}

@test "setup:remove 先呼叫 mdns-lab remove 再還原,預設保留 lab_egress" {
    dummy_ifaces; host_stubs; applied_routes; copy_jump
    bash "$T/jump/setup.sh" here --config "$CONF"
    : > "$T/log/calls"
    run bash "$T/jump/setup.sh" remove --config "$CONF"
    [ "$status" -eq 0 ]
    [ "$(calls | head -1)" = "mdns-lab remove --config $CONF" ]
    if nft list table inet lab_split 2>/dev/null; then false; fi
    nft list table inet lab_egress >/dev/null
}

@test "setup:有 ADMIN_USER 與 --corp-nets 時,dry-run 也預覽 corp-ssh 安裝" {
    dummy_ifaces; host_stubs; applied_routes
    set_conf ADMIN_USER admin-user
    mkdir -p "$R/etc/ssh/sshd_config.d"
    printf 'Match User admin-user Address *,!192.0.2.0/24\n    DenyUsers admin-user\nMatch User *,!admin-user Address *,!192.0.2.0/24\n    DenyUsers *\nMatch all\n    AllowTcpForwarding no\n' > "$R/etc/ssh/sshd_config.d/50-admin-user.conf"
    run bash /repo/jump/setup.sh here --config "$CONF" --corp-nets 198.51.100.0/25 --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"lab-corp-ssh"* ]]
    [ ! -e "$R/etc/lab-corp-ssh.conf" ]
}

@test "setup:--corp-nets 只給 here 用,其他子命令不認得" {
    run bash /repo/jump/setup.sh check --config "$CONF" --corp-nets any
    [ "$status" -ne 0 ]
    [[ "$output" == *"--corp-nets"* ]]
}

@test "setup:confirm 取消還原計時器並 enable 服務" {
    host_stubs
    run bash /repo/jump/setup.sh confirm
    [ "$status" -eq 0 ]
    calls | grep -q 'systemctl enable lab-egress.service lab-guard.service lab-split.service'
}

@test "setup:--corp-nets 缺值或格式錯誤時在任何修改前停止,不會吃掉 --dry-run" {
    dummy_ifaces; host_stubs; applied_routes
    for a in "--corp-nets --dry-run" "--corp-nets" "--corp-nets x;y" "--corp-nets 198.51.100.0/33" "--corp-nets 198.51.100.1/24" "--corp-nets 198.51.100.0/24," "--corp-nets 123" "--corp-nets 192.0.2.0/7" "--corp-nets 198.51.100.00/24"; do
        run bash /repo/jump/setup.sh here --config "$CONF" $a
        [ "$status" -ne 0 ]
        [[ "$output" == *"--corp-nets"* ]]
    done
    for v in "" "198.51.100.0/24, 203.0.113.0/28"; do
        run bash /repo/jump/setup.sh here --config "$CONF" --corp-nets "$v"
        [ "$status" -ne 0 ]
        [[ "$output" == *"--corp-nets"* ]]
    done
    [ ! -e "$R/etc/nftables.d/lab-egress.nft" ]
    if calls | grep -qE 'nmcli connection (modify|up)|systemd-run'; then false; fi
}

@test "setup:dry-run 時 sshd drop-in 還不存在,只預覽 corp-ssh 不失敗" {
    dummy_ifaces; host_stubs; applied_routes
    set_conf ADMIN_USER admin-user
    run bash /repo/jump/setup.sh here --config "$CONF" --corp-nets any --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"會執行 corp-ssh.sh install"* ]]
    [[ "$output" != *"已套用"* ]]
}

@test "setup:mdns-lab remove 失敗時仍還原網路,結束碼非零" {
    dummy_ifaces; host_stubs; applied_routes; copy_jump
    bash "$T/jump/setup.sh" here --config "$CONF"
    printf '#!/bin/bash\nexit 3\n' > "$T/jump/mdns-lab.sh"
    run bash "$T/jump/setup.sh" remove --config "$CONF"
    [ "$status" -ne 0 ]
    [[ "$output" == *"mdns-lab remove 失敗"* ]]
    if nft list table inet lab_split 2>/dev/null; then false; fi
    [ ! -e "$R/etc/netplan/60-lab-split.yaml" ]
}

@test "setup:--corp-nets 接受 any 與正確的網段清單" {
    dummy_ifaces; host_stubs; applied_routes
    for a in any 198.51.100.0/25 198.51.100.0/25,203.0.113.0/28; do
        run bash /repo/jump/setup.sh here --config "$CONF" --corp-nets "$a" --dry-run
        [ "$status" -eq 0 ]
    done
}

@test "setup:選項的值不能是另一個選項,--dry-run 不會被吃掉" {
    dummy_ifaces; host_stubs; applied_routes
    run bash /repo/jump/setup.sh here --config "$CONF" --out --dry-run
    [ "$status" -ne 0 ]
    [[ "$output" == *"--out 要接值"* ]]
    run bash /repo/jump/egress.sh remove --config "$CONF" --lab-if --dry-run
    [ "$status" -ne 0 ]
    if calls | grep -qE 'systemctl|nmcli connection (modify|up)|systemd-run'; then false; fi
}

@test "setup:mdns-lab 成功但核心還原失敗時,remove 結束碼非零" {
    dummy_ifaces; host_stubs; applied_routes; copy_jump
    bash "$T/jump/setup.sh" here --config "$CONF"
    stub nmcli 'case "$*" in *"connection modify"*) exit 4 ;; esac; exit 0'
    run bash "$T/jump/setup.sh" remove --config "$CONF"
    [ "$status" -ne 0 ]
    calls | grep -q '^mdns-lab remove'
}

@test "setup:check 有 NG 時結束碼非零,仍會跑 mdns-lab check" {
    dummy_ifaces; host_stubs; copy_jump
    run bash "$T/jump/setup.sh" check --config "$CONF"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG lab_egress 沒有載入"* ]]
    calls | grep -q '^mdns-lab check'
}
