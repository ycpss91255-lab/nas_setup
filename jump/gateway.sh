#!/usr/bin/env bash
set -euo pipefail

. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/common.sh"

gateway_usage() {
    cat <<'TXT'
跳板機模組 gateway:實驗室對外在 SIM 閘道與手機熱點之間一鍵切換(呼叫 jump-gateway.sh)。

用法(在跳板機上,用 root 執行):
  sudo bash gateway.sh here    --config split-routing.conf [--gateway-config 檔案]
  sudo bash gateway.sh check   --config split-routing.conf [--gateway-config 檔案]
  sudo bash gateway.sh confirm --config split-routing.conf [--gateway-config 檔案]
  sudo bash gateway.sh remove  --config split-routing.conf [--gateway-config 檔案]

  here     切到 SIM 閘道(jump-gateway.sh apply,排自動還原)
  check    檢查 SIM 閘道狀態(jump-gateway.sh check)
  confirm  確認 SIM 閘道,取消自動還原(jump-gateway.sh confirm)
  remove   切回手機熱點(jump-gateway.sh rollback)

  --gateway-config 預設 /etc/lab-split/jump-gateway.conf。切換前會比對兩份設定的
  CORP_IF、LAB_MAC、LAB_CON、LAB_NET、UPLINK_CON、CORP_NETS、CORP_ADDR、
  CORP_SRC_TABLE、CORP_SRC_RULE_PRIORITY、CORP_NETPLAN,不一致就停止。
TXT
    exit "${1:-1}"
}

gateway_load() {
    local line key val
    [ -r "$GW_CONFIG" ] || die "讀不到 $GW_CONFIG"
    declare -gA GWC=()
    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "${line//[[:space:]]/}" ] || continue
        [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || die "$GW_CONFIG:格式不對(要 KEY=值):$line"
        key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
        GWC[$key]="$val"
    done < "$GW_CONFIG"
}

gateway_same() {
    [ "${GWC[$1]-}" = "$2" ] || die "$GW_CONFIG 的 $1=${GWC[$1]-} 和 $CONFIG 不一致(要 $2)"
}

gateway_consistent() {
    gateway_same CORP_IF "$CORP_IF"
    gateway_same LAB_CON "$LAB_CON"
    gateway_same LAB_NET "$LAB_NET"
    gateway_same UPLINK_CON "$UPLINK_CON"
    gateway_same CORP_NETS "$CORP_NETS"
    [ "$(tr 'A-F' 'a-f' <<< "${GWC[LAB_MAC]-}")" = "$LAB_MAC" ] || die "$GW_CONFIG 的 LAB_MAC=${GWC[LAB_MAC]-} 和 $CONFIG 不一致(要 $LAB_MAC)"
    if is_none "$CORP_ADDR"; then
        gateway_same CORP_NETPLAN none
        return 0
    fi
    gateway_same CORP_NETPLAN "${NETPLAN_FILE#"$R"}"
    gateway_same CORP_ADDR "$CORP_ADDR"
    gateway_same CORP_SRC_TABLE "$SRC_TABLE"
    gateway_same CORP_SRC_RULE_PRIORITY "$SRC_PRIORITY"
}

gateway_main() {
    local cmd="${1:-}" action rest=()
    [ $# -gt 0 ] && shift
    GW_CONFIG=/etc/lab-split/jump-gateway.conf
    while [ $# -gt 0 ]; do
        case "$1" in
            --gateway-config) [ $# -ge 2 ] && [ -n "$2" ] && [[ "$2" != -* ]] || die "--gateway-config 要接值"; GW_CONFIG="$2"; shift 2 ;;
            *) rest+=("$1"); shift ;;
        esac
    done
    set -- ${rest[@]+"${rest[@]}"}
    strict_args "$@"
    case "$cmd" in
        here) action=apply ;;
        check) action=check ;;
        confirm) action=confirm ;;
        remove) action=rollback ;;
        -h|--help|help) gateway_usage 0 ;;
        *) gateway_usage ;;
    esac
    parse "$@"; module_opts; load_config
    gateway_load
    gateway_consistent
    if [ "$cmd" = here ] && { systemctl is-active -q lab-split-rollback.timer || systemctl is-active -q lab-split-rollback.service; } 2>/dev/null; then
        die "setup.sh 的自動還原還沒取消,到時會拆掉公司側路由。先執行 setup.sh confirm 再切 SIM"
    fi
    bash "$JUMP_DIR/jump-gateway.sh" --config "$GW_CONFIG" "$action"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    usage() { gateway_usage "$@"; }
    gateway_main "$@"
fi
