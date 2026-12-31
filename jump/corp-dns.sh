#!/usr/bin/env bash
set -euo pipefail

. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/common.sh"

corp_dns_usage() {
    cat <<'TXT'
跳板機模組 corp-dns:公司網域交給公司 DNS,解析出的位址寫進 lab_egress 的 corp_dyn(NM 的 dnsmasq)。

用法(在跳板機上,用 root 執行):
  sudo bash corp-dns.sh here   --config 檔案
  bash corp-dns.sh      check  --config 檔案
  sudo bash corp-dns.sh remove --config 檔案
  bash corp-dns.sh      render --config 檔案 --out 目錄

  here    安裝 corp-dns.conf(實驗室連線下次啟用時生效)
  check   公司網卡不是預設 DNS
  remove  移除 corp-dns.conf
  render  只產生檔案到目錄
TXT
    exit "${1:-1}"
}

render_dns() {
    local d
    printf 'no-resolv\n'
    is_none "$NAS_IP" || printf 'server=%s\n' "$NAS_IP"
    while read -r d; do printf 'server=/%s/%s\nnftset=/%s/4#inet#lab_egress#corp_dyn\n' "$d" "$CORP_DNS" "$d"; done < <(split "$CORP_DOMAIN")
}

corp_dns_render() {
    render_dns > "$1/corp-dns.conf"
}

corp_dns_wait() {
    local i dns_ok=0
    for i in $(seq 0 "$DNS_WAIT"); do
        if resolvectl status "$CORP_IF" 2>/dev/null | grep_q "Default Route: no" && resolvectl status "$UPLINK_IF" 2>/dev/null | grep_q "Default Route: yes"; then dns_ok=1; break; fi
        [ "$i" -lt "$DNS_WAIT" ] && sleep 1
    done
    [ "$dns_ok" -eq 1 ] || on_fail "$CORP_IF 仍是預設 DNS 路由,或 $UPLINK_IF 不是(等了 ${DNS_WAIT} 秒)"
}

corp_dns_install() {
    put "$1/corp-dns.conf" "$DNS_FILE" 0644
}

corp_dns_check() {
    resolvectl status "$CORP_IF" 2>/dev/null | grep_q "Default Route: no" && ok "$CORP_IF 不是預設 DNS" || ng "$CORP_IF 是預設 DNS"
}

corp_dns_main() {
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
            corp_dns_render "$tmp"
            corp_dns_install "$tmp"
            log "已安裝 $DNS_FILE(實驗室連線下次啟用時生效)" ;;
        check) parse "$@"; module_opts; load_config; corp_dns_check; return "$RC" ;;
        remove)
            parse "$@"; module_opts; load_config
            [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
            rm -f "$DNS_FILE"
            log "已移除 $DNS_FILE" ;;
        render)
            parse "$@"; module_opts; load_config
            [ -n "$OUT" ] || die "要給 --out"
            mkdir -p "$OUT"; corp_dns_render "$OUT"
            log "已產生到 $OUT" ;;
        -h|--help|help) corp_dns_usage 0 ;;
        *) corp_dns_usage ;;
    esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    usage() { corp_dns_usage "$@"; }
    corp_dns_main "$@"
fi
