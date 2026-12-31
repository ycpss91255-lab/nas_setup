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
MDNS_MAC=01:00:5e:00:00:fb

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
    local found="" count=0 i
    for i in $(seq 0 "$LAB_IF_WAIT"); do
        found="$(ip -o link | awk -v m="$LAB_MAC" '{for (i = 1; i < NF; i++) if ($i == "link/ether" && $(i + 1) == m) {n = $2; sub(/:$/, "", n); sub(/@.*/, "", n); print n}}')"
        count="$(printf '%s' "$found" | grep -c . || true)"
        [ "$count" -eq 1 ] && break
        [ "$i" -lt "$LAB_IF_WAIT" ] && sleep 1
    done
    [ "$count" -eq 1 ] || die "MAC $LAB_MAC 應該對應 1 張網卡,找到 ${count} 張:${found:-沒有}"
    [ "$found" != "$CORP_IF" ] || die "實驗室網卡 $found 不能是 CORP_IF"
    echo "$found"
}

installed() { [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)" == *" ok installed" ]]; }

set_allow() {
    local tmp
    [ -f "$AVAHI_CONF" ] || die "找不到 $AVAHI_CONF"
    grep_q -x '\[server\]' "$AVAHI_CONF" || die "$AVAHI_CONF 沒有 [server]"
    tmp="$(mktemp)"
    awk -v want="${1:+allow-interfaces=$1}" '
        /^\[/ { sec = ($0 == "[server]"); print; if (sec && want != "") print want; next }
        sec && /^[[:space:]]*allow-interfaces[[:space:]]*=/ { next }
        { print }' "$AVAHI_CONF" > "$tmp"
    if cmp -s "$tmp" "$AVAHI_CONF"; then rm -f "$tmp"; return 1; fi
    cat "$tmp" > "$AVAHI_CONF"
    rm -f "$tmp"
    log "$AVAHI_CONF:allow-interfaces=${1:-(已移除)}"
}

current_allow() {
    sed -n '/^\[server\]/,/^\[/p' "$AVAHI_CONF" 2>/dev/null | grep '^[[:space:]]*allow-interfaces[[:space:]]*=' | tr -d '[:space:]' || true
}

cmd_here() {
    local lab p missing=()
    [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    lab="$(find_lab_if)"
    for p in "${PKGS[@]}"; do installed "$p" || missing+=("$p"); done
    if [ "${#missing[@]}" -gt 0 ]; then
        log "安裝 ${missing[*]},設定好只在 $lab 廣播之前先遮蔽 avahi-daemon"
        systemctl mask "${UNITS[@]}"
        if ! { apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-upgrade -o Dpkg::Options::=--force-confold "${missing[@]}" </dev/null; }; then
            systemctl unmask "${UNITS[@]}"
            die "安裝 ${missing[*]} 失敗"
        fi
        [ -f "$AVAHI_CONF" ] || { systemctl unmask "${UNITS[@]}"; die "安裝後找不到 $AVAHI_CONF"; }
        set_allow "$lab" || true
        systemctl unmask "${UNITS[@]}"
        systemctl enable --now avahi-daemon.service
    elif set_allow "$lab"; then
        systemctl try-restart avahi-daemon.service
    fi
    systemctl is-active -q avahi-daemon.service || systemctl enable --now avahi-daemon.service
    log "mDNS 只在 $lab 廣播"
}

RC=0
ok() { echo "OK $*"; }
ng() { echo "NG $*"; RC=1; }

cmd_check() {
    local lab="" maddr
    if lab="$(find_lab_if 2>/dev/null)"; then ok "實驗室網卡 $lab"; else ng "找不到 MAC $LAB_MAC 的網卡"; fi
    systemctl is-active -q avahi-daemon.service && ok "avahi-daemon 執行中" || ng "avahi-daemon 沒有執行"
    if [ -n "$lab" ] && [ "$(current_allow)" = "allow-interfaces=$lab" ]; then
        ok "avahi 只在 $lab 廣播"
    else
        ng "avahi 的 allow-interfaces 不是實驗室網卡:${AVAHI_CONF}"
    fi
    if ! maddr="$(ip maddr show dev "$CORP_IF" 2>/dev/null)"; then
        ng "讀不到 $CORP_IF 的 multicast 群組"
    elif grep_q -- "$MDNS_MAC" <<< "$maddr"; then
        ng "$CORP_IF 加入了 mDNS 群組(UDP 5353)"
    else
        ok "$CORP_IF 沒有加入 mDNS 群組(UDP 5353)"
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
