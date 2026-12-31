#!/usr/bin/env bats

load helper

setup() {
    common_setup
    set_conf TABLE 216
    set_conf SRC_TABLE 217
    set_conf SRC_PRIORITY 215
    set_conf CORP_ADDR auto
    GW="$T/gw.conf"
    cat > "$GW" <<TXT
LAB_MAC=02:00:00:00:00:01
LAB_CON=lab-con
LAB_NET=192.0.2.0/24
GW=192.0.2.4
JUMP_DNS=203.0.113.53
CORP_NAME=intranet.example.net
UPLINK_CON=up-con
CORP_IF=corp0
CORP_ADDR=auto
CORP_NETS=198.51.100.0/25
CORP_SRC_RULE_PRIORITY=215
CORP_SRC_TABLE=217
CORP_NETPLAN=/etc/netplan/60-lab-split.yaml
PROBE_IP=203.0.113.4
PROBE_NAME=example.net
PROBE_UNIT=lab-uplink-probe.service
TXT
}
teardown() { common_teardown; }

copy_jump() {
    cp -a /repo/jump "$T/jump"
    printf '#!/bin/bash\necho "jump-gateway $*" >> %s/log/calls\n' "$T" > "$T/jump/jump-gateway.sh"
}
gw_set() { sed -i "s|^$1=.*|$1=$2|" "$GW"; }

@test "gateway:--help 列出 here、check、confirm、remove" {
    run bash /repo/jump/gateway.sh --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"here"* && "$output" == *"check"* && "$output" == *"confirm"* && "$output" == *"remove"* ]]
}

@test "gateway:here 切到 SIM、remove 切回、check 與 confirm 都交給 jump-gateway" {
    copy_jump
    for a in here:apply remove:rollback check:check confirm:confirm; do
        run bash "$T/jump/gateway.sh" "${a%%:*}" --config "$CONF" --gateway-config "$GW"
        echo "$output"
        [ "$status" -eq 0 ]
        calls | tail -1 | grep -qx "jump-gateway --config $GW ${a#*:}"
    done
}

@test "gateway:已在 SIM 模式時 here 照樣可以重跑,remove 可以切回" {
    copy_jump
    mkdir -p "$R/var/lib/lab-split/jump-gw-x"
    ln -s "$R/var/lib/lab-split/jump-gw-x" "$R/var/lib/lab-split/jump-gw-state"
    run bash "$T/jump/gateway.sh" here --config "$CONF" --gateway-config "$GW"
    [ "$status" -eq 0 ]
    run bash "$T/jump/gateway.sh" remove --config "$CONF" --gateway-config "$GW"
    [ "$status" -eq 0 ]
    [ "$(calls | grep -c '^jump-gateway')" -eq 2 ]
}

@test "gateway:兩份設定不一致時不切換" {
    copy_jump
    for kv in CORP_IF=eth9 LAB_MAC=02:00:00:00:00:02 LAB_CON=other LAB_NET=198.51.100.0/24 UPLINK_CON=other CORP_ADDR=198.51.100.3 CORP_SRC_TABLE=218 CORP_SRC_RULE_PRIORITY=214 CORP_NETPLAN=/etc/netplan/60-lab-eth0-company.yaml CORP_NETS=198.51.100.128/25; do
        cp "$GW" "$T/gw.bak"
        gw_set "${kv%%=*}" "${kv#*=}"
        run bash "$T/jump/gateway.sh" here --config "$CONF" --gateway-config "$GW"
        [ "$status" -ne 0 ]
        [[ "$output" == *"${kv%%=*}"* ]]
        cp "$T/gw.bak" "$GW"
    done
    if calls | grep -q '^jump-gateway'; then false; fi
}

@test "gateway:LAB_MAC 大小寫不同視為一致,固定 CORP_ADDR 兩邊相同就切換" {
    copy_jump
    gw_set LAB_MAC 02:00:00:00:00:0A
    set_conf LAB_MAC 02:00:00:00:00:0a
    set_conf CORP_ADDR 198.51.100.3
    gw_set CORP_ADDR 198.51.100.3
    run bash "$T/jump/gateway.sh" here --config "$CONF" --gateway-config "$GW"
    [ "$status" -eq 0 ]
}

@test "gateway:CORP_ADDR=none 時 jump-gateway 必須 CORP_NETPLAN=none" {
    copy_jump
    set_conf CORP_ADDR none
    gw_set CORP_ADDR 198.51.100.3
    run bash "$T/jump/gateway.sh" here --config "$CONF" --gateway-config "$GW"
    [ "$status" -ne 0 ]
    [[ "$output" == *"CORP_NETPLAN"* ]]
    gw_set CORP_NETPLAN none
    run bash "$T/jump/gateway.sh" here --config "$CONF" --gateway-config "$GW"
    [ "$status" -eq 0 ]
}

@test "gateway:安裝副本含 gateway.sh 與 jump-gateway,預設讀 /etc/lab-split/jump-gateway.conf" {
    grep -q 'gateway.sh' /repo/jump/lib/common.sh
    grep -q 'jump_gateway.py' /repo/jump/lib/common.sh
    bash /repo/jump/gateway.sh --help | grep -q '/etc/lab-split/jump-gateway.conf'
}

@test "gateway:setup 的自動還原還沒 confirm 時 here 拒絕,remove 照常" {
    copy_jump
    stub systemctl 'case "$*" in *is-active*lab-split-rollback*) exit 0 ;; esac; exit 3'
    run bash "$T/jump/gateway.sh" here --config "$CONF" --gateway-config "$GW"
    [ "$status" -ne 0 ]
    [[ "$output" == *"confirm"* ]]
    if calls | grep -q '^jump-gateway'; then false; fi
    run bash "$T/jump/gateway.sh" remove --config "$CONF" --gateway-config "$GW"
    [ "$status" -eq 0 ]
}
