#!/usr/bin/env bash
set -euo pipefail

. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/common.sh"

guard_usage() {
    cat <<'TXT'
跳板機模組 guard:入站防護(lab_guard)。公司側與上行只收已建立的連線與 DHCP 回覆。

用法(在跳板機上,用 root 執行):
  sudo bash guard.sh here   --config 檔案
  bash guard.sh      check  --config 檔案
  sudo bash guard.sh remove --config 檔案
  bash guard.sh      render --config 檔案 --out 目錄

  here    安裝 lab-guard.nft 與 lab-guard.service,載入 lab_guard
  check   lab_guard 已載入
  remove  停用並移除 lab_guard、服務與規則檔(公司側與上行的入站不再被擋)
  render  只產生檔案到目錄
TXT
    exit "${1:-1}"
}

render_guard() {
    printf 'table inet lab_guard\ndelete table inet lab_guard\ntable inet lab_guard {\n\tchain input {\n'
    printf '\t\ttype filter hook input priority -10; policy accept;\n'
    printf '\t\tiifname "%s" ct state established,related accept\n' "$CORP_IF"
    printf '\t\tiifname "%s" udp sport 67 udp dport 68 accept\n' "$CORP_IF"
    printf '\t\tiifname "%s" counter drop\n' "$CORP_IF"
    printf '\t\tiifname "%s" ct state established,related accept\n' "$UPLINK_IF"
    printf '\t\tiifname "%s" udp sport 67 udp dport 68 accept\n' "$UPLINK_IF"
    printf '\t\tiifname "%s" counter drop\n' "$UPLINK_IF"
    printf '\t\tiifname != "lo" udp dport 67 counter drop\n\t}\n}\n'
}

guard_render() {
    render_guard > "$1/lab-guard.nft"
}

guard_render_units() {
    cat > "$1/lab-guard.service" <<UNIT
[Unit]
Description=跳板機入站防護(lab_guard)
DefaultDependencies=no
After=local-fs.target
Before=network-pre.target NetworkManager.service
Wants=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f $NFT_DIR/lab-guard.nft
ExecStop=/usr/sbin/nft delete table inet lab_guard

[Install]
WantedBy=multi-user.target
UNIT
}

guard_nft_check() {
    nft -c -f "$1/lab-guard.nft" || die "lab-guard.nft 沒有通過 nft -c"
}

guard_install_rule() {
    put "$1/lab-guard.nft" "$NFT_DIR/lab-guard.nft" 0644
}

guard_install_unit() {
    put "$1/lab-guard.service" "$UNIT_DIR/lab-guard.service" 0644
}

guard_install() {
    guard_install_rule "$1"
    guard_install_unit "$1"
}

guard_apply() {
    systemctl enable --now lab-guard.service
    nft -f "$NFT_DIR/lab-guard.nft"
}

guard_remove() {
    try systemctl stop lab-guard.service
    try systemctl disable lab-guard.service
    try nft delete table inet lab_guard
    rm -f "$UNIT_DIR/lab-guard.service" "$NFT_DIR/lab-guard.nft"
    try systemctl daemon-reload
}

guard_check() {
    nft list table inet lab_guard >/dev/null 2>&1 && ok "lab_guard 已載入" || ng "lab_guard 沒有載入"
}

guard_main() {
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
            guard_render "$tmp"; guard_render_units "$tmp"
            guard_nft_check "$tmp"
            guard_install "$tmp"
            systemctl daemon-reload
            guard_apply
            log "lab_guard 已載入" ;;
        check) parse "$@"; module_opts; load_config; guard_check; return "$RC" ;;
        remove)
            parse "$@"; module_opts; load_config
            [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
            guard_remove
            log "已移除 lab_guard" ;;
        render)
            parse "$@"; module_opts; load_config
            [ -n "$OUT" ] || die "要給 --out"
            mkdir -p "$OUT"; guard_render "$OUT"; guard_render_units "$OUT"
            log "已產生到 $OUT" ;;
        -h|--help|help) guard_usage 0 ;;
        *) guard_usage ;;
    esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    usage() { guard_usage "$@"; }
    guard_main "$@"
fi
