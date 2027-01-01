#!/usr/bin/env bash
set +ax
set -euo pipefail
umask 077
export LC_ALL=C

invalid() { echo "設定錯誤，$*" >&2; exit 2; }
fail() { echo "NG $*" >&2; exit 1; }

mode=${1:-}
started=$SECONDS
case "$mode" in
    plan|here|check|remove) shift ;;
    *) invalid "用法 bash dhcp/deploy.sh plan|here|check|remove --conf 檔案 [--nas SSH] [--user 帳號] [--password-file 檔案] [--replace] [--strict] [-y]" ;;
esac
nas="" conf="" account="" pwfile="" replace=no yes=no strict=no
while [ "$#" -gt 0 ]; do
    case "$1" in
        --strict) [ "$mode" = plan ] || invalid "--strict 只適用於 plan"; strict=yes ;;
        --replace) replace=yes ;;
        -y) yes=yes ;;
        --nas|--conf|--user|--password-file)
            [ -n "${2:-}" ] || invalid "$1 缺少值"
            case "$1" in
                --nas) nas=$2 ;;
                --conf) conf=$2 ;;
                --user) account=$2 ;;
                --password-file) pwfile=$2 ;;
            esac
            shift ;;
        *) invalid "不認得的參數 ${1:0:80}" ;;
    esac
    shift
done
[[ -z "$nas" || "$nas" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.@-]*$ ]] || invalid "--nas"
[ -f "$conf" ] && [ -r "$conf" ] || invalid "需要可讀的 --conf 檔案"
required="DHCP_IF RANGE_START RANGE_END MASK GATEWAY DNS1 DOMAIN LEASE_SEC RESERVED_FILE"
for key in $required DNS2 ALLOW_OTHER_DHCP; do printf -v "$key" %s ""; done
seen=" "
while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$line" in
        ""|\#*) continue ;;
        *=*) key=${line%%=*}; value=${line#*=} ;;
        *) invalid "設定要用 KEY=VALUE" ;;
    esac
    [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ && " $required DNS2 ALLOW_OTHER_DHCP " == *" $key "* ]] || invalid "未知鍵 ${key:0:80}"
    [[ "$seen" != *" $key "* ]] || invalid "$key 重複"
    seen="$seen$key "
    printf -v "$key" %s "$value"
done < "$conf"
missing=""
for key in $required; do
    if [ -z "${!key}" ] && [ -t 0 ]; then
        IFS= read -r -p "請輸入 $key > " value || true
        printf -v "$key" %s "$value"
    fi
    [ -n "${!key}" ] || missing="$missing $key"
done
if [[ "$mode" = here || "$mode" = remove ]]; then
    if [ -z "$account" ] && [ -t 0 ]; then read -r -p "NAS 管理員帳號 > " account || true; fi
    [ -n "$account" ] || missing="$missing --user"
    [ -n "$pwfile" ] || [ -t 0 ] || missing="$missing --password-file"
