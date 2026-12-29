#!/usr/bin/env bats

load helper

s() { bash "$SR" "$@"; }

setup() {
    common_setup
    ip netns add lab; ip netns add up; ip netns add corp
    ip link add labx0 address 02:00:00:00:00:01 type veth peer name p0 netns lab
    ip link add up0 type veth peer name p0 netns up
    ip link add corp0 type veth peer name p0 netns corp
    ip addr add 192.0.2.1/24 dev labx0; ip link set labx0 up
    ip addr add 203.0.113.70/28 dev up0; ip link set up0 up
    ip addr add 203.0.113.2/28 dev corp0; ip link set corp0 up
    for n in lab up corp; do ip -n "$n" link set lo up; ip -n "$n" link set p0 up; done
    ip -n lab addr add 192.0.2.21/24 dev p0; ip -n lab route add default via 192.0.2.1
    ip -n up addr add 203.0.113.65/28 dev p0; ip -n up addr add 203.0.113.200/32 dev lo
    ip -n corp addr add 203.0.113.1/28 dev p0
    for a in 198.51.100.10 198.51.100.70 203.0.113.150 203.0.113.200; do ip -n corp addr add "$a/32" dev lo; done
    ip netns exec corp nft -f - <<'NFT'
table inet t {
    chain in {
        type filter hook input priority 0; policy accept;
        ip daddr 203.0.113.200 counter
    }
}
NFT
    ip route replace default via 203.0.113.1 dev corp0 metric 100
    ip route add 198.51.100.0/25 via 203.0.113.1 dev corp0
    ip route add default via 203.0.113.1 dev corp0 table 217
    ip rule add fwmark 0x20000000 lookup 217 pref 217
    nft add table ip test_nat
    nft add chain ip test_nat post '{ type nat hook postrouting priority srcnat; }'
    nft add rule ip test_nat post ip saddr 192.0.2.0/24 oifname != labx0 masquerade
    s render --config "$CONF" --out "$T/out"
}
teardown() { common_teardown; }
uplink_up() { ip route replace default via 203.0.113.65 dev up0 metric 50; }
uplink_down() { ip route del default via 203.0.113.65 dev up0 metric 50 2>/dev/null || true; }
labping() { ip netns exec lab ping -c1 -W1 "$1" >/dev/null 2>&1; }
selfping() { ping -c1 -W1 "$1" >/dev/null 2>&1; }
leaked() { ip netns exec corp nft list chain inet t in | grep -oE 'packets [0-9]+' | awk '{print $2}'; }

@test "forward:沒有規則、上行斷線時，實驗室的一般流量會從公司側漏出去(對照組)" {
    labping 203.0.113.200
    [ "$(leaked)" -gt 0 ]
}

@test "forward:只有 lab_egress、上行斷線時，實驗室與本機都出不了公司側" {
    nft -f "$T/out/lab-egress.nft"
    if labping 203.0.113.200; then false; fi
    if selfping 203.0.113.200; then false; fi
    [ "$(leaked)" -eq 0 ]
}

@test "forward:兩層規則、上行在線時一般流量走上行" {
    nft -f "$T/out/lab-egress.nft"
    s load --config "$CONF"
    uplink_up
    labping 203.0.113.200
    [ "$(leaked)" -eq 0 ]
}

@test "forward:公司固定網段走公司側，舊網段被拒絕" {
    nft -f "$T/out/lab-egress.nft"
    s load --config "$CONF"
    uplink_up
    labping 198.51.100.10
    if labping 198.51.100.70; then false; fi
}

@test "forward:corp_dyn 的位址經 mark 走公司側(實驗室與本機)" {
    nft -f "$T/out/lab-egress.nft"
    s load --config "$CONF"
    uplink_up
    if labping 203.0.113.150; then false; fi
    nft add element inet lab_egress corp_dyn '{ 203.0.113.150 }'
    labping 203.0.113.150
    selfping 203.0.113.150
}

@test "forward:兩層規則、上行斷線時一般流量立刻失敗" {
    nft -f "$T/out/lab-egress.nft"
    s load --config "$CONF"
    uplink_down
    if labping 203.0.113.200; then false; fi
    [ "$(leaked)" -eq 0 ]
    labping 198.51.100.10
}

@test "forward:只有 lab_split(lab_egress 被刪)時仍然不漏" {
    nft -f "$T/out/lab-egress.nft"
    s load --config "$CONF"
    nft delete table inet lab_egress
    uplink_down
    if labping 203.0.113.200; then false; fi
    [ "$(leaked)" -eq 0 ]
}

phoneping() { ip netns exec up ping -c1 -W1 "$1" >/dev/null 2>&1; }

