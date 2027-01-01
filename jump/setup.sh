#!/usr/bin/env bash
set -euo pipefail

. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/common.sh"
. "$JUMP_DIR/egress.sh"
. "$JUMP_DIR/guard.sh"
. "$JUMP_DIR/split.sh"
. "$JUMP_DIR/corp-route.sh"
. "$JUMP_DIR/uplink.sh"
. "$JUMP_DIR/corp-dns.sh"
. "$JUMP_DIR/admin-sshd.sh"

setup_usage() {
    cat <<'TXT'
跳板機一鍵設定:依序呼叫各模組,先排自動還原計時器,任一檢查失敗立刻還原。

用法(在跳板機上,用 root 執行):
  sudo bash setup.sh here    --config 檔案 [--corp-nets any|公司網段] [--takeover] [--dry-run]
  sudo bash setup.sh check   --config 檔案
  sudo bash setup.sh confirm [--config 檔案]
  sudo bash setup.sh remove  --config 檔案 [--full] [--dry-run]

  here     egress → guard → corp-route → uplink → split → corp-dns → admin-sshd,再 corp-ssh、mdns-lab
  check    唯讀檢查,逐項印出 OK/NG,有 NG 時結束碼非零
  confirm  取消自動還原計時器,開機時啟用
  remove   mdns-lab 之後反向還原;預設保留 lab_egress,--full 才移除

  --corp-nets  corp-ssh 的公司來源(any 或逗號分隔的網段);沒給時沿用已安裝的設定,都沒有就跳過 corp-ssh
  已切到 SIM 閘道(jump-gateway.sh apply 之後)時 here 會拒絕執行,先 jump-gateway.sh rollback
TXT
    exit "${1:-1}"
}

CORP_SSH_NETS_ARG=""

legacy_files() {
    local f
    for f in $LEGACY; do [ ! -e "$R$f" ] || echo "$R$f"; done
}

