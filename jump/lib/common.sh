[ -z "${JUMP_COMMON:-}" ] || return 0
JUMP_COMMON=1
JUMP_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd -P)"
JUMP_FILES="lib/common.sh egress.sh guard.sh split.sh corp-route.sh uplink.sh corp-dns.sh admin-sshd.sh gateway.sh jump-gateway.sh jump_gateway.py setup.sh"

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }
warn() { echo "警告:$*" >&2; }
on_fail() { die "$@"; }

STAMP="$(date +%Y%m%d)"
R="${SR_ROOT:-}"
LIB="$R/usr/local/lib/lab-split"
LIB_SCRIPT="$LIB/split-routing.sh"
ETC_DIR="$R/etc/lab-split"
ETC_CONF="$ETC_DIR/split-routing.conf"
STATE="$R/var/lib/lab-split"
NFT_DIR="$R/etc/nftables.d"
UNIT_DIR="$R/etc/systemd/system"
NETPLAN_DIR="$R/etc/netplan"
NETPLAN_FILE="$NETPLAN_DIR/60-lab-split.yaml"
DNSMASQ_DIR="$R/etc/NetworkManager/dnsmasq-shared.d"
DNS_FILE="$DNSMASQ_DIR/corp-dns.conf"
SRC_DISPATCHER="$R/etc/NetworkManager/dispatcher.d/91-lab-corp-src"
DISPATCHER="$R/etc/NetworkManager/dispatcher.d/90-lab-split"
RUN_NFT="$R/run/lab-split.nft"
SSHD_MAIN="$R/etc/ssh/sshd_config"
SSHD_DIR="$R/etc/ssh/sshd_config.d"
LEGACY="/etc/netplan/60-lab-eth0-company.yaml /etc/NetworkManager/dnsmasq-shared.d/company-only.conf /usr/local/lib/lab-split/lab-split-load.sh /usr/local/lib/lab-split/lab-if.sh /usr/local/lib/lab-split/check-nft-ifaces.sh /usr/local/lib/lab-split/uplink-check.sh /usr/local/lib/lab-split/lab-split.nft.in /usr/local/sbin/lab-split-rollback /usr/local/sbin/lab-split-confirm /usr/local/sbin/lab-split-verify"

KEYS="CORP_IF CORP_CON CORP_GW CORP_DHCP CORP_NETS OLD_LAB_NETS CORP_DOMAIN CORP_DNS NAS_IP LAB_MAC LAB_CON LAB_NET LAB_LEGACY_IF LAB_DHCP_CONF LAB_IF_WAIT UPLINK_IF UPLINK_CON UPLINK_METRIC UPLINK_DNS UPLINK_AVOID_NETS UPLINK_DNS_PRIORITY CORP_DNS_PRIORITY DNS_WAIT MARK TABLE CORP_ADDR SRC_TABLE SRC_PRIORITY ADMIN_USER ROLLBACK_MIN SETTLE_SEC"
STATE_KEYS="UPLINK_NEVER_DEFAULT UPLINK_METRIC_OLD UPLINK_IGNORE_DNS_OLD UPLINK_DNS_OLD UPLINK_SEARCH_OLD UPLINK_PS_OLD UPLINK_PRIO_OLD UPLINK_TYPE"

REMOVE_RC=0; TMPD=""; CONFIG=""; OUT=""; LAB_IF=""; DRY=0; FULL=0; CHECK_ONLY=0; TAKEOVER=0

defaults() {
    CORP_IF=eth0; CORP_CON=""; CORP_GW=""; CORP_DHCP=no; CORP_NETS=""; OLD_LAB_NETS=none; CORP_DOMAIN=""; CORP_DNS=127.0.0.53; NAS_IP=none
    LAB_MAC=""; LAB_CON=""; LAB_NET=""; LAB_LEGACY_IF=""; LAB_DHCP_CONF="$DNSMASQ_DIR/lab.conf"; LAB_IF_WAIT=30
    UPLINK_IF=wlan0; UPLINK_CON=""; UPLINK_METRIC=50; UPLINK_DNS=""; UPLINK_AVOID_NETS=none; UPLINK_DNS_PRIORITY=50; CORP_DNS_PRIORITY=200; DNS_WAIT=15
    MARK=0x10000000; TABLE=216; CORP_ADDR=none; SRC_TABLE=217; SRC_PRIORITY=215; ADMIN_USER=none
    ROLLBACK_MIN=10; SETTLE_SEC=3
}

