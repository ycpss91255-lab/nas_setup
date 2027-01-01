#!/usr/bin/env bats

load helper

setup() { common_setup; }
teardown() { [ "${SETUP_DONE:-}" != 1 ] || pkill dnsmasq 2>/dev/null || true; common_teardown; }
s() { bash "$SR" "$@"; }

@test "split-routing:--help 正常結束並列出子命令" {
    run s --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"here"* && "$output" == *"check"* && "$output" == *"remove"* ]]
}

@test "split-routing:沒有 --config 時停止" {
    run s check
    [ "$status" -ne 0 ]
    [[ "$output" == *"--config"* ]]
}

@test "split-routing:設定檔有不認得的鍵時停止" {
    echo "BOGUS=1" >> "$CONF"
    run s render --config "$CONF" --out "$T/out"
    [ "$status" -ne 0 ]
    [[ "$output" == *"BOGUS"* ]]
}

@test "split-routing:設定值有引號或 \$ 時停止" {
    set_conf CORP_DOMAIN 'example.net$x'
    run s render --config "$CONF" --out "$T/out"
    [ "$status" -ne 0 ]
}

@test "split-routing:網段格式錯誤時停止" {
    set_conf CORP_NETS 198.51.100.0/33
    run s render --config "$CONF" --out "$T/out"
    [ "$status" -ne 0 ]
    [[ "$output" == *"CORP_NETS"* ]]
}

@test "split-routing:UPLINK_IF 和 CORP_IF 相同時停止" {
    set_conf UPLINK_IF corp0
    run s render --config "$CONF" --out "$T/out"
    [ "$status" -ne 0 ]
    [[ "$output" == *"UPLINK_IF"* ]]
}

@test "split-routing:render 產生的檔案都帶入設定值，沒有殘留佔位，也沒有寫死的網卡" {
    run s render --config "$CONF" --out "$T/out" --lab-if labx0
    [ "$status" -eq 0 ]
    for f in lab-egress.nft lab-guard.nft lab-split.nft lab-egress.service lab-guard.service lab-split.service 60-lab-split.yaml corp-dns.conf 90-lab-split; do
        [ -s "$T/out/$f" ]
    done
    if grep -rn '@[A-Z_]*@' "$T/out"; then false; fi
    if grep -rnw -e eth0 -e wlan0 "$T/out"; then false; fi
    grep -q '"corp0"' "$T/out/lab-egress.nft"
    grep -q '198.51.100.0/25' "$T/out/lab-egress.nft"
    grep -q '198.51.100.64/26' "$T/out/lab-egress.nft"
    grep -q '0x20000000' "$T/out/lab-egress.nft"
    grep -q '"labx0"' "$T/out/lab-split.nft"
    grep -q '"up0"' "$T/out/lab-split.nft"
    grep -q '"up0"' "$T/out/lab-guard.nft"
    grep -q '"corp0"' "$T/out/lab-guard.nft"
    grep -q '02:00:00:00:00:01' "$T/out/90-lab-split"
}

