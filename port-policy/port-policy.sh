#!/usr/bin/env bash
set -euf -o pipefail

usage() {
    cat <<'TXT'
限制這台主機對外開放的 port。

用法:
  lab-ports show [PORT]                       列出可用範圍,或查詢一個 port(一般帳號可用)
  bash port-policy.sh render --config FILE    只印出規則,不套用
  sudo bash port-policy.sh add --config FILE  套用;沒在時限內確認就自動退回
  sudo lab-ports off                          在這台關閉限制,重開機、重跑 add 都不會加回
  sudo lab-ports on                           重新打開,一樣要確認
  sudo lab-ports confirm                      從新的 SSH 連線確認,之後開機自動套用
  sudo lab-ports check                        檢查
  sudo lab-ports rollback                     馬上退回上一版
  sudo lab-ports remove                       移除

FILE 也可以是資料夾:default.conf、class-<類別>.conf、<主機>.conf 依序覆蓋。
設定檔格式見 port-policy.conf.example。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }
root() { [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"; }

R=${PP_ROOT:-}
CONF=$R/etc/lab-ports.conf
OFF=$R/etc/lab-ports.off
RULES=$R/etc/nftables.d/lab-ports.nft
UNIT=$R/etc/systemd/system/lab-ports.service
BIN=$R/usr/local/bin/lab-ports
MOTD=$R/etc/update-motd.d/60-lab-ports
NEW=$R/run/lab-ports
PROC=${PP_PROC:-/proc}
NO_SESSION=4294967295
TABLE="inet lab_ports"

ports_ok() {
    local p a b
    [[ $1 =~ ^[1-9][0-9]{0,4}(-[1-9][0-9]{0,4})?(,[1-9][0-9]{0,4}(-[1-9][0-9]{0,4})?)*$ ]] || return 1
    for p in ${1//,/ }; do
        a=${p%-*}; b=${p#*-}
        (( b <= 65535 && a <= b )) || return 1
    done
}

in_list() {
    local p
    for p in ${2//,/ }; do
        if (( $1 >= ${p%-*} && $1 <= ${p#*-} )); then return 0; fi
    done
    return 1
}

read_conf() {
    local line k v
    [ -r "$1" ] || die "讀不到設定檔 $1"
    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "$line" ] || continue
        k=${line%%=*}; v=${line#*=}
        case $k in
            USER_PORTS) [[ $v =~ ^[0-9]+-[0-9]+$ ]] && ports_ok "$v" || die "設定格式不對:$line" ;;
            SYSTEM_TCP|SYSTEM_UDP) ports_ok "$v" || die "設定格式不對:$line" ;;
            INTERNAL_IFS) [[ $v =~ ^([A-Za-z0-9._-]+\*?(,[A-Za-z0-9._-]+\*?)*)?$ ]] || die "設定格式不對:$line" ;;
            CONFIRM_MIN) [[ $v =~ ^[1-9][0-9]?$ ]] || die "設定格式不對:$line" ;;
            ENFORCE) [[ $v =~ ^(yes|no)$ ]] || die "設定格式不對:$line" ;;
            CLASS) [[ ${2:-} = host && $v =~ ^[a-z0-9]+$ ]] || die "設定格式不對,CLASS 只能寫在設定資料夾的主機檔:$line" ;;
            *) die "不認得的設定:$line" ;;
        esac
        printf -v "$k" '%s' "$v"
    done < "$1"
}

load_conf() {
    local host
    USER_PORTS=; SYSTEM_TCP=; SYSTEM_UDP=; INTERNAL_IFS=; CONFIRM_MIN=5; ENFORCE=yes; CLASS=; SOURCES=
    if [ -d "$1" ]; then
        host=$1/${PP_HOST:-$(hostname -s)}.conf
        if [ -e "$host" ]; then read_conf "$host" host; fi
        ENFORCE=yes
        read_conf "$1/default.conf"
        if [ -n "$CLASS" ]; then read_conf "$1/class-$CLASS.conf"; fi
        if [ -e "$host" ]; then read_conf "$host" host; fi
        SOURCES="default.conf${CLASS:+ class-$CLASS.conf}"
        if [ -e "$host" ]; then SOURCES+=" ${host##*/}"; fi
    else
        read_conf "$1"
    fi
    [[ -n $USER_PORTS && -n $SYSTEM_TCP && -n $SYSTEM_UDP ]] || die "設定檔要有 USER_PORTS、SYSTEM_TCP、SYSTEM_UDP"
}

write_conf() {
    printf '%s\n' "USER_PORTS=$USER_PORTS" "SYSTEM_TCP=$SYSTEM_TCP" "SYSTEM_UDP=$SYSTEM_UDP" "INTERNAL_IFS=$INTERNAL_IFS" "CONFIRM_MIN=$CONFIRM_MIN"
}

on_cmd() { if [ -x "$BIN" ]; then echo "sudo lab-ports on"; else echo "sudo bash port-policy.sh on"; fi; }

off_note() { echo "這台已在本機關閉限制($(cat "$OFF")),要打開請執行 $(on_cmd)"; }

render() {
    local i range
    cat <<N
table $TABLE
delete table $TABLE
table $TABLE {
	set tcp_ok { type inet_service; flags interval; auto-merge; elements = { $SYSTEM_TCP,$USER_PORTS }; }
	set udp_ok { type inet_service; flags interval; auto-merge; elements = { $SYSTEM_UDP,$USER_PORTS }; }
	chain pre {
		type filter hook prerouting priority -140; policy accept;
N
    for i in lo ${INTERNAL_IFS//,/ }; do printf '\t\tiifname "%s" accept\n' "$i"; done
    printf '\t\tmeta l4proto != { tcp, udp, udplite, sctp, dccp } accept\n\t\ttcp flags & (fin | syn | rst | ack) != syn accept\n'
    printf '\t\tmeta nfproto ipv4 udp sport 67 udp dport 68 accept\n\t\tmeta nfproto ipv6 udp sport 547 udp dport 546 accept\n'
    printf '\t\ttcp dport @tcp_ok accept\n\t\tudp dport @udp_ok accept\n'
    if [ "$1" = compat ]; then
        range=$(ephemeral)
        printf '\t\tudp dport %s accept\n\t\tcounter drop\n\t}\n}\n' "$range"
        return
    fi
    cat <<'N'
		ct state established,related accept
		fib daddr type { broadcast, multicast } counter drop
		fib daddr type != { local, anycast } accept
		meta l4proto tcp counter reject with tcp reset
		counter reject with icmpx type port-unreachable
	}
}
N
}

ephemeral() { tr -s '\t ' - < /proc/sys/net/ipv4/ip_local_port_range; }

kernel_ok() {
    local rule
    for rule in 'ct state established accept' 'fib daddr type local accept' 'reject with icmpx type port-unreachable'; do
        printf 'table inet lab_ports_probe { chain c { type filter hook prerouting priority -140; %s; }; }\n' "$rule" > "$1"
        nft -c -f "$1" 2>/dev/null || return 1
    done
}

pick() {
    render full > "$1"
    nft -c -f "$1" 2> "$1.err" && return 0
    if kernel_ok "$1.probe"; then cat "$1.err" >&2; die "規則沒有通過 nft 檢查"; fi
    render compat > "$1"
    nft -c -f "$1" || die "規則沒有通過 nft 檢查"
}

compat() { ! grep -q 'ct state' "$1"; }
compat_note() { echo "相容模式:這台的核心功能不足,UDP $(ephemeral) 無法限制,被擋的連線會逾時而不是立刻拒絕"; }

sshd_ports() { sshd -T 2>/dev/null | awk '$1=="port" {print $2}'; }

session() { cat "$PROC/self/sessionid" 2>/dev/null || echo "$NO_SESSION"; }

newest_session() { { find "$PROC" -mindepth 2 -maxdepth 2 -name sessionid -exec grep -hs . {} + 2>/dev/null || true; } | awk -v no="$NO_SESSION" '$1+0 < no && $1+0 > m {m=$1+0} END {print m+0}'; }

unit() {
    cat <<'U'
[Unit]
Description=限制對外開放的 port(lab_ports)
DefaultDependencies=no
After=local-fs.target
Before=network-pre.target shutdown.target
Wants=network-pre.target
Conflicts=shutdown.target
ConditionPathExists=/etc/nftables.d/lab-ports.nft
ConditionPathExists=!/etc/lab-ports.off

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/nftables.d/lab-ports.nft
ExecStop=-/usr/sbin/nft delete table inet lab_ports

[Install]
WantedBy=multi-user.target
U
}

stop_timer() {
    systemctl stop lab-ports-rollback.timer 2>/dev/null || true
    systemctl reset-failed lab-ports-rollback.service 2>/dev/null || true
}

add() {
    local p ports
    root
    [ ! "$1" -ef "$CONF" ] || die "--config 不要直接用 $CONF,請先複製一份再改"
    load_conf "$1"
    if [ -n "$SOURCES" ]; then log "設定來源:$SOURCES"; fi
    if [ "$ENFORCE" = no ]; then
        remove
        log "設定是 ENFORCE=no,這台不套用"
        return 0
    fi
    if [ -e "$OFF" ] && [ "${2:-}" != on ]; then
        [ -e "$NEW/on" ] || { unload; stop_timer; stop_retry; }
        off_note
        return 0
    fi
    ports=$(sshd_ports)
    [ -n "$ports" ] || die "查不到 sshd 的 port"
    for p in $ports; do in_list "$p" "$SYSTEM_TCP" || die "SYSTEM_TCP 沒有包含 SSH 的 port $p"; done
    rm -rf "$NEW.next"
    install -d -m 0755 "$NEW.next"
    pick "$NEW.next/rules.nft"
    write_conf > "$NEW.next/conf"
    install -m 0755 "$(readlink -f "${BASH_SOURCE[0]}")" "$NEW.next/lab-ports"
    echo "$NO_SESSION" > "$NEW.next/session"
    if [ "${2:-}" = on ]; then touch "$NEW.next/on"; fi
    if [ -d "$NEW" ]; then rollback; fi
    trap 'rollback; rm -rf "$NEW.next"' EXIT
    stop_timer
    mv "$NEW.next" "$NEW"
    systemd-run --quiet --collect --unit=lab-ports-rollback -p Restart=on-failure -p RestartSec=10 --on-active="${CONFIRM_MIN}min" bash "$NEW/lab-ports" rollback || die "排不到自動退回,沒有套用"
    nft -f "$NEW/rules.nft" || die "載入規則失敗"
    newest_session > "$NEW/session"
    trap - EXIT
    if compat "$NEW/rules.nft"; then compat_note; fi
    log "已套用,$CONFIRM_MIN 分鐘內沒有確認會自動退回"
    log "請開新的 SSH 連線,執行 sudo bash $NEW/lab-ports confirm"
}

confirm() {
    local s from
    root
    [ -f "$NEW/rules.nft" ] || die "沒有等待確認的套用"
    [[ ! -e $OFF || -e $NEW/on ]] || die "這台已在本機關閉,不能確認"
    s=$(session)
    from=$(cat "$NEW/session")
    if (( s == NO_SESSION || s <= from )); then die "請從新的 SSH 連線確認"; fi
    nft list table $TABLE >/dev/null 2>&1 || die "規則已經不在,請重新套用"
    install -d -m 0755 "${RULES%/*}" "${BIN%/*}" "${MOTD%/*}"
    load_conf "$NEW/conf"
    unit > "$UNIT"
    chmod 0644 "$UNIT"
    systemctl daemon-reload
    systemctl enable lab-ports.service
    install -m 0644 "$NEW/conf" "$CONF.new"
    install -m 0755 "$NEW/lab-ports" "$BIN.new"
    printf '#!/bin/sh\n[ -e %s ] || echo "對外 port 只開放 %s,查詢:lab-ports show PORT"\n' "$OFF" "$USER_PORTS" > "$MOTD"
    chmod 0755 "$MOTD"
    install -m 0644 "$NEW/rules.nft" "$RULES.new"
    trap '' HUP INT TERM
    mv "$BIN.new" "$BIN"
    mv "$CONF.new" "$CONF"
    mv "$RULES.new" "$RULES"
    rm -f "$OFF"
    stop_timer
    rm -rf "$NEW"
    log "已確認,開機會自動套用"
}

unload() {
    local tables
    tables=$(nft list tables) || die "查不到目前的規則"
    if grep -qx "table $TABLE" <<<"$tables"; then nft delete table $TABLE || die "移除規則失敗"; fi
    rm -rf "$NEW"
}

rollback() {
    local pending=no
    root
    if [ -d "$NEW" ]; then pending=yes; fi
    if [ ! -f "$RULES" ]; then
        unload
        stop_timer
        uninstall
        log "已退回,目前沒有限制"
        return 0
    elif [ -e "$OFF" ]; then
        unload
        rm -f "$RULES.new" "$CONF.new" "$BIN.new"
        stop_timer
        systemctl disable lab-ports.service 2>/dev/null || true
        off_note
        return 0
    elif nft -f "$RULES"; then
        rm -rf "$NEW" "$RULES.new" "$CONF.new" "$BIN.new"
    else
        unload
        stop_timer
        echo "錯誤:上一版規則載入失敗,目前沒有限制" >&2
        return 0
    fi
    stop_timer
    if [ "$pending" = yes ]; then log "已退回"; else log "沒有等待確認的套用,已重新載入確認過的規則"; fi
}

stop_retry() { systemctl stop lab-ports-rollback.service 2>/dev/null || true; }

off() {
    root
    [ -e "$OFF" ] || date '+%F %T' > "$OFF"
    rm -f "$NEW/on"
    sync "$OFF" "${OFF%/*}"
    unload
    stop_timer
    stop_retry
    systemctl disable lab-ports.service 2>/dev/null || true
    log "已關閉限制,重開機、重跑 add 都不會加回。要打開請執行 $(on_cmd)"
}

on() {
    local tmp
    root
    if [ ! -f "$CONF" ]; then
        rm -f "$OFF"
        log "已取消本機關閉。這台還沒有設定,請用 add 套用"
        return 0
    fi
    tmp=$R/run/lab-ports.on
    install -m 0600 "$CONF" "$tmp"
    add "$tmp" on
    rm -f "$tmp"
}

uninstall() {
    systemctl disable lab-ports.service 2>/dev/null || true
    rm -f "$CONF" "$RULES" "$UNIT" "$BIN" "$MOTD" "$CONF.new" "$RULES.new" "$BIN.new"
    systemctl daemon-reload || true
}

listening() {
    ss -H -lntu | awk '{n=split($5,a,":"); h=substr($5,1,length($5)-length(a[n])-1); if (h !~ /^127\./ && h !~ /^\[::1\]/ && h !~ /%lo$/) print $1, a[n]}' | sort -u
}

check() {
    local rc=0 want got proto port list open=
    root
    if [ -d "$NEW" ]; then echo "NG 有套用還沒確認"; rc=1; fi
    if [ -e "$OFF" ]; then
        off_note
        got=$(nft list tables) || die "查不到目前的規則"
        if grep -qx "table $TABLE" <<<"$got"; then echo "NG 規則還在"; rc=1; fi
        exit "$rc"
    fi
    if [ ! -f "$CONF" ] || [ ! -f "$RULES" ]; then echo "NG 還沒安裝"; exit 1; fi
    load_conf "$CONF"
    want=$(unshare -n bash -c 'nft -f "$1" && nft -s list table inet lab_ports' _ "$RULES") || die "讀不到 $RULES 的規則"
    got=$(nft -s list table $TABLE 2>/dev/null) || got=
    if [ "$want" = "$got" ]; then echo "OK 規則已載入"; else echo "NG 載入中的規則和 $RULES 不同"; rc=1; fi
    if systemctl is-enabled -q lab-ports.service; then echo "OK 開機自動套用"; else echo "NG 沒有開機自動套用"; rc=1; fi
    for port in $(sshd_ports); do
        if ! in_list "$port" "$SYSTEM_TCP"; then echo "NG SSH 的 port $port 被擋"; rc=1; fi
    done
    if compat "$RULES"; then compat_note; open=,$(ephemeral); fi
    while read -r proto port; do
        if [ "$proto" = tcp ]; then list=$SYSTEM_TCP; else list=$SYSTEM_UDP$open; fi
        if ! in_list "$port" "$list,$USER_PORTS"; then echo "  外面連不到:$proto/$port"; fi
    done < <(listening)
    exit "$rc"
}

remove() {
    root
    unload
    stop_timer
    stop_retry
    systemctl stop lab-ports.service 2>/dev/null || true
    uninstall
    log "已移除"
}

show() {
    [[ -r $CONF && ( ! -e $OFF || -e $NEW/on ) ]] || { echo "這台沒有限制對外的 port"; return 0; }
    load_conf "$CONF"
    if [ -z "${1:-}" ]; then
        echo "可以使用:TCP、UDP $USER_PORTS"
        echo "系統使用:TCP $SYSTEM_TCP、UDP $SYSTEM_UDP"
        echo "其他 port 從別台電腦連不到,這台電腦自己連不受影響"
        return 0
    fi
    [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 )) || die "port 要是 1 到 65535"
    if in_list "$1" "$USER_PORTS"; then echo "$1 可以使用,別台電腦連得到"; return 0; fi
    if in_list "$1" "$SYSTEM_TCP,$SYSTEM_UDP"; then echo "$1 保留給系統使用"; return 0; fi
    echo "$1 從別台電腦連不到"
    echo "請改用 $USER_PORTS,或在自己的電腦執行 ssh -L $1:127.0.0.1:$1 帳號@主機"
    return 1
}

cmd=${1:-}
[ $# -eq 0 ] || shift
case $cmd in
    add|confirm|rollback|remove|off|on)
        root
        (umask 077; : >> "$R/run/lab-ports.lock")
        exec 9< "$R/run/lab-ports.lock"
        flock 9 ;;
esac
case $cmd in
    render|add)
        [[ $# = 2 && $1 = --config ]] || usage
        if [ "$cmd" = add ]; then add "$2"; else load_conf "$2"; render full; fi ;;
    confirm|check|rollback|remove|off|on) [ $# = 0 ] || usage; "$cmd" ;;
    show) [ $# -le 1 ] || usage; show "$@" ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
