#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
新主機上線:一個指令從「接上實驗室網路、用 DHCP 拿到 IP」做到「上線完成、驗證 0 個 NG」。
在管理用電腦(接在實驗室網段)上執行,依序:

  1. add-host   NAS 的 DHCP 保留、DNS、這台電腦的 hosts 與 ssh 設定(交給 NAS 的 DHCP 小幫手,不用登入 NAS)
  2. renew      主機重新取得 IP(從 NAS 租約找到它現在的 IP,ssh 進去重新連線),等它換到保留的 IP
  3. onboard 前半:hostname admin tailscale timesync uid ldapca ldap
  4. nfs        把所有主機的保留 IP 一次加進 NAS 的 NFS 允許名單;這是整個流程唯一一次 NAS 登入
                (「NAS 帳號 [預設]: 」直接 Enter 用預設帳號,密碼不顯示,兩步驟驗證碼會顯示);
                名單裡已經有就不登入
  5. onboard 後半:folders docker syslog monitor gpu-exporter verify

用法:
  bash onboard/new-host.sh --class CLASS [選項] <名稱> <MAC> [<名稱> <MAC> ...]

選項:
  --class CLASS            機器類別(onboard.conf 的 CLASS_<類別>_*),一次執行的主機都用同一個類別
  --login USER             第一次登入用的帳號(安裝系統時建立的);管理帳號已經建好時不用給
  --from STEP              從這一步接著做,前面的不再做。步驟:
                           add-host renew hostname admin tailscale timesync uid ldapca ldap nfs
                           folders docker syslog monitor gpu-exporter verify
  --current-ip 名稱=IP     主機現在的 IP(NAS 的租約找不到時才需要),可重複
  --config FILE            onboard 設定檔,預設是 repo 上一層的 conf/onboard.conf
  --add-host-config FILE   add-host 設定檔,預設是環境變數 ADD_HOST_CONF,沒有的話是 repo 上一層的 conf/add-host.conf
  --bind-pw-file FILE      LDAP 查詢帳號的密碼檔(600),沒給就在 ldap 那一步當場輸入
  --nas-pw-file FILE       NAS 管理員的密碼檔(600),沒給就在 nfs 那一步當場輸入
  --merge-to-ldap LIST     和 LDAP 帳號同名、要併入 LDAP 的本機帳號(這時 ldap 在 uid 前面)
  --renew-wait SEC         續租後最多等幾秒換到保留的 IP,預設 180
  --dry-run                只檢查每一步是不是已經做好,不改任何東西,也不登入 NAS。
                           主機已經在保留的 IP 上時,會在主機上跑一次只讀的 verify
                           (sudo 會問管理帳號的密碼,NAS 的 syslog 會多一筆 onboard-verify)
  --yes                    開始前不再確認
  -h, --help               顯示這份說明

每一步都可以重複執行,已經做好的不會再改。中途停下時,照最後印出的指令加 --from 接著做。
結束碼:0 = 全部完成且驗證 0 個 NG;2 = 步驟都做完但驗證有 NG;
        3 = 主機還沒有 docker,做到 syslog 先停(裝好 docker 後照指示 --from monitor);其他 = 失敗。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }
warn() { echo "警告:$*" >&2; }

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
REPO="$(dirname "$(dirname "$SELF")")"
ROOT="${ONBOARD_ROOT:-$REPO}"
CONFDIR="$(dirname "$REPO")/conf"
CONFIG=""; AH_CONF="${ADD_HOST_CONF:-}"; CLASS=""; LOGIN=""; FROM=""; BIND=""; NAS_PW=""; MERGE=""
DRY=0; YES=0; WAIT=180
NAMES=(); MACS=(); KEEP=()
declare -A CUR=() RIP=() A=()