@test "split-routing:render 的檔案沒有註解行" {
    s render --config "$CONF" --out "$T/out" --lab-if labx0
    if grep -nE '^[[:space:]]*#([^!]|$)' "$T/out"/*.nft "$T/out"/*.service "$T/out"/*.yaml "$T/out"/*.conf; then false; fi
    run grep -c '^#' "$T/out/90-lab-split"
    [ "$output" = 1 ]
}

@test "split-routing:render 的 nft 通過 nft -c" {
    s render --config "$CONF" --out "$T/out" --lab-if labx0
    nft -c -f "$T/out/lab-egress.nft"
    nft -c -f "$T/out/lab-guard.nft"
    nft -c -f "$T/out/lab-split.nft"
}

@test "split-routing:沒有舊網段(none)時 nft 仍然正確" {
    set_conf OLD_LAB_NETS none
    s render --config "$CONF" --out "$T/out" --lab-if labx0
    nft -c -f "$T/out/lab-egress.nft"
    nft -c -f "$T/out/lab-split.nft"
}

@test "split-routing:netplan 有公司路由、table、mark(十進位)與公司網域" {
    s render --config "$CONF" --out "$T/out"
    y="$T/out/60-lab-split.yaml"
    grep -q '^    corp0:' "$y"
    grep -q 'search: \["~example.net"\]' "$y"
    grep -q -- '- to: 198.51.100.0/25' "$y"
    grep -q 'via: 203.0.113.1' "$y"
    grep -q 'table: 217' "$y"
    grep -q 'mark: 536870912' "$y"
    grep -q 'priority: 217' "$y"
}

@test "split-routing:多個公司網段與網域都會展開" {
    set_conf CORP_NETS 198.51.100.0/25,203.0.113.128/25
    set_conf CORP_DOMAIN example.net,corp.example.com
    s render --config "$CONF" --out "$T/out"
    grep -q -- '- to: 203.0.113.128/25' "$T/out/60-lab-split.yaml"
    grep -q 'server=/corp.example.com/127.0.0.2#5353' "$T/out/corp-dns.conf"
    grep -q 'nftset=/example.net/4#inet#lab_egress#corp_dyn' "$T/out/corp-dns.conf"
    grep -q '198.51.100.0/25, 203.0.113.128/25' "$T/out/lab-egress.nft"
}

@test "split-routing:load 依 MAC 找實驗室網卡並載入 lab_split,重跑仍只有一份" {
    dummy_ifaces
    run s load --config "$CONF"
    [ "$status" -eq 0 ]
    run s load --config "$CONF"
    [ "$status" -eq 0 ]
    [ "$(nft list tables | grep -c 'inet lab_split')" -eq 1 ]
    nft list table inet lab_split | grep -q '"labx0"'
    nft list table inet lab_split | grep -q '"up0"'
    grep -q '"labx0"' $R/run/lab-split.nft
}

@test "split-routing:load 找不到 MAC 對應的網卡時停止" {
    dummy_ifaces
    set_conf LAB_MAC 02:00:00:00:00:99
    run s load --config "$CONF"
    [ "$status" -ne 0 ]
    if nft list table inet lab_split 2>/dev/null; then false; fi
}

@test "split-routing:load 在上行網卡不存在時停止" {
    dummy_ifaces
    set_conf UPLINK_IF nope0
    run s load --config "$CONF"
    [ "$status" -ne 0 ]
    [[ "$output" == *"nope0"* ]]
    if nft list table inet lab_split 2>/dev/null; then false; fi
}

@test "split-routing:load 寫出 lab.conf(目前名稱與舊名稱),內容相同時不改寫" {
    dummy_ifaces
    f=$R/etc/NetworkManager/dnsmasq-shared.d/lab.conf
    printf 'no-dhcp-interface=enx020000000001\n' > "$f"
    s load --config "$CONF"
    [ "$(cat "$f")" = "$(printf 'no-dhcp-interface=labx0\nno-dhcp-interface=enx020000000001')" ]
    m1="$(stat -c %Y.%i "$f")"; sleep 1
    s load --config "$CONF"
    [ "$(stat -c %Y.%i "$f")" = "$m1" ]
    ip link set labx0 down; ip link set labx0 name laby0; ip link set laby0 up
    s load --config "$CONF"
    grep -qx 'no-dhcp-interface=laby0' "$f"
    nft list table inet lab_split | grep -q '"laby0"'
}

@test "split-routing:load --check 只檢查，不寫 lab.conf、不載入" {
    dummy_ifaces
    f=$R/etc/NetworkManager/dnsmasq-shared.d/lab.conf
    printf 'x\n' > "$f"
    run s load --config "$CONF" --check
    [ "$status" -eq 0 ]
    [ "$(cat "$f")" = x ]
    if nft list table inet lab_split 2>/dev/null; then false; fi
}

@test "split-routing:上行網段和公司網段重疊時 check 判定失敗" {
    dummy_ifaces
    ip addr flush dev up0; ip addr add 198.51.100.10/24 dev up0
    run s uplink-check --config "$CONF"
    [ "$status" -ne 0 ]
    [[ "$output" == *"198.51.100.0/25"* ]]
    ip addr flush dev up0; ip addr add 203.0.113.70/28 dev up0
    run s uplink-check --config "$CONF"
    [ "$status" -eq 0 ]
}

@test "split-routing:公司網域經 dnsmasq 有結果並寫入 corp_dyn,其他名稱回 REFUSED" {
    s render --config "$CONF" --out "$T/out"
    d=/etc/NetworkManager/dnsmasq-shared.d; mkdir -p "$d"; c="$d/zz-jump-test-$$.conf"
    cp "$T/out/corp-dns.conf" "$c"
    nft -f "$T/out/lab-egress.nft"
    dnsmasq --conf-file=/dev/null --port=5353 --listen-address=127.0.0.2 --bind-interfaces --no-resolv --address=/example.net/198.51.100.20
    dnsmasq --conf-file=/dev/null --no-hosts --bind-interfaces --listen-address=127.0.0.1 --conf-file="$c"
    sleep 1
    [ "$(dig +short @127.0.0.1 host.example.net)" = 198.51.100.20 ]
    dig @127.0.0.1 example.com | grep -q 'status: REFUSED'
    rm -f "$c"
    nft list set inet lab_egress corp_dyn | grep -q '198.51.100.20'
}

@test "split-routing:here --dry-run 不改任何東西" {
    dummy_ifaces; host_stubs
    run s here --config "$CONF" --dry-run
    [ "$status" -eq 0 ]
    [ ! -e $R/etc/nftables.d/lab-egress.nft ]
    [ ! -e $R/etc/lab-split ]
    if nft list tables | grep -q lab_; then false; fi
    if calls | grep -qE 'nmcli connection (modify|up)|systemctl enable|systemd-run'; then false; fi
}

@test "split-routing:here 上行沒有連線時停止，不安裝" {
    dummy_ifaces; host_stubs
    UPLINK_STATE="30 (disconnected)" run s here --config "$CONF"
    [ "$status" -ne 0 ]
    [ ! -e $R/etc/nftables.d/lab-egress.nft ]
}

@test "split-routing:here 套用：安裝規則、路由、DNS、還原計時器" {
    dummy_ifaces; host_stubs; applied_routes
    run s here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '"corp0"' $R/etc/nftables.d/lab-egress.nft
    grep -q '"up0"' $R/etc/nftables.d/lab-guard.nft
    nft list table inet lab_egress >/dev/null
    nft list table inet lab_split | grep -q '"labx0"'
    grep -q 'mark: 536870912' $R/etc/netplan/60-lab-split.yaml
    grep -q 'nftset=/example.net/' $R/etc/NetworkManager/dnsmasq-shared.d/corp-dns.conf
    grep -q '02:00:00:00:00:01' $R/etc/NetworkManager/dispatcher.d/90-lab-split
    [ -x $R/usr/local/lib/lab-split/split-routing.sh ]
    cmp "$CONF" $R/etc/lab-split/split-routing.conf
    grep -q "split-routing.sh load --config $R/etc/lab-split/split-routing.conf" $R/etc/systemd/system/lab-split.service
    grep -qx 'UPLINK_NEVER_DEFAULT=yes' $R/var/lib/lab-split/backup/state.env
    calls | grep -q 'systemd-run --unit=lab-split-rollback --on-active=10min'
    calls | grep -q 'systemctl enable --now lab-egress.service'
    calls | grep -q 'netplan generate'
    calls | grep -q 'nmcli device reapply corp0'
    calls | grep -q 'nmcli connection modify up-con ipv4.never-default no ipv4.route-metric 50 ipv4.ignore-auto-dns yes ipv4.dns 203.0.113.53 ipv4.dns-search ~.'
    calls | grep -q 'nmcli connection up lab-con'
}

@test "split-routing:here 重跑不覆蓋原本的狀態，也不再備份" {
    dummy_ifaces; host_stubs; applied_routes
    printf 'old\n' > $R/etc/nftables.d/lab-guard.nft
    s here --config "$CONF"
    ls $R/var/lib/lab-split/bak/etc/nftables.d/lab-guard.nft.bak-* >/dev/null
    rm -rf $R/var/lib/lab-split/bak
    OLD_NEVER_DEFAULT=no run s here --config "$CONF"
    [ "$status" -eq 0 ]
    grep -qx 'UPLINK_NEVER_DEFAULT=yes' $R/var/lib/lab-split/backup/state.env
    if ls $R/var/lib/lab-split/bak/etc/nftables.d/*.bak-* 2>/dev/null; then false; fi
    [ "$(nft list tables | grep -c 'inet lab_split')" -eq 1 ]
}

@test "split-routing:here 套用後檢查失敗時立刻還原" {
    dummy_ifaces; host_stubs; applied_routes
    set_conf DNS_WAIT 1
    CORP_DNS_DEFAULT=yes run s here --config "$CONF"
    [ "$status" -ne 0 ]
    [[ "$output" == *"corp0"* ]]
    if nft list table inet lab_split 2>/dev/null; then false; fi
    [ ! -e $R/etc/netplan/60-lab-split.yaml ]
    calls | grep -q 'nmcli connection modify up-con ipv4.never-default yes'
}

@test "split-routing:check 套用後全部 OK,而且不寫檔" {
    dummy_ifaces; host_stubs; applied_routes
    s here --config "$CONF"
    before="$(find "$R" -newer "$CONF" -type f 2>/dev/null | sort | xargs -r md5sum)"
    run s check --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"NG"* ]]; then false; fi
    [[ "$output" == *"OK"* ]]
    [ "$(find "$R" -newer "$CONF" -type f 2>/dev/null | sort | xargs -r md5sum)" = "$before" ]
}

@test "split-routing:check 預設路由沒有走上行時 NG" {
    dummy_ifaces; host_stubs; applied_routes
    s here --config "$CONF"
    ip route del default via 203.0.113.65 dev up0 metric 50
    run s check --config "$CONF"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"* ]]
}

@test "split-routing:remove 預設保留 lab_egress,--full 才移除" {
    dummy_ifaces; host_stubs; applied_routes
    s here --config "$CONF"
    run s remove --config "$CONF"
    [ "$status" -eq 0 ]
    if nft list table inet lab_split 2>/dev/null; then false; fi
    nft list table inet lab_egress >/dev/null
    [ ! -e $R/etc/netplan/60-lab-split.yaml ]
    [ ! -e $R/etc/NetworkManager/dnsmasq-shared.d/corp-dns.conf ]
    [ ! -e $R/etc/NetworkManager/dispatcher.d/90-lab-split ]
    calls | grep -q 'nmcli connection modify up-con ipv4.never-default yes ipv4.route-metric -1'
    if ip rule | grep -q 'lookup 217'; then false; fi
    nft delete table inet lab_egress
    run s remove --config "$CONF"
    nft list table inet lab_egress >/dev/null
    run s remove --config "$CONF" --full
    [ "$status" -eq 0 ]
    if nft list table inet lab_egress 2>/dev/null; then false; fi
    [ ! -e $R/etc/nftables.d/lab-egress.nft ]
}

@test "split-routing:remove --dry-run 不改任何東西" {
    dummy_ifaces; host_stubs; applied_routes
    s here --config "$CONF"
    run s remove --config "$CONF" --dry-run
    [ "$status" -eq 0 ]
    nft list table inet lab_split >/dev/null
    [ -e $R/etc/netplan/60-lab-split.yaml ]
}

@test "split-routing:confirm 取消還原計時器並 enable 服務" {
    host_stubs
    run s confirm --config "$CONF"
    [ "$status" -eq 0 ]
    calls | grep -q 'systemctl stop lab-split-rollback.timer'
    calls | grep -q 'systemctl enable lab-egress.service lab-guard.service lab-split.service'
}

@test "split-routing:netplan 公司側用 NetworkManager,DNS 優先順序來自設定" {
    set_conf CORP_DNS_PRIORITY 210
    s render --config "$CONF" --out "$T/out"
    y="$T/out/60-lab-split.yaml"
    grep -q '^      renderer: NetworkManager' "$y"
    grep -q '^      networkmanager:' "$y"
    grep -q '^          ipv4.dns-priority: "210"' "$y"
}

@test "split-routing:CORP_DHCP=yes 時 netplan 公司側用 DHCP 且開機不等待,預設不輸出" {
    s render --config "$CONF" --out "$T/out"
    if grep -qE '^      (dhcp4|optional):' "$T/out/60-lab-split.yaml"; then false; fi
    set_conf CORP_DHCP yes
    s render --config "$CONF" --out "$T/out2"
    y="$T/out2/60-lab-split.yaml"
    [ "$(sed -n 5,7p "$y")" = "$(printf '      renderer: NetworkManager\n      optional: true\n      dhcp4: true')" ]
    set_conf CORP_DHCP maybe
    run s render --config "$CONF" --out "$T/out3"
    [ "$status" -ne 0 ]
    [[ "$output" == *"CORP_DHCP"* ]]
}

@test "split-routing:here 設定上行的 DNS 優先順序,remove 改回原值" {
    dummy_ifaces; host_stubs; applied_routes
    set_conf UPLINK_DNS_PRIORITY 40
    OLD_DNS_PRIO=7 run s here --config "$CONF"
    [ "$status" -eq 0 ]
    calls | grep 'nmcli connection modify up-con' | grep -q 'ipv4.dns-priority 40'
    grep -qx 'UPLINK_PRIO_OLD=7' $R/var/lib/lab-split/backup/state.env
    run s remove --config "$CONF"
    calls | grep 'nmcli connection modify up-con ipv4.never-default yes' | grep -q 'ipv4.dns-priority 7'
}

@test "split-routing:here 會等 DNS 預設路由移到上行" {
    dummy_ifaces; host_stubs; applied_routes
    set_conf DNS_WAIT 5
    CORP_DNS_SLOW=2 run s here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    nft list table inet lab_split >/dev/null
}

@test "split-routing:here 在公司側失去公司搜尋網域時還原" {
    dummy_ifaces; host_stubs; applied_routes
    set_conf DNS_WAIT 1
    CORP_DNS_DOMAIN= run s here --config "$CONF"
    [ "$status" -ne 0 ]
    [[ "$output" == *"~example.net"* ]]
    if nft list table inet lab_split 2>/dev/null; then false; fi
}

@test "split-routing:check 確認實驗室轉送的一般流量經上行" {
    dummy_ifaces; host_stubs; applied_routes
    s here --config "$CONF"
    run s check --config "$CONF"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK 實驗室轉送"*"up0"* ]]
}

@test "split-routing:有 NAS_IP 時,非公司名稱轉給 NAS 且不寫入 corp_dyn" {
    set_conf NAS_IP 127.0.0.3#5353
    s render --config "$CONF" --out "$T/out"
    grep -qx 'server=127.0.0.3#5353' "$T/out/corp-dns.conf"
    nft -f "$T/out/lab-egress.nft"
    d=/etc/NetworkManager/dnsmasq-shared.d; mkdir -p "$d"; c="$d/zz-jump-test-$$.conf"
    cp "$T/out/corp-dns.conf" "$c"
    dnsmasq --conf-file=/dev/null --port=5353 --listen-address=127.0.0.2 --bind-interfaces --no-resolv --address=/example.net/198.51.100.20
    dnsmasq --conf-file=/dev/null --port=5353 --listen-address=127.0.0.3 --bind-interfaces --no-resolv --address=/example.com/203.0.113.99
    dnsmasq --conf-file=/dev/null --no-hosts --bind-interfaces --listen-address=127.0.0.1 --conf-file="$c"
    sleep 1
    rm -f "$c"
    [ "$(dig +short @127.0.0.1 example.com)" = 203.0.113.99 ]
    [ "$(dig +short @127.0.0.1 host.example.net)" = 198.51.100.20 ]
    if nft list set inet lab_egress corp_dyn | grep -q '203.0.113.99'; then false; fi
    nft list set inet lab_egress corp_dyn | grep -q '198.51.100.20'
}

@test "split-routing:NAS_IP 格式錯誤時停止" {
    set_conf NAS_IP 203.0.113.300
    run s render --config "$CONF" --out "$T/out"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NAS_IP"* ]]
}

@test "split-routing:被覆蓋的檔案備份到狀態目錄,不留在會被載入或執行的目錄" {
    dummy_ifaces; host_stubs; applied_routes
    printf 'server=/example.org/192.0.2.9\n' > $R/etc/NetworkManager/dnsmasq-shared.d/corp-dns.conf
    printf '#!/bin/sh\nexit 0\n' > $R/etc/NetworkManager/dispatcher.d/90-lab-split
    chmod 0755 $R/etc/NetworkManager/dispatcher.d/90-lab-split
    run s here --config "$CONF"
    [ "$status" -eq 0 ]
    [ -z "$(find $R/etc -name '*.bak-*')" ]
    grep -q 'example.org' $R/var/lib/lab-split/bak/etc/NetworkManager/dnsmasq-shared.d/corp-dns.conf.bak-*
    [ ! -x "$(ls $R/var/lib/lab-split/bak/etc/NetworkManager/dispatcher.d/90-lab-split.bak-*)" ]
}

@test "split-routing:here 載入 lab_split 失敗時立刻還原" {
    dummy_ifaces; host_stubs; applied_routes
    real="$(command -v nft)"
    cat > "$T/bin/nft" <<SH
#!/bin/bash
if [ "\$1" = -c ] && grep -q 'table inet lab_split' "\$3" 2>/dev/null; then
    n=\$(( \$(cat "$T/log/nft-split" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$T/log/nft-split"
    [ "\$n" -lt 2 ] || exit 1
fi
exec $real "\$@"
SH
    chmod +x "$T/bin/nft"
    run s here --config "$CONF"
    [ "$status" -ne 0 ]
    [ ! -e $R/etc/netplan/60-lab-split.yaml ]
    calls | grep -q 'nmcli connection modify up-con ipv4.never-default yes'
}

legacy_install() {
    mkdir -p $R/usr/local/sbin $R/root/old-backup/netplan
    printf 'network:\n  version: 2\n' > $R/etc/netplan/60-lab-eth0-company.yaml
    printf 'no-resolv\n' > $R/etc/NetworkManager/dnsmasq-shared.d/company-only.conf
    printf '#!/bin/bash\n' > $R/usr/local/sbin/lab-split-rollback
    chmod 0755 $R/usr/local/sbin/lab-split-rollback
    mkdir -p $R/var/lib/lab-split
    cat > $R/root/old-backup/state.env <<TXT
UPLINK_CON=up-con
UPLINK_NEVER_DEFAULT=yes
UPLINK_METRIC_OLD=-1
UPLINK_DNS_OLD='203.0.113.9'
UPLINK_SEARCH_OLD=''
UPLINK_PS_OLD=0
UPLINK_PRIO_OLD=0
TXT
    ln -sfn $R/root/old-backup $R/var/lib/lab-split/backup
}

@test "split-routing:有手動安裝的舊版時,沒有 --takeover 就停止,不改任何東西" {
    dummy_ifaces; host_stubs; applied_routes; legacy_install
    run s here --config "$CONF"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--takeover"* && "$output" == *"company-only.conf"* ]]
    [ -e $R/etc/NetworkManager/dnsmasq-shared.d/company-only.conf ]
    [ ! -e $R/etc/nftables.d/lab-egress.nft ]
}

@test "split-routing:--takeover --dry-run 只列出會接手的檔案" {
    dummy_ifaces; host_stubs; applied_routes; legacy_install
    run s here --config "$CONF" --takeover --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"60-lab-eth0-company.yaml"* ]]
    [ -e $R/etc/netplan/60-lab-eth0-company.yaml ]
    [ ! -e $R/etc/nftables.d/lab-egress.nft ]
}

@test "split-routing:--takeover 把舊版檔案移到狀態目錄,沿用舊的套用前狀態" {
    dummy_ifaces; host_stubs; applied_routes; legacy_install
    run s here --config "$CONF" --takeover
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e $R/etc/netplan/60-lab-eth0-company.yaml ]
    [ ! -e $R/etc/NetworkManager/dnsmasq-shared.d/company-only.conf ]
    [ ! -e $R/usr/local/sbin/lab-split-rollback ]
    ls $R/var/lib/lab-split/legacy-*/etc/NetworkManager/dnsmasq-shared.d/company-only.conf >/dev/null
    grep -qx 'UPLINK_DNS_OLD=203.0.113.9' $R/var/lib/lab-split/backup/state.env
    run s remove --config "$CONF"
    [ "$status" -eq 0 ]
    calls | grep 'nmcli connection modify up-con ipv4.never-default yes' | grep -q 'ipv4.dns 203.0.113.9'
}