read_kv() {
    local file="$1" allowed="$2" line key val
    [ -r "$file" ] || die "讀不到 $file"
    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "${line//[[:space:]]/}" ] || continue
        [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || die "$file:格式不對(要 KEY=值):$line"
        key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
        [[ " $allowed " == *" $key "* ]] || die "$file:不認得的鍵 $key"
        [[ "$val" != *[\"\'\$\;\`\\]* ]] || die "$file:$key 的值不能有引號、\$、;、反斜線"
        printf -v "$key" '%s' "$val"
    done < "$file"
}

is_ip() {
    local IFS=. o; local -a p
    [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    read -ra p <<< "$1"
    for o in "${p[@]}"; do [ "$o" -le 255 ] || return 1; done
}
is_cidr() { [[ "$1" == */* ]] && is_ip "${1%/*}" && [[ "${1#*/}" =~ ^[0-9]{1,2}$ ]] && [ "${1#*/}" -le 32 ]; }
is_if() { [[ "$1" =~ ^[A-Za-z0-9_.-]{1,15}$ ]]; }
is_int() { [[ "$1" =~ ^[0-9]+$ ]]; }
is_name() { [[ "$1" =~ ^[A-Za-z0-9_.:-]+$ ]]; }
is_none() { [ -z "$1" ] || [ "$1" = none ]; }
split() { tr ',' '\n' <<< "$1" | sed '/^$/d'; }
each() {
    local fn="$1" key="$2" v
    while read -r v; do "$fn" "$v" || die "$key 不合規則:$v"; done < <(split "${!key}")
}
grep_q() { grep "$@" >/dev/null; }
need() { [ -n "${!1}" ] || die "設定檔要有 $1"; }

validate() {
    local k
    for k in CORP_IF CORP_CON CORP_GW CORP_NETS CORP_DOMAIN LAB_MAC LAB_CON LAB_NET UPLINK_IF UPLINK_CON UPLINK_DNS; do need "$k"; done
    is_if "$CORP_IF" || die "CORP_IF 不合規則:$CORP_IF"
    is_if "$UPLINK_IF" || die "UPLINK_IF 不合規則:$UPLINK_IF"
    [ "$UPLINK_IF" != "$CORP_IF" ] || die "UPLINK_IF 不能和 CORP_IF 相同"
    is_none "$LAB_LEGACY_IF" || is_if "$LAB_LEGACY_IF" || die "LAB_LEGACY_IF 不合規則"
    for k in CORP_CON LAB_CON UPLINK_CON; do is_name "${!k}" || die "$k 不合規則:${!k}"; done
    is_ip "$CORP_GW" || die "CORP_GW 不合規則:$CORP_GW"
    [[ "$CORP_DHCP" =~ ^(yes|no)$ ]] || die "CORP_DHCP 要是 yes 或 no:$CORP_DHCP"
    each is_cidr CORP_NETS
    is_none "$OLD_LAB_NETS" || each is_cidr OLD_LAB_NETS
    is_none "$UPLINK_AVOID_NETS" || each is_cidr UPLINK_AVOID_NETS
    is_cidr "$LAB_NET" || die "LAB_NET 不合規則:$LAB_NET"
    each is_ip UPLINK_DNS
    while read -r k; do [[ "$k" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || die "CORP_DOMAIN 不合規則:$k"; done < <(split "$CORP_DOMAIN")
    [[ "$CORP_DNS" =~ ^([0-9.]+)(#[0-9]+)?$ ]] && is_ip "${BASH_REMATCH[1]}" || die "CORP_DNS 不合規則:$CORP_DNS"
    if ! is_none "$NAS_IP"; then
        [[ "$NAS_IP" =~ ^([0-9.]+)(#[0-9]+)?$ ]] && is_ip "${BASH_REMATCH[1]}" || die "NAS_IP 不合規則:$NAS_IP"
    fi
    LAB_MAC="$(tr 'A-F' 'a-f' <<< "$LAB_MAC")"
    [[ "$LAB_MAC" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] || die "LAB_MAC 不合規則:$LAB_MAC"
    [ -n "$LAB_LEGACY_IF" ] || LAB_LEGACY_IF="enx${LAB_MAC//:/}"
    [ "${#LAB_LEGACY_IF}" -le 15 ] || LAB_LEGACY_IF=none
    [[ "$MARK" =~ ^0x[0-9a-f]{1,8}$ ]] || die "MARK 要是 0x 開頭的小寫十六進位:$MARK"
    is_int "$TABLE" && [ "$TABLE" -ge 1 ] && [ "$TABLE" -le 252 ] || die "TABLE 要是 1-252:$TABLE"
    if ! is_none "$CORP_ADDR"; then
        [ "$CORP_ADDR" = auto ] || is_ip "$CORP_ADDR" || die "CORP_ADDR 要是 none、auto 或公司側網卡的固定 IP:$CORP_ADDR"
        is_int "$SRC_TABLE" && [ "$SRC_TABLE" -ge 1 ] && [ "$SRC_TABLE" -le 252 ] || die "SRC_TABLE 要是 1-252:$SRC_TABLE"
        [ "$SRC_TABLE" != "$TABLE" ] || die "SRC_TABLE 不能和 TABLE 相同"
        is_int "$SRC_PRIORITY" && [ "$SRC_PRIORITY" != "$TABLE" ] || die "SRC_PRIORITY 要是數字，而且不能和 TABLE 相同"
    fi
    for k in UPLINK_METRIC LAB_IF_WAIT ROLLBACK_MIN SETTLE_SEC UPLINK_DNS_PRIORITY CORP_DNS_PRIORITY DNS_WAIT; do is_int "${!k}" || die "$k 要是數字:${!k}"; done
    is_none "$ADMIN_USER" || [[ "$ADMIN_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "ADMIN_USER 不合規則:$ADMIN_USER"
    [[ "${LAB_DHCP_CONF#"$R"}" =~ ^/[A-Za-z0-9_./-]+$ ]] || die "LAB_DHCP_CONF 要是絕對路徑"
}

load_config() {
    [ -n "$CONFIG" ] || die "要給 --config"
    defaults
    read_kv "$CONFIG" "$KEYS"
    validate
}

missing_value() {
    local pad
    pad=$(printf '%*s.' "$(( $1 - 1 ))" '' | tr ' ' '\n')
    bash -c "${pad%.}: \"\${2:?}\"" "$0" || exit 1
    exit 1
}

parse() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --config)  [ -n "${2:-}" ] || missing_value 146; CONFIG="$2"; shift 2 ;;
            --out)     [ -n "${2:-}" ] || missing_value 147; OUT="$2"; shift 2 ;;
            --lab-if)  [ -n "${2:-}" ] || missing_value 148; LAB_IF="$2"; shift 2 ;;
            --dry-run) DRY=1; shift ;;
            --full)    FULL=1; shift ;;
            --check)   CHECK_ONLY=1; shift ;;
            --takeover) TAKEOVER=1; shift ;;
            -h|--help) usage 0 ;;
            *)         die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
}

nft_list() { split "$1" | paste -sd, | sed 's/,/, /g'; }
nft_set() {
    printf '\tset %s {\n\t\ttype ipv4_addr\n\t\tflags interval\n' "$1"
    is_none "$2" || printf '\t\telements = { %s }\n' "$(nft_list "$2")"
    printf '\t}\n\n'
}
old_rule() { is_none "$OLD_LAB_NETS" || printf '\t\tip daddr @old_lab counter reject with icmpx admin-prohibited\n'; }

find_lab_if() {
    local found="" count=0 i
    for i in $(seq 0 "$LAB_IF_WAIT"); do
        found="$(ip -o link | awk -v m="$LAB_MAC" '{for (i = 1; i < NF; i++) if ($i == "link/ether" && $(i + 1) == m) {n = $2; sub(/:$/, "", n); sub(/@.*/, "", n); print n}}')"
        count="$(printf '%s' "$found" | grep -c . || true)"
        [ "$count" -eq 1 ] && break
        [ "$i" -lt "$LAB_IF_WAIT" ] && sleep 1
    done
    [ "$count" -eq 1 ] || die "MAC $LAB_MAC 應該對應 1 張網卡,找到 ${count} 張:${found:-沒有}"
    echo "$found"
}

ip2int() { local IFS=.; local -a o; read -ra o <<< "$1"; echo $(( (o[0] << 24) | (o[1] << 16) | (o[2] << 8) | o[3] )); }
int2ip() { echo "$(( ($1 >> 24) & 255 )).$(( ($1 >> 16) & 255 )).$(( ($1 >> 8) & 255 )).$(( $1 & 255 ))"; }
overlap() {
    local al=${1#*/} bl=${2#*/} l m
    l=$(( al < bl ? al : bl ))
    m=$(( l == 0 ? 0 : (0xffffffff << (32 - l)) & 0xffffffff ))
    [ $(( $(ip2int "${1%/*}") & m )) -eq $(( $(ip2int "${2%/*}") & m )) ]
}
first_host() { local n="$1"; int2ip $(( $(ip2int "${n%/*}") + 1 )); }

backup_once() {
    local b="$STATE/bak${1#"$R"}.bak-$STAMP"
    [ ! -e "$b" ] || return 0
    install -d -m 0700 "$(dirname "$b")"
    install -m 0600 "$1" "$b"
}
put() {
    local src="$1" dst="$2" mode="$3"
    if [ -e "$dst" ]; then
        cmp -s "$src" "$dst" && return 0
        backup_once "$dst"
    fi
    install -D -m "$mode" "$src" "$dst"
}

nm_get() { nmcli -g "$1" connection show "$UPLINK_CON" 2>/dev/null | tr -d '\\"'"'"'$;`' || true; }


convert_state() {
    local old new line key val
    old="$(readlink -f "$STATE/backup")"
    ( defaults; read_kv "$old/state.env" "$STATE_KEYS" ) >/dev/null 2>&1 && return 0
    new="$STATE/backup-$(date +%Y%m%d-%H%M%S)-legacy"
    install -d -m 0700 "$new"
    cp -a "$old/." "$new/"
    while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
        key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
        [[ " $STATE_KEYS " == *" $key "* ]] || continue
        [[ "$val" =~ ^\'(.*)\'$ ]] && val="${BASH_REMATCH[1]}"
        [[ "$val" != *[\"\'\$\;\`\\]* ]] || continue
        printf '%s=%s\n' "$key" "$val"
    done < "$old/state.env" > "$new/state.env"
    ln -sfn "$new" "$STATE/backup"
    log "舊版的套用前狀態 $old 轉成 $new"
}

save_state() {
    local bk
    if [ -e "$STATE/backup/state.env" ]; then
        convert_state
        log "已經有套用前的狀態 $(readlink -f "$STATE/backup"),保留不覆蓋"
        return 0
    fi
    bk="$STATE/backup-$(date +%Y%m%d-%H%M%S)"
    log "備份目前狀態到 $bk"
    install -d -m 0700 "$bk"
    nft list ruleset > "$bk/ruleset.nft" 2>/dev/null || true
    ip rule > "$bk/ip-rule.txt" 2>/dev/null || true
    ip route show table all > "$bk/ip-route.txt" 2>/dev/null || true
    [ ! -d "$NETPLAN_DIR" ] || cp -a "$NETPLAN_DIR" "$bk/netplan"
    {
        echo "UPLINK_TYPE=$(nm_get connection.type)"
        echo "UPLINK_NEVER_DEFAULT=$(nm_get ipv4.never-default)"
        echo "UPLINK_METRIC_OLD=$(nm_get ipv4.route-metric)"
        echo "UPLINK_IGNORE_DNS_OLD=$(nm_get ipv4.ignore-auto-dns)"
        echo "UPLINK_DNS_OLD=$(nm_get ipv4.dns)"
        echo "UPLINK_SEARCH_OLD=$(nm_get ipv4.dns-search)"
        echo "UPLINK_PS_OLD=$(nm_get 802-11-wireless.powersave)"
        echo "UPLINK_PRIO_OLD=$(nm_get ipv4.dns-priority)"
    } > "$bk/state.env"
    ln -sfn "$bk" "$STATE/backup"
}

sim_guard() {
    if [ -e "$STATE/jump-gw-state" ] || [ -L "$STATE/jump-gw-state" ]; then
        die "已切到 SIM 閘道($STATE/jump-gw-state 存在),here 會把預設路由與公司側 netplan 改回熱點上行的設定。先執行 jump-gateway.sh rollback 再重跑;連結已失效時 rollback 不會刪它,確認已不在 SIM 閘道後手動刪除這個連結"
    fi
}

strict_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --config|--out|--lab-if) [ $# -ge 2 ] && [ -n "$2" ] && [[ "$2" != -* ]] || die "$1 要接值"; shift 2 ;;
            *) shift ;;
        esac
    done
}

module_opts() {
    [ "$DRY" -eq 0 ] || die "模組單獨執行不支援 --dry-run,要預覽請用 render 或 setup.sh here --dry-run"
    [ "$TAKEOVER" -eq 0 ] && [ "$FULL" -eq 0 ] || die "--takeover、--full 只給 setup.sh 與 split-routing.sh 用"
}

install_tree() {
    local f
    for f in $JUMP_FILES; do put "$JUMP_DIR/$f" "$LIB/$f" 0755; done
    put "$JUMP_DIR/split-routing.sh" "$LIB_SCRIPT" 0755
}

try() { "$@" >/dev/null 2>&1 || true; }

RC=0
ok() { echo "OK $*"; }
ng() { echo "NG $*"; RC=1; }
