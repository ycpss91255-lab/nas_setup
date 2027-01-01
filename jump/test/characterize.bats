#!/usr/bin/env bats

load helper

G=/repo/jump/test/golden

setup() {
    common_setup
    mkdir -p "$T/snap"
    local c real
    for c in nft ip sshd install rm mv cp ln chmod; do
        real="$(PATH=/usr/sbin:/usr/bin:/sbin:/bin command -v "$c")"
        stub "$c" "exec $real \"\$@\""
    done
}
teardown() { PATH="${PATH#"${T:-}/bin:"}"; common_teardown; }

wifi_stubs() {
    host_stubs
    stub nmcli '
case "$*" in
  "-g GENERAL.STATE device show up0") echo "${UPLINK_STATE:-100 (connected)}" ;;
  "-g connection.type connection show up-con") echo "${UP_TYPE:-}" ;;
  "-g ipv4.never-default connection show up-con") echo "${OLD_NEVER_DEFAULT:-yes}" ;;
  "-g ipv4.route-metric connection show up-con") echo "-1" ;;
  "-g ipv4.ignore-auto-dns connection show up-con") echo "no" ;;
  "-g ipv4.dns connection show up-con") echo "" ;;
  "-g ipv4.dns-search connection show up-con") echo "" ;;
  "-g 802-11-wireless.powersave connection show up-con") echo "0" ;;
  "-g ipv4.dns-priority connection show up-con") echo "${OLD_DNS_PRIO:-0}" ;;
  *"connection show bad-con"*) exit 10 ;;
esac
exit 0'
}

norm() {
    sed -e "s#$T#<T>#g" \
        -e 's#/tmp/tmp\.[A-Za-z0-9]*#<TMP>#g' \
        -e 's#\.lab\.conf\.[A-Za-z0-9]*#.lab.conf.<RND>#g' \
        -e 's#bak-[0-9]\{8\}#bak-<DATE>#g' \
        -e 's#backup-[0-9]\{8\}-[0-9]\{6\}#backup-<TIME>#g' \
        -e 's#legacy-[0-9]\{8\}-[0-9]\{6\}#legacy-<TIME>#g'
}

tree_dump() {
    local p
    while IFS= read -r p; do
        case "$p" in
            ./usr/local/lib/lab-split/*) continue ;;
        esac
        if [ -L "$R/$p" ]; then
            echo "L $p -> $(readlink "$R/$p")"
        elif [ -d "$R/$p" ]; then
            echo "d $(stat -c %a "$R/$p") $p"
        else
            echo "f $(stat -c %a "$R/$p") $p"
            case "$p" in
                */ruleset.nft|*/ip-rule.txt|*/ip-route.txt) ;;
                *) sed 's/^/  | /' "$R/$p" ;;
            esac
        fi
    done < <(cd "$R" && find . -mindepth 1 | LC_ALL=C sort)
}

dir_dump() {
    local p
    while IFS= read -r p; do
        echo "f $(stat -c %a "$1/$p") $p"
        sed 's/^/  | /' "$1/$p"
    done < <(cd "$1" && find . -type f | LC_ALL=C sort)
}

record() {
    local name="$1"
    if [ -n "${GOLDEN_RECORD:-}" ]; then
        cp "$T/snap/$name" "$GOLDEN_RECORD/$name.txt"
    else
        diff -u "$G/$name.txt" "$T/snap/$name"
    fi
}

snap() {
    local name="$1" rc=0
    shift
    : > "$T/log/calls"
    "$@" > "$T/o.out" 2> "$T/o.err" || rc=$?
    cp "$T/log/calls" "$T/o.calls"
    {
        echo "rc=$rc"
        echo "-- stdout"; cat "$T/o.out"
        echo "-- stderr"; cat "$T/o.err"
        echo "-- calls"; grep -v '^install .*/usr/local/lib/lab-split/' "$T/o.calls" || true
        echo "-- tree"; tree_dump
    } | norm > "$T/snap/$name"
    record "$name"
}

