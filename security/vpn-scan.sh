#!/usr/bin/env bash
set -uo pipefail
export LC_ALL=C
R=${VPN_SCAN_ROOT:-}
[[ $R ]] || PATH=/usr/sbin:/usr/bin:/sbin:/bin
(( EUID == 0 )) || { echo '需要 root' >&2; exit 1; }
[[ ${VPN_SCAN_CHILD:-} ]] || VPN_SCAN_CHILD=1 exec timeout -k 10 "${VPN_SCAN_LIMIT:-900}" bash "$0"

NAMES='tailscaled?|derper|headscale|wg|wg-quick|wireguard(-go)?|boringtun(-cli)?|amneziawg(-go)?|openvpn3?|openvpn3-[^/]*|openvpn-(client|server)|zerotier(-one|-cli)?|cloudflared|warp-(svc|cli|taskbar)|frpc|frps|ngrok|nebula|netbird(-ui)?|netclient|twingated?|softether[^/]*|vpn(client|server|bridge|cmd|c|agentd?)|hamachid?|v2ray|v2raya|xray|sing-box|clash(-verge[^/]*|-meta[^/]*|-premium[^/]*|-linux[^/]*)?|mihomo|hysteria2?|tuic-(client|server)|trojan(-go)?|ss-(local|redir|server|tunnel)|ssserver|sslocal|shadowsocks[^/]*|chisel|rathole|tincd?|n2n|supernode|protonvpn[^/]*|nordvpnd?|mullvad[^/]*|expressvpnd?|surfshark[^/]*|windscribe[^/]*|openconnect|ocserv|gpclient|globalprotect[^/]*|pangp[^/]*|openfortivpn|forticlient[^/]*|charon(-nm|-systemd)?|strongswan[^/]*|swanctl|xl2tpd|pptpd?|pppd|sshuttle|tun2socks|iodined?|innernet|firezone[^/]*|easytier[^/]*|tor|autossh|bore|npc|gost|cpolar|natapp|localxpose|loclx|pinggy|playit[^/]*|zrok|ziti(-edge-tunnel|-router)?|inlets(-pro)?|tunnelto|pagekite|sshx|tmate|gs-netcat|code-tunnel|openp2p'
DESKTOPS='anydesk|rustdesk|teamviewer[^/]*|todesk[^/]*|sunlogin[^/]*|parsecd?|nxserver(\.bin)?|chrome-remote-desktop[^/]*|dwagent|dwagsvc|splashtop[^/]*'
PACKAGES='tailscale|wireguard(-tools|-go|-dkms)?|amneziawg.*|openvpn3?(-client)?|zerotier-one|strongswan(-starter|-swanctl)?|libreswan|xl2tpd|pptpd|cloudflared|cloudflare-warp|frp[cs]?|ngrok|nebula|netbird(-ui)?|twingate.*|softether.*|logmein-hamachi|v2raya?|xray|sing-box|clash.*|mihomo|hysteria|trojan(-go)?|shadowsocks.*|sshuttle|tinc|n2n|nordvpn.*|protonvpn.*|proton-vpn.*|mullvad.*|expressvpn|openconnect|ocserv|openfortivpn|forticlient|globalprotect.*|vpnc|iodine|chisel|tor|autossh|gost|cpolar|zrok|ziti.*|pagekite|tmate'
IMAGES='(^|[^a-z0-9])(tailscale|derper|headscale|wireguard|wg-easy|amneziawg|openvpn|zerotier|cloudflared|frpc|frps|ngrok|netbird|nebula|softether|strongswan|ipsec|gluetun|xray|v2ray|v2raya|sing-box|clash|mihomo|shadowsocks|hysteria|trojan|openconnect|ocserv|rathole|chisel|bore|gost|cpolar|localxpose|playit|zrok|ziti|inlets|pagekite|openp2p)([^a-z0-9]|$)'
KINDS='wireguard|amneziawg|ovpn|tun|ppp|ipip|gre|gretap|sit|vti|vti6|ip6tnl|xfrm|l2tp'
DEFAULTS='tunl0|gre0|gretap0|erspan0|sit0|ip6tnl0|ip_vti0|ip6_vti0|ip6gre0'
declare -A PORTS=()
while read -r proto port group _ || [[ $proto ]]; do
    [[ $group == vpn ]] && PORTS[$proto:$port]=1
