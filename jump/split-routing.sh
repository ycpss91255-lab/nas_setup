#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
跳板機(閘道)分流路由:實驗室與本機的一般上網走上行(例如手機熱點),
只有公司網段與公司網域解析出的位址走公司側網卡。上行斷線時一般流量直接被拒絕,不會經過公司。

用法(在跳板機上,用 root 執行):
  sudo bash split-routing.sh here    --config 檔案 [--takeover] [--dry-run]
  sudo bash split-routing.sh check   --config 檔案
  sudo bash split-routing.sh confirm [--config 檔案]
  sudo bash split-routing.sh remove  --config 檔案 [--full] [--dry-run]
  bash split-routing.sh      render  --config 檔案 --out 目錄 [--lab-if 網卡]

  here      檢查、備份、安裝並套用;先排好自動還原計時器(ROLLBACK_MIN 分鐘),任一檢查失敗立刻還原
  check     唯讀檢查,逐項印出 OK/NG,有 NG 時結束碼非零
  confirm   驗證通過後執行:取消自動還原計時器,開機時啟用
  remove    還原;預設保留 lab_egress(公司側只出公司),--full 才移除
  render    只產生檔案到目錄(檢查用)
  load      給 lab-split.service 與 NetworkManager dispatcher 用:依 MAC 找實驗室網卡並載入 lab_split
  uplink-check  檢查上行網段有沒有和公司、實驗室網段重疊

  --config  設定檔,格式見 split-routing.conf.example
  --dry-run 只顯示會做什麼,不修改
  --takeover 接手手動安裝的舊版:舊檔移到 /var/lib/lab-split/legacy-<時間>
TXT
    exit "${1:-1}"
}

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }
warn() { echo "警告:$*" >&2; }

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
DISPATCHER="$R/etc/NetworkManager/dispatcher.d/90-lab-split"
RUN_NFT="$R/run/lab-split.nft"
SSHD_MAIN="$R/etc/ssh/sshd_config"
SSHD_DIR="$R/etc/ssh/sshd_config.d"
LEGACY="/etc/netplan/60-lab-eth0-company.yaml /etc/NetworkManager/dnsmasq-shared.d/company-only.conf /usr/local/lib/lab-split/lab-split-load.sh /usr/local/lib/lab-split/lab-if.sh /usr/local/lib/lab-split/check-nft-ifaces.sh /usr/local/lib/lab-split/uplink-check.sh /usr/local/lib/lab-split/lab-split.nft.in /usr/local/sbin/lab-split-rollback /usr/local/sbin/lab-split-confirm /usr/local/sbin/lab-split-verify"

KEYS="CORP_IF CORP_CON CORP_GW CORP_NETS OLD_LAB_NETS CORP_DOMAIN CORP_DNS NAS_IP LAB_MAC LAB_CON LAB_NET LAB_LEGACY_IF LAB_DHCP_CONF LAB_IF_WAIT UPLINK_IF UPLINK_CON UPLINK_METRIC UPLINK_DNS UPLINK_AVOID_NETS UPLINK_DNS_PRIORITY CORP_DNS_PRIORITY DNS_WAIT MARK TABLE CORP_ADDR SRC_TABLE SRC_PRIORITY GUARD_TCP_PORTS GUARD_UDP_PORTS CORP_SSH_SRC ADMIN_USER CORP_LOGIN_GROUPS CORP_LOGIN_HOSTS ROLLBACK_MIN SETTLE_SEC"
STATE_KEYS="UPLINK_NEVER_DEFAULT UPLINK_METRIC_OLD UPLINK_IGNORE_DNS_OLD UPLINK_DNS_OLD UPLINK_SEARCH_OLD UPLINK_PS_OLD UPLINK_PRIO_OLD UPLINK_TYPE"

REMOVE_RC=0; TMPD=""; CONFIG=""; OUT=""; LAB_IF=""; DRY=0; FULL=0; CHECK_ONLY=0; TAKEOVER=0