snap_render() {
    local name="$1" rc=0
    shift
    rm -rf "$T/out"
    SR_ROOT='' bash "$SR" render --config "$CONF" --out "$T/out" "$@" > "$T/o.out" 2> "$T/o.err" || rc=$?
    {
        echo "rc=$rc"
        echo "-- stdout"; cat "$T/o.out"
        echo "-- stderr"; cat "$T/o.err"
        echo "-- files"; [ ! -d "$T/out" ] || dir_dump "$T/out"
    } | norm > "$T/snap/$name"
    record "$name"
}

s() { bash "$SR" "$@"; }

@test "特徵:render 各種設定的輸出與舊版逐檔相同" {
    snap_render render-base --lab-if labx0
    snap_render render-no-lab-if
    write_conf; set_conf ADMIN_USER admin-user
    snap_render render-admin --lab-if labx0
    write_conf; set_conf CORP_ADDR auto; set_conf SRC_TABLE 218; set_conf SRC_PRIORITY 214
    snap_render render-auto --lab-if labx0
    write_conf; set_conf CORP_ADDR 203.0.113.2; set_conf SRC_TABLE 218; set_conf SRC_PRIORITY 214
    snap_render render-static --lab-if labx0
    write_conf; set_conf OLD_LAB_NETS none; set_conf NAS_IP 127.0.0.3#5353; set_conf LAB_LEGACY_IF none; set_conf LAB_DHCP_CONF /etc/x/lab.conf
    snap_render render-nas --lab-if labx0
    write_conf; set_conf CORP_NETS 198.51.100.0/25,203.0.113.128/25; set_conf CORP_DOMAIN example.net,corp.example.com; set_conf CORP_DNS_PRIORITY 210
    snap_render render-multi --lab-if labx0
}

@test "特徵:設定檔錯誤時的訊息與結束碼與舊版相同" {
    echo "BOGUS=1" >> "$CONF"
    snap_render err-bogus
    write_conf; set_conf CORP_NETS 198.51.100.0/33
    snap_render err-cidr
    write_conf; set_conf UPLINK_IF corp0
    snap_render err-same-if
    write_conf; set_conf CORP_ADDR 203.0.113.2; set_conf SRC_TABLE 217
    snap_render err-src-table
    write_conf; echo "CORP_SSH_SRC=198.51.100.0/24" >> "$CONF"
    snap_render err-removed-key
    write_conf
    snap err-no-config s check
    snap err-no-out s render --config "$CONF"
    snap err-bad-arg s check --config "$CONF" --bogus
    snap usage-help s --help
    snap usage-none s
}

@test "特徵:here、check、confirm、remove 流程與舊版相同" {
    dummy_ifaces; host_stubs; applied_routes
    snap flow-here s here --config "$CONF"
    snap flow-check s check --config "$CONF"
    snap flow-here-again s here --config "$CONF"
    snap flow-confirm s confirm
    snap flow-remove s remove --config "$CONF"
    snap flow-remove-again s remove --config "$CONF"
    snap flow-remove-full s remove --config "$CONF" --full
}

@test "特徵:Wi-Fi 上行、CORP_ADDR=auto、管理帳號的流程與舊版相同" {
    dummy_ifaces; wifi_stubs; applied_routes
    set_conf CORP_ADDR auto; set_conf SRC_TABLE 218; set_conf SRC_PRIORITY 214; set_conf ADMIN_USER admin-user
    ip route replace default via 203.0.113.1 dev corp0 table 218
    mkdir -p "$R/etc/ssh/sshd_config.d"
    printf 'Include %s/etc/ssh/sshd_config.d/*.conf\n' "$R" > "$R/etc/ssh/sshd_config"
    UP_TYPE=802-11-wireless OLD_DNS_PRIO=7 snap wifi-here s here --config "$CONF"
    UP_TYPE=802-11-wireless snap wifi-check s check --config "$CONF"
    UP_TYPE=802-11-wireless snap wifi-remove s remove --config "$CONF"
}

@test "特徵:固定 CORP_ADDR 會停用並刪掉舊的來源 dispatcher" {
    dummy_ifaces; host_stubs; applied_routes
    set_conf CORP_ADDR 203.0.113.2; set_conf SRC_TABLE 218; set_conf SRC_PRIORITY 214
    printf '#!/bin/bash\necho "src-dispatcher $*" >> %s/log/calls\n' "$T" > "$R/etc/NetworkManager/dispatcher.d/91-lab-corp-src"
    chmod 0755 "$R/etc/NetworkManager/dispatcher.d/91-lab-corp-src"
    snap static-here s here --config "$CONF"
    snap static-check s check --config "$CONF"
    snap static-remove s remove --config "$CONF"
}