pos=()
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)         usage 0 ;;
        --class)           CLASS="${2:?--class 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --login)           LOGIN="${2:?--login 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --from)            FROM="${2:?--from 要給值}"; shift 2 ;;
        --current-ip)      v="${2:?--current-ip 要給值}"; [[ "$v" == *=* ]] || die "--current-ip 要寫成 名稱=IP:$v"
                           CUR["${v%%=*}"]="${v#*=}"; KEEP+=("$1" "$2"); shift 2 ;;
        --config)          CONFIG="${2:?--config 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --add-host-config) AH_CONF="${2:?--add-host-config 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --bind-pw-file)    BIND="${2:?--bind-pw-file 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --nas-pw-file)     NAS_PW="${2:?--nas-pw-file 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --merge-to-ldap)   MERGE="${2:?--merge-to-ldap 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --renew-wait)      WAIT="${2:?--renew-wait 要給值}"; KEEP+=("$1" "$2"); shift 2 ;;
        --dry-run)         DRY=1; shift ;;
        --yes)             YES=1; shift ;;
        -*)                die "不認得的參數:$1(請看 --help)" ;;
        *)                 pos+=("$1"); shift ;;
    esac
done

[ -n "$CLASS" ] || die "要給 --class(請看 --help)"
[ ${#pos[@]} -gt 0 ] || die "要給 <名稱> <MAC>(請看 --help)"
[ $(( ${#pos[@]} % 2 )) -eq 0 ] || die "要給成對的 <名稱> <MAC>"
[[ "$WAIT" =~ ^[0-9]{1,4}$ ]] || die "--renew-wait 要是秒數"
for ((i=0; i<${#pos[@]}; i+=2)); do
    n="${pos[i]}"; m="$(tr 'A-F-' 'a-f:' <<< "${pos[i+1]}")"
    [[ "$n" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "名稱不合規則(小寫英數字與 -):$n"
    [[ "$m" =~ ^[0-9a-f]{2}(:[0-9a-f]{2}){5}$ ]] || die "MAC 格式不對(例如 02:00:00:00:00:01):${pos[i+1]}"
    for x in "${NAMES[@]}"; do [ "$x" != "$n" ] || die "名稱重複:$n"; done
    NAMES+=("$n"); MACS+=("$m")
done
for n in "${!CUR[@]}"; do
    [[ " ${NAMES[*]} " == *" $n "* ]] || die "--current-ip 的 $n 不在這次的主機裡"
    [[ "${CUR[$n]}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "--current-ip 的 IP 不正確:${CUR[$n]}"
done
for f in "$BIND" "$NAS_PW"; do
    [ -n "$f" ] || continue
    [ -r "$f" ] || die "讀不到密碼檔:$f"
    case "$(stat -c %a "$f")" in 600|400) ;; *) die "密碼檔的權限要是 600(chmod 600 $f)" ;; esac
done

[ -n "$CONFIG" ] || CONFIG="$CONFDIR/onboard.conf"
[ -n "$AH_CONF" ] || AH_CONF="$CONFDIR/add-host.conf"
[ -r "$CONFIG" ] || die "讀不到 onboard 設定檔:$CONFIG(從 onboard/onboard.conf.example 複製一份來改)"
[ -r "$AH_CONF" ] || die "讀不到 add-host 設定檔:$AH_CONF(從 network/add-host.conf.example 複製一份來改)"
while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]] || continue
    v="${BASH_REMATCH[2]}"; while [[ "$v" == *" " ]]; do v="${v% }"; done
    A["${BASH_REMATCH[1]}"]="$v"
done < "$AH_CONF"
for k in NAS_SSH DHCP_IF HOSTS_PREFIX; do [ -n "${A[$k]:-}" ] || die "add-host 設定檔缺少 $k"; done
[[ "${A[NAS_SSH]}" =~ ^[A-Za-z0-9_][A-Za-z0-9._@-]*$ ]] || die "add-host 設定檔的 NAS_SSH 不正確"
[[ "${A[DHCP_IF]}" =~ ^[A-Za-z0-9._-]+$ ]] || die "add-host 設定檔的 DHCP_IF 不正確"
LEASES="${A[LEASES]:-/var/state/dhcp/dhcpd_${A[DHCP_IF]}.leases}"
[[ "$LEASES" =~ ^/[A-Za-z0-9._/-]+$ ]] || die "add-host 設定檔的 LEASES 不正確"

info_args=(info --config "$CONFIG" --class "$CLASS")
[ -z "$MERGE" ] || info_args+=(--merge-to-ldap "$MERGE")
INFO="$(bash "$ROOT/onboard/onboard.sh" "${info_args[@]}")" || die "onboard.sh 讀不了設定檔或類別(看上面的訊息)"
field() { awk -v k="$1" '$1==k{$1=""; sub(/^ /,""); print; exit}' <<< "$INFO"; }
read -ra OB <<< "$(field steps)"
SHARES="$(field shares)"; ADMIN="$(field admin)"; SKIPS=",$(field skip),"; DOCKER="$(field docker)"
[ ${#OB[@]} -gt 0 ] && [ -n "$ADMIN" ] || die "onboard.sh info 的輸出不對"

PRE=(); POST=(); seen=0
for s in "${OB[@]}"; do
    [ "$s" != folders ] || seen=1
    if [ "$seen" = 0 ]; then PRE+=("$s"); else POST+=("$s"); fi
done
ALL=(add-host renew "${PRE[@]}" nfs "${POST[@]}")
idx() { local i; for i in "${!ALL[@]}"; do [ "${ALL[$i]}" != "$1" ] || { echo "$i"; return 0; }; done; echo -1; }
FI=0
if [ -n "$FROM" ]; then
    FI="$(idx "$FROM")"
    [ "$FI" -ge 0 ] || die "不認得的步驟:$FROM(可用:${ALL[*]})"
fi
in_range() { [ "$FI" -le "$(idx "$1")" ]; }
skipped() { [[ "$SKIPS" == *",$1,"* ]]; }

if in_range add-host && [ "${A[DHCP_MODE]:-helper}" != helper ]; then
    die "add-host 設定檔的 DHCP_MODE 是 ${A[DHCP_MODE]},會多一次 NAS 登入;改成 DHCP_MODE=helper(NAS 的 DHCP 小幫手,見 network/nas-dhcp-helper.md)"
fi

resume() {
    local q
    q="$(printf '%q ' "${KEEP[@]}" "${pos[@]}")"
    echo "  bash onboard/new-host.sh ${q}--from $1" >&2
}
stop_at() { echo "錯誤:$2" >&2; echo "修好後從 $1 接著做(前面的步驟不會再做):" >&2; resume "$1"; exit "${3:-1}"; }

rssh() { ssh -o BatchMode=yes -o ConnectTimeout=10 "${A[NAS_SSH]}" "$@"; }
reserved_ip() { getent hosts "${A[HOSTS_PREFIX]}.$1" 2>/dev/null | awk '{print $1; exit}' || true; }
at_ip() {
    local ip="$1" mac="$2" seen
    ping -c1 -W1 "$ip" >/dev/null 2>&1 || true
    seen="$(ip neigh show "$ip" 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="lladdr"){print tolower($(i+1)); exit}}')"
    [ "$seen" = "$2" ] && [ -n "$mac" ]
}
lease_ip() {
    rssh "cat $LEASES" 2>/dev/null | awk -v m="$1" '
        $1=="lease"{ip=$2; st=""; hw=""}
        $1=="binding" && $2=="state"{st=$3; sub(/;$/,"",st)}
        $1=="hardware" && $2=="ethernet"{hw=tolower($3); sub(/;$/,"",hw)}
        $1=="}"{if(hw==m && st=="active") last=ip}
        END{if(last!="") print last}' || true
}
key_alias() {
    local a
    a="$(ssh -G "$1" 2>/dev/null | awk '$1=="hostkeyalias"{print $2; exit}' || true)"
    printf '%s' "${a:-${A[HOSTS_PREFIX]}.$1}"
}

EXPORTS=""
exported() {
    awk -v s="$1" -v ip="$2" '{p=$1; gsub(/"/,"",p); n=split(p,a,"/"); if(a[n]==s) for(i=2;i<=NF;i++){split($i,b,"("); if(b[1]==ip) f=1}} END{exit !f}' <<< "$EXPORTS"
}
nfs_missing() {
    local ip s miss=()
    IFS=',' read -ra _sh <<< "$SHARES"
    for ip in "$@"; do
        for s in "${_sh[@]}"; do
            if ! exported "$s" "$ip"; then miss+=("$ip"); break; fi
        done
    done
    printf '%s\n' "${miss[@]}"
}

ob() {
    local n="$1"; shift
    local a=(--config "$CONFIG" --host "$n" --class "$CLASS" --name "$n" --no-nfs-allow "$@")
    [ -z "$MERGE" ] || a+=(--merge-to-ldap "$MERGE")
    [ -z "$BIND" ] || a+=(--bind-pw-file "$BIND")
    bash "$ROOT/onboard/onboard.sh" "${a[@]}"
}

RENEW='set -eu
dev=$(ip -4 route show default | awk '"'"'NR==1 {for(i=1;i<NF;i++) if($i=="dev")print $(i+1)}'"'"')
test -n "$dev"
if systemctl is-active --quiet NetworkManager && con=$(nmcli -e no -g GENERAL.CONNECTION device show "$dev") && test -n "$con" && test "$con" != --; then
    set -- nmcli connection up "$con"
elif systemctl is-active --quiet systemd-networkd; then
    set -- networkctl renew "$dev"
else
    echo 無支援的網路管理程式 >&2
    exit 1
fi
systemd-run --collect --unit="renew-$(date +%s)-$$" --on-active=2 "$@"'

dry_run() {
    local i n ip rc s todo=0 lack=()
    log "檢查(--dry-run,不改任何東西,不登入 NAS)"
    if in_range add-host; then
        log "add-host(--dry-run)"
        rc=0; bash "$ROOT/network/add-host.sh" add "${pos[@]}" --config "$AH_CONF" --dry-run || rc=$?
        [ "$rc" -eq 0 ] || { warn "add-host 檢查失敗(結束碼 $rc)"; todo=1; }
    fi
    if [ -n "$SHARES" ] && in_range nfs; then EXPORTS="$(rssh 'cat /etc/exports' 2>/dev/null)" || warn "讀不到 NAS 的 /etc/exports"; fi
    for i in "${!NAMES[@]}"; do
        n="${NAMES[i]}"; ip="$(reserved_ip "$n")"
        echo
        log "$n(${MACS[i]})"
        if [ -z "$ip" ]; then echo "  要做   add-host:還沒有保留 IP,之後的步驟都還沒做"; todo=1; continue; fi
        echo "  已完成 保留 IP:$ip"
        if at_ip "$ip" "${MACS[i]}"; then
            echo "  已完成 renew:主機已經在 $ip"
        else
            echo "  要做   renew:主機不在 $ip(現在的 IP:${CUR[$n]:-$(lease_ip "${MACS[i]}")})"; todo=1; continue
        fi
        if [ -n "$SHARES" ] && in_range nfs; then
            lack=()
            IFS=',' read -ra _sh <<< "$SHARES"
            for s in "${_sh[@]}"; do exported "$s" "$ip" || lack+=("$s"); done
            if [ ${#lack[@]} -eq 0 ]; then echo "  已完成 nfs:$SHARES 都有 $ip"
            else echo "  要做   nfs:${lack[*]} 的 NFS 允許名單還沒有 $ip"; todo=1; fi
        fi
        log "  在 $n 跑只讀的 verify(sudo 會問管理帳號的密碼)"
        rc=0; ob "$n" --from verify || rc=$?
        case "$rc" in
            0) echo "  已完成 onboard:verify 0 個 NG" ;;
            2) echo "  要做   onboard:verify 有 NG(看上面)"; todo=1 ;;
            *) echo "  要做   onboard:verify 沒有跑完(結束碼 $rc)"; todo=1 ;;
        esac
    done
    echo
    if [ "$todo" = 0 ]; then log "全部都已完成,沒有要改的"; else log "還有要做的步驟(見上面「要做」),去掉 --dry-run 執行"; fi
    exit 0
}

[ "$DRY" = 0 ] || dry_run

echo "新主機上線:類別 $CLASS,步驟從 ${ALL[$FI]} 開始"
for i in "${!NAMES[@]}"; do echo "  - ${NAMES[i]} ${MACS[i]}"; done
echo "會依序做:${ALL[*]:$FI}"
if [ "$YES" = 0 ]; then
    { exec 4<>/dev/tty; } 2>/dev/null || die "沒有終端機可以確認;確定要做就加 --yes"
    printf '開始嗎?[y/N] ' >&4
    read -r ans <&4 || true
    exec 4>&-
    [[ "${ans:-}" =~ ^[Yy]$ ]] || die "已取消,沒有修改"
fi

if in_range add-host; then
    log "【add-host】DHCP 保留、DNS、hosts、ssh 設定"
    rc=0; bash "$ROOT/network/add-host.sh" add "${pos[@]}" --config "$AH_CONF" --yes || rc=$?
    [ "$rc" -eq 0 ] || stop_at add-host "add-host 失敗(結束碼 $rc),看上面的訊息"
fi

for n in "${NAMES[@]}"; do
    RIP[$n]="$(reserved_ip "$n")"
    [ -n "${RIP[$n]}" ] || stop_at add-host "查不到 $n 的保留 IP(getent hosts ${A[HOSTS_PREFIX]}.$n);add-host 做完了嗎?"
done

if in_range renew; then
    for i in "${!NAMES[@]}"; do
        n="${NAMES[i]}"; m="${MACS[i]}"; ip="${RIP[$n]}"
        if at_ip "$ip" "$m"; then log "【renew】$n 已經在保留的 IP $ip"; continue; fi
        cur="${CUR[$n]:-$(lease_ip "$m")}"
        [ -n "$cur" ] || stop_at renew "NAS 的租約找不到 $n($m)現在的 IP;主機開機、接上網路了嗎?知道 IP 的話加 --current-ip $n=<IP>"
        user="${LOGIN:-$ADMIN}"
        log "【renew】$n 現在是 $cur,用 $user 登入讓它重新取得 IP(第一次連線會問主機金鑰,請比對主控台上的指紋;sudo 會問 $user 的密碼)"
        rc=0; ssh -t -o "HostName=$cur" -o "HostKeyAlias=$(key_alias "$n")" "$user@$n" "sudo sh -c $(printf '%q' "$RENEW")" || rc=$?
        [ "$rc" -eq 0 ] || warn "續租指令結束碼 $rc(網路切換時連線會斷),繼續等 $ip"
        ok=0
        for ((t=0; t<WAIT; t++)); do
            if at_ip "$ip" "$m"; then ok=1; break; fi
            sleep 1
        done
        [ "$ok" = 1 ] || stop_at renew "$n 在 $WAIT 秒內沒有換到保留的 IP $ip(在主機上看 ip -4 addr;網路設定若是固定 IP 要先改成 DHCP)"
        log "【renew】$n 已經在 $ip"
    done
fi

s1=""
for s in "${PRE[@]}"; do if in_range "$s"; then s1="$s"; break; fi; done
if [ -n "$s1" ]; then
    for n in "${NAMES[@]}"; do
        log "【onboard 前半】$n:$s1 到 ${PRE[-1]}"
        a=()
        [ "$s1" = "${PRE[0]}" ] || a+=(--from "$s1")
        a+=(--until "${PRE[-1]}")
        [ -z "$LOGIN" ] || a+=(--login "$LOGIN")
        rc=0; ob "$n" "${a[@]}" || rc=$?
        [ "$rc" -eq 0 ] || stop_at "$s1" "$n 的 onboard 沒有完成(結束碼 $rc),看上面 onboard 的訊息;onboard 說的那一步也可以直接給 --from"
    done
fi

if in_range nfs; then
    if [ -z "$SHARES" ]; then
        log "【nfs】類別 $CLASS 不掛 NAS 資料夾,不用改 NFS 允許名單"
    else
        ips=(); for n in "${NAMES[@]}"; do ips+=("${RIP[$n]}"); done
        EXPORTS="$(rssh 'cat /etc/exports' 2>/dev/null)" || EXPORTS=""
        mapfile -t miss < <(nfs_missing "${ips[@]}" | grep . || true)
        if [ ${#miss[@]} -eq 0 ]; then
            log "【nfs】NAS 的 NFS 允許名單已經有 ${ips[*]}($SHARES),不用登入 NAS"
        else
            log "【nfs】把 ${miss[*]} 加進 NAS 的 NFS 允許名單($SHARES),只登入這一次"
            a=(add --config "$AH_CONF" --share "$SHARES")
            for ip in "${miss[@]}"; do a+=(--ip "$ip"); done
            [ -z "$NAS_PW" ] || a+=(--password-file "$NAS_PW")
            a+=(--yes)
            rc=0; bash "$ROOT/ldap/nas-nfs-access.sh" "${a[@]}" || rc=$?
            [ "$rc" -eq 0 ] || stop_at nfs "NAS 的 NFS 允許名單沒有改成功(結束碼 $rc),看上面的訊息"
            EXPORTS="$(rssh 'cat /etc/exports' 2>/dev/null)" || EXPORTS=""
            [ -z "$(nfs_missing "${miss[@]}" | grep . || true)" ] || warn "NAS 的 /etc/exports 還沒看到新的 IP;folders 掛載失敗時用 bash ldap/nas-nfs-access.sh list --config $AH_CONF 檢查"
        fi
    fi
fi

s2=""
for s in "${POST[@]}"; do if in_range "$s"; then s2="$s"; break; fi; done
NG=(); NODOCKER=()
if [ -n "$s2" ]; then
    for n in "${NAMES[@]}"; do
        until_=""
        if [ "$(idx monitor)" -ge "$(idx "$s2")" ] && ! skipped monitor && { [ "$DOCKER" != install ] || skipped docker; }; then
            rc=0; ssh -o BatchMode=yes -o ConnectTimeout=10 "$ADMIN@$n" 'command -v docker' >/dev/null 2>&1 || rc=$?
            [ "$rc" -ne 255 ] || stop_at "$s2" "用 $ADMIN 連不上 $n"
            if [ "$rc" -ne 0 ]; then
                NODOCKER+=("$n")
                until_="$(prev=""; for s in "${POST[@]}"; do [ "$s" != monitor ] || break; prev="$s"; done; echo "$prev")"
                warn "$n 還沒有 docker(這個類別不在 onboard 裡裝),monitor 需要它;這次做到 $until_"
                [ "$(idx "$until_")" -ge "$(idx "$s2")" ] || continue
            fi
        fi
        log "【onboard 後半】$n:從 $s2${until_:+ 到 $until_}"
        a=()
        a+=(--from "$s2")
        [ -z "$until_" ] || a+=(--until "$until_")
        rc=0; ob "$n" "${a[@]}" || rc=$?
        case "$rc" in
            0) ;;
            2) NG+=("$n") ;;
            *) stop_at "$s2" "$n 的 onboard 沒有完成(結束碼 $rc),看上面 onboard 的訊息;onboard 說的那一步也可以直接給 --from" ;;
        esac
    done
fi

echo
for n in "${NAMES[@]}"; do
    st="完成"
    [[ " ${NG[*]} " != *" $n "* ]] || st="驗證有 NG"
    [[ " ${NODOCKER[*]} " != *" $n "* ]] || st="等 docker"
    printf '  %-20s %-15s %s\n' "$n" "${RIP[$n]}" "$st"
done
if [ ${#NODOCKER[@]} -gt 0 ]; then
    echo "還要做:在 ${NODOCKER[*]} 裝好 docker(見 onboard/RUNBOOK.md「docker」),再接著做:" >&2
    resume monitor
    exit 3
fi
if [ ${#NG[@]} -gt 0 ]; then
    echo "錯誤:${NG[*]} 的步驟都做完了,但驗證有 NG(看上面)。安裝系統時建立的帳號還沒刪時這是預期的:照 onboard/RUNBOOK.md「移除舊的本機帳號」處理後,再驗證:" >&2
    resume verify
    exit 2
fi
log "全部完成:${NAMES[*]} 上線並驗證 0 個 NG"
