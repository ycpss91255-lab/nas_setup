#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
用本機短主機名作為 mDNS 名稱。

用法:
  sudo bash mdns.sh here  先確認名稱沒被別台使用，安裝套件、只在實體網卡啟用 mDNS(可以重複執行)
  bash mdns.sh check --name NAME  只檢查指定名稱是否被別台使用
  bash mdns.sh check      檢查套件、服務、allow-interfaces 與廣播名稱
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

R="${MDNS_ROOT:-}"
AVAHI_CONF="$R/etc/avahi/avahi-daemon.conf"
PENDING="$R/var/lib/onboard-mdns/restart-pending"
PKGS=(avahi-daemon libnss-mdns)
UNITS=(avahi-daemon.service avahi-daemon.socket)
installed() { [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)" == *" ok installed" ]]; }

phys_ifaces() {
    local d
    for d in "$R"/sys/class/net/*; do
        if [ -e "$d/device" ]; then echo "${d##*/}"; fi
    done | LC_ALL=C sort
}

default_if() {
    local r4 r6
    r4="$(ip route show default)" || return 1
    r6="$(ip -6 route show default)" || return 1
    printf '%s\n%s\n' "$r4" "$r6" | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); break}}' | LC_ALL=C sort -u
}

current_allow() {
    [ -f "$AVAHI_CONF" ] || return 0
    awk '/^\[/ { sec = (tolower($0) == "[server]"); next } sec && tolower($0) ~ /^[[:space:]]*allow-interfaces[[:space:]]*=/ { sub(/^[^=]*=/, ""); gsub(/[[:space:]]/, ""); print }' "$AVAHI_CONF"
}

allow_ok() {
    local list="$1" i items
    [ -n "$list" ] && [ "$ALLOW_N" -eq 1 ] || return 1
    IFS=, read -ra items <<< "$list"
    for i in "${items[@]}"; do
        grep -qxF -- "$i" <<< "$PHYS" || return 1
    done
    while IFS= read -r i; do
        [ -z "$i" ] || [[ ",$list," == *",$i,"* ]] || return 1
    done <<< "$DEF_IF"
}

