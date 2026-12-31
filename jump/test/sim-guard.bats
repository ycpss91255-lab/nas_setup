#!/usr/bin/env bats

load helper

setup() { common_setup; }
teardown() { common_teardown; }

sim_applied() {
    local d="$R/var/lib/lab-split/jump-gw-1"
    mkdir -p "$d"
    echo '{}' > "$d/state"
    touch "$d/applied"
    [ "${1:-}" != confirmed ] || touch "$d/confirmed"
    ln -sfn "$d" "$R/var/lib/lab-split/jump-gw-state"
}

refused() {
    [ "$status" -ne 0 ]
    [[ "$output" == *"SIM"* && "$output" == *"jump-gateway.sh rollback"* ]]
    [ ! -e "$R/etc/nftables.d/lab-egress.nft" ]
    [ ! -e "$R/etc/netplan/60-lab-split.yaml" ]
    if calls | grep -qE 'nmcli connection (modify|up)|systemd-run|netplan'; then false; fi
}

@test "sim:已切到 SIM 閘道時 setup.sh here 拒絕執行" {
    dummy_ifaces; host_stubs; applied_routes; sim_applied
    run bash /repo/jump/setup.sh here --config "$CONF"
    refused
}

@test "sim:SIM 閘道已 confirm 時 split-routing.sh here 也拒絕執行" {
    dummy_ifaces; host_stubs; applied_routes; sim_applied confirmed
    run bash /repo/jump/split-routing.sh here --config "$CONF"
    refused
}

@test "sim:切換快照連結失效時仍視為已切換,dry-run 也拒絕" {
    dummy_ifaces; host_stubs; applied_routes
    mkdir -p "$R/var/lib/lab-split"
    ln -sfn "$R/var/lib/lab-split/gone" "$R/var/lib/lab-split/jump-gw-state"
    run bash /repo/jump/setup.sh here --config "$CONF" --dry-run
    refused
}

@test "sim:已切到 SIM 閘道時單獨執行各模組的 here 也拒絕" {
    dummy_ifaces; host_stubs; applied_routes; sim_applied
    set_conf ADMIN_USER admin-user
    for m in egress guard split corp-route uplink corp-dns admin-sshd; do
        run bash "/repo/jump/$m.sh" here --config "$CONF"
        refused
    done
    [ ! -e "$R/etc/ssh/sshd_config.d/50-admin-user.conf" ]
    [ ! -e "$R/etc/NetworkManager/dnsmasq-shared.d/corp-dns.conf" ]
    if nft list tables | grep -q lab_; then false; fi
}

@test "sim:已切到 SIM 閘道時 check、load、confirm、remove 照常執行" {
    dummy_ifaces; host_stubs; applied_routes
    bash /repo/jump/split-routing.sh here --config "$CONF"
    sim_applied confirmed
    run bash /repo/jump/split-routing.sh check --config "$CONF"
    [[ "$output" != *"SIM"* ]]
    [[ "$output" == *"lab_egress"* ]]
    run bash /repo/jump/split-routing.sh load --config "$CONF"
    [ "$status" -eq 0 ]
    run bash /repo/jump/setup.sh confirm
    [ "$status" -eq 0 ]
    run bash /repo/jump/setup.sh remove --config "$CONF"
    [ "$status" -eq 0 ]
    [[ "$output" == *"已還原"* ]]
}

@test "sim:沒有切到 SIM 閘道時 here 照常套用" {
    dummy_ifaces; host_stubs; applied_routes
    run bash /repo/jump/split-routing.sh here --config "$CONF"
    [ "$status" -eq 0 ]
    nft list table inet lab_split >/dev/null
}