defaults() {
    CORP_IF=eth0; CORP_CON=""; CORP_GW=""; CORP_NETS=""; OLD_LAB_NETS=none; CORP_DOMAIN=""; CORP_DNS=127.0.0.53; NAS_IP=none
    LAB_MAC=""; LAB_CON=""; LAB_NET=""; LAB_LEGACY_IF=""; LAB_DHCP_CONF="$DNSMASQ_DIR/lab.conf"; LAB_IF_WAIT=30
    UPLINK_IF=wlan0; UPLINK_CON=""; UPLINK_METRIC=50; UPLINK_DNS=""; UPLINK_AVOID_NETS=none; UPLINK_DNS_PRIORITY=50; CORP_DNS_PRIORITY=200; DNS_WAIT=15
    MARK=0x10000000; TABLE=216; CORP_ADDR=none; SRC_TABLE=217; SRC_PRIORITY=215; GUARD_TCP_PORTS=22,111,9100; GUARD_UDP_PORTS=111,123,5353; CORP_SSH_SRC=none; ADMIN_USER=none; CORP_LOGIN_GROUPS=none; CORP_LOGIN_HOSTS=none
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
        is_ip "$CORP_ADDR" || die "CORP_ADDR 要是公司側網卡的固定 IP:$CORP_ADDR"
        is_int "$SRC_TABLE" && [ "$SRC_TABLE" -ge 1 ] && [ "$SRC_TABLE" -le 252 ] || die "SRC_TABLE 要是 1-252:$SRC_TABLE"
        [ "$SRC_TABLE" != "$TABLE" ] || die "SRC_TABLE 不能和 TABLE 相同"
        is_int "$SRC_PRIORITY" && [ "$SRC_PRIORITY" != "$TABLE" ] || die "SRC_PRIORITY 要是數字，而且不能和 TABLE 相同"
    fi
    for k in UPLINK_METRIC LAB_IF_WAIT ROLLBACK_MIN SETTLE_SEC UPLINK_DNS_PRIORITY CORP_DNS_PRIORITY DNS_WAIT; do is_int "${!k}" || die "$k 要是數字:${!k}"; done
    is_none "$GUARD_TCP_PORTS" || each is_int GUARD_TCP_PORTS
    is_none "$GUARD_UDP_PORTS" || each is_int GUARD_UDP_PORTS
    is_none "$CORP_SSH_SRC" || each is_cidr CORP_SSH_SRC
    if ! is_none "$CORP_LOGIN_GROUPS"; then
        [[ "$CORP_LOGIN_GROUPS" =~ ^[A-Za-z0-9_.-]+([ ,][A-Za-z0-9_.-]+)*$ ]] || die "CORP_LOGIN_GROUPS 不合規則:$CORP_LOGIN_GROUPS"
    fi
    if ! is_none "$CORP_LOGIN_HOSTS"; then
        while read -r k; do
            [[ "$k" =~ ^([A-Za-z0-9.-]+)=([0-9.]+)$ ]] && is_ip "${BASH_REMATCH[2]}" || die "CORP_LOGIN_HOSTS 要是 名稱=IP,逗號分隔:$k"
        done < <(split "$CORP_LOGIN_HOSTS")
    fi
    is_none "$ADMIN_USER" || [[ "$ADMIN_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "ADMIN_USER 不合規則:$ADMIN_USER"
    [[ "${LAB_DHCP_CONF#"$R"}" =~ ^/[A-Za-z0-9_./-]+$ ]] || die "LAB_DHCP_CONF 要是絕對路徑"
}

load_config() {
    [ -n "$CONFIG" ] || die "要給 --config"
    defaults
    read_kv "$CONFIG" "$KEYS"
    validate
}

parse() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --config)  CONFIG="${2:?}"; shift 2 ;;
            --out)     OUT="${2:?}"; shift 2 ;;
            --lab-if)  LAB_IF="${2:?}"; shift 2 ;;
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

render_egress() {
    printf 'table inet lab_egress\ndelete table inet lab_egress\ntable inet lab_egress {\n'
    nft_set corp_static "$CORP_NETS"
    printf '\tset corp_dyn {\n\t\ttype ipv4_addr\n\t}\n\n'
    nft_set old_lab "$OLD_LAB_NETS"
    cat <<NFT
	chain mark_pre {
		type filter hook prerouting priority mangle; policy accept;
		iifname { "$CORP_IF", "$UPLINK_IF" } return
		ip daddr @corp_dyn meta mark set $MARK
	}

	chain mark_out {
		type route hook output priority mangle; policy accept;
		ip daddr @corp_dyn meta mark set $MARK
	}

	chain forward {
		type filter hook forward priority filter - 20; policy accept;
		iifname "$UPLINK_IF" ct state established,related accept
		iifname "$UPLINK_IF" counter drop
		iifname "$CORP_IF" ct state established,related accept
		iifname "$CORP_IF" counter drop
		oifname != "$CORP_IF" return
		ct direction reply accept
$(old_rule)
		ip daddr @corp_static counter accept
		ip daddr @corp_dyn counter accept
		meta l4proto tcp counter reject with tcp reset
		counter reject with icmpx admin-prohibited
	}

	chain output {
		type filter hook output priority filter - 20; policy accept;
		oifname != "$CORP_IF" return
		ct direction reply accept
		fib daddr type { broadcast, multicast } accept
		meta l4proto 58 accept
		udp sport 68 udp dport 67 accept
$(old_rule)
		ip daddr @corp_static counter accept
		ip daddr @corp_dyn counter accept
		meta l4proto tcp counter reject with tcp reset
		counter reject with icmpx admin-prohibited
	}

	chain postnat {
		type nat hook postrouting priority srcnat + 10; policy accept;
		oifname "$CORP_IF" meta mark $MARK masquerade
	}
}
NFT
}