@test "split-routing:remove 之後再 here 會重新記錄套用前的狀態" {
    dummy_ifaces; host_stubs; applied_routes
    s here --config "$CONF"
    s remove --config "$CONF"
    applied_routes 2>/dev/null || true
    OLD_NEVER_DEFAULT=no run s here --config "$CONF"
    [ "$status" -eq 0 ]
    grep -qx 'UPLINK_NEVER_DEFAULT=no' $R/var/lib/lab-split/backup/state.env
}

@test "split-routing:NM 連線名稱不存在時停止,不安裝" {
    dummy_ifaces; host_stubs; applied_routes
    set_conf UPLINK_CON bad-con
    run s here --config "$CONF"
    [ "$status" -ne 0 ]
    [[ "$output" == *"bad-con"* ]]
    [ ! -e $R/etc/nftables.d/lab-egress.nft ]
}

@test "split-routing:remove 沒能留住 lab_egress 時結束碼非零並記錯誤" {
    dummy_ifaces; host_stubs; applied_routes
    s here --config "$CONF"
    nft delete table inet lab_egress
    rm -f $R/etc/nftables.d/lab-egress.nft
    run s remove --config "$CONF"
    [ "$status" -ne 0 ]
    calls | grep -qF 'logger -t lab-split -p user.err Jump restore done, but the egress firewall rules are not loaded.'
}

