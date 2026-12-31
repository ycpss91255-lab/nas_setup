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

  here    先從實驗室網卡確認 <hostname>.local 沒被別台使用，再安裝 avahi-daemon、libnss-mdns(已裝就跳過),設定 allow-interfaces=<實驗室網卡>,設定有變才重啟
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
PENDING="$R/var/lib/mdns-lab/restart-pending"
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

probe_name() {
    python3 - "$@" <<'PY'
import ipaddress, socket, struct, sys, time
name = tuple(sys.argv[1].lower().rstrip(".").split("."))
args = sys.argv[2:]
srcs = list(zip(args[0::2], args[1::2]))
def enc(n):
    return b"".join(bytes([len(p)]) + p.encode() for p in n.split(".")) + b"\0"
def rname(d, o):
    labs, jump, hops = [], None, 0
    while True:
        l = d[o]
        if l == 0:
            o += 1
            break
        if l & 0xC0 in (0x40, 0x80):
            raise ValueError
        if l & 0xC0 == 0xC0:
            hops += 1
            if hops > 32:
                raise ValueError
            if jump is None:
                jump = o + 2
            o = ((l & 0x3F) << 8) | d[o + 1]
            continue
        labs.append(d[o + 1:o + 1 + l].decode("ascii", "replace"))
        o += l + 1
    return tuple(x.lower() for x in labs), (o if jump is None else jump)
qname = enc(".".join(name))
query = struct.pack(">HHHHHH", 0, 0, 2, 0, 0, 0) + qname + struct.pack(">HH", 1, 1) + qname + struct.pack(">HH", 28, 1)
socks = []
try:
    if not srcs or len(args) % 2:
        raise OSError("probe 需要成對的網卡與位址")
    for ifname, a in srcs:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, 255)
        s.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, struct.pack("4s4si", bytes(4), socket.inet_aton(a), socket.if_nametoindex(ifname)))
        s.bind((a, 0))
        s.setblocking(False)
        socks.append(s)
except OSError as e:
    print(e, file=sys.stderr)
    sys.exit(2)
group = ("224.0.0.251", 5353)
found = set()
start = time.time()
sent = 0
while time.time() - start < 3:
    if sent < 3 and time.time() - start >= sent:
        for s in socks:
            try:
                s.sendto(query, group)
            except OSError as e:
                print(e, file=sys.stderr)
                sys.exit(2)
        sent += 1
    time.sleep(0.05)
    for s in socks:
        while True:
            try:
                d = s.recv(9000)
            except BlockingIOError:
                break
            try:
                if not struct.unpack(">H", d[2:4])[0] & 0x8000:
                    continue
                qd, an, ns, ar = struct.unpack(">HHHH", d[4:12])
                o = 12
                for _ in range(qd):
                    _, o = rname(d, o)
                    o += 4
                for _ in range(an + ns + ar):
                    n, o = rname(d, o)
                    t, c, _, l = struct.unpack(">HHIH", d[o:o + 10])
                    o += 10
                    r = d[o:o + l]
                    o += l
                    if len(r) != l:
                        break
                    if n == name and c & 0x7FFF == 1 and (t, l) in ((1, 4), (28, 16)):
                        found.add(str(ipaddress.ip_address(r)))
            except (ValueError, IndexError, struct.error):
                continue
for a in sorted(found):
    print(a)
PY
}

name_taken_by() {
    local out mine a
    out="$(probe_name "$@")" || die "無法在區網查詢 $1 是否已被使用"
    mine="$(ip -o addr show)" || die "無法讀取本機位址"
    mine="$(awk '{split($4, a, "/"); print a[1]}' <<< "$mine")"
    while IFS= read -r a; do
        [ -n "$a" ] || continue
        grep -qxF -- "$a" <<< "$mine" || echo "$a"
    done <<< "$out"
}

ensure_name_free() {
    local name="$1" others
    shift
    others="$(name_taken_by "$name" "$@")" || exit 1
    [ -z "$others" ] || die "$name 已被別台使用($(paste -sd' ' <<< "$others")),先排除名稱衝突再重跑"
}

