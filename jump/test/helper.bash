common_setup() {
    [ -f "${SR_DOCKERENV:-/.dockerenv}" ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"; mkdir -p "$T/bin" "$T/log"
    R="$T/root"
    export T R SR_ROOT="$R" PATH="$T/bin:$PATH"
    SR=/repo/jump/split-routing.sh
    CONF="$T/test.conf"
    write_conf
    mkdir -p "$R/etc/NetworkManager/dnsmasq-shared.d" "$R/etc/NetworkManager/dispatcher.d" "$R/etc/netplan" "$R/etc/nftables.d" "$R/etc/systemd/system" "$R/run"
    SETUP_DONE=1
}
common_teardown() {
    [ "${SETUP_DONE:-}" = 1 ] || return 0
    wipe_net
    case "${T:-}" in /tmp/tmp.*) rm -rf "$T" ;; esac
}
wipe_net() {
    [ "${SETUP_DONE:-}" = 1 ] || return 0
    local t
    for t in lab_egress lab_split lab_guard lab_failsafe; do nft delete table inet "$t" 2>/dev/null || true; done
    nft delete table ip test_nat 2>/dev/null || true
    ip rule del pref 217 2>/dev/null || true
    ip route flush table 217 2>/dev/null || true
    for t in labx0 laby0 up0 corp0; do ip link del "$t" 2>/dev/null || true; done
    for t in lab up corp; do ip netns del "$t" 2>/dev/null || true; done
}
write_conf() {
    cat > "$CONF" <<TXT
CORP_IF=corp0
CORP_CON=corp-con
CORP_GW=203.0.113.1
CORP_NETS=198.51.100.0/25
OLD_LAB_NETS=198.51.100.64/26
CORP_DOMAIN=example.net
CORP_DNS=127.0.0.2#5353
LAB_MAC=02:00:00:00:00:01
LAB_CON=lab-con
LAB_NET=192.0.2.0/24
UPLINK_IF=up0
UPLINK_CON=up-con
UPLINK_METRIC=50
UPLINK_DNS=203.0.113.53
UPLINK_AVOID_NETS=203.0.113.0/28
MARK=0x20000000
TABLE=217
ROLLBACK_MIN=10
SETTLE_SEC=0
LAB_IF_WAIT=0
TXT
}
set_conf() { sed -i "s|^$1=.*|$1=$2|" "$CONF"; grep -q "^$1=" "$CONF" || echo "$1=$2" >> "$CONF"; }
stub() {
    printf '#!/bin/bash\necho "$(basename "$0") $*" >> "%s/log/calls"\n%s\n' "$T" "${2:-exit 0}" > "$T/bin/$1"
    chmod +x "$T/bin/$1"
}
calls() { cat "$T/log/calls" 2>/dev/null || true; }
dummy_ifaces() {
    ip link add labx0 address 02:00:00:00:00:01 type dummy
    ip addr add 192.0.2.1/24 dev labx0; ip link set labx0 up
    ip link add up0 type dummy
    ip addr add 203.0.113.70/28 dev up0; ip link set up0 up
    ip link add corp0 type dummy
    ip addr add 203.0.113.2/28 dev corp0; ip link set corp0 up
}
applied_routes() {
    ip route replace default via 203.0.113.65 dev up0 metric 50
    ip route replace default via 203.0.113.1 dev corp0 metric 100
    ip route replace 198.51.100.0/25 via 203.0.113.1 dev corp0
    ip route replace default via 203.0.113.1 dev corp0 table 217
    ip rule add fwmark 0x20000000 lookup 217 pref 217
}
host_stubs() {
    stub nmcli '
case "$*" in
  "-g GENERAL.STATE device show up0") echo "${UPLINK_STATE:-100 (connected)}" ;;
  "-g ipv4.never-default connection show up-con") echo "${OLD_NEVER_DEFAULT:-yes}" ;;
  "-g ipv4.route-metric connection show up-con") echo "-1" ;;
  "-g ipv4.dns connection show up-con") echo "" ;;
  "-g ipv4.dns-search connection show up-con") echo "" ;;
  "-g 802-11-wireless.powersave connection show up-con") echo "0" ;;
  "-g ipv4.dns-priority connection show up-con") echo "${OLD_DNS_PRIO:-0}" ;;
  *"connection show bad-con"*) exit 10 ;;
esac
exit 0'
    stub netplan
    stub systemctl
    stub systemd-run
    stub logger
    stub resolvectl '
case "$2" in
  corp0)
    n=$(( $(cat "$T/log/dns-count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$T/log/dns-count"
    d="${CORP_DNS_DEFAULT:-no}"; [ "$n" -gt "${CORP_DNS_SLOW:-0}" ] || d=yes
    echo "Default Route: $d"; echo "DNS Domain: ${CORP_DNS_DOMAIN-~example.net}" ;;
  up0) echo "Default Route: yes" ;;
esac'
}

nsx() {
    local name="$1"
    shift
    nsenter --net="/run/netns/$name" "$@"
}