@test "split-routing:remove 改不回上行連線時結束碼非零" {
    dummy_ifaces; host_stubs; applied_routes
    s here --config "$CONF"
    stub nmcli 'case "$*" in *"connection modify"*) exit 4 ;; esac; exit 0'
    run s remove --config "$CONF"
    [ "$status" -ne 0 ]
    calls | grep -qF 'logger -t lab-split -p user.err Jump restore failed: up-con could not be reverted to its original settings.'
}

@test "split-routing:lab_egress 載入失敗時有備援規則擋住公司側" {
    s render --config "$CONF" --out "$T/out"
    grep -qx 'OnFailure=lab-egress-failsafe.service' "$T/out/lab-egress.service"
    grep -q "lab-egress-failsafe.nft" "$T/out/lab-egress-failsafe.service"
    grep -q 'ip link set dev corp0 down' "$T/out/lab-egress-failsafe.service"
    nft -c -f "$T/out/lab-egress-failsafe.nft"
    grep -q 'oifname "corp0" counter drop' "$T/out/lab-egress-failsafe.nft"
}

@test "split-routing:here 安裝備援規則,lab_egress 載入後移除備援 table" {
    dummy_ifaces; host_stubs; applied_routes
    nft add table inet lab_failsafe
    run s here --config "$CONF"
    [ "$status" -eq 0 ]
    [ -s $R/etc/nftables.d/lab-egress-failsafe.nft ]
    [ -s $R/etc/systemd/system/lab-egress-failsafe.service ]
    run nft list table inet lab_failsafe
    [ "$status" -ne 0 ]
}