render_failsafe() {
    printf 'table inet lab_failsafe\ndelete table inet lab_failsafe\ntable inet lab_failsafe {\n'
    printf '\tchain forward {\n\t\ttype filter hook forward priority filter - 30; policy accept;\n'
    printf '\t\toifname "%s" counter drop\n\t}\n\n' "$CORP_IF"
    printf '\tchain output {\n\t\ttype filter hook output priority filter - 30; policy accept;\n'
    printf '\t\toifname "%s" udp sport 68 udp dport 67 accept\n' "$CORP_IF"
    printf '\t\toifname "%s" counter drop\n\t}\n}\n' "$CORP_IF"
}

nft_saddr() { if [[ "$1" == *,* ]]; then printf '{ %s }' "$(nft_list "$1")"; else printf '%s' "$1"; fi; }
neg() { split "$1" | sed 's/^/!/' | paste -sd,; }

render_sshd() {
    printf 'Match User %s\n    AuthenticationMethods publickey\n    PasswordAuthentication no\n    KbdInteractiveAuthentication no\n' "$ADMIN_USER"
    if is_none "$CORP_SSH_SRC"; then
        printf 'Match User %s Address *,%s\n    DenyUsers %s\n' "$ADMIN_USER" "$(neg "$LAB_NET")" "$ADMIN_USER"
    else
        printf 'Match User %s Address *,%s,%s\n    DenyUsers %s\n' "$ADMIN_USER" "$(neg "$CORP_SSH_SRC")" "$(neg "$LAB_NET")" "$ADMIN_USER"
        printf 'Match User %s Address %s,%s\n    MaxAuthTries 3\n    X11Forwarding no\n    AllowAgentForwarding no\n    AllowTcpForwarding yes\n' "$ADMIN_USER" "$CORP_SSH_SRC" "$(neg "$LAB_NET")"
    fi
    if corp_login; then
        printf 'Match User *,!%s Address %s,%s\n    AllowGroups %s\n    PasswordAuthentication yes\n    MaxAuthTries 3\n    X11Forwarding no\n    AllowAgentForwarding no\n    AllowStreamLocalForwarding no\n    AllowTcpForwarding local\n    PermitOpen %s\n' \
            "$ADMIN_USER" "$CORP_SSH_SRC" "$(neg "$LAB_NET")" "${CORP_LOGIN_GROUPS//,/ }" "$(permit_open)"
        printf 'Match User *,!%s Address *,%s,%s\n    DenyUsers *\n' "$ADMIN_USER" "$(neg "$CORP_SSH_SRC")" "$(neg "$LAB_NET")"
    else
        printf 'Match User *,!%s Address *,%s\n    DenyUsers *\n' "$ADMIN_USER" "$(neg "$LAB_NET")"
    fi
}

corp_login() { ! is_none "$CORP_SSH_SRC" && ! is_none "$CORP_LOGIN_GROUPS" && ! is_none "$CORP_LOGIN_HOSTS"; }
permit_open() { split "$CORP_LOGIN_HOSTS" | awk -F= '{printf "%s%s:22 %s:22", (NR > 1 ? " " : ""), $2, $1}'; }

render_guard() {
    printf 'table inet lab_guard\ndelete table inet lab_guard\ntable inet lab_guard {\n\tchain input {\n'
    printf '\t\ttype filter hook input priority -10; policy accept;\n'
    printf '\t\tiifname "%s" ct state established,related accept\n' "$CORP_IF"
    is_none "$CORP_SSH_SRC" || printf '\t\tiifname "%s" ip saddr %s tcp dport 22 ct state new limit rate 10/minute burst 20 packets counter accept\n' "$CORP_IF" "$(nft_saddr "$CORP_SSH_SRC")"
    is_none "$GUARD_TCP_PORTS" || printf '\t\tiifname "%s" tcp dport { %s } counter drop\n' "$CORP_IF" "$(nft_list "$GUARD_TCP_PORTS")"
    is_none "$GUARD_UDP_PORTS" || printf '\t\tiifname "%s" udp dport { %s } counter drop\n' "$CORP_IF" "$(nft_list "$GUARD_UDP_PORTS")"
    printf '\t\tiifname "%s" ct state established,related accept\n' "$UPLINK_IF"
    printf '\t\tiifname "%s" udp sport 67 udp dport 68 accept\n' "$UPLINK_IF"
    printf '\t\tiifname "%s" counter drop\n' "$UPLINK_IF"
    printf '\t\tiifname != "lo" udp dport 67 counter drop\n\t}\n}\n'
}

