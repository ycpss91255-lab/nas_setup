#!/usr/bin/env bash
set -euo pipefail

. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/common.sh"

corp_route_usage() {
    cat <<'TXT'
跳板機模組 corp-route:公司側 netplan(公司網段路由、policy table、公司網域、DNS 優先順序)與公司側來源路由 dispatcher。

用法(在跳板機上,用 root 執行):
  sudo bash corp-route.sh here   --config 檔案
  bash corp-route.sh      check  --config 檔案
  sudo bash corp-route.sh remove --config 檔案
  bash corp-route.sh      render --config 檔案 --out 目錄

  here    安裝 60-lab-split.yaml 與來源 dispatcher,套用 netplan(已切到 SIM 閘道時拒絕)
  check   公司網段、有 mark 的流量經公司網卡;來源規則與 fwmark 規則存在
  remove  移除 60-lab-split.yaml 與來源 dispatcher,改回備份的 netplan,清掉規則與路由表
  render  只產生檔案到目錄
TXT
    exit "${1:-1}"
}

render_netplan() {
    local n d search=""
    while read -r d; do search+="${search:+, }\"~$d\""; done < <(split "$CORP_DOMAIN")
    printf 'network:\n  version: 2\n  ethernets:\n    %s:\n      renderer: NetworkManager\n' "$CORP_IF"
    [ "$CORP_DHCP" != yes ] || printf '      optional: true\n      dhcp4: true\n'
    printf '      nameservers:\n        search: [%s]\n      routes:\n' "$search"
    while read -r n; do printf '        - to: %s\n          via: %s\n' "$n" "$CORP_GW"; done < <(split "$CORP_NETS")
    printf '        - to: default\n          via: %s\n          table: %s\n' "$CORP_GW" "$TABLE"
    is_none "$CORP_ADDR" || printf '        - to: default\n          via: %s\n          table: %s\n' "$CORP_GW" "$SRC_TABLE"
    printf '      routing-policy:\n        - from: 0.0.0.0/0\n          mark: %s\n          table: %s\n          priority: %s\n' "$((MARK))" "$TABLE" "$TABLE"
    is_none "$CORP_ADDR" || [ "$CORP_ADDR" = auto ] || printf '        - from: %s\n          table: %s\n          priority: %s\n' "$CORP_ADDR" "$SRC_TABLE" "$SRC_PRIORITY"
    printf '      networkmanager:\n        passthrough:\n          ipv4.dns-priority: "%s"\n' "$CORP_DNS_PRIORITY"
}

corp_ipv4() {
    ip -4 -o addr show dev "$1" scope global | awk 'NR == 1 {sub(/\/.*/, "", $4); print $4}'
}

corp_route_render() {
    render_netplan > "$1/60-lab-split.yaml"
}

corp_route_render_units() {
    if [ "$CORP_ADDR" = auto ]; then
        {
            printf '#!/bin/bash\nset -euo pipefail\n'
            declare -f corp_ipv4
            cat <<DISP
[ "\$1" = "$CORP_IF" ] || exit 0
case "\$2" in
    up|dhcp4-change|down) ;;
    *) exit 0 ;;
esac
exec 9<"\$0"
flock 9
while ip -4 rule del pref "$SRC_PRIORITY" lookup "$SRC_TABLE" 2>/dev/null; do :; done
[ "\$2" != down ] || exit 0
addr="\$(corp_ipv4 "\$1")"
[ -n "\$addr" ] || exit 1
ip -4 rule add pref "$SRC_PRIORITY" from "\$addr" lookup "$SRC_TABLE"
DISP
        } > "$1/91-lab-corp-src"
        chmod 0755 "$1/91-lab-corp-src"
    fi
}

corp_route_install() {
    if [ "$CORP_ADDR" = auto ]; then
        put "$1/91-lab-corp-src" "$SRC_DISPATCHER" 0755
    elif [ -x "$SRC_DISPATCHER" ]; then
        "$SRC_DISPATCHER" "$CORP_IF" down
        rm -f "$SRC_DISPATCHER"
    fi
}

corp_route_apply() {
    put "$1/60-lab-split.yaml" "$NETPLAN_FILE" 0600
    netplan generate
    nmcli connection reload
    nmcli device reapply "$CORP_IF" || nmcli connection up "$CORP_CON"
}

corp_route_src_up() {
    [ "$CORP_ADDR" != auto ] || "$SRC_DISPATCHER" "$CORP_IF" up
}

corp_route_post_check() {
    ip rule | grep_q "fwmark $MARK lookup $TABLE" || on_fail "沒有 fwmark $MARK lookup $TABLE 的規則"
    ip route show table "$TABLE" | grep_q "default via $CORP_GW dev $CORP_IF" || on_fail "table $TABLE 沒有 default via $CORP_GW dev $CORP_IF"
}