@test "split-routing:here 的路由檢查不會把 metric 500 當成 50" {
    dummy_ifaces; host_stubs; applied_routes
    ip route del default via 203.0.113.65 dev up0 metric 50
    ip route add default via 203.0.113.65 dev up0 metric 500
    run s here --config "$CONF"
    [ "$status" -ne 0 ]
    [[ "$output" == *"metric 50"* ]]
}

@test "split-routing:--takeover 保留上行監控也會讀的 /etc/default/lab-split" {
    dummy_ifaces; host_stubs; applied_routes; legacy_install
    mkdir -p $R/etc/default
    printf 'UPLINK_IF=up0\n' > $R/etc/default/lab-split
    run s here --config "$CONF" --takeover
    [ "$status" -eq 0 ]
    [ "$(cat $R/etc/default/lab-split)" = "UPLINK_IF=up0" ]
}

@test "split-routing:here 移除備援 table 時也停掉備援 unit,之後還能再觸發" {
    dummy_ifaces; host_stubs; applied_routes
    run s here --config "$CONF"
    [ "$status" -eq 0 ]
    calls | grep -q 'systemctl stop lab-egress-failsafe.service'
}

@test "split-routing:--takeover 不會改到 symlink 指向的檔案權限" {
    dummy_ifaces; host_stubs; applied_routes; legacy_install
    printf '#!/bin/bash\n' > "$T/target.sh"; chmod 0755 "$T/target.sh"
    rm -f $R/usr/local/sbin/lab-split-rollback
    ln -s "$T/target.sh" $R/usr/local/sbin/lab-split-rollback
    run s here --config "$CONF" --takeover
    [ "$status" -eq 0 ]
    [ -x "$T/target.sh" ]
}

