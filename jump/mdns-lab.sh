#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
跳板機的 mDNS:安裝 avahi,只在實驗室網卡廣播 <hostname>.local,公司側不廣播。
實驗室網卡依分流設定檔的 LAB_MAC 找出目前的名稱。

用法(在跳板機上):
  sudo bash mdns-lab.sh here   --config split-routing.conf
  bash mdns-lab.sh      check  --config split-routing.conf
  sudo bash mdns-lab.sh remove --config split-routing.conf

  here    安裝 avahi-daemon、libnss-mdns(已裝就跳過),設定 allow-interfaces=<實驗室網卡>,設定有變才重啟
  check   唯讀檢查，逐項印出 OK/NG,有 NG 時結束碼非零
  remove  移除 allow-interfaces,有變才重啟(套件不移除)
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }
grep_q() { grep "$@" >/dev/null; }

R="${SR_ROOT:-}"
AVAHI_CONF="$R/etc/avahi/avahi-daemon.conf"
PKGS=(avahi-daemon libnss-mdns)
UNITS=(avahi-daemon.service avahi-daemon.socket)
MDNS_MAC4=01:00:5e:00:00:fb
MDNS_MAC6=33:33:00:00:00:fb

load_config() {
    local line
    [ -n "$CONFIG" ] || die "要給 --config"
    [ -r "$CONFIG" ] || die "讀不到 $CONFIG"
    LAB_MAC=""; LAB_IF_WAIT=30; CORP_IF=eth0
    while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" =~ ^(LAB_MAC|LAB_IF_WAIT|CORP_IF)=(.*)$ ]] || continue
        printf -v "${BASH_REMATCH[1]}" '%s' "${BASH_REMATCH[2]}"
    done < "$CONFIG"
    LAB_MAC="$(tr 'A-F' 'a-f' <<< "$LAB_MAC")"
    [[ "$LAB_MAC" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] || die "LAB_MAC 不合規則:${LAB_MAC:-<空白>}"
    [[ "$LAB_IF_WAIT" =~ ^[0-9]+$ ]] || die "LAB_IF_WAIT 要是數字:$LAB_IF_WAIT"
    [[ "$CORP_IF" =~ ^[A-Za-z0-9_.-]{1,15}$ ]] || die "CORP_IF 不合規則:$CORP_IF"
}

find_lab_if() {
    local wait="${1:-$LAB_IF_WAIT}" found="" count=0 i
    for i in $(seq 0 "$wait"); do
        found="$(ip -o link | awk -v m="$LAB_MAC" '{for (i = 1; i < NF; i++) if ($i == "link/ether" && $(i + 1) == m) {n = $2; sub(/:$/, "", n); sub(/@.*/, "", n); print n}}')"
        count="$(printf '%s' "$found" | grep -c . || true)"
        [ "$count" -eq 1 ] && break
        [ "$i" -lt "$wait" ] && sleep 1
    done
    [ "$count" -eq 1 ] || die "MAC $LAB_MAC 應該對應 1 張網卡,找到 ${count} 張:$(printf '%s' "${found:-沒有}" | paste -sd' ')"
    [ "$found" != "$CORP_IF" ] || die "實驗室網卡 $found 不能是 CORP_IF"
    echo "$found"
}

installed() { [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)" == *" ok installed" ]]; }
masked() { [ "$(systemctl is-enabled "$1" 2>/dev/null || true)" = masked ]; }

set_allow() {
    local tmp
    [ -f "$AVAHI_CONF" ] || die "找不到 $AVAHI_CONF"
    grep_q -x '\[server\]' "$AVAHI_CONF" || die "$AVAHI_CONF 沒有 [server]"
    tmp="$(mktemp "$AVAHI_CONF.XXXXXX")" || die "無法建立暫存檔"
    if ! awk -v want="${1:+allow-interfaces=$1}" '
        /^\[/ { sec = ($0 == "[server]"); print; if (sec && want != "") print want; next }
        sec && /^[[:space:]]*allow-interfaces[[:space:]]*=/ { next }
        { print }' "$AVAHI_CONF" > "$tmp"; then
        rm -f "$tmp"; die "無法產生新的 $AVAHI_CONF"
    fi
    if cmp -s "$tmp" "$AVAHI_CONF"; then rm -f "$tmp"; return 1; fi
    if ! { chmod --reference="$AVAHI_CONF" "$tmp" && chown --reference="$AVAHI_CONF" "$tmp" && mv -f "$tmp" "$AVAHI_CONF"; }; then
        rm -f "$tmp"; die "無法寫入 $AVAHI_CONF"
    fi
    log "$AVAHI_CONF:allow-interfaces=${1:-(已移除)}"
}

current_allow() {
    awk '/^\[/ { sec = ($0 == "[server]"); next } sec && /^[[:space:]]*allow-interfaces[[:space:]]*=/ { gsub(/[[:space:]]/, ""); print }' "$AVAHI_CONF" 2>/dev/null || true
}

mdns_member() { ip maddr show dev "$1" 2>/dev/null | grep_q -e "$MDNS_MAC4" -e "$MDNS_MAC6"; }

still_masked() { [ "$?" -eq 0 ] || echo "錯誤:avahi-daemon 保持遮蔽(不會廣播),修正後重跑 here" >&2; }

cmd_here() {
    local lab p u changed=0 missing=()
    [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    lab="$(find_lab_if)"
    for p in "${PKGS[@]}"; do installed "$p" || missing+=("$p"); done
    if [ "${#missing[@]}" -gt 0 ]; then
        log "安裝 ${missing[*]},設定好只在 $lab 廣播之前先遮蔽 avahi-daemon"
        trap still_masked EXIT
        systemctl mask "${UNITS[@]}"
        apt-get update -q || die "apt-get update 失敗"
        DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-upgrade -o Dpkg::Options::=--force-confold "${missing[@]}" </dev/null \
            || die "安裝 ${missing[*]} 失敗"
    fi
    if set_allow "$lab"; then changed=1; fi
    for u in "${UNITS[@]}"; do
        if masked "$u"; then systemctl unmask "$u"; fi
    done
    trap - EXIT
    systemctl is-enabled -q avahi-daemon.service || systemctl enable avahi-daemon.service
    if ! systemctl is-active -q avahi-daemon.service; then
        systemctl enable --now avahi-daemon.service
    elif [ "$changed" -eq 1 ]; then
        systemctl restart avahi-daemon.service
    fi
    log "mDNS 只在 $lab 廣播"
}

RC=0
ok() { echo "OK $*"; }
ng() { echo "NG $*"; RC=1; }

cmd_check() {
    local lab=""
    if lab="$(find_lab_if 0 2>/dev/null)"; then ok "實驗室網卡 $lab"; else ng "找不到 MAC $LAB_MAC 的網卡"; fi
    systemctl is-active -q avahi-daemon.service && ok "avahi-daemon 執行中" || ng "avahi-daemon 沒有執行"
    systemctl is-enabled -q avahi-daemon.service && ok "avahi-daemon 開機啟動" || ng "avahi-daemon 沒有 enable"
    if [ -n "$lab" ] && [ "$(current_allow)" = "allow-interfaces=$lab" ]; then
        ok "allow-interfaces 是 $lab"
    else
        ng "avahi 的 allow-interfaces 不是實驗室網卡:${AVAHI_CONF}"
    fi
    if [ -n "$lab" ] && mdns_member "$lab"; then ok "$lab 加入 mDNS 群組"; else ng "${lab:-實驗室網卡} 沒有加入 mDNS 群組"; fi
    if ! ip link show dev "$CORP_IF" >/dev/null 2>&1; then
        ng "找不到 $CORP_IF"
    elif mdns_member "$CORP_IF"; then
        ng "$CORP_IF 加入了 mDNS 群組(會收發 UDP 5353)"
    else
        ok "$CORP_IF 沒有加入 mDNS 群組(IPv4、IPv6)"
    fi
    return "$RC"
}

cmd_remove() {
    [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    [ -f "$AVAHI_CONF" ] || { log "沒有 $AVAHI_CONF,不用移除"; return 0; }
    if set_allow ""; then systemctl try-restart avahi-daemon.service; fi
    log "已移除 allow-interfaces,avahi 會在所有網卡廣播"
}

CONFIG=""
cmd="${1:-}"; [ $# -gt 0 ] && shift
while [ $# -gt 0 ]; do
    case "$1" in
        --config) CONFIG="${2:?}"; shift 2 ;;
        -h|--help) usage 0 ;;
        *) die "不認得的參數:$1(請看 --help)" ;;
    esac
done
case "$cmd" in
    here)   load_config; cmd_here ;;
    check)  load_config; cmd_check ;;
    remove) load_config; cmd_remove ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