corp_route_domain_check() {
    local d
    while read -r d; do
        resolvectl status "$CORP_IF" 2>/dev/null | grep_q -- "~$d" || on_fail "$CORP_IF 沒有 ~$d 搜尋網域"
    done < <(split "$CORP_DOMAIN")
}

corp_route_restore_netplan() {
    local bk="$1" f
    if [ -n "$bk" ] && [ -d "$bk/netplan" ]; then
        for f in "$bk"/netplan/*.yaml; do
            [ -e "$f" ] || continue
            cmp -s "$f" "$NETPLAN_DIR/$(basename "$f")" || install -m 0600 "$f" "$NETPLAN_DIR/"
        done
    fi
    try netplan generate
    try nmcli connection reload
}

corp_route_up() {
    try nmcli connection up "$CORP_CON"
}

corp_route_flush() {
    try ip rule del pref "$TABLE"
    if ! is_none "$CORP_ADDR"; then
        try ip rule del pref "$SRC_PRIORITY"
        try ip route flush table "$SRC_TABLE"
    fi
    try ip route flush table "$TABLE"
}

corp_route_check() {
    local corp_probe dns1
    dns1="$(split "$UPLINK_DNS" | head -1)"
    corp_probe="$(first_host "$(split "$CORP_NETS" | head -1)")"
    ip route get "$corp_probe" 2>/dev/null | grep_q "dev $CORP_IF" && ok "公司網段($corp_probe)經 $CORP_IF" || ng "公司網段($corp_probe)沒有經 $CORP_IF"
    ip route get "$dns1" mark "$MARK" 2>/dev/null | grep_q "dev $CORP_IF" && ok "有 mark 的流量經 $CORP_IF" || ng "有 mark 的流量沒有經 $CORP_IF"
    if [ "$CORP_ADDR" = auto ]; then
        local addr
        addr="$(corp_ipv4 "$CORP_IF" 2>/dev/null || true)"
        if [ -n "$addr" ] && ip -4 rule show pref "$SRC_PRIORITY" | awk -v addr="$addr" -v table="$SRC_TABLE" '
            $2 == "from" && $3 == addr && $4 == "lookup" && $5 == table {found=1}
            END {exit !(found && NR == 1)}'; then
            ok "來源 $addr → table $SRC_TABLE"
        else
            ng "$CORP_IF 沒有 IPv4 或缺少 from $addr lookup $SRC_TABLE"
        fi
    elif ! is_none "$CORP_ADDR"; then
        ip rule | grep_q "from $CORP_ADDR lookup $SRC_TABLE" && ok "來源 $CORP_ADDR → table $SRC_TABLE" || ng "沒有 from $CORP_ADDR lookup $SRC_TABLE"
    fi
    ip rule | grep_q "fwmark $MARK lookup $TABLE" && ok "fwmark $MARK → table $TABLE" || ng "沒有 fwmark $MARK lookup $TABLE"
}

corp_route_main() {
    local cmd="${1:-}" tmp bk
    [ $# -gt 0 ] && shift
    strict_args "$@"
    case "$cmd" in
        here)
            parse "$@"; module_opts; load_config
            sim_guard
            [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
            nmcli -g connection.id connection show "$CORP_CON" >/dev/null 2>&1 || die "找不到 NetworkManager 連線 $CORP_CON"
            tmp="$(mktemp -d)"; TMPD="$tmp"
            trap 'rm -rf "$TMPD"' EXIT
            corp_route_render "$tmp"; corp_route_render_units "$tmp"
            save_state
            corp_route_install "$tmp"
            corp_route_apply "$tmp"
            corp_route_src_up
            corp_route_post_check
            log "公司側 netplan 已套用" ;;
        check) parse "$@"; module_opts; load_config; corp_route_check; return "$RC" ;;
        remove)
            parse "$@"; module_opts; load_config
            [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
            bk="$(readlink -f "$STATE/backup" 2>/dev/null || true)"
            rm -f "$SRC_DISPATCHER" "$NETPLAN_FILE"
            corp_route_restore_netplan "$bk"
            corp_route_up
            corp_route_flush
            log "已移除公司側 netplan 與來源規則" ;;
        render)
            parse "$@"; module_opts; load_config
            [ -n "$OUT" ] || die "要給 --out"
            mkdir -p "$OUT"; corp_route_render "$OUT"; corp_route_render_units "$OUT"
            log "已產生到 $OUT" ;;
        -h|--help|help) corp_route_usage 0 ;;
        *) corp_route_usage ;;
    esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    usage() { corp_route_usage "$@"; }
    corp_route_main "$@"
fi