ssh_conf() { set_conf ADMIN_USER admin-user; }
sshd_T() { sshd -T -f "$T/sshd_config" -C "user=$1,addr=$2,host=host-a,laddr=192.0.2.1,lport=22"; }

@test "split-routing:lab_guard 公司側只收已建立的連線與 DHCP 回覆,其他新連線一律丟掉" {
    s render --config "$CONF" --out "$T/out"
    g="$T/out/lab-guard.nft"
    mapfile -t rules < <(grep -F 'iifname "corp0"' "$g" | sed 's/^[[:space:]]*//')
    [ "${#rules[@]}" -eq 3 ]
    [ "${rules[0]}" = 'iifname "corp0" ct state established,related accept' ]
    [ "${rules[1]}" = 'iifname "corp0" udp sport 67 udp dport 68 accept' ]
    [ "${rules[2]}" = 'iifname "corp0" counter drop' ]
    if grep -q 'dport 22' "$g"; then false; fi
    nft -c -f "$g"
}

@test "split-routing:設定檔還有已移除的公司端登入或黑名單鍵時停止" {
    for k in CORP_SSH_SRC=198.51.100.0/24 CORP_LOGIN_GROUPS=ops-users CORP_LOGIN_HOSTS=host-a.example.com=192.0.2.10 GUARD_TCP_PORTS=22 GUARD_UDP_PORTS=123; do
        write_conf
        echo "$k" >> "$CONF"
        run s render --config "$CONF" --out "$T/out"
        [ "$status" -ne 0 ]
        [[ "$output" == *"${k%%=*}"* ]]
    done
}