fi
[ -z "$missing" ] || invalid "缺少$missing"
[[ -z "$account" || "$account" =~ ^[A-Za-z0-9_.-]+$ ]] || invalid "--user"
[[ "$DHCP_IF" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,14}$ ]] || invalid "DHCP_IF"
[[ "$RESERVED_FILE" =~ ^[A-Za-z0-9_./-]+$ ]] || invalid "RESERVED_FILE"
case "$RESERVED_FILE" in
    /*) ;;
    *) case "$conf" in */*) RESERVED_FILE=${conf%/*}/$RESERVED_FILE ;; esac ;;
esac
[ -f "$RESERVED_FILE" ] && [ -r "$RESERVED_FILE" ] || invalid "讀不到 RESERVED_FILE"
case "${ALLOW_OTHER_DHCP:=no}" in yes|no) ;; *) invalid "ALLOW_OTHER_DHCP 要填 yes 或 no" ;; esac

validate() {
    awk -v start="$RANGE_START" -v end="$RANGE_END" -v mask="$MASK" -v gw="$GATEWAY" \
        -v dns="$DNS1" -v dns2="$DNS2" -v domain="$DOMAIN" -v lease="$LEASE_SEC" -v card="$1" '
    function bad(k) { print k " 不正確或衝突" > "/dev/stderr"; exit 1 }
    function ip(s,   a,i,x) {
        if (split(s,a,".")!=4) bad("IPv4")
        for(i=1;i<=4;i++) {
            if(a[i] !~ /^(0|[1-9][0-9]*)$/ || a[i]>255) bad("IPv4")
            x=x*256+a[i]
        }
        return x
    }
    function usable(x) { return x>net && x<net+size-1 }
    function pool(x) { return x>=lo && x<=hi }
    BEGIN {
        size=4294967296-ip(mask)
        for(b=4;b<size;b*=2) {}
        if(b!=size || size==4294967296) bad("MASK")
        lo=ip(start); hi=ip(end); net=int(lo/size)*size
        if(!usable(lo) || !usable(hi) || hi<lo) bad("動態範圍")
        if(!usable(ip(gw)) || pool(ip(gw))) bad("GATEWAY")
        if(card!="" && (!usable(ip(card)) || pool(ip(card)))) bad("NAS 位址")
        ip(dns); if(dns2!="") ip(dns2)
        n=split(domain,d,".")
        if(length(domain)>253) bad("DOMAIN")
        for(i=1;i<=n;i++) if(length(d[i])>63 || d[i]!~/^[A-Za-z0-9-]+$/ || d[i]~/^-|-$/) bad("DOMAIN")
        if(lease!~/^[1-9][0-9]*$/ || lease+0>2147483647) bad("LEASE_SEC")
    }
    { sub(/\r$/,"") }
    !NF || /^ *#/ { next }
    {
        m=tolower($2)
        if(NF!=3 || $1!~/^[a-zA-Z0-9_.-]+$/ || length($1)>253 || split(m,a,":")!=6) bad("保留清單第 " NR " 行")
        for(i=1;i<=6;i++) if(a[i]!~/^[a-f0-9][a-f0-9]$/) bad("MAC")
        x=ip($3)
        if(!usable(x) || pool(x) || $3==gw || $3==card) bad("保留 IP")
        if(names[tolower($1)]++ || macs[m]++ || ips[$3]++) bad("重複的名稱、MAC 或 IP")
        print "host=" $1 " " m " " $3
    }'
}
for key in RANGE_START RANGE_END MASK GATEWAY DNS1 DNS2 DOMAIN LEASE_SEC; do
    [[ "${!key}" =~ ^[A-Za-z0-9.-]*$ ]] || invalid "$key"
done
hosts=$(validate "" < "$RESERVED_FILE") || invalid "請檢查網段與保留清單"
unset secret
if [[ "$mode" = here || "$mode" = remove ]]; then
    if [ -n "$pwfile" ]; then
        [[ -f "$pwfile" && ! -L "$pwfile" && $(stat -c %a -- "$pwfile") = 600 ]] || invalid "密碼檔須為權限 600 的一般檔案"
        secret=$(<"$pwfile")
        secret=${secret%$'\r'}
    else
        IFS= read -rs -p "NAS 管理員密碼 > " secret || invalid "缺少密碼"
        echo
    fi
    [[ -n "$secret" && "$secret" != *$'\n'* ]] || invalid "密碼須為非空單行"
fi

remote() {
    if [ -n "$nas" ]; then
        ssh -T -o BatchMode=yes "$nas" "$1"
    else
        sh -c "$1"
    fi
}

section() {
    awk -v iface="$DHCP_IF" '
    function flush() {
        if(active && fields["ifname"]==iface) {
            if(found++ || duplicate) exit 1
            for(k in fields) print k "=" fields[k]
        }
        split("",fields); duplicate=0
    }
    { sub(/^[ \t]+/,""); sub(/[ \t\r]+$/,"") }
    /^\[/ { flush(); active=($0~/^\[interface[0-9]+\]$/); next }
    active && /=/ {
        k=$0; sub(/[ \t]*=.*/,"",k); sub(/^[^=]*=[ \t]*/,"")
        if(k in fields) duplicate=1
        fields[k]=$0
    }
    END { flush() }'
}

field() {
    awk -v key="$1" 'index($0,key "=")==1 { print substr($0,length(key)+2) }' <<< "$2"
}

