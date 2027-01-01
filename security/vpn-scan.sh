#!/usr/bin/env bash
set -uo pipefail
export LC_ALL=C
R=${VPN_SCAN_ROOT:-}
[[ $R ]] || PATH=/usr/sbin:/usr/bin:/sbin:/bin
(( EUID == 0 )) || { echo '需要 root' >&2; exit 1; }

NAMES='tailscaled?|derper|headscale|wg|wg-quick|wireguard(-go)?|boringtun(-cli)?|amneziawg(-go)?|openvpn3?|openvpn3-.*|openvpn-(client|server)|zerotier(-one|-cli)?|cloudflared|warp-(svc|cli|taskbar)|frpc|frps|ngrok|nebula|netbird(-ui)?|netclient|twingated?|softether.*|vpn(client|server|bridge|cmd|c|agentd?)|hamachid?|v2ray|v2raya|xray|sing-box|clash(-verge.*|-meta.*|-premium.*|-linux.*)?|mihomo|hysteria2?|tuic-(client|server)|trojan(-go)?|ss-(local|redir|server|tunnel)|ssserver|sslocal|shadowsocks.*|chisel|rathole|tincd?|n2n|supernode|protonvpn.*|nordvpnd?|mullvad.*|expressvpnd?|surfshark.*|windscribe.*|openconnect|ocserv|gpclient|globalprotect.*|pangp.*|openfortivpn|forticlient.*|charon(-nm|-systemd)?|strongswan.*|swanctl|xl2tpd|pptpd?|pppd|sshuttle|tun2socks|iodined?|innernet|firezone.*|easytier.*|tor'
PACKAGES='tailscale|wireguard(-tools|-go|-dkms)?|amneziawg.*|openvpn3?(-client)?|zerotier-one|strongswan(-starter|-swanctl)?|libreswan|xl2tpd|pptpd|cloudflared|cloudflare-warp|frp[cs]?|ngrok|nebula|netbird(-ui)?|twingate.*|softether.*|logmein-hamachi|v2raya?|xray|sing-box|clash.*|mihomo|hysteria|trojan(-go)?|shadowsocks.*|sshuttle|tinc|n2n|nordvpn.*|protonvpn.*|proton-vpn.*|mullvad.*|expressvpn|openconnect|ocserv|openfortivpn|forticlient|globalprotect.*|vpnc|iodine|chisel|tor'
IMAGES='(^|[^a-z0-9])(tailscale|derper|headscale|wireguard|wg-easy|amneziawg|openvpn|zerotier|cloudflared|frpc|frps|ngrok|netbird|nebula|softether|strongswan|ipsec|gluetun|xray|v2ray|v2raya|sing-box|clash|mihomo|shadowsocks|hysteria|trojan|openconnect|ocserv)([^a-z0-9]|$)'
KINDS='wireguard|amneziawg|ovpn|tun|ppp|ipip|gre|gretap|sit|vti|vti6|ip6tnl|xfrm|l2tp'
DEFAULTS='tunl0|gre0|gretap0|erspan0|sit0|ip6tnl0|ip_vti0|ip6_vti0|ip6gre0'

