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

. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/common.sh"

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

neg() { split "$1" | sed 's/^/!/' | paste -sd,; }

render_sshd() {
    printf 'Match User %s\n    AuthenticationMethods publickey\n    PasswordAuthentication no\n    KbdInteractiveAuthentication no\n' "$ADMIN_USER"
    printf 'Match User %s Address *,%s\n    DenyUsers %s\n' "$ADMIN_USER" "$(neg "$LAB_NET")" "$ADMIN_USER"
    printf 'Match User *,!%s Address *,%s\n    DenyUsers *\n' "$ADMIN_USER" "$(neg "$LAB_NET")"
    printf 'Match all\n    AllowTcpForwarding no\n    AllowStreamLocalForwarding no\n    AllowAgentForwarding no\n    PermitTunnel no\n    X11Forwarding no\n'
}

render_guard() {
    printf 'table inet lab_guard\ndelete table inet lab_guard\ntable inet lab_guard {\n\tchain input {\n'
    printf '\t\ttype filter hook input priority -10; policy accept;\n'
    printf '\t\tiifname "%s" ct state established,related accept\n' "$CORP_IF"
    printf '\t\tiifname "%s" udp sport 67 udp dport 68 accept\n' "$CORP_IF"
    printf '\t\tiifname "%s" counter drop\n' "$CORP_IF"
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
    is_none "$CORP_ADDR" || [ "$CORP_ADDR" = auto ] || printf '        - from: %s\n          table: %s\n          priority: %s\n' "$CORP_ADDR" "$SRC_TABLE" "$SRC_PRIORITY"
    printf '      networkmanager:\n        passthrough:\n          ipv4.dns-priority: "%s"\n' "$CORP_DNS_PRIORITY"
}

render_dns() {
    local d
    printf 'no-resolv\n'
    is_none "$NAS_IP" || printf 'server=%s\n' "$NAS_IP"
    while read -r d; do printf 'server=/%s/%s\nnftset=/%s/4#inet#lab_egress#corp_dyn\n' "$d" "$CORP_DNS" "$d"; done < <(split "$CORP_DOMAIN")
}

corp_ipv4() {
    ip -4 -o addr show dev "$1" scope global | awk 'NR == 1 {sub(/\/.*/, "", $4); print $4}'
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
    if [ "$CORP_ADDR" = auto ]; then
        {
            printf '#!/bin/bash\nset -euo pipefail\n'
            declare -f corp_ipv4
            cat <<DISP
[ "\$1" = "$CORP_IF" ] || exit 0
case "\$2" in
    up|dhcp4-change|down) ;;
    *) exit 0 ;;
esac
exec 9<"\$0"
flock 9
while ip -4 rule del pref "$SRC_PRIORITY" lookup "$SRC_TABLE" 2>/dev/null; do :; done
[ "\$2" != down ] || exit 0
addr="\$(corp_ipv4 "\$1")"
[ -n "\$addr" ] || exit 1
ip -4 rule add pref "$SRC_PRIORITY" from "\$addr" lookup "$SRC_TABLE"
DISP
        } > "$1/91-lab-corp-src"
        chmod 0755 "$1/91-lab-corp-src"
    fi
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
    log "sshd:$ADMIN_USER 只用 key;所有帳號只接受 $LAB_NET"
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
    install_tree
    put "$CONFIG" "$ETC_CONF" 0600
    put "$tmp/lab-egress.nft" "$NFT_DIR/lab-egress.nft" 0644
    put "$tmp/lab-guard.nft" "$NFT_DIR/lab-guard.nft" 0644
    put "$tmp/lab-egress-failsafe.nft" "$NFT_DIR/lab-egress-failsafe.nft" 0644
    for f in lab-egress.service lab-egress-failsafe.service lab-guard.service lab-split.service; do put "$tmp/$f" "$UNIT_DIR/$f" 0644; done
    put "$tmp/90-lab-split" "$DISPATCHER" 0755
    if [ "$CORP_ADDR" = auto ]; then
        put "$tmp/91-lab-corp-src" "$SRC_DISPATCHER" 0755
    elif [ -x "$SRC_DISPATCHER" ]; then
        "$SRC_DISPATCHER" "$CORP_IF" down
        rm -f "$SRC_DISPATCHER"
    fi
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
    [ "$CORP_ADDR" != auto ] || "$SRC_DISPATCHER" "$CORP_IF" up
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
    rm -f "$DNS_FILE" "$DISPATCHER" "$SRC_DISPATCHER" "$RUN_NFT" "$NETPLAN_FILE"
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
    if [ "$CORP_ADDR" = auto ]; then
        local addr
        addr="$(corp_ipv4 "$CORP_IF" 2>/dev/null || true)"
        if [ -n "$addr" ] && ip -4 rule show pref "$SRC_PRIORITY" | awk -v addr="$addr" -v table="$SRC_TABLE" '
            $2 == "from" && $3 == addr && $4 == "lookup" && $5 == table {found=1}
            END {exit !(found && NR == 1)}'; then
            ok "來源 $addr → table $SRC_TABLE"
        else
            ng "$CORP_IF 沒有 IPv4 或缺少 from $addr lookup $SRC_TABLE"
        fi
    elif ! is_none "$CORP_ADDR"; then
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