@test "forward:從上行那一側進來的新連線到不了公司網段、corp_dyn 與實驗室" {
    nft -f "$T/out/lab-egress.nft"
    s load --config "$CONF"
    uplink_up
    nft add element inet lab_egress corp_dyn '{ 203.0.113.150 }'
    ip -n up route add default via 203.0.113.70
    ip -n corp route add default via 203.0.113.2
    run phoneping 198.51.100.10
    [ "$status" -ne 0 ]
    run phoneping 203.0.113.150
    [ "$status" -ne 0 ]
    run phoneping 192.0.2.21
    [ "$status" -ne 0 ]
    n="$(nft list chain inet lab_egress forward | grep -oE 'iifname "up0" counter packets [0-9]+' | awk '{print $NF}')"
    [ "${n:-0}" -ge 3 ]
    labping 203.0.113.200
    labping 198.51.100.10
}

@test "forward:從上行進來、目的地在 corp_dyn 的封包不會被打 mark" {
    s render --config "$CONF" --out "$T/out"
    grep -A3 'chain mark_pre' "$T/out/lab-egress.nft" | grep -q 'iifname { "corp0", "up0" } return'
}

@test "forward:只有備援規則時,一般流量與本機都出不了公司側" {
    s render --config "$CONF" --out "$T/out"
    nft -f "$T/out/lab-egress-failsafe.nft"
    run labping 203.0.113.200
    [ "$status" -ne 0 ]
    run selfping 203.0.113.200
    [ "$status" -ne 0 ]
    [ "$(leaked)" -eq 0 ]
}

corpdrops() { nft list chain inet lab_egress forward | sed -n 's/.*iifname "corp0" counter packets \([0-9]*\) .*drop.*/\1/p'; }

@test "forward:公司側主機連不進實驗室,實驗室連公司仍正常" {
    nft -f "$T/out/lab-egress.nft"
    s load --config "$CONF"
    ip -n corp route add 192.0.2.0/24 via 203.0.113.2
    labping 198.51.100.10
    before="$(corpdrops)"
    run ip netns exec corp ping -c1 -W1 -I 198.51.100.10 192.0.2.21
    [ "$status" -ne 0 ]
    after="$(corpdrops)"
    [ "${after:-0}" -gt "${before:-0}" ]
    labping 198.51.100.10
}

@test "forward:公司側位址的回程固定走公司側,其他流量仍走上行" {
    set_conf CORP_ADDR 203.0.113.2
    set_conf SRC_TABLE 218
    set_conf SRC_PRIORITY 214
    s render --config "$CONF" --out "$T/out"
    nft -f "$T/out/lab-egress.nft"
    s load --config "$CONF"
    uplink_up
    y="$T/out/60-lab-split.yaml"
    from="$(awk '/- from: /{f=$3} /table: 218/{if (f) {t=1}} t && /priority:/{print f; exit}' "$y")"
    prio="$(grep -A2 -- "- from: $from\$" "$y" | awk '/priority:/{print $2}')"
    via="$(grep -B2 'table: 218' "$y" | awk '/via:/{print $2; exit}')"
    [ "$from" = 203.0.113.2 ] && [ -n "$prio" ] && [ -n "$via" ]
    ip route add default via "$via" dev corp0 table 218
    ip rule add from "$from" lookup 218 priority "$prio"
    ok=0
    ip route get 203.0.113.240 from 203.0.113.2 | grep -q 'dev corp0' && ok=1
    ip rule del priority "$prio"; ip route flush table 218
    [ "$ok" = 1 ]
    ip route get 203.0.113.200 | grep -q 'dev up0'
    ip route get 203.0.113.200 from 192.0.2.21 iif labx0 | grep -q 'dev up0'
}

corpconn() { ip netns exec corp timeout 3 bash -c "exec 3<>/dev/tcp/203.0.113.2/$1" 2>/dev/null; }
guarddrops() { nft list chain inet lab_guard input | sed -n 's/.*iifname "corp0" counter packets \([0-9]*\) .*drop.*/\1/p'; }

@test "forward:公司側連跳板機本身的新連線(SSH 與其他埠)都被丟掉,跳板機自己往公司側的連線回程正常" {
    run corpconn 2222
    [ "$status" -ne 124 ]
    nft -f "$T/out/lab-guard.nft"
    before="$(guarddrops)"
    for p in 22 2222 53; do
        run corpconn "$p"
        [ "$status" -eq 124 ]
    done
    after="$(guarddrops)"
    [ "${after:-0}" -gt "${before:-0}" ]
    selfping 203.0.113.1
}

@test "forward:三張規則都載入時,實驗室連公司正常、公司側 UDP 新封包被丟掉" {
    nft -f "$T/out/lab-egress.nft"
    s load --config "$CONF"
    nft -f "$T/out/lab-guard.nft"
    labping 198.51.100.10
    before="$(guarddrops)"
    ip netns exec corp bash -c 'echo x > /dev/udp/203.0.113.2/53' || true
    ip netns exec corp bash -c 'echo x > /dev/udp/203.0.113.2/5353' || true
    after="$(guarddrops)"
    [ "$((after - before))" -ge 2 ]
    labping 198.51.100.10
}
