#!/usr/bin/env bash
set -euo pipefail

. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/common.sh"

split_usage() {
    cat <<'TXT'
跳板機模組 split:實驗室轉送分流(lab_split)。依 LAB_MAC 找實驗室網卡,網卡換名時由 dispatcher 重新載入。

用法(在跳板機上,用 root 執行):
  sudo bash split.sh here   --config 檔案
  bash split.sh      check  --config 檔案
  sudo bash split.sh remove --config 檔案
  sudo bash split.sh load   --config 檔案 [--check]
  bash split.sh      render --config 檔案 --out 目錄 [--lab-if 網卡]

  here    安裝 lab-split.service 與 dispatcher,載入 lab_split
  check   找得到實驗室網卡;lab_split 用到實驗室網卡與上行網卡;實驗室轉送的一般流量經上行
  remove  停用 lab-split.service,移除 lab_split 與 dispatcher
  load    依 MAC 找實驗室網卡並載入 lab_split(--check 只檢查)
  render  只產生檔案到目錄
TXT
    exit "${1:-1}"
}

render_split() {
    printf 'table inet lab_split\ndelete table inet lab_split\ntable inet lab_split {\n'
    nft_set corp_static "$CORP_NETS"
    nft_set old_lab "$OLD_LAB_NETS"
    cat <<NFT
	chain forward {
		type filter hook forward priority filter - 10; policy accept;
		iifname != "$1" return
		ct state established,related accept
		oifname "$1" accept
		meta nfproto ipv6 counter reject with icmpx admin-prohibited
$(old_rule)
		oifname "$CORP_IF" ip daddr @corp_static counter accept
		oifname "$CORP_IF" meta mark $MARK counter accept
		oifname "$UPLINK_IF" counter accept
		meta l4proto tcp counter reject with tcp reset
		counter reject with icmpx admin-prohibited
	}
}
NFT
}

split_render() {
    [ -z "${2:-}" ] || render_split "$2" > "$1/lab-split.nft"
}

split_render_units() {
    cat > "$1/lab-split.service" <<UNIT
[Unit]
Description=實驗室轉送分流(lab_split)
Requires=lab-egress.service
After=lab-egress.service network-pre.target systemd-udev-settle.service
Before=NetworkManager.service network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$LIB_SCRIPT load --config $ETC_CONF
ExecStop=/usr/sbin/nft delete table inet lab_split
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
UNIT
    cat > "$1/90-lab-split" <<DISP
#!/bin/bash
[ "\$2" = up ] || exit 0
[ "\$(cat "/sys/class/net/\$1/address" 2>/dev/null)" = "$LAB_MAC" ] || exit 0
systemctl is-enabled -q lab-split.service || systemctl is-active -q lab-split.service || exit 0
grep -q "\"\$1\"" $RUN_NFT 2>/dev/null && nft list table inet lab_split >/dev/null 2>&1 && exit 0
logger -t lab-split "實驗室網卡現在是 \$1,重新載入"
systemctl restart lab-split.service
DISP
}

split_nft_check() {
    nft -c -f "$1/lab-split.nft" || die "lab-split.nft 沒有通過 nft -c"
}

split_install() {
    put "$1/lab-split.service" "$UNIT_DIR/lab-split.service" 0644
    put "$1/90-lab-split" "$DISPATCHER" 0755
}

write_lab_dhcp() {
    local want tmp dir
    dir="$(dirname "$LAB_DHCP_CONF")"
    [ -d "$dir" ] || { warn "$dir 不存在,不寫 $LAB_DHCP_CONF"; return 0; }
    want="no-dhcp-interface=$1"
    if ! is_none "$LAB_LEGACY_IF" && [ "$LAB_LEGACY_IF" != "$1" ]; then want+=$'\n'"no-dhcp-interface=$LAB_LEGACY_IF"; fi
    [ "$(cat "$LAB_DHCP_CONF" 2>/dev/null)" != "$want" ] || return 0
    tmp="$(mktemp "$dir/.lab.conf.XXXXXX")"
    printf '%s\n' "$want" > "$tmp"
    chmod 0644 "$tmp"
    mv -f "$tmp" "$LAB_DHCP_CONF"
    log "寫入 $LAB_DHCP_CONF($1 不提供 DHCP,實驗室連線下次啟用時生效)"
}

