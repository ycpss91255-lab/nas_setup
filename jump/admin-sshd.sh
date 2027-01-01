#!/usr/bin/env bash
set -euo pipefail

. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/common.sh"

admin_sshd_usage() {
    cat <<'TXT'
跳板機模組 admin-sshd:管理帳號(ADMIN_USER)只用 key,所有帳號只接受 LAB_NET,關閉 sshd 轉送。

用法(在跳板機上,用 root 執行):
  sudo bash admin-sshd.sh here   --config 檔案
  sudo bash admin-sshd.sh check  --config 檔案
  sudo bash admin-sshd.sh remove --config 檔案
  bash admin-sshd.sh      render --config 檔案 --out 目錄

  here    安裝 /etc/ssh/sshd_config.d/50-<ADMIN_USER>.conf,通過 sshd -t 才重新載入 sshd
  check   sshd -T 對管理帳號與一般帳號的結果符合 drop-in
  remove  移除 drop-in 並重新載入 sshd(會恢復 sshd 原本的登入與轉送設定)
  render  只產生檔案到目錄
TXT
    exit "${1:-1}"
}

neg() { split "$1" | sed 's/^/!/' | paste -sd,; }

render_sshd() {
    printf 'Match User %s\n    AuthenticationMethods publickey\n    PasswordAuthentication no\n    KbdInteractiveAuthentication no\n' "$ADMIN_USER"
    printf 'Match User %s Address *,%s\n    DenyUsers %s\n' "$ADMIN_USER" "$(neg "$LAB_NET")" "$ADMIN_USER"
    printf 'Match User *,!%s Address *,%s\n    DenyUsers *\n' "$ADMIN_USER" "$(neg "$LAB_NET")"
    printf 'Match all\n    AllowTcpForwarding no\n    AllowStreamLocalForwarding no\n    AllowAgentForwarding no\n    PermitTunnel no\n    X11Forwarding no\n'
}

admin_sshd_render() {
    is_none "$ADMIN_USER" || render_sshd > "$1/sshd-50-$ADMIN_USER.conf"
}

install_sshd() {
    local dst="$SSHD_DIR/50-$ADMIN_USER.conf" old="$TMPD/sshd-old.conf"
    rm -f "$old"
    [ ! -e "$dst" ] || cp -a "$dst" "$old"
    put "$1" "$dst" 0644
    if ! sshd -t -f "$SSHD_MAIN"; then
        if [ -e "$old" ]; then cp -a "$old" "$dst"; else rm -f "$dst"; fi
        on_fail "sshd -t 檢查 $dst 失敗,已改回原本的 sshd 設定"
    fi
    systemctl reload ssh 2>/dev/null || systemctl reload sshd
    log "sshd:$ADMIN_USER 只用 key;所有帳號只接受 $LAB_NET"
}

admin_sshd_install() {
    is_none "$ADMIN_USER" || install_sshd "$1/sshd-50-$ADMIN_USER.conf"
}

admin_sshd_check() {
    local peer other
    peer="$(first_host "$LAB_NET")"
    other="$(first_host "$(split "$CORP_NETS" | head -1)")"
    sshd_t() { sshd -T -f "$SSHD_MAIN" -C "user=$1,addr=$2,host=x,laddr=$peer,lport=22" 2>/dev/null; }
    sshd_t "$ADMIN_USER" "$peer" | grep_q -x 'authenticationmethods publickey' && ok "$ADMIN_USER 只用 key" || ng "$ADMIN_USER 不是只用 key"
    sshd_t "$ADMIN_USER" "$other" | grep_q -x "denyusers $ADMIN_USER" && ok "$ADMIN_USER 不接受 $other" || ng "$ADMIN_USER 接受 $other"
    sshd_t "lab-check-user" "$other" | grep_q -x 'denyusers \*' && ok "一般帳號不接受 $other" || ng "一般帳號接受 $other"
    sshd_t "$ADMIN_USER" "$peer" | grep_q -x 'allowtcpforwarding no' && ok "sshd 不能轉送" || ng "sshd 可以轉送"
}

admin_sshd_main() {
    local cmd="${1:-}" tmp
    [ $# -gt 0 ] && shift
    strict_args "$@"
    case "$cmd" in
        here|check|remove)
            parse "$@"; module_opts; load_config
            ! is_none "$ADMIN_USER" || die "設定檔的 ADMIN_USER 是 none,沒有 drop-in" ;;
    esac
    case "$cmd" in
        here)
            sim_guard
            [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
            tmp="$(mktemp -d)"; TMPD="$tmp"
            trap 'rm -rf "$TMPD"' EXIT
            admin_sshd_render "$tmp"
            admin_sshd_install "$tmp" ;;
        check) admin_sshd_check; return "$RC" ;;
        remove)
            [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
            rm -f "$SSHD_DIR/50-$ADMIN_USER.conf"
            sshd -t -f "$SSHD_MAIN" || die "移除後 sshd -t 失敗,請檢查 $SSHD_DIR"
            systemctl reload ssh 2>/dev/null || systemctl reload sshd
            log "已移除 $SSHD_DIR/50-$ADMIN_USER.conf" ;;
        render)
            parse "$@"; module_opts; load_config
            [ -n "$OUT" ] || die "要給 --out"
            mkdir -p "$OUT"; admin_sshd_render "$OUT"
            log "已產生到 $OUT" ;;
        -h|--help|help) admin_sshd_usage 0 ;;
        *) admin_sshd_usage ;;
    esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    usage() { admin_sshd_usage "$@"; }
    admin_sshd_main "$@"
fi
