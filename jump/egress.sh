#!/usr/bin/env bash
set -euo pipefail

. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/common.sh"

egress_usage() {
    cat <<'TXT'
跳板機模組 egress:公司側只出公司(lab_egress,fail-closed)與載入失敗時的備援(lab_failsafe)。

用法(在跳板機上,用 root 執行):
  sudo bash egress.sh here   --config 檔案
  bash egress.sh      check  --config 檔案
  sudo bash egress.sh remove --config 檔案
  bash egress.sh      render --config 檔案 --out 目錄

  here    安裝 lab-egress.nft、lab-egress-failsafe.nft 與服務,載入 lab_egress,移除備援 table
  check   lab_egress 已載入
  remove  停用並移除 lab_egress、lab_failsafe、服務與規則檔
  render  只產生檔案到目錄
TXT
    exit "${1:-1}"
}

render_egress() {
    printf 'table inet lab_egress\ndelete table inet lab_egress\ntable inet lab_egress {\n'
    nft_set corp_static "$CORP_NETS"
    printf '\tset corp_dyn {\n\t\ttype ipv4_addr\n\t}\n\n'
    nft_set old_lab "$OLD_LAB_NETS"
    cat <<NFT
	chain mark_pre {
		type filter hook prerouting priority mangle; policy accept;
		iifname { "$CORP_IF", "$UPLINK_IF" } return
		ip daddr @corp_dyn meta mark set $MARK
	}

	chain mark_out {
		type route hook output priority mangle; policy accept;
		ip daddr @corp_dyn meta mark set $MARK
	}

	chain forward {
		type filter hook forward priority filter - 20; policy accept;
		iifname "$UPLINK_IF" ct state established,related accept
		iifname "$UPLINK_IF" counter drop
		iifname "$CORP_IF" ct state established,related accept
		iifname "$CORP_IF" counter drop
		oifname != "$CORP_IF" return
		ct direction reply accept
$(old_rule)
		ip daddr @corp_static counter accept
		ip daddr @corp_dyn counter accept
		meta l4proto tcp counter reject with tcp reset
		counter reject with icmpx admin-prohibited
	}

	chain output {
		type filter hook output priority filter - 20; policy accept;
		oifname != "$CORP_IF" return
		ct direction reply accept
		fib daddr type { broadcast, multicast } accept
		meta l4proto 58 accept
		udp sport 68 udp dport 67 accept
$(old_rule)
		ip daddr @corp_static counter accept
		ip daddr @corp_dyn counter accept
		meta l4proto tcp counter reject with tcp reset
		counter reject with icmpx admin-prohibited
	}

	chain postnat {
		type nat hook postrouting priority srcnat + 10; policy accept;
		oifname "$CORP_IF" meta mark $MARK masquerade
	}
}
NFT
}

render_failsafe() {
    printf 'table inet lab_failsafe\ndelete table inet lab_failsafe\ntable inet lab_failsafe {\n'
    printf '\tchain forward {\n\t\ttype filter hook forward priority filter - 30; policy accept;\n'
    printf '\t\toifname "%s" counter drop\n\t}\n\n' "$CORP_IF"
    printf '\tchain output {\n\t\ttype filter hook output priority filter - 30; policy accept;\n'
    printf '\t\toifname "%s" udp sport 68 udp dport 67 accept\n' "$CORP_IF"
    printf '\t\toifname "%s" counter drop\n\t}\n}\n' "$CORP_IF"
}

egress_render() {
    render_egress > "$1/lab-egress.nft"
    render_failsafe > "$1/lab-egress-failsafe.nft"
}

egress_render_units() {
    cat > "$1/lab-egress.service" <<UNIT
[Unit]
Description=跳板機公司側只出公司(lab_egress,fail-closed)
OnFailure=lab-egress-failsafe.service
DefaultDependencies=no
After=local-fs.target
Before=network-pre.target NetworkManager.service lab-split.service
Wants=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f $NFT_DIR/lab-egress.nft
ExecStop=/usr/sbin/nft delete table inet lab_egress

[Install]
WantedBy=multi-user.target
UNIT
    cat > "$1/lab-egress-failsafe.service" <<UNIT
[Unit]
Description=lab_egress 載入失敗時擋住公司側(lab_failsafe)
DefaultDependencies=no

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c '/usr/sbin/nft -f $NFT_DIR/lab-egress-failsafe.nft || /usr/sbin/ip link set dev $CORP_IF down'
UNIT
}