installed() { [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)" == *" ok installed" ]]; }
masked() { [[ "$(systemctl is-enabled "$1" 2>/dev/null || true)" == masked* ]]; }
any_masked() { local u; for u in "${UNITS[@]}"; do masked "$u" && return 0; done; return 1; }

set_allow() {
    local tmp
    [ -f "$AVAHI_CONF" ] || die "找不到 $AVAHI_CONF"
    grep_q -ix '\[server\]' "$AVAHI_CONF" || die "$AVAHI_CONF 沒有 [server]"
    tmp="$(mktemp "$AVAHI_CONF.XXXXXX")" || die "無法建立暫存檔"
    if ! awk -v want="${1:+allow-interfaces=$1}" '
        /^\[/ { sec = (tolower($0) == "[server]"); print; if (sec && want != "" && !done) { print want; done = 1 }; next }
        sec && tolower($0) ~ /^[[:space:]]*allow-interfaces[[:space:]]*=/ { next }
        { print }' "$AVAHI_CONF" > "$tmp"; then
        rm -f "$tmp"; die "無法產生新的 $AVAHI_CONF"
    fi
    local rc=0
    cmp -s "$tmp" "$AVAHI_CONF" || rc=$?
    [ "$rc" -le 1 ] || { rm -f "$tmp"; die "無法比對 $AVAHI_CONF"; }
    [ "$rc" -eq 1 ] || { rm -f "$tmp"; return 1; }
    if ! { mkdir -p "$(dirname "$PENDING")" && : > "$PENDING"; }; then
        rm -f "$tmp"; die "無法寫入 $PENDING"
    fi
    if ! { chmod --reference="$AVAHI_CONF" "$tmp" && chown --reference="$AVAHI_CONF" "$tmp" && mv -f "$tmp" "$AVAHI_CONF"; }; then
        rm -f "$tmp"; die "無法寫入 $AVAHI_CONF"
    fi
    log "$AVAHI_CONF:allow-interfaces=${1:-(已移除)}"
    return 0
}

current_allow() {
    awk '/^\[/ { sec = (tolower($0) == "[server]"); next } sec && tolower($0) ~ /^[[:space:]]*allow-interfaces[[:space:]]*=/ { gsub(/[[:space:]]/, ""); print }' "$AVAHI_CONF" 2>/dev/null || true
}

has_mdns() { grep_q -e "$MDNS_MAC4" -e "$MDNS_MAC6" <<< "$1"; }

on_exit() {
    [ "$?" -ne 0 ] || return 0
    if systemctl is-active -q avahi-daemon.service; then
        echo "錯誤:here 沒有完成，avahi-daemon 仍在執行，可能還在所有網卡廣播，修正後重跑 here" >&2
    elif any_masked; then
        echo "錯誤:avahi-daemon 已停止並保持遮蔽(不會廣播),修正後重跑 here" >&2
    else
        echo "錯誤:here 沒有完成，avahi-daemon 沒有執行，修正後重跑 here" >&2
    fi
}

cmd_here() {
    local lab host out a p u srcs pairs missing=()
    [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    lab="$(find_lab_if)"
    host="$(hostname)" || die "無法取得主機名"
    host="${host%%.*}"
    out="$(ip -o -4 addr show dev "$lab")" || die "無法讀取 $lab 的 IPv4 位址"
    mapfile -t srcs < <(awk '{split($4, a, "/"); print a[1]}' <<< "$out")
    [ "${#srcs[@]}" -gt 0 ] && [ -n "${srcs[0]}" ] || die "$lab 沒有 IPv4 位址，無法檢查 $host.local 是否已被使用"
    pairs=()
    for a in "${srcs[@]}"; do pairs+=("$lab" "$a"); done
    ensure_name_free "$host.local" "${pairs[@]}"
    for p in "${PKGS[@]}"; do installed "$p" || missing+=("$p"); done
    trap on_exit EXIT
    if [ "${#missing[@]}" -gt 0 ]; then
        log "安裝 ${missing[*]},設定好只在 $lab 廣播之前先停止並遮蔽 avahi-daemon"
        systemctl mask --now "${UNITS[@]}"
        apt-get update -q || die "apt-get update 失敗"
        DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-upgrade -o Dpkg::Options::=--force-confold "${missing[@]}" </dev/null \
            || die "安裝 ${missing[*]} 失敗"
    fi
    set_allow "$lab" || true
    for u in "${UNITS[@]}"; do
        case "$(systemctl is-enabled "$u" 2>/dev/null || true)" in
            masked) systemctl unmask "$u" ;;
            masked-runtime) systemctl unmask --runtime "$u" ;;
        esac
        ! masked "$u" || die "$u 仍被遮蔽"
    done
    if ! systemctl is-active -q avahi-daemon.service; then
        systemctl enable --now avahi-daemon.service
    else
        systemctl is-enabled -q avahi-daemon.service || systemctl enable avahi-daemon.service
        [ ! -e "$PENDING" ] || systemctl restart avahi-daemon.service
    fi
    rm -f "$PENDING"
    trap - EXIT
    log "mDNS 只在 $lab 廣播"
}

RC=0
ok() { echo "OK $*"; }
ng() { echo "NG $*"; RC=1; }

cmd_check() {
    local lab="" maddr
    if lab="$(find_lab_if 0 2>/dev/null)"; then ok "實驗室網卡 $lab"; else ng "找不到 MAC $LAB_MAC 的網卡"; fi
    systemctl is-active -q avahi-daemon.service && ok "avahi-daemon 執行中" || ng "avahi-daemon 沒有執行"
    systemctl is-enabled -q avahi-daemon.service && ok "avahi-daemon 開機啟動" || ng "avahi-daemon 沒有 enable"
    if [ -n "$lab" ] && [ "$(current_allow)" = "allow-interfaces=$lab" ]; then
        ok "allow-interfaces 是 $lab"
    else
        ng "avahi 的 allow-interfaces 不是實驗室網卡:${AVAHI_CONF}"
    fi
    if [ -n "$lab" ] && maddr="$(ip maddr show dev "$lab" 2>/dev/null)" && has_mdns "$maddr"; then
        ok "$lab 有 mDNS 的 multicast MAC"
    else
        ng "${lab:-實驗室網卡} 沒有 mDNS 的 multicast MAC"
    fi
    if ! maddr="$(ip maddr show dev "$CORP_IF" 2>/dev/null)"; then
        ng "讀不到 $CORP_IF 的 multicast 群組"
    elif has_mdns "$maddr"; then
        ng "$CORP_IF 有 mDNS 的 multicast MAC(UDP 5353)"
    else
        ok "$CORP_IF 沒有 mDNS 的 multicast MAC(IPv4、IPv6)"
    fi
    return "$RC"
}

cmd_remove() {
    [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    [ -f "$AVAHI_CONF" ] || { log "沒有 $AVAHI_CONF,不用移除"; return 0; }
    set_allow "" || true
    [ ! -e "$PENDING" ] || systemctl try-restart avahi-daemon.service
    rm -f "$PENDING"
    log "已移除 allow-interfaces;avahi-daemon 執行時會在所有網卡廣播"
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
