#!/usr/bin/env bash
set -euo pipefail

. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/common.sh"

uplink_usage() {
    cat <<'TXT'
跳板機模組 uplink:上行連線(例如手機熱點)當預設路由與預設 DNS,Wi-Fi 上行關閉省電。

用法(在跳板機上,用 root 執行):
  sudo bash uplink.sh here         --config 檔案
  bash uplink.sh      check        --config 檔案
  sudo bash uplink.sh remove       --config 檔案
  bash uplink.sh      uplink-check --config 檔案

  here          備份上行連線原設定,改成預設路由(UPLINK_METRIC)、DNS(UPLINK_DNS)(已切到 SIM 閘道時拒絕)
  check         上行網段沒有重疊;一般流量經上行;上行是預設 DNS
  remove        把上行連線改回備份的原設定
  uplink-check  檢查上行網段有沒有和公司、實驗室網段重疊
TXT
    exit "${1:-1}"
}

uplink_require_connected() {
    local state
    state="$(nmcli -g GENERAL.STATE device show "$UPLINK_IF" 2>/dev/null || true)"
    [[ "$state" == 100* ]] || die "$UPLINK_IF 沒有連線(${state:-沒有狀態}),先讓上行連上"
}

uplink_overlap() {
    local net c rc=0
    net="$(ip -4 -o route show dev "$UPLINK_IF" proto kernel scope link 2>/dev/null | awk '{print $1; exit}')"
    [ -n "$net" ] || { echo "$UPLINK_IF 沒有 IPv4 網段" >&2; return 1; }
    [[ "$net" == */* ]] || net="$net/32"
    while read -r c; do
        if overlap "$net" "$c"; then echo "上行網段 $net 和 $c 重疊" >&2; rc=1; fi
    done < <(split "$CORP_NETS"; echo "$LAB_NET"; is_none "$UPLINK_AVOID_NETS" || split "$UPLINK_AVOID_NETS")
    [ "$rc" -ne 0 ] || echo "上行網段 $net 沒有和公司、實驗室網段重疊"
    return "$rc"
}

uplink_apply() {
    set -- ipv4.never-default no ipv4.route-metric "$UPLINK_METRIC" ipv4.ignore-auto-dns yes ipv4.dns "$UPLINK_DNS" ipv4.dns-search "~." ipv4.dns-priority "$UPLINK_DNS_PRIORITY"
    [ "$(nm_get connection.type)" != 802-11-wireless ] || set -- "$@" 802-11-wireless.powersave 2
    nmcli connection modify "$UPLINK_CON" "$@"
    nmcli connection up "$UPLINK_CON"
    sleep "$SETTLE_SEC"
}

uplink_post_check() {
    ip route show default | grep_q -E "dev $UPLINK_IF( .*)? metric $UPLINK_METRIC( |$)" || on_fail "預設路由沒有經 $UPLINK_IF(metric $UPLINK_METRIC)"
}

uplink_load_state() {
    UPLINK_TYPE=""; UPLINK_NEVER_DEFAULT=yes; UPLINK_METRIC_OLD=-1; UPLINK_IGNORE_DNS_OLD=no
    UPLINK_DNS_OLD=""; UPLINK_SEARCH_OLD=""; UPLINK_PS_OLD=""; UPLINK_PRIO_OLD=0
    [ -z "$1" ] || [ ! -r "$1/state.env" ] || read_kv "$1/state.env" "$STATE_KEYS"
}

uplink_restore() {
    local bk="$1"
    set -- ipv4.never-default "$UPLINK_NEVER_DEFAULT" ipv4.route-metric "$UPLINK_METRIC_OLD" ipv4.ignore-auto-dns "$UPLINK_IGNORE_DNS_OLD" ipv4.dns "$UPLINK_DNS_OLD" ipv4.dns-search "$UPLINK_SEARCH_OLD" ipv4.dns-priority "${UPLINK_PRIO_OLD:-0}"
    [ -n "$UPLINK_TYPE" ] || UPLINK_TYPE="$(nm_get connection.type)"
    [ "$UPLINK_TYPE" != 802-11-wireless ] || [ -z "$UPLINK_PS_OLD" ] || set -- "$@" 802-11-wireless.powersave "$UPLINK_PS_OLD"
    if nmcli connection modify "$UPLINK_CON" "$@" >/dev/null 2>&1; then
        [ -z "$bk" ] || rm -f "$STATE/backup"
    else
        warn "$UPLINK_CON 改回原設定失敗,保留 $STATE/backup"
        try logger -t lab-split -p user.err "Jump restore failed: $UPLINK_CON could not be reverted to its original settings."
        REMOVE_RC=1
    fi
}

uplink_up() {
    try nmcli connection up "$UPLINK_CON"
}

uplink_check_route() {
    local dns1
    uplink_overlap >/dev/null 2>&1 && ok "上行網段沒有重疊" || ng "上行網段重疊或沒有位址"
    dns1="$(split "$UPLINK_DNS" | head -1)"
    ip route get "$dns1" 2>/dev/null | grep_q "dev $UPLINK_IF" && ok "一般流量($dns1)經 $UPLINK_IF" || ng "一般流量($dns1)沒有經 $UPLINK_IF"
}

uplink_check_dns() {
    resolvectl status "$UPLINK_IF" 2>/dev/null | grep_q "Default Route: yes" && ok "$UPLINK_IF 是預設 DNS" || ng "$UPLINK_IF 不是預設 DNS"
}

uplink_main() {
    local cmd="${1:-}" bk
    [ $# -gt 0 ] && shift
    strict_args "$@"
    case "$cmd" in
        here)
            parse "$@"; module_opts; load_config
            sim_guard
            [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
            uplink_require_connected
            uplink_overlap || die "上行網段重疊,不套用"
            nmcli -g connection.id connection show "$UPLINK_CON" >/dev/null 2>&1 || die "找不到 NetworkManager 連線 $UPLINK_CON"
            save_state
            uplink_apply
            uplink_post_check
            log "上行 $UPLINK_CON 已設為預設路由(metric $UPLINK_METRIC)、DNS $UPLINK_DNS" ;;
        check) parse "$@"; module_opts; load_config; uplink_check_route; uplink_check_dns; return "$RC" ;;
        remove)
            parse "$@"; module_opts; load_config
            [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
            bk="$(readlink -f "$STATE/backup" 2>/dev/null || true)"
            uplink_load_state "$bk"
            uplink_restore "$bk"
            uplink_up
            log "已把 $UPLINK_CON 改回原設定"
            return "$REMOVE_RC" ;;
        uplink-check) parse "$@"; module_opts; load_config; uplink_overlap ;;
        -h|--help|help) uplink_usage 0 ;;
        *) uplink_usage ;;
    esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    usage() { uplink_usage "$@"; }
    uplink_main "$@"
fi