egress_nft_check() {
    local f
    for f in lab-egress.nft lab-egress-failsafe.nft; do nft -c -f "$1/$f" || die "$f 沒有通過 nft -c"; done
}

egress_install_rule() {
    put "$1/lab-egress.nft" "$NFT_DIR/lab-egress.nft" 0644
}

egress_install_failsafe() {
    put "$1/lab-egress-failsafe.nft" "$NFT_DIR/lab-egress-failsafe.nft" 0644
}

egress_install_units() {
    put "$1/lab-egress.service" "$UNIT_DIR/lab-egress.service" 0644
    put "$1/lab-egress-failsafe.service" "$UNIT_DIR/lab-egress-failsafe.service" 0644
}

egress_install() {
    egress_install_rule "$1"
    egress_install_failsafe "$1"
    egress_install_units "$1"
}

egress_apply() {
    systemctl enable --now lab-egress.service
    nft -f "$NFT_DIR/lab-egress.nft"
    try systemctl stop lab-egress-failsafe.service
    try systemctl reset-failed lab-egress.service lab-egress-failsafe.service
    if nft list table inet lab_failsafe >/dev/null 2>&1; then nft delete table inet lab_failsafe; fi
}

egress_assert_loaded() {
    nft list table inet lab_egress >/dev/null
}

egress_remove_full() {
    try systemctl stop lab-egress.service
    try systemctl disable lab-egress.service
    try nft delete table inet lab_egress
    try nft delete table inet lab_failsafe
    rm -f "$UNIT_DIR/lab-egress.service" "$NFT_DIR/lab-egress.nft" "$UNIT_DIR/lab-split.service" "$UNIT_DIR/lab-egress-failsafe.service" "$NFT_DIR/lab-egress-failsafe.nft"
    try systemctl daemon-reload
}

egress_remove() {
    try systemctl stop lab-egress.service
    try systemctl disable lab-egress.service
    try nft delete table inet lab_egress
    try nft delete table inet lab_failsafe
    rm -f "$UNIT_DIR/lab-egress.service" "$NFT_DIR/lab-egress.nft" "$UNIT_DIR/lab-egress-failsafe.service" "$NFT_DIR/lab-egress-failsafe.nft"
    try systemctl daemon-reload
}

egress_keep() {
    if ! nft list table inet lab_egress >/dev/null 2>&1 && [ -r "$NFT_DIR/lab-egress.nft" ]; then
        nft -f "$NFT_DIR/lab-egress.nft" >/dev/null 2>&1 || warn "lab_egress 載入失敗"
        try systemctl enable lab-egress.service
    fi
}

egress_check() {
    nft list table inet lab_egress >/dev/null 2>&1 && ok "lab_egress 已載入" || ng "lab_egress 沒有載入"
}

egress_main() {
    local cmd="${1:-}" tmp
    [ $# -gt 0 ] && shift
    strict_args "$@"
    case "$cmd" in
        here)
            parse "$@"; module_opts; load_config
            sim_guard
            [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
            tmp="$(mktemp -d)"; TMPD="$tmp"
            trap 'rm -rf "$TMPD"' EXIT
            egress_render "$tmp"; egress_render_units "$tmp"
            egress_nft_check "$tmp"
            egress_install "$tmp"
            systemctl daemon-reload
            egress_apply
            egress_assert_loaded
            log "lab_egress 已載入" ;;
        check) parse "$@"; module_opts; load_config; egress_check; return "$RC" ;;
        remove)
            parse "$@"; module_opts; load_config
            [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
            egress_remove
            log "已移除 lab_egress 與 lab_failsafe" ;;
        render)
            parse "$@"; module_opts; load_config
            [ -n "$OUT" ] || die "要給 --out"
            mkdir -p "$OUT"; egress_render "$OUT"; egress_render_units "$OUT"
            log "已產生到 $OUT" ;;
        -h|--help|help) egress_usage 0 ;;
        *) egress_usage ;;
    esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    usage() { egress_usage "$@"; }
    egress_main "$@"
fi