set_allow() {
    local tmp rc=0
    [ -f "$AVAHI_CONF" ] || die "找不到 $AVAHI_CONF"
    grep -qix '\[server\]' "$AVAHI_CONF" || die "$AVAHI_CONF 沒有 [server]"
    tmp="$(mktemp "$AVAHI_CONF.XXXXXX")" || die "無法建立暫存檔"
    if ! awk -v want="allow-interfaces=$1" '
        /^\[/ { sec = (tolower($0) == "[server]"); print; if (sec && !done) { print want; done = 1 }; next }
        sec && tolower($0) ~ /^[[:space:]]*allow-interfaces[[:space:]]*=/ { next }
        { print }' "$AVAHI_CONF" > "$tmp"; then
        rm -f "$tmp"; die "無法產生新的 $AVAHI_CONF"
    fi
    cmp -s "$tmp" "$AVAHI_CONF" || rc=$?
    [ "$rc" -le 1 ] || { rm -f "$tmp"; die "無法比對 $AVAHI_CONF"; }
    [ "$rc" -eq 1 ] || { rm -f "$tmp"; return 0; }
    if ! { mkdir -p "$(dirname "$PENDING")" && : > "$PENDING"; }; then
        rm -f "$tmp"; die "無法寫入 $PENDING"
    fi
    if ! { chmod --reference="$AVAHI_CONF" "$tmp" && chown --reference="$AVAHI_CONF" "$tmp" && mv -f "$tmp" "$AVAHI_CONF"; }; then
        rm -f "$tmp"; die "無法寫入 $AVAHI_CONF"
    fi
    log "$AVAHI_CONF:allow-interfaces=$1"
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

host="$(hostname)" || die "無法取得主機名"
host="${host%%.*}"

cmd="${1:-}"
if [ "$cmd" = check ] && [ "${2:-}" = --name ] && [ "$#" = 3 ]; then
    [[ "$3" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || die "名稱不合規則"
    host="$3"
    cmd=probe
    shift 2
fi
[ "$#" -le 1 ] || die "不認得的參數:$2(請看 --help)"
case "$cmd" in
    here) [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)" ;;
    check|probe) ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac

restarted=0
PHYS="$(phys_ifaces)"
[ -n "$PHYS" ] || die "找不到實體網卡(/sys/class/net/*/device)"
DEF_IF="$(default_if)" || die "無法讀取預設路由"
while IFS= read -r i; do
    [ -z "$i" ] || grep -qxF -- "$i" <<< "$PHYS" || die "預設路由的網卡 $i 不是實體網卡，無法自動決定 allow-interfaces"
done <<< "$DEF_IF"
cur="$(current_allow)"
ALLOW_N=0
[ ! -f "$AVAHI_CONF" ] || ALLOW_N="$(awk '/^\[/ { sec = (tolower($0) == "[server]"); next } sec && tolower($0) ~ /^[[:space:]]*allow-interfaces[[:space:]]*=/ { n++ } END { print n + 0 }' "$AVAHI_CONF")"
if allow_ok "$cur"; then
    want="$cur"
else
    want="$(paste -sd, <<< "$PHYS")"
fi

missing=()
for p in "${PKGS[@]}"; do
    installed "$p" || missing+=("$p")
done
if [ "$cmd" = check ]; then
    [ "${#missing[@]}" -eq 0 ] || die "未安裝:${missing[*]}"
    { systemctl is-enabled --quiet avahi-daemon && systemctl is-active --quiet avahi-daemon; } || die "avahi-daemon 未啟用或未執行"
    allow_ok "$cur" || die "avahi 的 allow-interfaces 沒有限制在實體網卡:$(paste -sd' ' <<< "${cur:-未設定}")(應為 $want)"
    [ ! -e "$PENDING" ] || die "allow-interfaces 已改但 avahi-daemon 還沒重啟，請重跑 here"
else
    srcs=()
    IFS=, read -ra list <<< "$want"
    for i in "${list[@]}"; do
        out="$(ip -o -4 addr show dev "$i")" || die "無法讀取 $i 的 IPv4 位址"
        while IFS= read -r a; do
            [ -z "$a" ] || srcs+=("$i" "$a")
        done < <(awk '{split($4, a, "/"); print a[1]}' <<< "$out")
    done
    [ "${#srcs[@]}" -gt 0 ] || die "$want 沒有 IPv4 位址，無法檢查 $host.local 是否已被使用"
    ensure_name_free "$host.local" "${srcs[@]}"
    [ "$cmd" != probe ] || exit 0
    if [ "${#missing[@]}" -gt 0 ]; then
        log "安裝 ${missing[*]},設定好只在實體網卡廣播之前先停止並遮蔽 avahi-daemon"
        systemctl mask --now "${UNITS[@]}" || die "無法遮蔽 avahi-daemon"
        apt-get update -q || die "apt-get update 失敗,avahi-daemon 保持遮蔽，修正後重跑 here"
        DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-upgrade -o Dpkg::Options::=--force-confold "${missing[@]}" </dev/null \
            || die "安裝 ${missing[*]} 失敗,avahi-daemon 保持遮蔽，修正後重跑 here"
    fi
    allow_ok "$cur" || set_allow "$want"
    for u in "${UNITS[@]}"; do
        case "$(systemctl is-enabled "$u" 2>/dev/null || true)" in
            masked) systemctl unmask "$u" || die "無法解除遮蔽 $u" ;;
            masked-runtime) systemctl unmask --runtime "$u" || die "無法解除遮蔽 $u" ;;
        esac
    done
    if ! systemctl is-active --quiet avahi-daemon; then
        systemctl enable --now avahi-daemon || die "啟用 avahi-daemon 失敗"
        rm -f "$PENDING"
    else
        systemctl is-enabled --quiet avahi-daemon || systemctl enable avahi-daemon || die "啟用 avahi-daemon 失敗"
        if [ -e "$PENDING" ]; then
            systemctl restart avahi-daemon || die "重啟 avahi-daemon 失敗"
            rm -f "$PENDING"
            restarted=1
        fi
    fi
fi

read_avahi_name() {
    local reply i
    for i in $(seq 30); do
        reply="$(busctl call org.freedesktop.Avahi / org.freedesktop.Avahi.Server GetState)" || die "無法取得 Avahi 廣播名稱"
        [ "$reply" != "i 2" ] || break
        [ "$i" -lt 30 ] || die "Avahi 30 秒內沒有完成名稱註冊:$reply"
        sleep 1
    done
    reply="$(busctl call org.freedesktop.Avahi / org.freedesktop.Avahi.Server GetHostName)" || die "無法取得 Avahi 廣播名稱"
    [[ "$reply" =~ ^s\ \"([^\"]+)\"$ ]] || die "無法解析 Avahi 廣播名稱:$reply"
    name="${BASH_REMATCH[1]}"
}

read_avahi_name
if [ "$name" != "$host" ] && [ "$cmd" = here ] && [ "$restarted" -eq 0 ]; then
    systemctl restart avahi-daemon || die "重啟 avahi-daemon 失敗"
    read_avahi_name
fi
[ "$name" = "$host" ] || die "Avahi 廣播名稱 $name 與短主機名 $host 不符"
[ "$cmd" != here ] || rm -f "$PENDING"
log "mDNS 已就緒:$host.local"