emit() {
    local field line=VPN
    for field; do line+=$'\t'${field//[[:cntrl:]]/}; done
    printf '%s\n' "$line"
}
gap() { emit GAP "$1" - - "$2"; }
owner() { stat -c %U "$1" 2>/dev/null || echo '?'; }

declare -A handles=() devices=() normal=() other=()

collect_namespaces() {
    local p pid link root mnt rest path
    local -A seen=()
    handles=()
    for p in "$R"/proc/[0-9]*; do
        pid=${p##*/}
        link=$(readlink "$p/ns/net" 2>/dev/null) || continue
        handles[$link]+="$p/ns/net "
        mnt=$(readlink "$p/ns/mnt" 2>/dev/null) || continue
        [[ ${seen[$mnt]+x} ]] && continue
        seen[$mnt]=1
        while read -r _ _ _ root path rest; do
            [[ $rest == *' - nsfs '* && $root == net:* ]] || continue
            handles[$root]+="$R/proc/$pid/root$path "
        done < <(cat "$p/mountinfo" 2>/dev/null)
    done
}

read_namespace() {
    local handle links ports count
    for handle in $1; do
        links=$(nsenter --net="$handle" ip -d -o link 2>/dev/null) && [[ $links ]] || continue
        ports=$(nsenter --net="$handle" ss -Hlntup 2>/dev/null) || continue
        count=$(nsenter --net="$handle" ip xfrm state count 2>/dev/null) || count=
        scan_links "$links"
        scan_ports "$ports"
        if [[ $count =~ count\ ([0-9]+) ]] && (( BASH_REMATCH[1] > 0 )); then
            emit RUN IPsec - xfrm "${BASH_REMATCH[1]} 條連線"
        fi
        return 0
    done
    return 1
}

scan_links() {
    local line name kind
    while IFS= read -r line; do
        name=${line#*: }; name=${name%%:*}; name=${name%%@*}
        [[ $name =~ ^($DEFAULTS)$ ]] && continue
        [[ $line =~ \\\ +($KINDS)(\ |$) ]] || continue
        kind=${BASH_REMATCH[1]}
        if [[ $kind == tun ]]; then
            devices[$name]=$(( ${devices[$name]:-0} + 1 ))
        else
            emit RUN 網卡 - "$name" "$kind"
        fi
    done <<< "$1"
}

scan_ports() {
    local proto address port who
    local -A seen=()
    while read -r proto _ _ _ address _ who; do
        port=${address##*:}
        case $proto:$port in
            udp:51820|udp:1194|udp:500|udp:4500|udp:1701|udp:41641|udp:9993|tcp:1194|tcp:1723) ;;
            *) continue ;;
        esac
        [[ $address == 127.* || $address == '[::1]'* ]] && continue
        [[ $who == *'"slirp4netns"'* || $who == *'"qemu-system'* ]] && continue
        [[ ${seen[$proto$port]+x} ]] && continue
        seen[$proto$port]=1
        who=${who#*\"} who=${who%%\"*}
        emit RUN port - "$port/$proto" "VPN 預設 port，程序 ${who:-核心}"
    done <<< "$1"
}

scan_network() {
    local ns
    local -a retry=()
    collect_namespaces
    (( ${#handles[@]} )) || { gap 網路 '讀不到任何網路命名空間'; return; }
    for ns in "${!handles[@]}"; do
        read_namespace "${handles[$ns]}" || retry+=("$ns")
    done
    (( ${#retry[@]} )) || return 0
    collect_namespaces
    for ns in "${retry[@]}"; do
        [[ ${handles[$ns]:-} ]] || continue
        read_namespace "${handles[$ns]}" || gap 網路 "$ns 讀不到"
    done
}

scan_tun() {
    local fd p comm exe name key value
    while IFS= read -r fd; do
        p=${fd%/fd/*}
        comm=$(cat "$p/comm" 2>/dev/null) || continue
        exe=$(readlink "$p/exe" 2>/dev/null)
        name=
        while read -r key value; do
            [[ $key == iff: ]] && name=$value
        done < <(cat "$p/fdinfo/${fd##*/}" 2>/dev/null)
        if [[ $exe =~ ^/usr/bin/(slirp4netns|qemu-system-[a-z0-9_]+)$ && $(stat -Lc %u "$p/exe" 2>/dev/null) == 0 ]]; then
            [[ $name ]] && normal[$name]=$(( ${normal[$name]:-0} + 1 ))
        else
            [[ $name ]] && other[$name]=$(( ${other[$name]:-0} + 1 ))
            emit RUN 虛擬網卡 "$(owner "$p")" "$comm" "使用 ${name:-/dev/net/tun}，程式 $exe"
        fi
    done < <(find "$R"/proc/[0-9]*/fd -maxdepth 1 -lname /dev/net/tun 2>/dev/null)
    for name in "${!devices[@]}"; do
        if (( devices[$name] > ${normal[$name]:-0} + ${other[$name]:-0} )); then
            emit RUN 虛擬網卡 - "$name" '找不到使用它的程序'
        fi
    done
    for name in "${!normal[@]}"; do
        if (( normal[$name] > ${devices[$name]:-0} )); then
            gap 網路 "虛擬網卡 $name 所在的容器網路沒讀到"
        fi
    done
}

scan_processes() {
    local p comm exe base line word hit found=0
    local -a argv
    for p in "$R"/proc/[0-9]*; do
        comm=$(cat "$p/comm" 2>/dev/null) || continue
        found=1
        exe=$(readlink "$p/exe" 2>/dev/null)
        base=${exe% (deleted)}
        argv=()
        mapfile -d '' -t argv < <(cat "$p/cmdline" 2>/dev/null)
        line=${argv[0]:-}
        set -- "$comm" "${base##*/}" "${line##*/}"
        [[ ${line##*/} =~ ^(ba|da|z)?sh$|^(python|node|perl)[0-9.]*$ && ${argv[1]:-} != -* ]] && set -- "$@" "${argv[1]##*/}"
        hit=
        for word; do [[ ${word,,} =~ ^($NAMES)(\.exe|\.py|\.appimage)?$ ]] && hit=$word; done
        [[ $hit ]] && emit RUN 程序 "$(owner "$p")" "$hit" "程式 $exe"
    done
    (( found )) || gap 程序 '讀不到任何程序'
}

scan_services() {
    local units unit sub state
    if ! units=$(systemctl list-units --all --type=service --plain --no-legend 2>/dev/null); then
        gap 服務 'systemctl 沒有回應'
        return
    fi
    while read -r unit _ _ sub _; do
        [[ $unit =~ ^($NAMES)(@.*)?\.service$ && $sub == running ]] && emit RUN 服務 root "$unit" 執行中
    done <<< "$units"
    units=$(systemctl list-unit-files --type=service --no-legend 2>/dev/null) || { gap 服務 '讀不到服務清單'; return; }
    while read -r unit state _; do
        [[ $unit == openvpn.service ]] && continue
        [[ $unit =~ ^($NAMES)(@.*)?\.service$ && $state == enabled* ]] && emit INST 服務 root "$unit" 開機會啟動
    done <<< "$units"
}

scan_packages() {
    local list status name
    if ! list=$(dpkg-query -W -f='${db:Status-Status} ${Package}\n' 2>/dev/null); then
        gap 套件 '讀不到套件清單'
    fi
    while read -r status name; do
        [[ $status == installed && $name =~ ^($PACKAGES)$ ]] && emit INST 套件 root "$name" -
    done <<< "$list"
    if command -v snap >/dev/null; then
        list=$(timeout 30 snap list 2>/dev/null) || gap 套件 'snap 沒有回應'
        while read -r name _; do
            [[ $name =~ ^($PACKAGES)$ ]] && emit INST snap root "$name" -
        done <<< "$list"
    fi
    return 0
}

scan_configs() {
    local file dir
    for dir in wireguard amnezia openvpn cloudflared sing-box xray v2ray frp nebula netbird ipsec.d/private swanctl/conf.d; do
        [[ -d $R/etc/$dir ]] || continue
        while IFS= read -r file; do
            emit INST 設定檔 root "${file#"$R"}" -
        done < <(find "$R/etc/$dir" -maxdepth 2 \( -type f -o -type l \) ! -name update-resolv-conf ! -iname 'readme*' 2>/dev/null)
    done
    for file in "$R"/var/lib/tailscale/tailscaled.state "$R"/var/lib/zerotier-one/identity.public; do
        [[ -e $file ]] && emit INST 設定檔 root "${file#"$R"}" -
    done
    while IFS= read -r file; do
        emit INST 連線設定 root "${file#"$R"}" -
    done < <(
        grep -rlE '^type=(vpn|wireguard)$' "$R"/{etc,run}/NetworkManager/system-connections 2>/dev/null
        grep -rlE '^[[:space:]]*Kind=(wireguard|tun|tap)' "$R"/{etc,run}/systemd/network 2>/dev/null
        grep -rlE 'mode:[[:space:]]*wireguard' "$R"/etc/netplan 2>/dev/null
        grep -rlwE 'tailscaled?|openvpn|wg-quick|zerotier-one|cloudflared|frpc|ngrok|sing-box|xray' "$R"/etc/crontab "$R"/etc/cron.* "$R"/var/spool/cron 2>/dev/null
    )
}

list_containers() {
    local sock=$1 user=$2 list state name image
    if ! list=$(timeout 30 docker -H "unix://$sock" ps -a --no-trunc --format '{{.State}}	{{.Names}}	{{.Image}}' 2>/dev/null); then
        gap 容器 "$user 的 Docker 沒有回應"
        return
    fi
    while IFS=$'\t' read -r state name image; do
        [[ ${name,,} =~ $IMAGES || ${image,,} =~ $IMAGES ]] || continue
        if [[ $state == running ]]; then
            emit RUN 容器 "$user" "$name" "$image"
        else
            emit INST 容器 "$user" "$name" "$image（$state）"
        fi
    done <<< "$list"
}

scan_containers() {
    local sock dir user count
    local -A live=()
    if [[ -e $R/run/docker.sock ]]; then
        live[root]=1
        list_containers "$R/run/docker.sock" root
    fi
    for sock in "$R"/run/user/*/docker.sock; do
        [[ -e $sock ]] || continue
        user=$(owner "$sock")
        live[$user]=1
        list_containers "$sock" "$user"
    done
    for dir in "$R"/var/lib/docker "$R"/var/lib/rootless-docker/* "$R"/home/*/.local/share/docker; do
        [[ -d $dir/containers ]] || continue
        count=$(find "$dir/containers" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)
        (( count )) || continue
        case $dir in
            */var/lib/docker) user=root ;;
            */rootless-docker/*) user=$(getent passwd "${dir##*/}" | cut -d: -f1); user=${user:-${dir##*/}} ;;
            *) user=$(owner "$dir") ;;
        esac
        [[ ${live[$user]:-} ]] || gap 容器 "$user 的 Docker 沒在執行，$count 個容器沒檢查"
    done
    if command -v podman >/dev/null; then gap 容器 '有 podman，沒有檢查它的容器'; fi
    return 0
}

scan_files() {
    local target type line count rc errors out user path status
    local -a roots=()
    for path in home root opt srv usr/local var/tmp tmp; do
        [[ -d $R/$path ]] && roots+=("$R/$path")
    done
    if ! out=$(findmnt -rno TARGET,FSTYPE 2>/dev/null); then gap 檔名 '讀不到掛載清單'; fi
    while read -r target type; do
        case $type in
            ext[234]|xfs|btrfs|zfs|f2fs|ntfs*|exfat|fuseblk) ;;
            nfs*|cifs|fuse.sshfs)
                [[ $target == /home || $target == /home/* ]] && gap 檔名 "網路資料夾 $target 沒檢查"
                continue ;;
            *) continue ;;
        esac
        case $target in
            /|/boot|/boot/*|/snap/*|/run/*|/var/lib/docker*|/var/lib/containerd*|/var/lib/rootless*|/home) continue ;;
        esac
        printf -v target %b "$target"
        roots+=("$R$target")
    done <<< "$out"
    errors=$(mktemp -p .) || { gap 檔名 '無法建立暫存檔'; return; }
    for path in "${roots[@]}"; do
        rc=0
        out=$(timeout "${VPN_SCAN_TIMEOUT:-300}" find "$path" -xdev \
            \( -name .git -o -name node_modules -o -name .cache -o -path '*/.local/share/docker' -o -path '*/snapshots/*/fs' -o -name overlay2 \) -prune -o \
            -regextype posix-extended \( \
                \( \( -type f -perm /111 -o -type l \) -iregex ".*/($NAMES)(\.exe|\.AppImage)?" \) \
                -o -type f \( -iregex ".*/($NAMES)(@[^/]*)?\.service" -o -iregex ".*/($NAMES)[-_0-9][^/]*\.(deb|rpm|AppImage|exe|msi|tgz|tar\.gz|zip)" -o -iname '*.ovpn' -o -name 'wg[0-9]*.conf' \) \
                -o -type d -iregex '.*/(\.config|\.local/share)/(tailscale|cloudflared|ngrok|clash|mihomo|sing-box|v2ray|xray|netbird)' \
            \) -printf '%u\t%p\0' 2> "$errors" | tr '\n\0' ' \n') || rc=$?
        while IFS=$'\t' read -r user line; do
            [[ $line ]] && emit INST 檔名 "$user" "${line##*/}" "${line#"$R"}"
        done <<< "$out"
        if (( rc == 124 )); then
            gap 檔名 "${path#"$R"} 逾時，沒有找完"
            continue
        fi
        count=$(grep -cv 'No such file or directory' "$errors") || count=0
        if (( count )); then gap 檔名 "${path#"$R"} 有 $count 個位置讀不到"; fi
    done
    rm -f -- "$errors"
}

scan_network
scan_tun
scan_processes
scan_services
scan_packages
scan_configs
scan_containers
scan_files
emit END - - - -