done < "$(dirname -- "${BASH_SOURCE[0]}")/vpn-ports.conf"
(( ${#PORTS[@]} )) || { echo '讀不到 port 清單' >&2; exit 1; }

emit() {
    local field line=VPN
    for field; do field=${field//[[:cntrl:]]/}; line+=$'\t'${field:--}; done
    printf '%s\n' "$line"
}
gap() { emit GAP "$1" - - "$2"; }
brief() { timeout --foreground -k 5 30 "$@"; }
enter() {
    brief bash -c '
        exec 9< "$2" || exit 1
        [[ $(stat -Lfc %T /proc/self/fd/9) == nsfs && $(stat -Lc %i /proc/self/fd/9) == "$1" ]] || exit 1
        shift 2
        exec nsenter --net=/proc/self/fd/9 "$@"' _ "$@"
}
present() {
    local message
    message=$(brief stat -Lc . "$2" 2>&1 > /dev/null) && return 0
    [[ $message == *': No such file or directory' || $message == *': Not a directory' ]] || gap "$1" "${2#"$R"} 讀不到"
    return 1
}
on_network() {
    local mount
    [[ ! $mounts_read ]] && return 0
    for mount in "${network[@]}"; do [[ $1 == "$mount" || $1 == "$mount"/* ]] && return 0; done
    return 1
}
account() { local name; name=$(getent passwd "$1" | cut -d: -f1); echo "${name:-$1}"; }
owner() { account "$(stat -c %u "$1" 2>/dev/null || echo '?')"; }
field() { sed -n "s/^$2:[[:space:]]*\([^[:space:]]*\).*/\1/p" "$1/status" 2>/dev/null; }
runner() { account "$(field "$1" Uid)"; }
arguments() { tr '\n\0' ' \n' < "$1/cmdline"; }

ended() {
    local threads
    [[ $(field "$1" State) == [ZX] ]] || return 1
    threads=$(field "$1" Threads)
    [[ ${threads:-1} == [01] ]]
}

grab() {
    local label=$1 path=$2
    shift 2
    REPLY=$("$@" 2>/dev/null) && return 0
    ended "${path%%/fd/*}" && return 1
    sleep 0.1
    REPLY=$("$@" 2>/dev/null) && return 0
    [[ -e $path || -L $path ]] && ! ended "${path%%/fd/*}" && lost[$label]=$(( ${lost[$label]:-0} + 1 ))
    return 1
}

report_lost() {
    local label
    for label in "${!lost[@]}"; do gap "$1" "${lost[$label]} 個程序的${label}讀不到"; done
    lost=()
}

judge() {
    local kind=$1 what=$2 rc=$3 partial=$4 count
    (( rc )) || return 0
    if (( rc == 124 || rc == 137 )); then gap "$kind" "$what 沒有找完，逾時或被中斷"; return; fi
    if (( rc != partial )) || [[ ! -s $errors ]]; then gap "$kind" "$what 沒有找完，結束碼 $rc"; return; fi
    count=$(grep -cvE ': (No such file or directory|No such process)$' "$errors")
    if (( $? > 1 )); then gap "$kind" "$what 的錯誤訊息讀不到"; return; fi
    (( count == 0 )) || gap "$kind" "$what 有 $count 個位置讀不到"
}

all_trusted() {
    local rest=$1 found=
    while [[ $rest =~ pid=([0-9]+) ]]; do
        found=${BASH_REMATCH[1]} rest=${rest#*"${BASH_REMATCH[0]}"}
        trusted "$R/proc/$found" || return 1
    done
    [[ $found ]]
}

trusted() {
    local exe
    exe=$(readlink "$1/exe" 2>/dev/null)
    [[ $exe =~ ^/usr/bin/(slirp4netns|qemu-system-[a-z0-9_]+)$ && $1/exe -ef $R$exe ]]
}

declare -A handles=() devices=() normal=() other=() lost=()

collect_namespaces() {
    local p pid link root mnt rest path
    local -A seen=()
    handles=() lost=()
    for p in "$R"/proc/[0-9]*; do
        pid=${p##*/}
        grab 網路命名空間 "$p" readlink "$p/ns/net" || continue
        link=$REPLY
        handles[$link]+="$p/ns/net "
        grab 掛載命名空間 "$p" readlink "$p/ns/mnt" || continue
        mnt=$REPLY
        [[ ${seen[$mnt]+x} ]] && continue
        grab 掛載清單 "$p" cat "$p/mountinfo" || continue
        seen[$mnt]=1
        while read -r _ _ _ root path rest; do
            [[ $rest == *' - nsfs '* && $root == net:* ]] || continue
            handles[$root]+="$R/proc/$pid/root$path "
        done <<< "$REPLY"
    done
}

read_namespace() {
    local handle links ports count inode=${1//[^0-9]/}
    for handle in $2; do
        [[ $(brief stat -Lfc %T "$handle" 2>/dev/null) == nsfs && $(brief stat -Lc %i "$handle" 2>/dev/null) == "$inode" ]] || continue
        links=$(enter "$inode" "$handle" ip -d -o link 2>/dev/null) && [[ $links ]] || continue
        ports=$(enter "$inode" "$handle" ss -Hlntup 2>/dev/null) || continue
        count=$(enter "$inode" "$handle" ip xfrm state count 2>&1) || count+=' failed'
        if [[ $count == *failed ]]; then
            [[ $count == *'Protocol not supported'* ]] || continue
            count='count 0'
        fi
        [[ $count =~ count\ ([0-9]+) ]] || continue
        count=${BASH_REMATCH[1]}
        scan_links "$links"
        scan_ports "$ports"
        (( count == 0 )) || emit RUN IPsec - xfrm "$count 條連線"
        return 0
    done
    return 1
}

scan_links() {
    local line name kind
    while IFS= read -r line; do
        name=${line#*: }; name=${name%%: *}
        [[ $line =~ \\\ +($KINDS)(\ |$) ]] || continue
        kind=${BASH_REMATCH[1]}
        [[ ! $kind =~ ^(wireguard|amneziawg|ovpn|tun|ppp)$ && ${name%%@*} =~ ^($DEFAULTS)$ ]] && continue
        if [[ $kind == tun ]]; then
            devices[x$name]=$(( ${devices[x$name]:-0} + 1 ))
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
        [[ $port =~ ^[0-9]+$ && ${PORTS[$proto:$port]:-} ]] || continue
        [[ $address == 127.* || $address == '[::1]'* ]] && continue
        all_trusted "$who" && continue
        [[ ${seen[$proto$port]+x} ]] && continue
        seen[$proto$port]=1
        who=${who#*\"} who=${who%%\"*}
        emit RUN port - "$port/$proto" "VPN 預設 port，程序 ${who:-核心}"
    done <<< "$1"
}

scan_network() {
    local ns
    local -a left=()
    local -A finished=()
    for _ in 1 2 3; do
        collect_namespaces
        (( ${#handles[@]} )) || { gap 網路 '讀不到任何網路命名空間'; return; }
        left=()
        for ns in "${!handles[@]}"; do
            [[ ${finished[$ns]:-} ]] && continue
            if read_namespace "$ns" "${handles[$ns]}"; then finished[$ns]=1; else left+=("$ns"); fi
        done
        (( ${#left[@]} || ${#lost[@]} )) || break
    done
    (( ${#left[@]} == 0 )) || collect_namespaces
    for ns in "${left[@]}"; do [[ ${handles[$ns]:-} ]] && gap 網路 "$ns 讀不到"; done
    report_lost 網路
}

scan_tun() {
    local fd fds p comm exe name key value rc=0 have known unknown
    local -A counted=()
    fds=$(find "$R"/proc/[0-9]*/fd -maxdepth 1 -lname /dev/net/tun 2> "$errors") || rc=$?
    judge 網路 '虛擬網卡的使用者' "$rc" 1
    while IFS= read -r fd; do
        [[ $fd ]] || continue
        p=${fd%/fd/*}
        grab 虛擬網卡 "$fd" cat "$p/fdinfo/${fd##*/}" || continue
        name=
        while read -r key value; do
            [[ $key == iff: ]] && name=$value
        done <<< "$REPLY"
        [[ ${counted[$p $name]:-} ]] && continue
        counted[$p $name]=1
        if trusted "$p"; then
            [[ $name ]] && normal[x$name]=$(( ${normal[x$name]:-0} + 1 ))
        else
            [[ $name ]] && other[x$name]=$(( ${other[x$name]:-0} + 1 ))
            comm=$(cat "$p/comm" 2>/dev/null)
            exe=$(readlink "$p/exe" 2>/dev/null)
            emit RUN 虛擬網卡 "$(runner "$p")" "$comm" "使用 ${name:-/dev/net/tun}，程式 $exe"
        fi
    done <<< "$fds"
    for name in "${!devices[@]}"; do
        have=${devices[$name]} known=${normal[$name]:-0} unknown=${other[$name]:-0}
        if (( have > known + unknown )); then emit RUN 虛擬網卡 - "${name#x}" '找不到使用它的程序'; fi
    done
    for name in "${!normal[@]}"; do
        known=${normal[$name]} have=${devices[$name]:-0}
        if (( known > have )); then gap 網路 "虛擬網卡 ${name#x} 所在的容器網路沒讀到"; fi
    done
    report_lost 網路
}

reverse_ssh() {
    local arg flag flags value host='' reverse='' tunnel='' cleared='' stdio=''
    shift
    while (( $# )); do
        arg=$1
        shift
        [[ $arg == -- ]] && break
        if [[ $arg != -?* ]]; then
            [[ $host ]] && break
            host=1
            continue
        fi
        (( ${#arg} > 4096 )) && return 2
        flags=${arg#-}
        while [[ $flags ]]; do
            flag=${flags:0:1} flags=${flags:1}
            case $flag in
                [BbcDEeFIiJLlmOopPQRSWw])
                    value=$flags flags=
                    if [[ ! $value ]]; then value=${1:-}; shift; fi
                    value=${value,,} value=${value//\"/}
                    case $flag in
                        R) reverse=1 ;;
                        w) tunnel=${tunnel:-yes} ;;
                        W) stdio=yes ;;
                        o)
                            [[ $value =~ ^[[:space:]]*remoteforward ]] && reverse=1
                            [[ $value =~ ^[[:space:]]*tunnel[[:space:]=]+([a-z]+) ]] && tunnel=${tunnel:-${BASH_REMATCH[1]}}
                            [[ $value =~ ^[[:space:]]*clearallforwardings[[:space:]=]+([a-z]+) ]] && cleared=${cleared:-${BASH_REMATCH[1]}} ;;
                    esac ;;
            esac
        done
    done
    cleared=${cleared:-$stdio}
    [[ ${cleared:-no} == @(no|false) && ( $reverse || ${tunnel:-no} != @(no|false) ) ]]
}

scan_processes() {
    local p comm exe base line word hit desktop rc found=0
    local -a argv
    for p in "$R"/proc/[0-9]*; do
        grab 名稱 "$p" cat "$p/comm" || continue
        comm=$REPLY
        found=1
        grab 指令 "$p" arguments "$p" || continue
        argv=()
        mapfile -t argv <<< "$REPLY"
        exe=$(readlink "$p/exe" 2>/dev/null)
        if [[ ! $exe && $REPLY ]]; then grab 程式位置 "$p" readlink "$p/exe" && exe=$REPLY; fi
        base=${exe% (deleted)}
        line=${argv[0]:-}
        set -- "$comm" "${base##*/}" "${line##*/}"
        [[ ${line##*/} =~ ^(ba|da|z)?sh$|^(python|node|perl)[0-9.]*$ && ${argv[1]:-} && ${argv[1]} != -* ]] && set -- "$@" "${argv[1]##*/}"
        hit='' desktop=''
        for word; do
            [[ ${word,,} =~ ^($NAMES)(\.exe|\.py|\.appimage)?$ ]] && hit=$word
            [[ ${word,,} =~ ^($DESKTOPS)(\.exe|\.appimage)?$ ]] && desktop=$word
        done
        [[ $hit ]] && emit RUN 程序 "$(runner "$p")" "$hit" "程式 $exe"
        [[ $desktop ]] && emit DESK 程序 "$(runner "$p")" "$desktop" 執行中
        [[ ${base##*/} == ssh ]] || continue
        if [[ $line == 'ssh: '* ]]; then
            emit GAP '反向 SSH' "$(runner "$p")" ssh '背景共用連線，看不出有沒有反向轉送'
            continue
        fi
        rc=0
        reverse_ssh "${argv[@]}" || rc=$?
        case $rc in
            0) emit RUN '反向 SSH' "$(runner "$p")" ssh '反向轉送或 SSH 通道' ;;
            2) emit GAP '反向 SSH' "$(runner "$p")" ssh '參數太長，沒有解析' ;;
        esac
    done
    (( found )) || gap 程序 '讀不到任何程序'
    report_lost 程序
}

scan_services() {
    local units unit sub state
    if ! units=$(brief systemctl list-units --all --type=service --plain --no-legend 2>/dev/null); then
        gap 服務 'systemctl 沒有回應'
        return
    fi
    while read -r unit _ _ sub _; do
        [[ $unit =~ ^($NAMES)(@.*)?\.service$ && $sub == running ]] && emit RUN 服務 root "${unit/#autossh@*/autossh@.service}" 執行中
    done <<< "$units"
    units=$(brief systemctl list-unit-files --type=service --no-legend 2>/dev/null) || { gap 服務 '讀不到服務清單'; return; }
    while read -r unit state _; do
        [[ $unit == openvpn.service ]] && continue
        [[ $unit =~ ^($NAMES)(@.*)?\.service$ && $state == enabled* ]] && emit INST 服務 root "${unit/#autossh@*/autossh@.service}" 開機會啟動
    done <<< "$units"
}

scan_packages() {
    local list status name
    if ! list=$(dpkg-query -W -f='${db:Status-Status} ${Package}\n' 2>/dev/null); then
        gap 套件 '讀不到套件清單'
    fi
    while read -r status name; do
        [[ $status == installed && $name =~ ^($PACKAGES)$ ]] && emit INST 套件 root "$name" -
        [[ $status == installed && $name =~ ^($DESKTOPS)$ ]] && emit DESK 套件 root "$name" -
    done <<< "$list"
    if command -v snap >/dev/null; then
        list=$(brief snap list 2>/dev/null) || gap 套件 'snap 沒有回應'
        while read -r name _; do
            [[ $name =~ ^($PACKAGES)$ ]] && emit INST snap root "$name" -
        done <<< "$list"
    fi
    return 0
}

search() {
    local what=$1 pattern=$2 file out rc=0
    local -a paths=()
    shift 2
    for file; do present 設定檔 "$file" && paths+=("$file"); done
    (( ${#paths[@]} )) || return 0
    out=$(grep -rlwE "$pattern" "${paths[@]}" 2> "$errors") || rc=$?
    (( rc == 1 )) || judge 設定檔 "$what" "$rc" 2
    while IFS= read -r file; do
        [[ $file ]] && emit INST 連線設定 root "${file#"$R"}" -
    done <<< "$out"
}

scan_configs() {
    local file dir out rc
    for dir in wireguard amnezia openvpn cloudflared sing-box xray v2ray frp nebula netbird ipsec.d/private swanctl/conf.d; do
        present 設定檔 "$R/etc/$dir" || continue
        rc=0
        out=$(find "$R/etc/$dir" -maxdepth 2 \( -type f -o -type l \) ! -name update-resolv-conf ! -iname 'readme*' 2> "$errors") || rc=$?
        judge 設定檔 "/etc/$dir" "$rc" 1
        while IFS= read -r file; do
            [[ $file ]] && emit INST 設定檔 root "${file#"$R"}" -
        done <<< "$out"
    done
    for file in "$R"/var/lib/tailscale/tailscaled.state "$R"/var/lib/zerotier-one/identity.public; do
        present 設定檔 "$file" && emit INST 設定檔 root "${file#"$R"}" -
    done
    search 網路連線設定 '^type=(vpn|wireguard)$' "$R"/{etc,run}/NetworkManager/system-connections
    search 網路介面設定 '^[[:space:]]*Kind=(wireguard|tun|tap)' "$R"/{etc,run}/systemd/network
    search netplan 'mode:[[:space:]]*wireguard' "$R"/etc/netplan
    search 排程 'tailscaled?|openvpn|wg-quick|zerotier-one|cloudflared|frpc|ngrok|sing-box|xray' "$R"/etc/crontab "$R"/etc/cron.* "$R"/var/spool/cron
}

list_containers() {
    local sock=$1 user=$2 uid=$3 list state name image count=0
    if ! list=$(brief setpriv --reuid="$uid" --regid="$uid" --clear-groups env HOME=/ docker -H "unix://$sock" ps -a --no-trunc --format '{{.State}}	{{.Names}}	{{.Image}}' 2>/dev/null | head -c 1000001); then
        gap 容器 "$user 的 Docker 沒有回應"
        return
    fi
    if (( ${#list} >= 1000000 )); then gap 容器 "$user 的 Docker 清單太長，沒有讀完"; return; fi
    while IFS=$'\t' read -r state name image; do
        [[ $state ]] || continue
        count=$((count+1))
        [[ ${name,,} =~ $IMAGES || ${image,,} =~ $IMAGES ]] || continue
        if [[ $state == running ]]; then
            emit RUN 容器 "$user" "$name" "$image"
        else
            emit INST 容器 "$user" "$name" "$image（$state）"
        fi
    done <<< "$list"
    live[$user]=$count
}

scan_containers() {
    local sock dir user uid count out rc home
    local -a stores=("$R"/var/lib/docker "$R"/var/lib/rootless-docker/*)
    local -A live=()
    if [[ -e $R/run/docker.sock ]]; then
        if [[ $(brief systemctl is-active docker.service 2>/dev/null) == active || $(brief systemctl is-active docker.socket 2>/dev/null) =~ ^(inactive|failed|unknown)$ ]]; then
            list_containers "$R/run/docker.sock" root 0
        else
            gap 容器 'root 的 Docker 已停止，沒有啟動它來檢查'
        fi
    fi
    for sock in "$R"/run/user/*/docker.sock; do
        [[ -e $sock || -L $sock ]] || continue
        uid=${sock%/docker.sock} uid=${uid##*/}
        user=$(account "$uid")
        if [[ -L $sock || ! -S $sock || $(stat -c %u "$sock" 2>/dev/null) != "$uid" ]]; then
            gap 容器 "$user 的 Docker 連線檔類型或擁有者不符"
            continue
        fi
        list_containers "$sock" "$user" "$uid"
    done
    if ! on_network /home; then
        for home in "$R"/home/*; do
            on_network "${home#"$R"}" || stores+=("$home/.local/share/docker")
        done
    fi
    for dir in "${stores[@]}"; do
        present 容器 "$dir/containers" || continue
        if [[ $(brief realpath "$dir/containers") != "$dir/containers" ]]; then
            gap 容器 "${dir#"$R"} 是連結，沒檢查"
            continue
        fi
        case $dir in
            */var/lib/docker) user=root ;;
            */rootless-docker/*) user=$(account "${dir##*/}") ;;
            *) user=$(owner "$dir") ;;
        esac
        rc=0
        out=$(find "$dir/containers" -mindepth 1 -maxdepth 1 -xdev -type d -printf x 2> "$errors") || rc=$?
        judge 容器 "$user 的 Docker 資料" "$rc" 1
        count=${#out}
        (( count )) || continue
        if [[ ! ${live[$user]:-} ]]; then
            gap 容器 "$user 的 Docker 沒在執行，$count 個容器沒檢查"
        elif [[ $count -gt ${live[$user]} ]]; then
            gap 容器 "$user 的 Docker 有 $count 個容器，只讀到 ${live[$user]} 個"
        fi
    done
    if command -v podman >/dev/null; then gap 容器 '有 podman，沒有檢查它的容器'; fi
    return 0
}

scan_mounts() {
    local target type out
    if ! out=$(brief findmnt -rno TARGET,FSTYPE 2>/dev/null) || [[ ! $out ]]; then
        gap 檔名 '讀不到掛載清單，檔名與個人 Docker 資料沒檢查'
        return
    fi
    mounts_read=1
    while read -r target type; do
        printf -v target %b "$target"
        case $type in
            ext[234]|xfs|btrfs|zfs|f2fs|ntfs*|exfat|fuseblk)
                case $target in
                    /|/boot|/boot/*|/snap/*|/run/*|/var/lib/docker*|/var/lib/containerd*|/var/lib/rootless*|/home|/root|/opt|/srv|/usr/local|/var/tmp|/tmp) ;;
                    *) roots+=("$R$target") ;;
                esac ;;
            nfs*|cifs|fuse.sshfs)
                network+=("$target")
                case $target in /home|/home/*|/root|/opt|/srv|/usr/local) gap 檔名 "網路資料夾 $target 沒檢查" ;; esac ;;
            fuse.portal|fuse.gvfsd-fuse) ;;
            *) [[ $target == /home || $target == /home/* ]] && gap 檔名 "$target 是 $type，沒檢查" ;;
        esac
    done <<< "$out"
}

scan_files() {
    local line rc out user path file kind
    for path in home root opt srv usr/local var/tmp tmp; do
        on_network "/$path" || roots+=("$R/$path")
    done
    for path in "${roots[@]}"; do
        present 檔名 "$path" || continue
        rc=0
        out=$(timeout --foreground -k 5 "${VPN_SCAN_TIMEOUT:-300}" find "$path" -xdev \
            \( -name .git -o -name node_modules -o -name .cache -o -path '*/.local/share/docker' -o -path '*/snapshots/*/fs' -o -name overlay2 \) -prune -o \
            -regextype posix-extended \( \
                \( \( -type f -perm /111 -o -type l \) -iregex ".*/($NAMES|$DESKTOPS)(\.exe|\.AppImage)?" \) \
                -o -type f \( -iregex ".*/($NAMES)(@[^/]*)?\.service" -o -iregex ".*/($NAMES)[-_0-9][^/]*\.(deb|rpm|AppImage|exe|msi|tgz|tar\.gz|zip)" -o -iname '*.ovpn' -o -name 'wg[0-9]*.conf' \) \
                -o -type d -iregex '.*/(\.config|\.local/share)/(tailscale|cloudflared|ngrok|clash|mihomo|sing-box|v2ray|xray|netbird)' \
            \) -printf '%u\t%p\0' 2> "$errors" | tr '\n\0' ' \n') || rc=$?
        while IFS=$'\t' read -r user line; do
            [[ $line ]] || continue
            file=${line##*/} kind=INST
            [[ ${file,,} =~ ^($DESKTOPS)(\.exe|\.appimage)?$ ]] && kind=DESK
            [[ ${file,,} == autossh@*.service ]] && line=${line%/*}/autossh@.service file=autossh@.service
            emit "$kind" 檔名 "$user" "$file" "${line#"$R"}"
        done <<< "$out"
        judge 檔名 "${path#"$R"}" "$rc" 1
        [[ -e $path ]] || gap 檔名 "${path#"$R"} 檢查途中消失"
    done
}

errors=$(mktemp -p .) || { echo '無法建立暫存檔' >&2; exit 1; }
trap 'rm -f -- "$errors"' EXIT
declare -a network=() roots=()
mounts_read=
scan_mounts
scan_network
scan_tun
scan_processes
scan_services
scan_packages
scan_configs
scan_containers
scan_files
emit END - - - -