@test "特徵:套用後檢查失敗、sshd -t 失敗時的還原與舊版相同" {
    dummy_ifaces; host_stubs; applied_routes
    set_conf DNS_WAIT 1
    CORP_DNS_DEFAULT=yes snap fail-dns s here --config "$CONF"
    write_conf; set_conf ADMIN_USER admin-user
    applied_routes 2>/dev/null || true
    mkdir -p "$R/etc/ssh/sshd_config.d"
    printf 'Include %s/etc/ssh/sshd_config.d/*.conf\n' "$R" > "$R/etc/ssh/sshd_config"
    stub sshd 'exit 1'
    snap fail-sshd s here --config "$CONF"
}

@test "特徵:dry-run、上行未連線、連線名稱錯誤時與舊版相同" {
    dummy_ifaces; host_stubs; applied_routes
    snap dry-here s here --config "$CONF" --dry-run
    snap dry-remove s remove --config "$CONF" --dry-run
    snap dry-remove-full s remove --config "$CONF" --dry-run --full
    UPLINK_STATE="30 (disconnected)" snap refuse-uplink s here --config "$CONF"
    set_conf UPLINK_CON bad-con
    snap refuse-con s here --config "$CONF"
}

@test "特徵:被覆蓋的檔案備份與舊版相同" {
    dummy_ifaces; host_stubs; applied_routes
    printf 'server=/example.org/192.0.2.9\n' > "$R/etc/NetworkManager/dnsmasq-shared.d/corp-dns.conf"
    printf '#!/bin/sh\nexit 0\n' > "$R/etc/NetworkManager/dispatcher.d/90-lab-split"
    chmod 0755 "$R/etc/NetworkManager/dispatcher.d/90-lab-split"
    printf 'old\n' > "$R/etc/nftables.d/lab-guard.nft"
    snap bak-here s here --config "$CONF"
}

legacy() {
    mkdir -p "$R/usr/local/sbin" "$R/root/old-backup/netplan" "$R/var/lib/lab-split"
    printf 'network:\n  version: 2\n' > "$R/etc/netplan/60-lab-eth0-company.yaml"
    printf 'no-resolv\n' > "$R/etc/NetworkManager/dnsmasq-shared.d/company-only.conf"
    printf '#!/bin/bash\n' > "$R/usr/local/sbin/lab-split-rollback"
    chmod 0755 "$R/usr/local/sbin/lab-split-rollback"
    printf "UPLINK_CON=up-con\nUPLINK_NEVER_DEFAULT=yes\nUPLINK_METRIC_OLD=-1\nUPLINK_DNS_OLD='203.0.113.9'\nUPLINK_SEARCH_OLD=''\nUPLINK_PS_OLD=0\nUPLINK_PRIO_OLD=0\n" > "$R/root/old-backup/state.env"
    ln -sfn "$R/root/old-backup" "$R/var/lib/lab-split/backup"
}

@test "特徵:接手舊版(--takeover)的流程與舊版相同" {
    dummy_ifaces; host_stubs; applied_routes; legacy
    snap legacy-refuse s here --config "$CONF"
    snap legacy-dry s here --config "$CONF" --takeover --dry-run
    snap legacy-here s here --config "$CONF" --takeover
    snap legacy-remove s remove --config "$CONF"
}

@test "特徵:load、uplink-check 與舊版相同" {
    dummy_ifaces
    printf 'no-dhcp-interface=enx020000000001\n' > "$R/etc/NetworkManager/dnsmasq-shared.d/lab.conf"
    snap load-check s load --config "$CONF" --check
    snap load s load --config "$CONF"
    snap load-again s load --config "$CONF"
    snap uplink-ok s uplink-check --config "$CONF"
    ip addr flush dev up0; ip addr add 198.51.100.10/24 dev up0
    snap uplink-overlap s uplink-check --config "$CONF"
    set_conf LAB_MAC 02:00:00:00:00:99
    snap load-no-mac s load --config "$CONF"
}

