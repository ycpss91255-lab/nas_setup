#!/usr/bin/env bats

load helper

setup() { common_setup; }
teardown() { common_teardown; }

M=/repo/jump

@test "modules:共用函式與模組通過 shellcheck" {
    cd /repo/jump
    shellcheck -s bash -S warning -e SC2034 lib/common.sh
    shellcheck -S warning -x -e SC2034 split-routing.sh egress.sh guard.sh split.sh corp-route.sh uplink.sh corp-dns.sh admin-sshd.sh setup.sh
}

@test "modules:各模組 render 合起來和 split-routing.sh render 逐檔相同" {
    set_conf ADMIN_USER admin-user; set_conf CORP_ADDR auto; set_conf SRC_TABLE 218
    bash "$M/split-routing.sh" render --config "$CONF" --out "$T/all" --lab-if labx0
    for m in egress guard corp-route corp-dns admin-sshd; do
        bash "$M/$m.sh" render --config "$CONF" --out "$T/mod"
    done
    bash "$M/split.sh" render --config "$CONF" --out "$T/mod" --lab-if labx0
    diff -r "$T/all" "$T/mod"
}

@test "modules:每個模組都有 here、check、remove 與 --help" {
    for m in egress guard split corp-route uplink corp-dns admin-sshd; do
        run bash "$M/$m.sh" --help
        [ "$status" -eq 0 ]
        [[ "$output" == *"here"* && "$output" == *"check"* && "$output" == *"remove"* ]]
        run bash "$M/$m.sh" bogus
        [ "$status" -ne 0 ]
    done
}

@test "modules:egress、guard 單獨 here、check、remove" {
    host_stubs
    run bash "$M/egress.sh" here --config "$CONF"
    [ "$status" -eq 0 ]
    nft list table inet lab_egress >/dev/null
    calls | grep -q 'systemctl enable --now lab-egress.service'
    run bash "$M/egress.sh" check --config "$CONF"
    [ "$status" -eq 0 ]
    [[ "$output" == "OK lab_egress 已載入" ]]
    run bash "$M/guard.sh" here --config "$CONF"
    [ "$status" -eq 0 ]
    nft list table inet lab_guard | grep -q '"corp0"'
    run bash "$M/guard.sh" check --config "$CONF"
    [ "$status" -eq 0 ]
    run bash "$M/guard.sh" remove --config "$CONF"
    [ "$status" -eq 0 ]
    if nft list table inet lab_guard 2>/dev/null; then false; fi
    [ ! -e "$R/etc/nftables.d/lab-guard.nft" ]
    run bash "$M/guard.sh" check --config "$CONF"
    [ "$status" -ne 0 ]
    printf 'x\n' > "$R/etc/systemd/system/lab-split.service"
    run bash "$M/egress.sh" remove --config "$CONF"
    [ "$status" -eq 0 ]
    if nft list table inet lab_egress 2>/dev/null; then false; fi
    [ ! -e "$R/etc/systemd/system/lab-egress.service" ]
    [ -e "$R/etc/systemd/system/lab-split.service" ]
}

@test "modules:split 單獨 here 安裝整個模組目錄並載入 lab_split,remove 移除" {
    dummy_ifaces; host_stubs
    run bash "$M/split.sh" here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    nft list table inet lab_split | grep -q '"labx0"'
    [ -x "$R/usr/local/lib/lab-split/split-routing.sh" ]
    [ -s "$R/usr/local/lib/lab-split/split.sh" ]
    for f in setup.sh lib/common.sh egress.sh guard.sh corp-route.sh uplink.sh corp-dns.sh admin-sshd.sh; do
        cmp "/repo/jump/$f" "$R/usr/local/lib/lab-split/$f"
    done
    nft delete table inet lab_split
    run bash "$R/usr/local/lib/lab-split/split-routing.sh" load --config "$R/etc/lab-split/split-routing.conf"
    [ "$status" -eq 0 ]
    nft list table inet lab_split | grep -q '"labx0"'
    run bash "$M/split.sh" remove --config "$CONF"
    [ "$status" -eq 0 ]
    if nft list table inet lab_split 2>/dev/null; then false; fi
    [ ! -e "$R/etc/NetworkManager/dispatcher.d/90-lab-split" ]
}

@test "modules:corp-dns 單獨 here、remove" {
    host_stubs
    run bash "$M/corp-dns.sh" here --config "$CONF"
    [ "$status" -eq 0 ]
    grep -q 'nftset=/example.net/' "$R/etc/NetworkManager/dnsmasq-shared.d/corp-dns.conf"
    run bash "$M/corp-dns.sh" remove --config "$CONF"
    [ "$status" -eq 0 ]
    [ ! -e "$R/etc/NetworkManager/dnsmasq-shared.d/corp-dns.conf" ]
}

@test "modules:admin-sshd 單獨 here、check、remove,ADMIN_USER 是 none 時停止" {
    host_stubs
    run bash "$M/admin-sshd.sh" check --config "$CONF"
    [ "$status" -ne 0 ]
    [[ "$output" == *"ADMIN_USER"* ]]
    set_conf ADMIN_USER admin-user
    mkdir -p "$R/etc/ssh/sshd_config.d"
    printf 'Include %s/etc/ssh/sshd_config.d/*.conf\n' "$R" > "$R/etc/ssh/sshd_config"
    run bash "$M/admin-sshd.sh" here --config "$CONF"
    [ "$status" -eq 0 ]
    [ -s "$R/etc/ssh/sshd_config.d/50-admin-user.conf" ]
    run bash "$M/admin-sshd.sh" check --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    run bash "$M/admin-sshd.sh" remove --config "$CONF"
    [ "$status" -eq 0 ]
    [ ! -e "$R/etc/ssh/sshd_config.d/50-admin-user.conf" ]
    calls | grep -q 'systemctl reload ssh'
}

@test "modules:uplink 單獨 check 與 uplink-check,corp-route 單獨 check" {
    dummy_ifaces; host_stubs; applied_routes
    run bash "$M/uplink.sh" uplink-check --config "$CONF"
    [ "$status" -eq 0 ]
    run bash "$M/uplink.sh" check --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK 上行網段沒有重疊"* && "$output" == *"OK up0 是預設 DNS"* ]]
    run bash "$M/corp-route.sh" check --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK fwmark 0x20000000 → table 217"* ]]
}

@test "modules:單獨執行時 --dry-run、--takeover、--full 在修改前就停止" {
    host_stubs
    set_conf ADMIN_USER admin-user
    mkdir -p "$R/etc/ssh/sshd_config.d"
    echo keep > "$R/etc/ssh/sshd_config.d/50-admin-user.conf"
    for m in egress guard split corp-route uplink corp-dns admin-sshd; do
        for a in --dry-run --takeover --full; do
            run bash "$M/$m.sh" remove --config "$CONF" "$a"
            [ "$status" -ne 0 ]
        done
        run bash "$M/$m.sh" here --config "$CONF" --dry-run
        [ "$status" -ne 0 ]
        [[ "$output" == *"--dry-run"* ]]
    done
    [ "$(cat "$R/etc/ssh/sshd_config.d/50-admin-user.conf")" = keep ]
    if calls | grep -qE 'systemctl|nmcli connection'; then false; fi
}