render_split() {
    printf 'table inet lab_split\ndelete table inet lab_split\ntable inet lab_split {\n'
    nft_set corp_static "$CORP_NETS"
    nft_set old_lab "$OLD_LAB_NETS"
    cat <<NFT
	chain forward {
		type filter hook forward priority filter - 10; policy accept;
		iifname != "$1" return
		ct state established,related accept
		oifname "$1" accept
		meta nfproto ipv6 counter reject with icmpx admin-prohibited
$(old_rule)
		oifname "$CORP_IF" ip daddr @corp_static counter accept
		oifname "$CORP_IF" meta mark $MARK counter accept
		oifname "$UPLINK_IF" counter accept
		meta l4proto tcp counter reject with tcp reset
		counter reject with icmpx admin-prohibited
	}
}
NFT
}

render_netplan() {
    local n d search=""
    while read -r d; do search+="${search:+, }\"~$d\""; done < <(split "$CORP_DOMAIN")
    printf 'network:\n  version: 2\n  ethernets:\n    %s:\n      renderer: NetworkManager\n      nameservers:\n        search: [%s]\n      routes:\n' "$CORP_IF" "$search"
    while read -r n; do printf '        - to: %s\n          via: %s\n' "$n" "$CORP_GW"; done < <(split "$CORP_NETS")
    printf '        - to: default\n          via: %s\n          table: %s\n' "$CORP_GW" "$TABLE"
    is_none "$CORP_ADDR" || printf '        - to: default\n          via: %s\n          table: %s\n' "$CORP_GW" "$SRC_TABLE"
    printf '      routing-policy:\n        - from: 0.0.0.0/0\n          mark: %s\n          table: %s\n          priority: %s\n' "$((MARK))" "$TABLE" "$TABLE"
    is_none "$CORP_ADDR" || printf '        - from: %s\n          table: %s\n          priority: %s\n' "$CORP_ADDR" "$SRC_TABLE" "$SRC_PRIORITY"
    printf '      networkmanager:\n        passthrough:\n          ipv4.dns-priority: "%s"\n' "$CORP_DNS_PRIORITY"
}

render_dns() {
    local d
    printf 'no-resolv\n'
    is_none "$NAS_IP" || printf 'server=%s\n' "$NAS_IP"
    while read -r d; do printf 'server=/%s/%s\nnftset=/%s/4#inet#lab_egress#corp_dyn\n' "$d" "$CORP_DNS" "$d"; done < <(split "$CORP_DOMAIN")
}

render_units() {
    cat > "$1/lab-egress.service" <<UNIT
[Unit]
Description=跳板機公司側只出公司(lab_egress,fail-closed)
OnFailure=lab-egress-failsafe.service
DefaultDependencies=no
After=local-fs.target
Before=network-pre.target NetworkManager.service lab-split.service
Wants=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f $NFT_DIR/lab-egress.nft
ExecStop=/usr/sbin/nft delete table inet lab_egress

[Install]
WantedBy=multi-user.target
UNIT
    cat > "$1/lab-egress-failsafe.service" <<UNIT
[Unit]
Description=lab_egress 載入失敗時擋住公司側(lab_failsafe)
DefaultDependencies=no

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c '/usr/sbin/nft -f $NFT_DIR/lab-egress-failsafe.nft || /usr/sbin/ip link set dev $CORP_IF down'
UNIT
    cat > "$1/lab-guard.service" <<UNIT
[Unit]
Description=跳板機入站防護(lab_guard)
DefaultDependencies=no
After=local-fs.target
Before=network-pre.target NetworkManager.service
Wants=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f $NFT_DIR/lab-guard.nft
ExecStop=/usr/sbin/nft delete table inet lab_guard

[Install]
WantedBy=multi-user.target
UNIT
    cat > "$1/lab-split.service" <<UNIT
[Unit]
Description=實驗室轉送分流(lab_split)
Requires=lab-egress.service
After=lab-egress.service network-pre.target systemd-udev-settle.service
Before=NetworkManager.service network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$LIB_SCRIPT load --config $ETC_CONF
ExecStop=/usr/sbin/nft delete table inet lab_split
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
UNIT
    cat > "$1/90-lab-split" <<DISP
#!/bin/bash
[ "\$2" = up ] || exit 0
[ "\$(cat "/sys/class/net/\$1/address" 2>/dev/null)" = "$LAB_MAC" ] || exit 0
systemctl is-enabled -q lab-split.service || systemctl is-active -q lab-split.service || exit 0
grep -q "\"\$1\"" $RUN_NFT 2>/dev/null && nft list table inet lab_split >/dev/null 2>&1 && exit 0
logger -t lab-split "實驗室網卡現在是 \$1,重新載入"
systemctl restart lab-split.service
DISP
}