@test "特徵:安裝到系統的副本可以自己執行 load 與 remove" {
    dummy_ifaces; host_stubs; applied_routes
    s here --config "$CONF"
    lib="$R/usr/local/lib/lab-split"
    [ -x "$lib/split-routing.sh" ]
    if grep -rq '/repo' "$lib"; then false; fi
    for f in split-routing.sh setup.sh lib/common.sh egress.sh guard.sh split.sh corp-route.sh uplink.sh corp-dns.sh admin-sshd.sh; do
        [ ! -e "/repo/jump/$f" ] || cmp "/repo/jump/$f" "$lib/$f"
    done
    if [ -e /repo/jump/setup.sh ]; then
        [ "$(cd "$lib" && find . -type f | LC_ALL=C sort | paste -sd' ')" = "./admin-sshd.sh ./corp-dns.sh ./corp-route.sh ./egress.sh ./gateway.sh ./guard.sh ./jump-gateway.sh ./jump_gateway.py ./lib/common.sh ./setup.sh ./split-routing.sh ./split.sh ./uplink.sh" ]
    fi
    cp -a "$lib" "$T/lib-copy"
    nft delete table inet lab_split
    run bash "$T/lib-copy/split-routing.sh" load --config "$R/etc/lab-split/split-routing.conf"
    [ "$status" -eq 0 ]
    nft list table inet lab_split | grep -q '"labx0"'
    run bash "$lib/split-routing.sh" remove --config "$R/etc/lab-split/split-routing.conf"
    [ "$status" -eq 0 ]
    if nft list table inet lab_split 2>/dev/null; then false; fi
}

@test "特徵:套用途中指令失敗、預設路由不符、lab_split 載入失敗時的還原與舊版相同" {
    dummy_ifaces; host_stubs; applied_routes
    stub nmcli '
case "$*" in
  "-g GENERAL.STATE device show up0") echo "100 (connected)" ;;
  "-g ipv4.never-default connection show up-con") echo "yes" ;;
  "-g ipv4.route-metric connection show up-con") echo "-1" ;;
  "connection modify up-con ipv4.never-default no"*) exit 4 ;;
esac
exit 0'
    snap fail-modify s here --config "$CONF"
    host_stubs
    applied_routes 2>/dev/null || true
    ip route del default via 203.0.113.65 dev up0 metric 50
    ip route add default via 203.0.113.65 dev up0 metric 500
    sleep 1
    snap fail-route s here --config "$CONF"
    ip route del default via 203.0.113.65 dev up0 metric 500
    applied_routes 2>/dev/null || true
    real="$(PATH=/usr/sbin:/usr/bin:/sbin:/bin command -v nft)"
    cat > "$T/bin/nft" <<SH
#!/bin/bash
echo "nft \$*" >> "$T/log/calls"
if [ "\$1" = -c ] && grep -q 'table inet lab_split' "\$3" 2>/dev/null; then
    n=\$(( \$(cat "$T/log/nft-split" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$T/log/nft-split"
    [ "\$n" -lt 2 ] || exit 1
fi
exec $real "\$@"
SH
    chmod +x "$T/bin/nft"
    sleep 1
    snap fail-load s here --config "$CONF"
}

@test "特徵:--config、--out、--lab-if 缺值時的訊息與結束碼與舊版相同" {
    snap err-miss-config s check --config
    snap err-miss-out s render --config "$CONF" --out
    snap err-miss-lab-if s render --config "$CONF" --out "$T/out" --lab-if
    snap err-empty-config s check --config ""
}

@test "特徵:缺值的訊息是 bash 內建訊息,行號與舊版相同" {
    cd /repo/jump
    run bash split-routing.sh check --config
    [ "$status" -eq 1 ]
    [ "$output" = "split-routing.sh: line 146: 2: parameter null or not set" ]
    run env LC_ALL=C.UTF-8 bash split-routing.sh render --config x --out
    [ "$status" -eq 1 ]
    [ "$output" = "split-routing.sh: line 147: 2: parameter null or not set" ]
    grep -q 'bash -c' /repo/jump/lib/common.sh
}