@test "split-routing:sshd drop-in:管理帳號只用 key,所有帳號只接受實驗室網段" {
    ssh_conf
    s render --config "$CONF" --out "$T/out"
    f="$T/out/sshd-50-admin-user.conf"
    [ -s "$f" ]
    printf 'Include %s\n' "$f" > "$T/sshd_config"
    sshd -t -f "$T/sshd_config"
    out="$(sshd_T admin-user 192.0.2.5)"
    grep -qx 'passwordauthentication no' <<< "$out"
    grep -qx 'kbdinteractiveauthentication no' <<< "$out"
    grep -qx 'authenticationmethods publickey' <<< "$out"
    if grep -q '^denyusers' <<< "$out"; then false; fi
    if grep -q '^denyusers' <<< "$(sshd_T alice 192.0.2.5)"; then false; fi
    for a in 198.51.100.7 203.0.113.2 203.0.113.200 198.51.100.200; do
        grep -qx 'denyusers admin-user' <<< "$(sshd_T admin-user "$a")"
        grep -qx 'denyusers \*' <<< "$(sshd_T alice "$a")"
    done
    if grep -qiE 'PermitOpen|AllowGroups|PasswordAuthentication yes' "$f"; then false; fi
}

@test "split-routing:sshd drop-in:所有帳號(含管理帳號)都不能轉送,實驗室來源仍可登入" {
    ssh_conf
    s render --config "$CONF" --out "$T/out"
    f="$T/out/sshd-50-admin-user.conf"
    printf 'Include %s\nX11Forwarding yes\nAllowTcpForwarding yes\nAllowStreamLocalForwarding yes\nPermitTunnel yes\nAllowAgentForwarding yes\n' "$f" > "$T/sshd_config"
    sshd -t -f "$T/sshd_config"
    for u in admin-user alice; do
        for a in 192.0.2.5 198.51.100.7; do
            out="$(sshd_T "$u" "$a")"
            grep -qx 'allowtcpforwarding no' <<< "$out"
            grep -qx 'allowstreamlocalforwarding no' <<< "$out"
            grep -qx 'permittunnel no' <<< "$out"
            grep -qx 'x11forwarding no' <<< "$out"
            grep -qx 'allowagentforwarding no' <<< "$out"
        done
        if grep -q '^denyusers' <<< "$(sshd_T "$u" 192.0.2.5)"; then false; fi
    done
}