render_all() {
    local dir="$1"
    mkdir -p "$dir"
    render_egress > "$dir/lab-egress.nft"
    render_guard > "$dir/lab-guard.nft"
    render_failsafe > "$dir/lab-egress-failsafe.nft"
    [ -z "${2:-}" ] || render_split "$2" > "$dir/lab-split.nft"
    render_netplan > "$dir/60-lab-split.yaml"
    render_dns > "$dir/corp-dns.conf"
    is_none "$ADMIN_USER" || render_sshd > "$dir/sshd-50-$ADMIN_USER.conf"
    render_units "$dir"
    ! grep -rq '@[A-Z_]*@' "$dir" || die "產生的檔案裡留有佔位"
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
    echo "$found"
}

write_lab_dhcp() {
    local want tmp dir
    dir="$(dirname "$LAB_DHCP_CONF")"
    [ -d "$dir" ] || { warn "$dir 不存在,不寫 $LAB_DHCP_CONF"; return 0; }
    want="no-dhcp-interface=$1"
    if ! is_none "$LAB_LEGACY_IF" && [ "$LAB_LEGACY_IF" != "$1" ]; then want+=$'\n'"no-dhcp-interface=$LAB_LEGACY_IF"; fi
    [ "$(cat "$LAB_DHCP_CONF" 2>/dev/null)" != "$want" ] || return 0
    tmp="$(mktemp "$dir/.lab.conf.XXXXXX")"
    printf '%s\n' "$want" > "$tmp"
    chmod 0644 "$tmp"
    mv -f "$tmp" "$LAB_DHCP_CONF"
    log "寫入 $LAB_DHCP_CONF($1 不提供 DHCP,實驗室連線下次啟用時生效)"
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

uplink_check() {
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

cmd_load() {
    local lab tmp n
    lab="$(find_lab_if)"
    for n in "$UPLINK_IF" "$CORP_IF" "$lab"; do
        ip link show dev "$n" >/dev/null 2>&1 || die "網卡 $n 不存在"
    done
    [ "$UPLINK_IF" != "$lab" ] && [ "$CORP_IF" != "$lab" ] || die "實驗室網卡 $lab 不能是 UPLINK_IF 或 CORP_IF"
    [ "$CHECK_ONLY" -eq 1 ] || write_lab_dhcp "$lab"
    tmp="$(mktemp)"
    render_split "$lab" > "$tmp"
    nft -c -f "$tmp" || { rm -f "$tmp"; die "lab_split 規則沒有通過 nft -c"; }
    echo "lab_split:LAB_IF=$lab UPLINK_IF=$UPLINK_IF CORP_IF=$CORP_IF"
    if [ "$CHECK_ONLY" -eq 1 ]; then rm -f "$tmp"; return 0; fi
    install -D -m 0644 "$tmp" "$RUN_NFT"
    rm -f "$tmp"
    nft -f "$RUN_NFT"
}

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

apply_failed() {
    trap - ERR
    echo "錯誤:$*,立刻還原" >&2
    try systemctl stop lab-split-rollback.timer
    ( FULL=0; DRY=0; do_remove ) || true
    exit 1
}

post_checks() {
    ip route show default | grep_q -E "dev $UPLINK_IF( .*)? metric $UPLINK_METRIC( |$)" || apply_failed "預設路由沒有經 $UPLINK_IF(metric $UPLINK_METRIC)"
    ip rule | grep_q "fwmark $MARK lookup $TABLE" || apply_failed "沒有 fwmark $MARK lookup $TABLE 的規則"
    ip route show table "$TABLE" | grep_q "default via $CORP_GW dev $CORP_IF" || apply_failed "table $TABLE 沒有 default via $CORP_GW dev $CORP_IF"
    local i dns_ok=0 d
    for i in $(seq 0 "$DNS_WAIT"); do
        if resolvectl status "$CORP_IF" 2>/dev/null | grep_q "Default Route: no" && resolvectl status "$UPLINK_IF" 2>/dev/null | grep_q "Default Route: yes"; then dns_ok=1; break; fi
        [ "$i" -lt "$DNS_WAIT" ] && sleep 1
    done
    [ "$dns_ok" -eq 1 ] || apply_failed "$CORP_IF 仍是預設 DNS 路由,或 $UPLINK_IF 不是(等了 ${DNS_WAIT} 秒)"
    while read -r d; do
        resolvectl status "$CORP_IF" 2>/dev/null | grep_q -- "~$d" || apply_failed "$CORP_IF 沒有 ~$d 搜尋網域"
    done < <(split "$CORP_DOMAIN")
}

install_sshd() {
    local dst="$SSHD_DIR/50-$ADMIN_USER.conf" old="$TMPD/sshd-old.conf"
    rm -f "$old"
    [ ! -e "$dst" ] || cp -a "$dst" "$old"
    put "$1" "$dst" 0644
    if ! sshd -t -f "$SSHD_MAIN"; then
        if [ -e "$old" ]; then cp -a "$old" "$dst"; else rm -f "$dst"; fi
        apply_failed "sshd -t 檢查 $dst 失敗,已改回原本的 sshd 設定"
    fi
    systemctl reload ssh 2>/dev/null || systemctl reload sshd
    log "sshd:$ADMIN_USER 只用 key,只接受 ${CORP_SSH_SRC} 與 $LAB_NET;其他帳號只限 $LAB_NET"
}

cmd_here() {
    local state lab f tmp
    [ "$DRY" -eq 1 ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    state="$(nmcli -g GENERAL.STATE device show "$UPLINK_IF" 2>/dev/null || true)"
    [[ "$state" == 100* ]] || die "$UPLINK_IF 沒有連線(${state:-沒有狀態}),先讓上行連上"
    uplink_check || die "上行網段重疊,不套用"
    for f in "$UPLINK_CON" "$CORP_CON" "$LAB_CON"; do
        nmcli -g connection.id connection show "$f" >/dev/null 2>&1 || die "找不到 NetworkManager 連線 $f"
    done
    lab="$(find_lab_if)"
    TMPD="$(mktemp -d)"
    trap 'rm -rf "$TMPD"' EXIT
    tmp="$TMPD"
    render_all "$tmp" "$lab"
    if [ "$(id -u)" -eq 0 ]; then
        for f in lab-egress.nft lab-egress-failsafe.nft lab-guard.nft lab-split.nft; do nft -c -f "$tmp/$f" || die "$f 沒有通過 nft -c"; done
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
    put "$(readlink -f "$0")" "$LIB_SCRIPT" 0755
    put "$CONFIG" "$ETC_CONF" 0600
    put "$tmp/lab-egress.nft" "$NFT_DIR/lab-egress.nft" 0644
    put "$tmp/lab-guard.nft" "$NFT_DIR/lab-guard.nft" 0644
    put "$tmp/lab-egress-failsafe.nft" "$NFT_DIR/lab-egress-failsafe.nft" 0644
    for f in lab-egress.service lab-egress-failsafe.service lab-guard.service lab-split.service; do put "$tmp/$f" "$UNIT_DIR/$f" 0644; done
    put "$tmp/90-lab-split" "$DISPATCHER" 0755
    systemctl daemon-reload
    set -E
    trap 'apply_failed "套用途中有指令失敗"' ERR
    systemctl stop lab-split-rollback.timer lab-split-rollback.service >/dev/null 2>&1 || true
    systemctl reset-failed lab-split-rollback.service >/dev/null 2>&1 || true
    log "排 ${ROLLBACK_MIN} 分鐘後自動還原(確認沒問題後執行 confirm 取消)"
    systemd-run --unit=lab-split-rollback --on-active="${ROLLBACK_MIN}min" "$LIB_SCRIPT" remove --config "$ETC_CONF"
    systemctl enable --now lab-egress.service
    nft -f "$NFT_DIR/lab-egress.nft"
    try systemctl stop lab-egress-failsafe.service
    try systemctl reset-failed lab-egress.service lab-egress-failsafe.service
    nft list table inet lab_failsafe >/dev/null 2>&1 && nft delete table inet lab_failsafe
    systemctl enable --now lab-guard.service
    nft -f "$NFT_DIR/lab-guard.nft"
    nft list table inet lab_egress >/dev/null
    put "$tmp/60-lab-split.yaml" "$NETPLAN_FILE" 0600
    netplan generate
    nmcli connection reload
    nmcli device reapply "$CORP_IF" || nmcli connection up "$CORP_CON"
    set -- ipv4.never-default no ipv4.route-metric "$UPLINK_METRIC" ipv4.ignore-auto-dns yes ipv4.dns "$UPLINK_DNS" ipv4.dns-search "~." ipv4.dns-priority "$UPLINK_DNS_PRIORITY"
    [ "$(nm_get connection.type)" != 802-11-wireless ] || set -- "$@" 802-11-wireless.powersave 2
    nmcli connection modify "$UPLINK_CON" "$@"
    nmcli connection up "$UPLINK_CON"
    sleep "$SETTLE_SEC"
    post_checks
    ( cmd_load ) || apply_failed "載入 lab_split 失敗"
    systemctl start lab-split.service
    nft list table inet lab_split | grep_q "\"$lab\"" || apply_failed "lab_split 沒有用到 $lab"
    nft list table inet lab_split | grep_q "\"$UPLINK_IF\"" || apply_failed "lab_split 沒有用到 $UPLINK_IF"
    put "$tmp/corp-dns.conf" "$DNS_FILE" 0644
    is_none "$ADMIN_USER" || install_sshd "$tmp/sshd-50-$ADMIN_USER.conf"
    trap - ERR
    systemd-run --unit=lab-split-reup --collect nmcli connection up "$LAB_CON" || warn "重新啟用 $LAB_CON 失敗,請手動執行 nmcli connection up $LAB_CON"
    log "完成。${ROLLBACK_MIN} 分鐘內驗證(check),沒問題執行 confirm,否則會自動還原"
}

try() { "$@" >/dev/null 2>&1 || true; }

do_remove() {
    local bk f
    UPLINK_TYPE=""; UPLINK_NEVER_DEFAULT=yes; UPLINK_METRIC_OLD=-1; UPLINK_IGNORE_DNS_OLD=no
    UPLINK_DNS_OLD=""; UPLINK_SEARCH_OLD=""; UPLINK_PS_OLD=""; UPLINK_PRIO_OLD=0
    bk="$(readlink -f "$STATE/backup" 2>/dev/null || true)"
    [ -z "$bk" ] || [ ! -r "$bk/state.env" ] || read_kv "$bk/state.env" "$STATE_KEYS"
    if [ "$DRY" -eq 1 ]; then
        log "會移除 lab_split、$NETPLAN_FILE、$DNS_FILE、$DISPATCHER"
        [ "$FULL" -eq 1 ] && log "會移除 lab_egress 與它的服務" || log "會保留 lab_egress"
        log "會把 $UPLINK_CON 改回 never-default=$UPLINK_NEVER_DEFAULT、metric $UPLINK_METRIC_OLD"
        return 0
    fi
    try systemctl stop lab-split.service
    try systemctl disable lab-split.service
    try nft delete table inet lab_split
    if [ "$FULL" -eq 1 ]; then
        try systemctl stop lab-egress.service
        try systemctl disable lab-egress.service
        try nft delete table inet lab_egress
        try nft delete table inet lab_failsafe
        rm -f "$UNIT_DIR/lab-egress.service" "$NFT_DIR/lab-egress.nft" "$UNIT_DIR/lab-split.service" "$UNIT_DIR/lab-egress-failsafe.service" "$NFT_DIR/lab-egress-failsafe.nft"
        try systemctl daemon-reload
    elif ! nft list table inet lab_egress >/dev/null 2>&1 && [ -r "$NFT_DIR/lab-egress.nft" ]; then
        nft -f "$NFT_DIR/lab-egress.nft" >/dev/null 2>&1 || warn "lab_egress 載入失敗"
        try systemctl enable lab-egress.service
    fi
    rm -f "$DNS_FILE" "$DISPATCHER" "$RUN_NFT" "$NETPLAN_FILE"
    if [ -n "$bk" ] && [ -d "$bk/netplan" ]; then
        for f in "$bk"/netplan/*.yaml; do
            [ -e "$f" ] || continue
            cmp -s "$f" "$NETPLAN_DIR/$(basename "$f")" || install -m 0600 "$f" "$NETPLAN_DIR/"
        done
    fi
    try netplan generate
    try nmcli connection reload
    set -- ipv4.never-default "$UPLINK_NEVER_DEFAULT" ipv4.route-metric "$UPLINK_METRIC_OLD" ipv4.ignore-auto-dns "$UPLINK_IGNORE_DNS_OLD" ipv4.dns "$UPLINK_DNS_OLD" ipv4.dns-search "$UPLINK_SEARCH_OLD" ipv4.dns-priority "${UPLINK_PRIO_OLD:-0}"
    [ -n "$UPLINK_TYPE" ] || UPLINK_TYPE="$(nm_get connection.type)"
    [ "$UPLINK_TYPE" != 802-11-wireless ] || [ -z "$UPLINK_PS_OLD" ] || set -- "$@" 802-11-wireless.powersave "$UPLINK_PS_OLD"
    if nmcli connection modify "$UPLINK_CON" "$@" >/dev/null 2>&1; then
        [ -z "$bk" ] || rm -f "$STATE/backup"
    else
        warn "$UPLINK_CON 改回原設定失敗,保留 $STATE/backup"
        try logger -t lab-split -p user.err "還原:$UPLINK_CON 改回原設定失敗"
        REMOVE_RC=1
    fi
    try nmcli connection up "$CORP_CON"
    try nmcli connection up "$UPLINK_CON"
    try ip rule del pref "$TABLE"
    if ! is_none "$CORP_ADDR"; then
        try ip rule del pref "$SRC_PRIORITY"
        try ip route flush table "$SRC_TABLE"
    fi
    try ip route flush table "$TABLE"
    try nmcli connection up "$LAB_CON"
    if [ "$FULL" -eq 1 ]; then
        try logger -t lab-split "已完整還原,lab_egress 已移除(備份 ${bk:-無})"
    elif nft list table inet lab_egress >/dev/null 2>&1; then
        try logger -t lab-split "已還原,保留 lab_egress:公司側只出公司(備份 ${bk:-無})"
    else
        try logger -t lab-split -p user.err "已還原,但 lab_egress 沒有載入"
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

RC=0
ok() { echo "OK $*"; }
ng() { echo "NG $*"; RC=1; }

cmd_check() {
    local lab="" lab_ip="" lab_peer="" corp_probe dns1
    nft list table inet lab_egress >/dev/null 2>&1 && ok "lab_egress 已載入" || ng "lab_egress 沒有載入"
    nft list table inet lab_guard >/dev/null 2>&1 && ok "lab_guard 已載入" || ng "lab_guard 沒有載入"
    if lab="$(find_lab_if 2>/dev/null)"; then ok "實驗室網卡 $lab"; else ng "找不到 MAC $LAB_MAC 的網卡"; fi
    if [ -n "$lab" ] && nft list table inet lab_split 2>/dev/null | grep_q "\"$lab\""; then ok "lab_split 用到 $lab"; else ng "lab_split 沒有用到實驗室網卡"; fi
    nft list table inet lab_split 2>/dev/null | grep_q "\"$UPLINK_IF\"" && ok "lab_split 用到 $UPLINK_IF" || ng "lab_split 沒有用到 $UPLINK_IF"
    uplink_check >/dev/null 2>&1 && ok "上行網段沒有重疊" || ng "上行網段重疊或沒有位址"
    dns1="$(split "$UPLINK_DNS" | head -1)"
    corp_probe="$(first_host "$(split "$CORP_NETS" | head -1)")"
    ip route get "$dns1" 2>/dev/null | grep_q "dev $UPLINK_IF" && ok "一般流量($dns1)經 $UPLINK_IF" || ng "一般流量($dns1)沒有經 $UPLINK_IF"
    lab_ip="$(ip -4 -o addr show dev "${lab:-none}" 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4; exit}')"
    lab_peer="$(first_host "$LAB_NET")"
    [ "$lab_peer" != "$lab_ip" ] || lab_peer="$(int2ip $(( $(ip2int "$lab_peer") + 1 )))"
    if [ -n "$lab_ip" ] && ip route get "$dns1" from "$lab_peer" iif "$lab" 2>/dev/null | grep_q "dev $UPLINK_IF"; then ok "實驗室轉送的一般流量經 $UPLINK_IF"; else ng "實驗室轉送的一般流量沒有經 $UPLINK_IF"; fi
    ip route get "$corp_probe" 2>/dev/null | grep_q "dev $CORP_IF" && ok "公司網段($corp_probe)經 $CORP_IF" || ng "公司網段($corp_probe)沒有經 $CORP_IF"
    ip route get "$dns1" mark "$MARK" 2>/dev/null | grep_q "dev $CORP_IF" && ok "有 mark 的流量經 $CORP_IF" || ng "有 mark 的流量沒有經 $CORP_IF"
    if ! is_none "$CORP_ADDR"; then
        ip rule | grep_q "from $CORP_ADDR lookup $SRC_TABLE" && ok "來源 $CORP_ADDR → table $SRC_TABLE" || ng "沒有 from $CORP_ADDR lookup $SRC_TABLE"
    fi
    ip rule | grep_q "fwmark $MARK lookup $TABLE" && ok "fwmark $MARK → table $TABLE" || ng "沒有 fwmark $MARK lookup $TABLE"
    resolvectl status "$CORP_IF" 2>/dev/null | grep_q "Default Route: no" && ok "$CORP_IF 不是預設 DNS" || ng "$CORP_IF 是預設 DNS"
    resolvectl status "$UPLINK_IF" 2>/dev/null | grep_q "Default Route: yes" && ok "$UPLINK_IF 是預設 DNS" || ng "$UPLINK_IF 不是預設 DNS"
    return "$RC"
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
    here)    parse "$@"; load_config; cmd_here ;;
    check)   parse "$@"; load_config; cmd_check ;;
    remove)  parse "$@"; load_config; cmd_remove ;;
    confirm) parse "$@"; cmd_confirm ;;
    load)    parse "$@"; load_config; cmd_load ;;
    uplink-check) parse "$@"; load_config; uplink_check ;;
    render)
        parse "$@"; load_config
        [ -n "$OUT" ] || die "要給 --out"
        render_all "$OUT" "$LAB_IF"
        log "已產生到 $OUT" ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