split_load() {
    local lab tmp n
    lab="$(find_lab_if)"
    for n in "$UPLINK_IF" "$CORP_IF" "$lab"; do
        ip link show dev "$n" >/dev/null 2>&1 || die "網卡 $n 不存在"
    done
    [ "$UPLINK_IF" != "$lab" ] && [ "$CORP_IF" != "$lab" ] || die "實驗室網卡 $lab 不能是 UPLINK_IF 或 CORP_IF"
    [ "$CHECK_ONLY" -eq 1 ] || write_lab_dhcp "$lab"
    tmp="$(mktemp)"
    render_split "$lab" > "$tmp"
    nft -c -f "$tmp" || { rm -f "$tmp"; die "lab_split 規則沒有通過 nft -c"; }
    echo "lab_split:LAB_IF=$lab UPLINK_IF=$UPLINK_IF CORP_IF=$CORP_IF"
    if [ "$CHECK_ONLY" -eq 1 ]; then rm -f "$tmp"; return 0; fi
    install -D -m 0644 "$tmp" "$RUN_NFT"
    rm -f "$tmp"
    nft -f "$RUN_NFT"
}

split_start() {
    systemctl start lab-split.service
    nft list table inet lab_split | grep_q "\"$1\"" || on_fail "lab_split 沒有用到 $1"
    nft list table inet lab_split | grep_q "\"$UPLINK_IF\"" || on_fail "lab_split 沒有用到 $UPLINK_IF"
}

split_reup() {
    systemd-run --unit=lab-split-reup --collect nmcli connection up "$LAB_CON" || warn "重新啟用 $LAB_CON 失敗,請手動執行 nmcli connection up $LAB_CON"
}

split_stop() {
    try systemctl stop lab-split.service
    try systemctl disable lab-split.service
    try nft delete table inet lab_split
}

split_lab_up() {
    try nmcli connection up "$LAB_CON"
}

CHECK_LAB=""
split_check() {
    CHECK_LAB=""
    if CHECK_LAB="$(find_lab_if 2>/dev/null)"; then ok "實驗室網卡 $CHECK_LAB"; else ng "找不到 MAC $LAB_MAC 的網卡"; fi
    if [ -n "$CHECK_LAB" ] && nft list table inet lab_split 2>/dev/null | grep_q "\"$CHECK_LAB\""; then ok "lab_split 用到 $CHECK_LAB"; else ng "lab_split 沒有用到實驗室網卡"; fi
    nft list table inet lab_split 2>/dev/null | grep_q "\"$UPLINK_IF\"" && ok "lab_split 用到 $UPLINK_IF" || ng "lab_split 沒有用到 $UPLINK_IF"
}

split_check_forward() {
    local lab="$CHECK_LAB" lab_ip="" lab_peer="" dns1
    dns1="$(split "$UPLINK_DNS" | head -1)"
    lab_ip="$(ip -4 -o addr show dev "${lab:-none}" 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4; exit}')"
    lab_peer="$(first_host "$LAB_NET")"
    [ "$lab_peer" != "$lab_ip" ] || lab_peer="$(int2ip $(( $(ip2int "$lab_peer") + 1 )))"
    if [ -n "$lab_ip" ] && ip route get "$dns1" from "$lab_peer" iif "$lab" 2>/dev/null | grep_q "dev $UPLINK_IF"; then ok "實驗室轉送的一般流量經 $UPLINK_IF"; else ng "實驗室轉送的一般流量沒有經 $UPLINK_IF"; fi
}

split_main() {
    local cmd="${1:-}" tmp lab
    [ $# -gt 0 ] && shift
    strict_args "$@"
    case "$cmd" in
        here)
            parse "$@"; module_opts; load_config
            sim_guard
            [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
            lab="$(find_lab_if)"
            tmp="$(mktemp -d)"; TMPD="$tmp"
            trap 'rm -rf "$TMPD"' EXIT
            split_render "$tmp" "$lab"; split_render_units "$tmp"
            split_nft_check "$tmp"
            install_tree
            put "$CONFIG" "$ETC_CONF" 0600
            split_install "$tmp"
            systemctl daemon-reload
            ( split_load ) || die "載入 lab_split 失敗"
            split_start "$lab"
            log "lab_split 已載入($lab)" ;;
        check) parse "$@"; module_opts; load_config; split_check; split_check_forward; return "$RC" ;;
        remove)
            parse "$@"; module_opts; load_config
            [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
            split_stop
            rm -f "$DISPATCHER" "$RUN_NFT"
            split_lab_up
            log "已移除 lab_split" ;;
        load) parse "$@"; module_opts; load_config; split_load ;;
        render)
            parse "$@"; module_opts; load_config
            [ -n "$OUT" ] || die "要給 --out"
            mkdir -p "$OUT"; split_render "$OUT" "$LAB_IF"; split_render_units "$OUT"
            log "已產生到 $OUT" ;;
        -h|--help|help) split_usage 0 ;;
        *) split_usage ;;
    esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    usage() { split_usage "$@"; }
    split_main "$@"
fi