@test "split-routing:here 安裝 sshd drop-in,通過 sshd -t 後重新載入" {
    dummy_ifaces; host_stubs; applied_routes; ssh_conf
    mkdir -p $R/etc/ssh/sshd_config.d
    printf 'Include %s/etc/ssh/sshd_config.d/*.conf\n' "$R" > $R/etc/ssh/sshd_config
    run s here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    [ -s $R/etc/ssh/sshd_config.d/50-admin-user.conf ]
    calls | grep -q 'systemctl reload ssh'
}

@test "split-routing:netplan 依公司側位址選路由(CORP_ADDR、SRC_TABLE、SRC_PRIORITY)" {
    set_conf CORP_ADDR 203.0.113.2
    set_conf SRC_TABLE 218
    set_conf SRC_PRIORITY 214
    s render --config "$CONF" --out "$T/out"
    y="$T/out/60-lab-split.yaml"
    grep -A2 -- '- to: default' "$y" | grep -q 'table: 218'
    grep -A2 -- '- from: 203.0.113.2$' "$y" | grep -q 'table: 218'
    grep -A2 -- '- from: 203.0.113.2$' "$y" | grep -q 'priority: 214'
}

@test "split-routing:SRC_TABLE 不能和 TABLE 相同" {
    set_conf CORP_ADDR 203.0.113.2
    set_conf SRC_TABLE 217
    run s render --config "$CONF" --out "$T/out"
    [ "$status" -ne 0 ]
    [[ "$output" == *"SRC_TABLE"* ]]
}

@test "split-routing:auto 只在 netplan 加來源表預設路由，保留原有分流" {
    set_conf SRC_TABLE 218
    s render --config "$CONF" --out "$T/base" --lab-if labx0
    set_conf CORP_ADDR auto
    s render --config "$CONF" --out "$T/out" --lab-if labx0
    for f in lab-split.nft lab-egress.nft lab-guard.nft; do
        cmp "$T/base/$f" "$T/out/$f"
    done
    y="$T/out/60-lab-split.yaml"
    grep -B2 'table: 218' "$y" | grep -F 'via: 203.0.113.1'
    [ "$(grep -c -- '- from:' "$y")" = 1 ]
    grep -F 'mark: 536870912' "$y"
    bash -n "$T/out/91-lab-corp-src"
}

@test "split-routing:auto 安裝立即生效，續租替換、斷線清除、移除清表" {
    dummy_ifaces; host_stubs; applied_routes
    set_conf CORP_ADDR auto
    set_conf SRC_TABLE 218
    set_conf SRC_PRIORITY 214
    ip route replace default via 203.0.113.1 dev corp0 table 218
    s here --config "$CONF"
    d="$R/etc/NetworkManager/dispatcher.d/91-lab-corp-src"
    s check --config "$CONF"
    ip rule show pref 214 | grep -F 'from 203.0.113.2 lookup 218'
    ip addr del 203.0.113.2/28 dev corp0
    ip addr add 203.0.113.3/28 dev corp0
    ip route replace default via 203.0.113.1 dev corp0 metric 100
    ip route replace 198.51.100.0/25 via 203.0.113.1 dev corp0
    ip route replace default via 203.0.113.1 dev corp0 table 217
    ip route replace default via 203.0.113.1 dev corp0 table 218
    "$d" up0 up
    run s check --config "$CONF"
    [ "$status" != 0 ]
    "$d" corp0 dhcp4-change
    [ "$(ip rule show pref 214 | wc -l)" = 1 ]
    ip rule show pref 214 | grep -F 'from 203.0.113.3 lookup 218'
    "$d" corp0 up
    [ "$(ip rule show pref 214 | wc -l)" = 1 ]
    ip rule show pref 214 | grep -F 'from 203.0.113.3 lookup 218'
    s check --config "$CONF"
    "$d" corp0 down
    [ -z "$(ip rule show pref 214)" ]
    "$d" corp0 up
    s remove --config "$CONF"
    [ ! -e "$d" ]
    [ -z "$(ip rule show pref 214)" ]
    [ -z "$(ip route show table 218 2>/dev/null)" ]
}