probe_dhcp() {
    local dir image
    dir=$(dirname "$0")
    image=$(awk '$1 ~ /^python:/ {print $1; exit}' "$dir/../monitor/zabbix/images.lock") || return 1
    [[ "$image" =~ ^python:[A-Za-z0-9_.-]+$ ]] || return 1
    remote "
        path=\$(getcfg container-station Install_Path -f /etc/config/qpkg.conf) || exit 1
        [ -n \"\$path\" ] || exit 1
        docker=\$path/bin/docker
        \"\$docker\" image inspect '$image' >/dev/null </dev/null || exit 1
        exec \"\$docker\" run --rm -i --pull never --network host --cap-drop ALL --cap-add NET_RAW --security-opt no-new-privileges --memory 64m --cpus 0.5 --read-only '$image' python - '$DHCP_IF'
    " < "$dir/probe.py"
}

preflight() {
    local card addr
    card=$(remote 'cat /etc/config/nm.conf' | section) || return 1
    addr=$(field ip "$card")
    [[ -n "$addr" && $(field ip4_type "$card") = STATIC && $(field subnet_mask "$card") = "$MASK" ]] || return 1
    printf '%s\n' "$hosts" | awk '/^host=/{print substr($0,6)}' | validate "$addr" >/dev/null || return 1
    remote "ip -4 addr show dev $DHCP_IF" | awk -v addr="$addr" -v mask="$MASK" '
        BEGIN {
            split(mask,m,".")
            for(i=1;i<=4;i++) for(x=m[i];x>0;x=int(x/2)) bits+=x%2
        }
        $1=="inet" && $2==addr "/" bits { ok=1 }
        END { exit !ok }' || return 1
    echo "ok $DHCP_IF 固定 IP $addr 與動態範圍同網段"
    local probe servers
    other=unknown
    if probe=$(probe_dhcp 2>/dev/null); then
        servers=$(printf '%s\n' "$probe" | awk -v addr="$addr" 'NF && $0!=addr {print substr($0,1,64)}') || return 1
        if [ -n "$servers" ]; then
            other=found
            echo "需要確認其他 DHCP 伺服器的回應"
            printf '%s\n' "$servers"
        elif [ "$probe" = "$addr" ]; then
            echo "ok 探測只收到本機 DHCP 回應"
            other=none
        elif [[ -z "$probe" && "$status" != enable ]]; then
            echo "ok 探測沒有收到任何 DHCP 回應"
            other=none
        else
            echo "未收到可辨識的 DHCP 回應，需要人工確認"
        fi
    else
        echo "無法探測其他 DHCP 伺服器，需要人工確認"
    fi
    [[ "$other" != found || "$ALLOW_OTHER_DHCP" = yes || "$mode" = plan ]]
}

normalize() {
    awk -v iface="$DHCP_IF" '
    function reservations(s,   n,i,j,rows,pairs,k,v,h) {
        if(s=="") return
        if(s!~/^\[.*\]$/) exit 1
        sub(/^\[[ \t]*/,"",s); sub(/[ \t]*\]$/,"",s)
        if(s=="") return
        if(s!~/^\{.*\}$/) exit 1
        sub(/^\{/,"",s); sub(/\}$/,"",s)
        n=split(s,rows,/\}[ \t]*,[ \t]*\{/)
        for(i=1;i<=n;i++) {
            split("",h)
            count=split(rows[i],pairs,/,/)
            for(j=1;j<=count;j++) {
                if(pairs[j]!~/^[ \t]*"[A-Za-z0-9_]+"[ \t]*:[ \t]*"[a-zA-Z0-9_.:-]*"[ \t]*$/) exit 1
                split(pairs[j],part,"\""); k=part[2]; v=part[4]
                if(k in h) exit 1
                h[k]=v
            }
            if(("ifname" in h) && h["ifname"]!=iface) exit 1
            if(h["Device_name"]!~/^[a-zA-Z0-9_.-]+$/ || h["MAC_address"]!~/^[a-fA-F0-9:]+$/ || h["IP_address"]!~/^[0-9.]+$/) exit 1
            print "host=" h["Device_name"] " " tolower(h["MAC_address"]) " " h["IP_address"]
        }
    }
    {
        k=$0; sub(/=.*/,"",k); sub(/^[^=]*=/,""); a[k]=$0
    }
    END {
        if(!NR) exit 0
        if(a["dhcp_status"]!~/^(enable|disable)$/ || a["max_lease_time"]!~/^[1-9][0-9]*$/) exit 1
        print "dhcp_status=" a["dhcp_status"]
        n=split("dhcp_ip_range_s dhcp_ip_range_e dhcp_mask option_routers DNS_primary DNS_secondary domain_name max_lease_time netbios_name_servers next_server file_name",keys," ")
        for(i=1;i<=n;i++) {
            k=keys[i]
            if(a[k]!~/^[a-zA-Z0-9_.:\/,-]*$/ || (i<=5 && a[k]=="")) exit 1
            print k "=" a[k]
        }
        reservations(a["reserved_ip"])
    }'
}

desired() {
    printf '%s\n' "dhcp_status=enable" "dhcp_ip_range_s=$RANGE_START" "dhcp_ip_range_e=$RANGE_END" \
        "dhcp_mask=$MASK" "option_routers=$GATEWAY" "DNS_primary=$DNS1" "DNS_secondary=$DNS2" \
        "domain_name=$DOMAIN" "max_lease_time=$LEASE_SEC"
    local k
    for k in netbios_name_servers next_server file_name; do
        printf '%s=%s\n' "$k" "$(field "$k" "$old")"
    done
    printf '%s\n' "$hosts"
}

differences() {
    printf '%s\n---\n%s\n' "$1" "$2" | awk -F= '
    /^---$/ {new=1; next}
    /^host=/ {delta[$2]+=new?1:-1; next}
    !NF || $1=="dhcp_status" {next}
    !new {old[$1]=$2; next}
    old[$1]!=$2 {print $1,substr(old[$1],1,300),"→",substr($2,1,300)}
    END {for(h in delta) if(delta[h]) print (delta[h]>0?"新增保留":"移除保留"),substr(h,1,300)}'
}

runtime() {
    { printf '%s\n---\n' "$1"; remote "cat /etc/dhcp/dhcpd_$DHCP_IF.conf"; } | awk '
    /^---$/ {reading=1; next}
    !reading {
        if($1~/^host=/) hosts[substr($1,6) " " $2 " " $3]++
        else {split($0,p,"="); want[p[1]]=p[2]}
        next
    }
    function put(k,v) {if(k in got) bad=1; got[k]=v}
    /^[ \t]*host[ \t]+[^ \t]+[ \t]*\{/ {if(inside) bad=1; inside=1; name=mac=ip=""; next}
    inside && $1=="#dev_name" {name=$2; gsub(/[";]/,"",name); next}
    {
        sub(/#.*/,""); sub(/[ \t]+$/,"")
        sub(/;$/,"")
    }
    inside {
        if($1=="hardware" && $2=="ethernet") mac=tolower($3)
        if($1=="fixed-address") ip=$2
        if($1=="}") {hosts[name " " mac " " ip]--; inside=0}
        next
    }
    $1=="subnet" && $3=="netmask" {sub(/\{.*/,"",$4); put("dhcp_mask",$4); put("net",$2)}
    $1=="range" {put("dhcp_ip_range_s",$2); put("dhcp_ip_range_e",$3)}
    $1=="option" && $2=="routers" {put("option_routers",$3)}
    $1=="option" && $2=="domain-name-servers" {sub(/^.*servers[ \t]+/,""); gsub(/[ \t]/,""); put("dns",$0)}
    $1=="option" && $2=="domain-name" {gsub(/"/,"",$3); put("domain_name",$3)}
    $1=="default-lease-time" {put("default",$2)}
    $1=="max-lease-time" {put("max_lease_time",$2)}
    END {
        split(want["dhcp_ip_range_s"],a,"."); split(want["dhcp_mask"],m,".")
        for(i=1;i<=4;i++) {
            size=256-m[i]
            net=net (i==1?"":".") int(a[i]/size)*size
        }
        want["net"]=net; want["default"]=want["max_lease_time"]
        want["dns"]=want["DNS_primary"] (want["DNS_secondary"]!=""?"," want["DNS_secondary"]:"")
        n=split("net dhcp_mask dhcp_ip_range_s dhcp_ip_range_e option_routers dns domain_name default max_lease_time",keys," ")
        for(i=1;i<=n;i++) if(got[keys[i]]!=want[keys[i]]) {print "NG 執行設定",keys[i]; bad=1}
        for(h in hosts) if(hosts[h]) {print "NG 執行設定的保留清單"; bad=1; break}
        exit (bad || inside)
    }'
}

process_state() {
    remote "p=/var/lib/dhcpd/$DHCP_IF.pid
        if [ ! -e \"\$p\" ]; then echo stopped; exit; fi
        pid=\$(cat \"\$p\") || exit 1
        case \"\$pid\" in ''|*[!0-9]*) exit 1;; esac
        cat /proc/\$pid/cmdline" | tr '\000' '\n' | awk -v file="dhcpd_$DHCP_IF.conf" '
        NR==1 && $0=="stopped" {print; exit}
        NR==1 && /(^|\/)dhcpd$/ {daemon=1}
        prev=="-cf" {sub(/^.*\//,""); if($0==file && daemon) print "running"}
        {prev=$0}'
}

read_nm() {
    remote 'cat /etc/config/nm_dhcpd.conf && printf .'
}

read_leases() {
    local file=/var/state/dhcp/dhcpd_$DHCP_IF.leases
    if [ "$1" = enable ]; then
        remote "cat $file"
    else
        remote "[ ! -e $file ] || cat $file"
    fi
}

check_leases() {
    local now result missing outside
    now=$(date -u '+%Y/%m/%d %H:%M:%S') || fail "無法取得 UTC 時間"
    result=$({ printf '%s\n' "$hosts"; read_leases optional; } | awk -v now="$now" -v start="$RANGE_START" -v end="$RANGE_END" '
        function num(s,   a) {split(s,a,"."); return ((a[1]*256+a[2])*256+a[3])*256+a[4]}
        restarted && /^host=/ {reserved[$2]=1; next}
        {
            gsub(/"([^"\\]|\\.)*"/,"")
            sub(/#.*/,"")
            gsub(/}/,";};")
            n=split($0,parts,/[;{]/)
            for(i=1;i<=n;i++) {
                $0=parts[i]
                if($1=="lease") {ip=$2; mac=""; active=valid=0}
                if(ip=="") continue
                if($1=="ends") valid=($2=="never" || ($3 " " $4)>now)
                if($1=="binding" && $2=="state") active=($3=="active")
                if($1=="hardware" && $2=="ethernet") mac=tolower($3)
                if($1=="}") {
                    if(restarted) after[ip]=(active?mac:"")
                    else {before[ip]=(active && valid); device[ip]=mac}
                    ip=""
                }
            }
        }
        END {
            for(ip in before) {
                if(!before[ip] || (device[ip] in reserved) || ((ip in after) && after[ip]==device[ip])) continue
                if(num(ip)<num(start) || num(ip)>num(end)) outside++; else lost++
            }
            print lost+0, outside+0
        }' "$backup.leases" restarted=1 -) || fail "無法比對租約，備份在 $backup.leases"
    read -r missing outside <<< "$result"
    if [ "$outside" != 0 ]; then echo "$outside 筆租約不在新的動態範圍內，備份在 $backup.leases"; fi
    [ "$missing" = 0 ] || fail "$missing 筆租約在重啟後不見，備份在 $backup.leases"
    echo "ok 重啟後沒有遺失有效租約"
}

verify() {
    local raw current state bad=0
    raw=$(read_nm) || return 1
    current=$(printf '%s' "${raw%.}" | section | normalize) || { echo "NG 持久設定格式"; return 1; }
    state=$(field dhcp_status "$1")
    if [[ $(field dhcp_status "$current") = "$state" && -z $(differences "$current" "$1") ]]; then
        echo "ok 持久設定與保留清單"
    else
        echo "NG 持久設定或保留清單"
        bad=1
    fi
    if [ "$state" = enable ]; then
        if runtime "$1"; then echo "ok dhcpd 執行設定"; else echo "NG dhcpd 執行設定"; bad=1; fi
        state=running
    else
        state=stopped
    fi
    if [ "$(process_state)" = "$state" ]; then echo "ok $DHCP_IF 程序狀態"; else echo "NG $DHCP_IF 程序狀態"; bad=1; fi
    return "$bad"
}

wait_verify() {
    local i result
    for i in 1 2 3 4 5; do
        if result=$(verify "$1" 2>&1); then echo "$result"; return 0; fi
        sleep 1
    done
    echo "$result"
    return 1
}

reservation_delta() {
    printf '%s\n---\n%s\n' "$1" "$2" | awk '
    /^---$/ {new=1; next}
    /^host=/ {
        sub(/^host=/,"")
        if(new) {target[$0]=1; after[++m]=$0}
        else {source[$0]=1; before[++n]=$0}
    }
    END {
        for(i=1;i<=n;i++) if(!(before[i] in target)) {
            print "DELETE=" before[i]
            split(before[i],h," "); mac[h[2]]=ip[h[3]]=1
        }
        for(i=1;i<=m;i++) if(!(after[i] in source)) {
            split(after[i],h," ")
            if(h[2] in mac || h[3] in ip) conflict=1
            print "POST=" after[i]
        }
        if(conflict) print "split"
    }'
}

combo() {
    printf '%s\n%s\n' "$2" "${3:-}" | awk -F= -v op="$1" -v iface="$DHCP_IF" '
    /^(POST|DELETE)=/ {
        split($2,h," ")
        rows=rows (rows?",":"") "{\"action\":\"" $1 "\",\"dhcp_interface\":\"" iface "\",\"device_name\":\"" h[1] "\",\"reserved_mac\":\"" h[2] "\",\"reserved_ip\":\"" h[3] "\"}"
        next
    }
    NF {a[$1]=$2}
    END {
        d=e="{}"
        switching=(op=="enable" || op=="disable")
        if(switching) {
            rows=""
            op=(op=="enable"?"POST":"DELETE")
        }
        d=sprintf("{\"action\":\"%s\",\"dhcp_interface\":\"%s\"",op,iface)
        if(op!="DELETE" && op!="reservations") {
            dns=a["DNS_primary"] (a["DNS_secondary"]!=""?"," a["DNS_secondary"]:"")
            d=d ",\"dhcp_leaseTime\":" a["max_lease_time"] ",\"dhcp_DNS\":\"" dns "\""
            split("ipRange_s ipRange_e mask gateway DNSsuffix WINSserver TFTPserver bootFile",api," ")
            split("dhcp_ip_range_s dhcp_ip_range_e dhcp_mask option_routers domain_name netbios_name_servers next_server file_name",keys," ")
            for(i=1;i<=8;i++) d=d ",\"dhcp_" api[i] "\":\"" a[keys[i]] "\""
        }
        d=d "}"
        if(switching) {e=d; d="{}"}
        if(op=="reservations") d="{}"
        printf "{\"interface_setting\":{},\"vswitch_dhcpd\":{},\"dhcpd\":%s,\"enable_dhcpd\":%s,\"reserved_ip\":[%s],\"clear_client\":{}}",d,e,rows
    }'
}

request() {
    {
        printf 'url = "https://127.0.0.1:443%s"\n' "$1"
        if [ "$#" -gt 1 ]; then
            printf 'data = "%s"\n' "${2//\"/\\\"}"
        fi
        if [ "$#" -gt 2 ]; then printf 'header = "Content-Type: application/json"\n'; fi
    } | remote 'curl -q -kfSs --noproxy "*" --max-time 30 -K - 2>/dev/null'
}

login() {
    local xml
    xml=$(printf '%s' "$secret" | base64 | awk -v user="$account" '
        BEGIN {printf "url = \"https://127.0.0.1:443/cgi-bin/authLogin.cgi\"\ndata = \"user=%s&pwd=",user}
        {gsub(/\+/,"%2B"); gsub(/\//,"%2F"); gsub(/=/,"%3D"); printf "%s",$0}
        END {print "&remme=0&serviceKey=1\""}' |
        remote 'curl -q -kfSs --noproxy "*" --max-time 30 -K - 2>/dev/null') || fail "登入 API 沒有回應"
    unset secret
    xml=${xml//<!\[CDATA\[/}
    xml=${xml//]]>/}
    if [[ "$xml" = *"<need_2sv>1</need_2sv>"* || "$xml" = *"<need_2_step_verification>1</need_2_step_verification>"* ]]; then
        fail "NAS 要求兩步驟驗證，已停止"
    fi
    [[ "$xml" = *"<authPassed>1</authPassed>"* && "$xml" = *"<isAdmin>1</isAdmin>"* ]] || fail "NAS 管理員登入失敗"
    xml=${xml#*<authSid>}
    xml=${xml%%</authSid>*}
    [[ "$xml" =~ ^[a-zA-Z0-9]+$ ]] || fail "NAS 沒有回傳有效的工作階段"
    sid=$xml
}

apply_combo() {
    local api=/netmgr/api.fcgi/api reply issue i
    reply=$(request "$api/dhcpd/combo?sid=$sid" "$1" json) || return 1
    issue=$(printf '%s' "$reply" | awk '
        {s=s $0}
        END {
            gsub(/[[:space:]"]/,"",s)
            if(s~/^\{(issue_no|data):[0-9]+\}$/) {sub(/^.*:/,"",s); sub(/\}$/,"",s)}
            if(s~/^[0-9]+$/) print s
        }') || return 1
    if [ -n "$issue" ]; then
        for ((i=0;i<30;i++)); do
            reply=$(request "$api/asd?sid=$sid&issue_no=$issue") || return 1
            case "$reply" in
                ""|0|'"0"') sleep 1 ;;
                timeout|'"timeout"') return 0 ;;
                *) break ;;
            esac
        done
    fi
    printf '%s' "$reply" | awk '
        {s=s $0}
        END {
            gsub(/[[:space:]]/,"",s)
            if(s~/^"\[.*\]"$/) {s=substr(s,2,length(s)-2); gsub(/\\"/,"\"",s)}
            if(s!~/^\[\{.*\}\]$/) exit 1
            s=substr(s,3,length(s)-4)
            n=split(s,r,/\},\{/)
            for(i=1;i<=n;i++) if(r[i]!~/(^|,)"err_code":(0|"0")(,|$)/ || gsub(/"err_code":/,"",r[i])!=1) exit 1
            exit !n
        }'
}

read_current() {
    local data
    data=$(read_nm) || return 1
    printf '%s' "${data%.}" | section | normalize
}

delete_before_post() {
    local deletes current remaining
    deletes=$(awk '/^DELETE=/' <<< "$1") || return 1
    apply_combo "$(combo reservations "" "$deletes")" || return 1
    current=$(read_current) && [ -n "$current" ] || return 1
    remaining=$(reservation_delta "$current" "$2") || return 1
    [ "$remaining" = "$3" ]
}

update_settings() {
    local from=$1 to=$2 op=$3 delta posts
    delta=$(reservation_delta "$from" "$to") || return 1
    if [ "$op" = reservations ] && [ -z "$delta" ]; then return 0; fi
    if [[ "$delta" = *$'\nsplit' ]]; then
        posts=$(awk '/^POST=/' <<< "$delta") || return 1
        if delete_before_post "$delta" "$to" "$posts"; then
            delta=$posts
        elif [ "$op" = restore ]; then
            delta=""
        else
            return 1
        fi
    fi
    if [ "$op" = restore ]; then op=PUT; fi
    apply_combo "$(combo "$op" "$to" "$delta")"
}

restore() {
    local current
    case "$operation" in
        disable) apply_combo "$(combo enable "$old")" || true ;;
        enable) apply_combo "$(combo disable "")" || true ;;
        POST) apply_combo "$(combo DELETE "")" || true ;;
        PUT)
            if current=$(read_current) && [ -n "$current" ]; then
                update_settings "$current" "$old" restore || true
            else
                apply_combo "$(combo PUT "$old")" || true
            fi
            if current=$(read_current) && [ -n "$current" ]; then
                update_settings "$current" "$old" reservations || true
            fi
            if [ "$status" = disable ]; then apply_combo "$(combo disable "")" || true; fi ;;
    esac
    wait_verify "$old"
}

finish() {
    local rc=$?
    trap - EXIT
    trap '' HUP INT TERM
    if [ "$pending" = yes ]; then
        echo "NG 套用或驗證失敗，正在還原" >&2
        if restore; then echo "已還原"; else echo "NG 還原未確認，請依備份 $backup 檢查 NAS" >&2; fi
        echo "租約備份在 $backup.leases"
        rc=1
    fi
    if [ -n "$sid" ]; then
        request /cgi-bin/authLogout.cgi "logout=1&del_client=1&user=$account&sid=$sid" >/dev/null || echo "警告，NAS 登出失敗" >&2
    fi
    if [ "$mode" = here ]; then echo "here 耗時 $((SECONDS-started)) 秒"; fi
    exit "$rc"
}

sid="" pending=no other=none
trap finish EXIT
trap 'exit 1' INT HUP TERM
raw=$(read_nm) || fail "讀不到 nm_dhcpd.conf"
old=$(printf '%s' "${raw%.}" | section | normalize) || fail "介面設定重複或格式不明"
status=$(field dhcp_status "$old")
precheck=0
if [ "$mode" != remove ] && ! preflight; then
    echo "NG 請確認介面、固定 IP、網段及其他 DHCP 伺服器" >&2
    [ "$mode" = check ] || exit 1
    precheck=1
fi
want=$(desired)
if [ "$mode" = check ]; then
    verify "$want"
    exit "$precheck"
fi

if [ "$mode" = remove ]; then
    echo "保留 NAS 介面設定與清單檔 $RESERVED_FILE"
    if [ "$status" != enable ]; then verify "$old"; exit 0; fi
    operation=disable
    want=${old/dhcp_status=enable/dhcp_status=disable}
    echo "將停用 $DHCP_IF 的 DHCP"
elif [ -z "$old" ]; then
    echo "將建立並啟用 $DHCP_IF 的 DHCP"
    operation=POST
else
    diff=$(differences "$old" "$want")
    if [ -n "$diff" ]; then
        echo "$diff"
        echo "更新 $DHCP_IF 的設定與逐筆增刪保留資料需要 --replace"
        if [[ "$replace" != yes && "$mode" != plan ]]; then
            fail "已保留 NAS 原設定"
        fi
        operation=PUT
    elif [ "$status" = disable ]; then
        echo "將啟用 $DHCP_IF 的 DHCP，保留原設定"
        operation=enable
    else
        echo "保留 $DHCP_IF 現有設定，不寫入"
        verify "$want"
        exit 0
    fi
fi
if [ "$mode" != remove ]; then echo "這次寫入會重啟 DHCP"; fi
if [ "$mode" = plan ]; then
    blocked=0
    if [[ "$operation" = PUT && "$replace" != yes ]]; then blocked=1; fi
    if [[ "$other" != none && "$ALLOW_OTHER_DHCP" != yes ]]; then
        echo "請先確認網段上沒有其他 DHCP 伺服器，再設定 ALLOW_OTHER_DHCP=yes"
        blocked=1
    fi
    if [ "$strict" = yes ]; then exit "$blocked"; fi
    exit 0
fi
[[ "$other" = none || "$ALLOW_OTHER_DHCP" = yes ]] || fail "請先確認網段上沒有其他 DHCP 伺服器，再設定 ALLOW_OTHER_DHCP=yes"
if [ "$yes" != yes ]; then
    [ -t 0 ] || invalid "非互動執行須加 -y"
    read -r -p "確認套用至 $DHCP_IF？[y/N] " answer
    [[ "$answer" = [yY] ]] || fail "取消"
fi
login
latest=$(read_nm) || fail "無法重新確認 NAS 設定"
[ "$latest" = "$raw" ] || fail "預檢後 NAS 設定已變更，請重新執行"
dir="$HOME/.local/state/nas-dhcp"
mkdir -p "$dir" || fail "無法建立備份目錄"
backup=$(mktemp "$dir/$DHCP_IF.XXXXXXXX") || fail "無法建立備份"
printf '%s' "${raw%.}" > "$backup" || fail "無法備份"
echo "原設定已備份至 $backup"
if ! (set -C; read_leases "$status" > "$backup.leases"); then
    fail "無法讀取或備份 $DHCP_IF 的租約檔，未寫入設定"
fi
chmod 600 "$backup.leases" || fail "無法設定租約備份權限"
echo "租約已備份至 $backup.leases"
pending=yes
case "$operation" in
    PUT|POST) update_settings "$old" "$want" "$operation" ;;
    disable) apply_combo "$(combo disable "")" ;;
    enable) apply_combo "$(combo enable "$want")" ;;
esac || fail "NAS 回報失敗或回應不明"
wait_verify "$want" || exit 1
pending=no
if [ "$mode" = here ]; then check_leases; fi