takeover_legacy() {
    local dst f
    dst="$STATE/legacy-$(date +%Y%m%d-%H%M%S)"
    while read -r f; do
        [ -n "$f" ] || continue
        install -d -m 0700 "$dst$(dirname "${f#"$R"}")"
        mv "$f" "$dst${f#"$R"}"
        [ -L "$dst${f#"$R"}" ] || chmod a-x "$dst${f#"$R"}"
        log "舊版檔案 $f 移到 $dst${f#"$R"}"
    done < <(legacy_files)
}

render_all() {
    local dir="$1"
    mkdir -p "$dir"
    render_egress > "$dir/lab-egress.nft"
    guard_render "$dir"
    render_failsafe > "$dir/lab-egress-failsafe.nft"
    split_render "$dir" "${2:-}"
    corp_route_render "$dir"
    corp_dns_render "$dir"
    admin_sshd_render "$dir"
    egress_render_units "$dir"
    guard_render_units "$dir"
    split_render_units "$dir"
    corp_route_render_units "$dir"
    ! grep -rq '@[A-Z_]*@' "$dir" || die "產生的檔案裡留有佔位"
}

apply_failed() {
    trap - ERR
    echo "錯誤:$*,立刻還原" >&2
    try systemctl stop lab-split-rollback.timer
    ( FULL=0; DRY=0; do_remove ) || true
    exit 1
}

on_fail() { apply_failed "$@"; }

cmd_here() {
    local lab f tmp
    sim_guard
    [ "$DRY" -eq 1 ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    uplink_require_connected
    uplink_overlap || die "上行網段重疊,不套用"
    for f in "$UPLINK_CON" "$CORP_CON" "$LAB_CON"; do
        nmcli -g connection.id connection show "$f" >/dev/null 2>&1 || die "找不到 NetworkManager 連線 $f"
    done
    lab="$(find_lab_if)"
    TMPD="$(mktemp -d)"
    trap 'rm -rf "$TMPD"' EXIT
    tmp="$TMPD"
    render_all "$tmp" "$lab"
    if [ "$(id -u)" -eq 0 ]; then
        egress_nft_check "$tmp"
        guard_nft_check "$tmp"
        split_nft_check "$tmp"
    fi
    log "實驗室網卡 $lab,上行 $UPLINK_IF,公司側 $CORP_IF"
    local legacy
    legacy="$(legacy_files | paste -sd' ')"
    if [ -n "$legacy" ]; then
        [ "$TAKEOVER" -eq 1 ] || die "找到手動安裝的舊版檔案:$legacy。先執行舊版的還原,或加 --takeover 接手(舊檔移到 $STATE/legacy-<時間>)"
        log "會接手舊版:$legacy"
    fi
    if [ "$DRY" -eq 1 ]; then
        log "會備份目前的 nft、路由、netplan 與 $UPLINK_CON 的設定到 $STATE"
        log "會安裝 $NFT_DIR/lab-egress.nft、lab-guard.nft、systemd 服務、$DISPATCHER、$NETPLAN_FILE、$DNS_FILE"
        log "會排 ${ROLLBACK_MIN} 分鐘後自動還原,改 $UPLINK_CON 為預設路由(metric $UPLINK_METRIC)、DNS $UPLINK_DNS"
        return 0
    fi
    [ -z "$legacy" ] || takeover_legacy
    save_state
    install_tree
    put "$CONFIG" "$ETC_CONF" 0600
    egress_install_rule "$tmp"
    guard_install_rule "$tmp"
    egress_install_failsafe "$tmp"
    egress_install_units "$tmp"
    guard_install_unit "$tmp"
    split_install "$tmp"
    corp_route_install "$tmp"
    systemctl daemon-reload
    set -E
    trap 'apply_failed "套用途中有指令失敗"' ERR
    systemctl stop lab-split-rollback.timer lab-split-rollback.service >/dev/null 2>&1 || true
    systemctl reset-failed lab-split-rollback.service >/dev/null 2>&1 || true
    log "排 ${ROLLBACK_MIN} 分鐘後自動還原(確認沒問題後執行 confirm 取消)"
    systemd-run --unit=lab-split-rollback --on-active="${ROLLBACK_MIN}min" "$LIB_SCRIPT" remove --config "$ETC_CONF"
    egress_apply
    guard_apply
    egress_assert_loaded
    corp_route_apply "$tmp"
    uplink_apply
    corp_route_src_up
    uplink_post_check
    corp_route_post_check
    corp_dns_wait
    corp_route_domain_check
    ( split_load ) || apply_failed "載入 lab_split 失敗"
    split_start "$lab"
    corp_dns_install "$tmp"
    admin_sshd_install "$tmp"
    trap - ERR
    split_reup
    log "完成。${ROLLBACK_MIN} 分鐘內驗證(check),沒問題執行 confirm,否則會自動還原"
}

do_remove() {
    local bk
    bk="$(readlink -f "$STATE/backup" 2>/dev/null || true)"
    uplink_load_state "$bk"
    if [ "$DRY" -eq 1 ]; then
        log "會移除 lab_split、$NETPLAN_FILE、$DNS_FILE、$DISPATCHER"
        [ "$FULL" -eq 1 ] && log "會移除 lab_egress 與它的服務" || log "會保留 lab_egress"
        log "會把 $UPLINK_CON 改回 never-default=$UPLINK_NEVER_DEFAULT、metric $UPLINK_METRIC_OLD"
        return 0
    fi
    split_stop
    if [ "$FULL" -eq 1 ]; then
        egress_remove_full
    else
        egress_keep
    fi
    rm -f "$DNS_FILE" "$DISPATCHER" "$SRC_DISPATCHER" "$RUN_NFT" "$NETPLAN_FILE"
    corp_route_restore_netplan "$bk"
    uplink_restore "$bk"
    corp_route_up
    uplink_up
    corp_route_flush
    split_lab_up
    if [ "$FULL" -eq 1 ]; then
        try logger -t lab-split "已完整還原,lab_egress 已移除(備份 ${bk:-無})"
    elif nft list table inet lab_egress >/dev/null 2>&1; then
        try logger -t lab-split "已還原,保留 lab_egress:公司側只出公司(備份 ${bk:-無})"
    else
        try logger -t lab-split -p user.err "Jump restore done, but the egress firewall rules are not loaded."
        warn "lab_egress 沒有載入"
        REMOVE_RC=1
    fi
    log "已還原$([ "$FULL" -eq 1 ] && echo '(含 lab_egress)' || echo ',保留 lab_egress')"
}

cmd_remove() {
    [ "$DRY" -eq 1 ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    do_remove
    [ "$DRY" -eq 1 ] || try systemctl stop lab-split-rollback.timer
    return "$REMOVE_RC"
}

cmd_confirm() {
    [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    systemctl stop lab-split-rollback.timer || true
    systemctl enable lab-egress.service lab-guard.service lab-split.service
    log "已取消自動還原,開機時會載入 lab_egress、lab_guard、lab_split"
}

check_items() {
    egress_check
    guard_check
    split_check
    uplink_check_route
    split_check_forward
    corp_route_check
    corp_dns_check
    uplink_check_dns
}

cmd_check() {
    check_items
    return "$RC"
}

setup_corp_ssh() {
    local nets="$CORP_SSH_NETS_ARG" dropin="" conf="$R/etc/lab-corp-ssh.conf"
    if is_none "$ADMIN_USER"; then
        log "ADMIN_USER 是 none,跳過 corp-ssh"
        return 0
    fi
    if [ -r "$conf" ]; then
        [ -n "$nets" ] || nets="$(sed -n 's/^CORP_SSH_NETS=//p' "$conf" | head -1)"
        dropin="$(sed -n 's/^SSHD_DROPIN=//p' "$conf" | head -1)"
    fi
    if [ -z "$nets" ]; then
        log "沒有 --corp-nets,corp-ssh 也還沒安裝,跳過(要安裝時加 --corp-nets any 或公司網段)"
        return 0
    fi
    set -- install --corp-if "$CORP_IF" --corp-nets "$nets" --admin-user "$ADMIN_USER" --lab-net "$LAB_NET"
    [ -z "$dropin" ] || set -- "$@" --sshd-dropin "$dropin"
    if [ "$DRY" -eq 1 ]; then
        if [ "$(id -u)" -ne 0 ] || [ ! -e "$R${dropin:-/etc/ssh/sshd_config.d/50-$ADMIN_USER.conf}" ]; then
            log "會執行 corp-ssh.sh $*(要 root 且 sshd drop-in 已安裝才能預覽)"
            return 0
        fi
        set -- "$@" --dry-run
        bash "$JUMP_DIR/corp-ssh.sh" "$@" || die "corp-ssh 預覽失敗"
        return 0
    fi
    log "corp-ssh:安裝或更新 lab-corp-ssh(不改變目前的 allow/deny)"
    bash "$JUMP_DIR/corp-ssh.sh" "$@" || die "corp-ssh 安裝失敗;網路設定已套用,還原計時器仍在"
}

setup_mdns() {
    local m="$JUMP_DIR/mdns-lab.sh"
    if [ ! -f "$m" ]; then
        log "沒有 mdns-lab.sh,跳過 mDNS"
        return 0
    fi
    if [ "$DRY" -eq 1 ]; then
        log "會執行 mdns-lab.sh $1 --config $CONFIG"
        return 0
    fi
    bash "$m" "$1" --config "$CONFIG"
}

corp_nets_ok() {
    local n m oct='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
    [ "$1" != any ] || return 0
    [[ "$1" =~ ^$oct(\.$oct){3}/([89]|[12][0-9]|3[0-2])(,$oct(\.$oct){3}/([89]|[12][0-9]|3[0-2]))*$ ]] || return 1
    while read -r n; do
        m=$(( (0xffffffff << (32 - ${n#*/})) & 0xffffffff ))
        [ $(( $(ip2int "${n%/*}") & ~m & 0xffffffff )) -eq 0 ] || return 1
    done < <(split "$1")
}

setup_main() {
    local cmd="${1:-}" a
    local -a rest=()
    [ $# -gt 0 ] && shift
    while [ $# -gt 0 ]; do
        if [ "$1" = --corp-nets ] && [ "$cmd" = here ]; then
            [ $# -ge 2 ] && corp_nets_ok "$2" || die "--corp-nets 要接 any 或逗號分隔的 IPv4 網段(網路位址,前綴至少 8)"
            CORP_SSH_NETS_ARG="$2"; shift 2
        else
            rest+=("$1"); shift
        fi
    done
    set -- ${rest[@]+"${rest[@]}"}
    strict_args "$@"
    case "$cmd" in
        here)
            parse "$@"; load_config
            cmd_here
            setup_corp_ssh
            setup_mdns here || die "mdns-lab here 失敗;網路設定已套用,還原計時器仍在" ;;
        check)
            parse "$@"; load_config
            check_items
            [ ! -f "$JUMP_DIR/mdns-lab.sh" ] || bash "$JUMP_DIR/mdns-lab.sh" check --config "$CONFIG" || RC=1
            return "$RC" ;;
        remove)
            parse "$@"; load_config
            [ "$DRY" -eq 1 ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
            a=0
            setup_mdns remove || { warn "mdns-lab remove 失敗,繼續還原網路設定"; a=1; }
            cmd_remove
            return "$a" ;;
        confirm) parse "$@"; cmd_confirm ;;
        -h|--help|help) setup_usage 0 ;;
        *) setup_usage ;;
    esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    usage() { setup_usage "$@"; }
    setup_main "$@"
fi
