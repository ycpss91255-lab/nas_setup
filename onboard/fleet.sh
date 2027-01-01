#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
多台主機一致性稽核(只讀,不修改目標)。從管理用電腦同時用 ssh 在各台執行唯讀的收集腳本,
回到本機比對後印出 Markdown:總表(每台一列)、每台都相同的項目、偏差清單。

用法:
  bash fleet.sh --hosts host-a,host-b[:類別],... --admin NAME --subnet CIDR [選項]
  sudo bash fleet.sh here --admin NAME --subnet CIDR      在本機收集,印出原始結果

  --hosts LIST         主機,逗號分隔;主機:類別 會用設定檔的 CLASS_<類別>_ALLOW 比對可登入群組
  --hosts-file FILE    主機清單,每行「主機[:類別] [SSH 目標]」,可和 --hosts 一起用
  --jobs N             同時收集的主機數上限,1 到 50,預設 10
  --admin NAME         本機管理帳號(可由設定檔 ADMIN_USER 提供)
  --subnet CIDR        實驗室網段(可由設定檔 SUBNET 提供)
  --config FILE        站點設定檔(onboard.conf),讀 ADMIN_USER、SUBNET、NAS、SSH_IDENTITY、CLASS_<類別>_ALLOW
  --allow-groups LIST  沒有指定類別的主機,可登入群組要等於這個清單
  --nas ADDR           校時來源要只有它,syslog 要轉送到它
  --login USER         ssh 登入的帳號(不是 root 時,單台由目標的 sudo 詢問密碼;
                       多台在開頭問一次,所有主機共用)
  --identity FILE      ssh 私鑰
  --ssh-opt OPT        傳給 ssh 的 -o 選項,可以重複
  --ignore-users LIST  不算多出來的本機帳號(例如廠商帳號)
  --dry-run            只印出要執行的 ssh 指令,不連線

結束碼:0 = 沒有偏差,2 = 有偏差,3 = 有主機連不上或收集失敗,其他 = 參數錯誤。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }

HOSTS=""; HOSTS_FILE=""; JOBS=10; ADMIN=""; SUBNET=""; CONFIG=""; ALLOW=""; NAS=""; LOGIN=""; IDENT=""; IGNORE=""; DRY=0
SSH_OPTS=(); ARGS=("$@")
declare -A C=()

parse() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --hosts)        HOSTS="${2:?}"; shift 2 ;;
            --hosts-file)   HOSTS_FILE="${2:?}"; shift 2 ;;
            --jobs)         JOBS="${2:?}"; shift 2 ;;
            --admin)        ADMIN="${2:?}"; shift 2 ;;
            --subnet)       SUBNET="${2:?}"; shift 2 ;;
            --config)       CONFIG="${2:?}"; shift 2 ;;
            --allow-groups) ALLOW="${2:-}"; shift 2 ;;
            --nas)          NAS="${2:?}"; shift 2 ;;
            --login)        LOGIN="${2:?}"; shift 2 ;;
            --identity)     IDENT="${2:?}"; shift 2 ;;
            --ssh-opt)      SSH_OPTS+=(-o "${2:?}"); shift 2 ;;
            --ignore-users) IGNORE="${2:-}"; shift 2 ;;
            --dry-run)      DRY=1; shift ;;
            -h|--help)      usage 0 ;;
            *)              die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    [[ "$JOBS" =~ ^([1-9]|[1-4][0-9]|50)$ ]] || die "--jobs 要給 1 到 50 的整數"
}

load_config() {
    [ -n "$CONFIG" ] || return 0
    [ -r "$CONFIG" ] || die "讀不到設定檔:$CONFIG"
    local line n=0 re='^([A-Z][A-Z0-9_]*|CLASS_[a-z0-9]+_[A-Z][A-Z_]*)=([A-Za-z0-9._@:/,~ +%-]*)$'
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n+1))
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        [[ "$line" =~ $re ]] || die "設定檔第 ${n} 行格式不對:$line"
        C["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
    done < "$CONFIG"
    [ -n "$ADMIN" ] || ADMIN="${C[ADMIN_USER]:-}"
    [ -n "$SUBNET" ] || SUBNET="${C[SUBNET]:-}"
    [ -n "$NAS" ] || NAS="${C[NAS]:-}"
    if [ -z "$IDENT" ] && [ -n "${C[SSH_IDENTITY]:-}" ]; then
        IDENT="${C[SSH_IDENTITY]}"; [[ "$IDENT" != \~/* ]] || IDENT="$HOME/${IDENT#\~/}"
    fi
}

check_args() {
    [[ "$ADMIN" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "要給 --admin"
    [[ "$SUBNET" =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}/([1-9]|[12][0-9]|3[0-2])$ ]] || die "要給 --subnet(IPv4 CIDR,例如 192.0.2.0/24)"
    local o; IFS=. read -ra _os <<< "${SUBNET%/*}"
    for o in "${_os[@]}"; do [ "$o" -le 255 ] || die "--subnet 不合規則:$SUBNET"; done
    [ -z "$LOGIN" ] || [[ "$LOGIN" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "--login 不合規則:$LOGIN"
}

ip2int() { local IFS=. a b c d; read -r a b c d <<< "$1"; echo $(( (a<<24)|(b<<16)|(c<<8)|d )); }
int2ip() { echo "$(( ($1>>24)&255 )).$(( ($1>>16)&255 )).$(( ($1>>8)&255 )).$(( $1&255 ))"; }
subnet_mask() { local bits="${SUBNET#*/}"; echo $(( bits == 0 ? 0 : (0xFFFFFFFF << (32-bits)) & 0xFFFFFFFF )); }
inside_ip() {
    local bits="${SUBNET#*/}" n
    n=$(( $(ip2int "${SUBNET%/*}") & $(subnet_mask) ))
    int2ip $(( n + (bits >= 31 ? 0 : 1) ))
}
outside_ip() {
    local c m; m="$(subnet_mask)"
    for c in 198.51.100.1 203.0.113.1 192.0.2.1; do
        [ $(( $(ip2int "$c") & m )) -eq $(( $(ip2int "${SUBNET%/*}") & m )) ] || { echo "$c"; return; }
    done
}

out() { printf 'FLEET:%s=%s\n' "$1" "$2"; }
joined() { sed '/^$/d' | sort -u | paste -sd, -; }

glob_re() { sed -e 's/[][\.^$+(){}|]/\\&/g' -e 's/\*/.*/g' -e 's/?/./g' <<< "$1"; }
glob_match() { local re; re="$(glob_re "$1")"; [[ "$2" =~ ^${re}$ ]]; }
host_match() {
    local pat="$1" addr="$2"
    if [[ "$pat" == */* ]]; then
        [[ "$pat" =~ ^[0-9.]+/([0-9]|[12][0-9]|3[0-2])$ ]] || return 1
        local bits="${pat#*/}" mask
        mask=$(( bits == 0 ? 0 : (0xFFFFFFFF << (32-bits)) & 0xFFFFFFFF ))
        [ $(( $(ip2int "$addr") & mask )) -eq $(( $(ip2int "${pat%/*}") & mask )) ]
    else
        glob_match "$pat" "$addr"
    fi
}
user_match() {
    local pat="$1" user="$2" addr="$3"
    if [[ "$pat" == *@* ]]; then glob_match "${pat%%@*}" "$user" && host_match "${pat#*@}" "$addr"
    else glob_match "$pat" "$user"; fi
}
any_user() {
    local list="$1" user="$2" addr="$3" p
    while read -r p; do [ -n "$p" ] && user_match "$p" "$user" "$addr" && return 0; done <<< "$list"
    return 1
}
any_group() {
    local list="$1" p g; shift
    while read -r p; do
        [ -n "$p" ] || continue
        for g in "$@"; do glob_match "$p" "$g" && return 0; done
    done <<< "$list"
    return 1
}
vals() { awk -v k="$1" '$1==k{for(i=2;i<=NF;i++) print $i}' <<< "$2"; }

sshd_class() {
    local e="$1" addr="$2" grps=() l
    [ -n "$e" ] || { echo error; return; }
    read -ra grps <<< "$(id -nG "$ADMIN" 2>/dev/null || true)"
    l="$(vals denyusers "$e")"
    ! any_user "$l" "$ADMIN" "$addr" || { echo deny; return; }
    l="$(vals denygroups "$e")"
    [ ${#grps[@]} -eq 0 ] || ! any_group "$l" "${grps[@]}" || { echo deny; return; }
    l="$(vals allowusers "$e")"
    [ -z "$l" ] || any_user "$l" "$ADMIN" "$addr" || { echo deny; return; }
    l="$(vals allowgroups "$e")"
    [ -z "$l" ] || { [ ${#grps[@]} -gt 0 ] && any_group "$l" "${grps[@]}"; } || { echo deny; return; }
    if grep -qx 'authenticationmethods publickey' <<< "$e"; then echo publickey; return; fi
    if grep -qx 'passwordauthentication no' <<< "$e" && grep -qx 'kbdinteractiveauthentication no' <<< "$e"; then echo publickey; return; fi
    echo password
}

sudoers_list() {
    local todo=(/etc/sudoers) seen="," f line p g
    while [ ${#todo[@]} -gt 0 ]; do
        f="${todo[0]}"; todo=("${todo[@]:1}")
        [ -f "$f" ] || continue
        [[ "$seen" == *",$f,"* ]] && continue
        seen="${seen}${f},"; echo "$f"
        while IFS= read -r line; do
            if [[ "$line" =~ ^[[:space:]]*[@#]include[[:space:]]+(.+)$ ]]; then
                p="${BASH_REMATCH[1]}"; p="${p%"${p##*[![:space:]]}"}"; p="${p#\"}"; p="${p%\"}"
                [[ "$p" == /* ]] || p="$(dirname "$f")/$p"; todo+=("$p")
            elif [[ "$line" =~ ^[[:space:]]*[@#]includedir[[:space:]]+(.+)$ ]]; then
                p="${BASH_REMATCH[1]}"; p="${p%"${p##*[![:space:]]}"}"; p="${p#\"}"; p="${p%\"}"
                [[ "$p" == /* ]] || p="$(dirname "$f")/$p"
                for g in "$p"/*; do
                    [ -f "$g" ] || continue
                    case "$(basename "$g")" in *.*|*~|README) continue ;; esac
                    todo+=("$g")
                done
            fi
        done < "$f"
    done
}

collect_sudo() {
    local f line who p nopw=() miss=()
    while IFS= read -r f; do
        while IFS= read -r line; do
            if [[ "$line" =~ ^[[:space:]]*Defaults ]]; then
                [[ "$line" =~ \![[:space:]]*authenticate ]] && nopw+=("$f:$line")
                continue
            fi
            [[ "$line" =~ ^[[:space:]]*($|@include|(User|Runas|Host|Cmnd)_Alias[[:space:]]) ]] && continue
            [[ "$line" =~ ^[[:space:]]*# && ! "$line" =~ ^[[:space:]]*#[0-9]+([[:space:],]|$) ]] && continue
            [[ "$line" == *NOPASSWD* ]] && nopw+=("$f:$line")
            who="$(sed -E 's/\\ /\x01/g' <<< "$line" | awk '{o="";q=0;for(i=1;i<=length($0);i++){c=substr($0,i,1); if(c=="\""){q=!q;continue} if(q&&c==" ")c="\001"; o=o c} print o}' | sed -E 's/[[:space:]]*,[[:space:]]*/,/g; s/^[[:space:]]*([^[:space:]]+).*/\1/')"
            IFS=',' read -ra _ps <<< "$who"
            for p in "${_ps[@]}"; do
                p="${p//$'\x01'/ }"
                case "$p" in
                    '!'*|ALL) ;;
                    '#'[0-9]*) getent passwd "${p#\#}" >/dev/null 2>&1 || miss+=("$p") ;;
                    %:*|%*) getent group "${p#%}" >/dev/null 2>&1 || getent group "${p#%:}" >/dev/null 2>&1 || miss+=("$p") ;;
                    *) [[ "$p" =~ ^[A-Z][A-Z0-9_]*$ ]] || getent passwd "$p" >/dev/null 2>&1 || miss+=("$p") ;;
                esac
            done
        done < <(awk 'buf == "" && /^[[:space:]]*#/ && !/^[[:space:]]*#[0-9]+([[:space:],]|$)/ { print; next } { if (sub(/\\$/, "")) { buf = buf $0; next } print buf $0; buf = "" }' "$f")
    done < <(sudoers_list)
    out sudo_nopasswd "$(IFS=';'; echo "${nopw[*]:-}")"
    out sudo_missing "$(printf '%s\n' "${miss[@]:-}" | joined)"
}

collect() {
    export LC_ALL=C
    local sshd home e f u d n v ports state targets src
    sshd="$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd)"
    out begin 1
    out os "$( ( . /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown}" ) )"
    out users "$(awk -F: '$3>=1000 && $3<65534 {print $1}' /etc/passwd | joined)"
    if id "$ADMIN" >/dev/null 2>&1; then
        out admin_uid "$(id -u "$ADMIN")"
        out admin_groups "$(id -nG "$ADMIN" | tr ' ' '\n' | joined)"
        home="$(getent passwd "$ADMIN" | cut -d: -f6)"
    else
        out admin_uid ""; out admin_groups ""; home=""
    fi
    e="$("$sshd" -T -C "user=$ADMIN,host=fleet-check,addr=$(inside_ip)" 2>/dev/null || true)"
    out sshd_in "$(sshd_class "$e" "$(inside_ip)")"
    e="$("$sshd" -T -C "user=$ADMIN,host=fleet-check,addr=$(outside_ip)" 2>/dev/null || true)"
    out sshd_out "$(sshd_class "$e" "$(outside_ip)")"
    collect_sudo
    v="$(systemctl is-active sssd 2>/dev/null | head -1 || true)"; out sssd "${v:-unknown}"
    v="$(awk -F= '/^[[:space:]]*simple_allow_groups[[:space:]]*=/{print $2; exit}' /etc/sssd/sssd.conf 2>/dev/null || true)"
    out allow_groups "$(tr ',' '\n' <<< "$v" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | tr '[:upper:]' '[:lower:]' | joined)"
    local mnts=() ok=() miss=() m
    mapfile -t mnts < <(awk '$0=="# BEGIN nas-folders"{p=1;next} $0=="# END nas-folders"{p=0} p && !/^#/ && NF>=2 {print $2}' /etc/fstab 2>/dev/null)
    if [ ${#mnts[@]} -gt 0 ]; then
        for m in "${mnts[@]}"; do
            timeout 10 ls "$m" >/dev/null 2>&1 || true
            if findmnt -n -T "$m" -t nfs4,nfs >/dev/null 2>&1; then ok+=("$m"); else miss+=("$m"); fi
        done
        out mounts "$(printf '%s\n' "${ok[@]:-}" | joined)"
        out mounts_missing "$(printf '%s\n' "${miss[@]:-}" | joined)"
    else
        out mounts "$(findmnt -n -t nfs,nfs4 -o TARGET 2>/dev/null | joined || true)"
        out mounts_missing ""
    fi
    state="$(systemctl is-active rsyslog 2>/dev/null | head -1 || true)"
    targets="$(cat /etc/rsyslog.conf /etc/rsyslog.d/*.conf 2>/dev/null | grep -v '^[[:space:]]*#' \
        | sed -nE 's/.*target="([^"]+)".*/\1/p; s/^[^#]*[[:space:]]@@?\(?[a-z]*\)?([A-Za-z0-9._-]+).*/\1/p' | joined || true)"
    out rsyslog "${state:-unknown}${targets:+ $targets}"
    src="$(chronyc -n sources 2>/dev/null | awk '/^\^[*+]/{print $2}' | joined || true)"
    if [ -n "$src" ]; then out time "chrony $src"
    else
        src="$(timedatectl show-timesync -p ServerName --value 2>/dev/null || true)"
        if [ -n "$src" ]; then out time "timesyncd $src"; else out time ""; fi
    fi
    ports="$(ss -ltnH 2>/dev/null | awk '{n=split($4,a,":"); print a[n]}' | grep -xE '9100|9101|9400|9835' | joined || true)"
    out exporters "$ports"
    out failed "$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | joined || true)"
    v=""
    for f in /etc/subuid /etc/subgid; do
        [ -f "$f" ] || continue
        while IFS=: read -r u _; do
            [ -n "$u" ] || continue
            getent passwd "$u" >/dev/null 2>&1 || v="${v:+$v,}$f:$u"
        done < "$f"
    done
    out subid_orphans "$v"
    v=""
    for d in /home/*/; do
        [ -d "$d" ] || continue
        d="${d%/}"; n="${d##*/}"
        [ "$n" = lost+found ] && continue
        getent passwd "$n" >/dev/null 2>&1 && continue
        awk -F: -v d="$d" '$6==d{f=1} END{exit !f}' /etc/passwd && continue
        v="${v:+$v,}$d"
    done
    out home_orphans "$v"
    f="/etc/ssh/sshd_config.d/50-${ADMIN}.conf"
    out dropin_sha "$( [ -f "$f" ] && sha256sum "$f" | cut -c1-64 || true)"
    f="${home:+$home/.ssh/authorized_keys}"
    out keys_sha "$( [ -n "$f" ] && [ -f "$f" ] && sha256sum "$f" | cut -c1-64 || true)"
    out end 1
}

payload() {
    declare -p ADMIN SUBNET
    declare -f ip2int int2ip subnet_mask inside_ip outside_ip out joined glob_re glob_match host_match user_match any_user any_group vals sshd_class sudoers_list collect_sudo collect
    echo collect
}

pass_prompt() {
    local m="FLEET:" cur="" c
    while IFS= read -r -d '' -n1 c; do
        [ "$c" = $'\r' ] && continue
        cur+="$c"
        if [ "$cur" = "$m" ]; then printf '%s' "$m"; exec tr -d '\r'; fi
        [[ "$m" == "$cur"* ]] || { printf '%s' "$cur" >&2; cur=""; }
    done
    printf '%s' "$cur" >&2
}

load_multi() {
    ! declare -F mh_run >/dev/null || return 0
    export MH_NAME=fleet
    . "$(dirname -- "${BASH_SOURCE[0]}")/multi.sh"
}

SSH=()
fetch() {
    local t="$1" uid b64 remote
    uid="$(ssh "${SSH[@]}" -- "$t" 'id -u' </dev/null)" || return 255
    if [ "$uid" = 0 ]; then
        payload | ssh "${SSH[@]}" -- "$t" bash -s
        return
    fi
    b64="$(payload | base64 -w0)"
    remote="sudo bash -c \"\$(printf %s $b64 | base64 -d)\""
    if [ -t 0 ] && [ -t 2 ]; then
        echo "==> ${t}:由目標的 sudo 詢問密碼" >&2
        ssh -t "${SSH[@]}" -- "$t" "$remote" | pass_prompt
    else
        ssh "${SSH[@]}" -- "$t" "$remote" </dev/null
    fi
}

fetch_uid() {
    ssh -o BatchMode=yes "${SSH[@]}" -- "${TARGET[$1]}" 'id -u' </dev/null > "$MH_OUT" || return 69
}

fetch_many() {
    local t="${TARGET[$1]}" remote rc=0
    if [ "${FUID[$1]}" = 0 ]; then
        payload | ssh -o BatchMode=yes "${SSH[@]}" -- "$t" bash -s > "$MH_OUT" || rc=$?
    else
        remote="bash -c \"\$(printf %s $({ echo 'exec </dev/null'; payload; } | base64 -w0) | base64 -d)\""
        if [ -n "$SUDO_PW" ]; then
            printf '%s\n' "$SUDO_PW" | ssh -o BatchMode=yes "${SSH[@]}" -- "$t" "sudo -S -k -p '' $remote" > "$MH_OUT" || rc=$?
        else
            ssh -o BatchMode=yes "${SSH[@]}" -- "$t" "sudo $remote" </dev/null > "$MH_OUT" || rc=$?
        fi
    fi
    [ "$rc" -ne 255 ] || return 69
    if [ "$rc" -eq 1 ] && [ -n "$SUDO_PW" ] && [ "${FUID[$1]}" != 0 ] && ! grep -q '^FLEET:' "$MH_OUT"; then return 77; fi
    return "$rc"
}

note_states() {
    local h
    for h in "$@"; do STATE["$h"]="${MH_STATE[$h]}" RCS["$h"]="${MH_RC[$h]}" SECS["$h"]="${MH_SEC[$h]}"; done
}

collect_many() {
    local h rc=0 ready=() need=()
    declare -gA MH_TARGET=()
    for h in "${LIST[@]}"; do MH_TARGET["$h"]="${TARGET[$h]}"; done
    mh_run --jobs "$JOBS" -- fetch_uid "${LIST[@]}" || rc=$?
    [ "$rc" -le 1 ] || exit "$rc"
    note_states "${LIST[@]}"
    for h in "${LIST[@]}"; do
        [ "${STATE[$h]}" = ok ] || continue
        FUID["$h"]="$(tail -1 "$(mh_out "$h")")"
        if [ "${FUID[$h]}" = 0 ]; then ready+=("$h"); else need+=("$h"); fi
    done
    if [ ${#need[@]} -gt 0 ] && [ -t 0 ] && [ -t 2 ]; then
        unset mh_value mh_part
        mh_ask_password SUDO_PW 'sudo 密碼(所有主機共用):' || exit $?
        rc=0
        check_sudo_password "$SUDO_PW" ssh -o BatchMode=yes "${SSH[@]}" -- "${need[@]}" || rc=$?
        [ "$rc" -le 1 ] || exit "$rc"
        if [ "$rc" -eq 1 ]; then note_states "${need[@]}"; need=(); fi
    fi
    ready+=("${need[@]}")
    [ ${#ready[@]} -gt 0 ] || return 0
    rc=0
    mh_run --jobs "$JOBS" -- fetch_many "${ready[@]}" || rc=$?
    SUDO_PW=""
    [ "$rc" -le 1 ] || exit "$rc"
    note_states "${ready[@]}"
}

declare -A V=() BAD=() HOSTCLASS=() SEENH=() TARGET=() FUID=() STATE=() RCS=() SECS=() SPEC=() MH_TARGET=()
declare +x SUDO_PW=""
LIST=()
DEVS=()
UNREACH=0

dev() { DEVS+=("- $1:$2"); BAD["$1"]=$(( ${BAD[$1]:-0} + 1 )); }
val() { printf '%s' "${V[$1|$2]:-}"; }
norm() { tr ',' '\n' <<< "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | tr '[:upper:]' '[:lower:]' | joined; }
cell() { local s="${1:-}"; s="${s//|/\\|}"; printf '%s' "${s:--}"; }

NAS_SET=","
is_nas() { [[ "$NAS_SET" == *",$1,"* ]]; }
any_nas() { local x; IFS=',' read -ra _xs <<< "$1"; for x in "${_xs[@]}"; do is_nas "$x" && return 0; done; return 1; }
all_nas() { local x; IFS=',' read -ra _xs <<< "$1"; [ ${#_xs[@]} -gt 0 ] || return 1; for x in "${_xs[@]}"; do is_nas "$x" || return 1; done; }

expect_allow() {
    local c="${HOSTCLASS[$1]:-}"
    if [ -n "$c" ]; then
        [ -n "${C[CLASS_${c}_ALLOW]:-}" ] || die "設定檔沒有類別 ${c}(CLASS_${c}_ALLOW)"
        printf '%s' "${C[CLASS_${c}_ALLOW]}"
    else
        printf '%s' "$ALLOW"
    fi
}

check_host() {
    local h="$1" u extra=() want have t
    IFS=',' read -ra _us <<< "$(val "$h" users)"
    for u in "${_us[@]}"; do
        [ -n "$u" ] && [ "$u" != "$ADMIN" ] || continue
        [[ ",$IGNORE," == *",$u,"* ]] && continue
        extra+=("$u")
    done
    [ ${#extra[@]} -eq 0 ] || dev "$h" "多出本機帳號 $(IFS=,; echo "${extra[*]}")(uid≥1000)"
    [ -n "$(val "$h" admin_uid)" ] || dev "$h" "沒有管理帳號 $ADMIN"
    [ "$(val "$h" sshd_in)" = publickey ] || dev "$h" "網段內 sshd 對 $ADMIN 不是只接受 key($(val "$h" sshd_in))"
    [ "$(val "$h" sshd_out)" = deny ] || dev "$h" "網段外的連線沒有拒絕 $ADMIN($(val "$h" sshd_out))"
    [ -z "$(val "$h" sudo_nopasswd)" ] || dev "$h" "sudoers 有 NOPASSWD 或 !authenticate:$(val "$h" sudo_nopasswd)"
    [ -z "$(val "$h" sudo_missing)" ] || dev "$h" "sudoers 指向不存在的帳號或群組:$(val "$h" sudo_missing)"
    [ "$(val "$h" sssd)" = active ] || dev "$h" "sssd 不是 active($(val "$h" sssd))"
    want="$(expect_allow "$h")"
    if [ -n "$want" ]; then
        have="$(val "$h" allow_groups)"
        [ "$have" = "$(norm "$want")" ] || dev "$h" "可登入群組是 ${have:-<沒有設定>},應該是 $(norm "$want")"
    fi
    [ -n "$(val "$h" mounts)" ] || dev "$h" "沒有掛載 NAS 資料夾"
    [ -z "$(val "$h" mounts_missing)" ] || dev "$h" "fstab 有但沒有掛載的 NAS 資料夾:$(val "$h" mounts_missing)"
    t="$(val "$h" rsyslog)"
    if [ "${t%% *}" != active ]; then dev "$h" "rsyslog 不是 active(${t%% *})"
    elif [ "$t" = active ]; then dev "$h" "沒有 syslog 轉送設定"
    elif [ -n "$NAS" ] && ! any_nas "${t#* }"; then dev "$h" "syslog 轉送到 ${t#* },不是 NAS($NAS)"; fi
    t="$(val "$h" time)"
    if [ -z "$t" ]; then dev "$h" "沒有校時來源"
    elif [ -n "$NAS" ] && ! all_nas "${t#* }"; then dev "$h" "校時來源是 ${t#* },不是只有 NAS($NAS)"; fi
    [[ ",$(val "$h" exporters)," == *",9100,"* ]] || dev "$h" "node-exporter 9100 沒有在聽"
    [ -z "$(val "$h" failed)" ] || dev "$h" "有 failed units:$(val "$h" failed)"
    [ -z "$(val "$h" subid_orphans)" ] || dev "$h" "subuid/subgid 有不存在的帳號:$(val "$h" subid_orphans)"
    [ -z "$(val "$h" home_orphans)" ] || dev "$h" "不存在帳號的家目錄:$(val "$h" home_orphans)"
    [ -n "$(val "$h" dropin_sha)" ] || dev "$h" "沒有 sshd drop-in /etc/ssh/sshd_config.d/50-${ADMIN}.conf"
    [ -n "$(val "$h" keys_sha)" ] || dev "$h" "$ADMIN 沒有 authorized_keys"
}

cross_hash() {
    local key="$1" label="$2" h v top="" best=0 n
    declare -A cnt=()
    for h in "${LIST[@]}"; do v="$(val "$h" "$key")"; [ -n "$v" ] && cnt["$v"]=$(( ${cnt[$v]:-0} + 1 )); done
    [ ${#cnt[@]} -gt 1 ] || return 0
    for v in "${!cnt[@]}"; do
        n="${cnt[$v]}"
        if [ "$n" -gt "$best" ]; then best="$n"; top="$v"; elif [ "$n" -eq "$best" ]; then top=""; fi
    done
    for h in "${LIST[@]}"; do
        v="$(val "$h" "$key")"
        [ -n "$v" ] && [ "$v" != "$top" ] && dev "$h" "$label 和其他主機不同(${v:0:12}…)"
    done
    return 0
}

same_items() {
    local key label h v first n=0 lines=()
    local -a keys=(os users admin_uid admin_groups sshd_in sshd_out allow_groups mounts rsyslog time exporters dropin_sha keys_sha)
    local -A labels=([os]=OS [users]="本機帳號(uid≥1000)" [admin_uid]="管理帳號 uid" [admin_groups]="管理帳號群組"
        [sshd_in]="sshd 網段內" [sshd_out]="sshd 網段外" [allow_groups]="可登入群組" [mounts]="NAS 掛載"
        [rsyslog]="rsyslog 轉送" [time]="校時來源" [exporters]="exporter 埠"
        [dropin_sha]="sshd drop-in 50-${ADMIN}.conf sha256" [keys_sha]="${ADMIN} authorized_keys sha256")
    for h in "${LIST[@]}"; do [ -n "$(val "$h" end)" ] && n=$((n+1)); done
    [ "$n" -gt 0 ] || { echo "(沒有收集到資料)"; return; }
    for key in "${keys[@]}"; do
        first=""; label="${labels[$key]}"
        for h in "${LIST[@]}"; do
            [ -n "$(val "$h" end)" ] || continue
            v="$(val "$h" "$key")"
            [ -n "$v" ] || { first=""; break; }
            if [ -z "$first" ]; then first="$v"; elif [ "$v" != "$first" ]; then first=""; break; fi
        done
        [ -z "$first" ] || lines+=("- ${label}:\`${first}\`(${n}/${n})")
    done
    if [ ${#lines[@]} -eq 0 ]; then echo "(沒有每台都相同的項目)"; else printf '%s\n' "${lines[@]}"; fi
}

row() {
    local h="$1" sudo="" res="" st
    if [ -z "$(val "$h" end)" ]; then
        st="${V[$h|state]:-連不上}"
        printf '| %s | %s |%s\n' "$h" "$st" "$(printf ' |%.0s' $(seq 13))"
        return
    fi
    [ -z "$(val "$h" sudo_nopasswd)" ] || sudo="NOPASSWD"
    [ -z "$(val "$h" sudo_missing)" ] || sudo="${sudo:+$sudo;}不存在:$(val "$h" sudo_missing)"
    res="$(val "$h" subid_orphans)"; [ -z "$(val "$h" home_orphans)" ] || res="${res:+$res;}$(val "$h" home_orphans)"
    local cols=(
        "$(val "$h" os)" "$(val "$h" users)"
        "$( [ -n "$(val "$h" admin_uid)" ] && echo "$(val "$h" admin_uid) / $(val "$h" admin_groups)" || echo 沒有)"
        "$(val "$h" sshd_in) / $(val "$h" sshd_out)" "${sudo:-OK}"
        "$(val "$h" sssd) $(val "$h" allow_groups)" "$(val "$h" mounts)$( [ -z "$(val "$h" mounts_missing)" ] || echo " 沒有:$(val "$h" mounts_missing)")" "$(val "$h" rsyslog)" "$(val "$h" time)"
        "$(val "$h" exporters)" "$(val "$h" failed)" "${res:-無}"
        "$( [ "${BAD[$h]:-0}" -eq 0 ] && echo 對齊 || echo "偏差 ${BAD[$h]} 項")"
    )
    local c line="| $h |"
    for c in "${cols[@]}"; do line+=" $(cell "$c") |"; done
    printf '%s\n' "$line"
}

fleet() {
    local spec h c t raw rc target
    IFS=',' read -ra _hs <<< "$HOSTS"
    if [ -n "$HOSTS_FILE" ]; then
        load_multi
        mh_hosts_file "$HOSTS_FILE" || exit 1
        _hs+=("${MH_HOSTS[@]}")
    fi
    for spec in "${_hs[@]}"; do
        [ -n "$spec" ] || continue
        h="${spec%%:*}"; c=""; [[ "$spec" == *:* ]] && c="${spec#*:}"
        [[ "$h" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "主機名稱不合規則:$h"
        [ -z "${SEENH[$h]:-}" ] || die "主機重複:$h"
        SEENH["$h"]=1
        if [ -n "$c" ]; then
            [ -n "$CONFIG" ] || die "主機:類別 要搭配 --config"
            [[ "$c" =~ ^[a-z0-9]+$ ]] && [ -n "${C[CLASS_${c}_ALLOW]:-}" ] || die "設定檔沒有類別 ${c}(CLASS_${c}_ALLOW)"
            HOSTCLASS["$h"]="$c"
        fi
        target="${MH_TARGET[$spec]:-$spec}"
        [ "$target" != "$spec" ] || target="$h"
        [ -z "$LOGIN" ] || target="${target#*@}"
        TARGET["$h"]="${LOGIN:+$LOGIN@}$target"
        LIST+=("$h")
        # shellcheck disable=SC2034
        SPEC["$h"]="$spec $target"
    done
    [ ${#LIST[@]} -gt 0 ] || die "要給 --hosts"
    [ -z "$NAS" ] || NAS_SET=",$NAS,$(getent ahostsv4 "$NAS" 2>/dev/null | awk '{print $1}' | sort -u | paste -sd, -),"
    SSH=("${SSH_OPTS[@]}")
    [ -z "$IDENT" ] || SSH+=(-i "$IDENT" -o IdentitiesOnly=yes)
    SSH+=(-o ConnectTimeout=10)
    if [ "$DRY" -eq 1 ]; then
        for h in "${LIST[@]}"; do
            t="${TARGET[$h]}"
            echo "(dry-run) ssh ${SSH[*]} -- $t id -u"
            echo "(dry-run) root:收集腳本由 stdin 送給 ssh ${SSH[*]} -- $t bash -s;其他帳號:ssh ${SSH[*]} -- $t sudo bash -c <收集腳本>"
        done
        return 0
    fi
    if [ ${#LIST[@]} -gt 1 ]; then
        load_multi
        collect_many
    fi
    for h in "${LIST[@]}"; do
        t="${TARGET[$h]}"; rc=0
        if [ ${#LIST[@]} -gt 1 ]; then
            raw="$(cat -- "$(mh_out "$h")")"
        else
            echo "==> 收集 $t" >&2
            raw="$(fetch "$t")" || rc=$?
        fi
        while IFS= read -r line; do
            [[ "$line" =~ ^FLEET:([a-z_]+)=(.*)$ ]] && V["$h|${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
        done <<< "$raw"
        [ -n "$(val "$h" end)" ] && { STATE["$h"]=ok; continue; }
        UNREACH=1
        for c in "${!V[@]}"; do [[ "$c" != "$h|"* ]] || unset "V[$c]"; done
        case "${STATE[$h]:-}" in
            unreachable) V["$h|state"]="連不上" ;;
            auth)        V["$h|state"]="密碼錯誤或沒有 sudo 權限" ;;
            skipped)     V["$h|state"]="沒有收集,前面有主機密碼錯誤" ;;
            *)           if [ "$rc" -eq 255 ]; then V["$h|state"]="連不上"; else V["$h|state"]="收集失敗"; fi; STATE["$h"]=fail ;;
        esac
        DEVS+=("- $h:${V[$h|state]}")
    done
    for h in "${LIST[@]}"; do [ -z "$(val "$h" end)" ] || check_host "$h"; done
    cross_hash dropin_sha "sshd drop-in 50-${ADMIN}.conf 的 sha256"
    cross_hash keys_sha "${ADMIN} authorized_keys 的 sha256"

    echo "# 多台主機一致性稽核 $(date '+%F %T')"
    echo
    echo "管理帳號 \`$ADMIN\`,網段 \`$SUBNET\`,共 ${#LIST[@]} 台。"
    echo
    echo "## 總表"
    echo
    echo "| 主機 | OS | 本機帳號 uid≥1000 | 管理帳號 uid / 群組 | sshd 網段內 / 外 | sudo | sssd / 可登入群組 | NAS 掛載 | rsyslog 轉送 | 校時來源 | exporter | failed units | 殘留 | 結論 |"
    echo "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|"
    for h in "${LIST[@]}"; do row "$h"; done
    echo
    echo "## 每台都相同的項目"
    echo
    same_items
    echo
    echo "## 偏差清單"
    echo
    if [ ${#DEVS[@]} -eq 0 ]; then echo "沒有偏差"; else printf '%s\n' "${DEVS[@]}"; fi
    if [ ${#LIST[@]} -gt 1 ]; then
        # shellcheck disable=SC2034
        MH_ORDER=("${LIST[@]}")
        for h in "${LIST[@]}"; do
            MH_STATE["$h"]="${STATE[$h]}" MH_RC["$h"]="${RCS[$h]}" MH_SEC["$h"]="${SECS[$h]}"
            [ "${STATE[$h]}" != fail ] || [ "${RCS[$h]}" -ne 0 ] || MH_RC["$h"]=1
        done
        mh_summary >&2
        [ "$UNREACH" -eq 0 ] || retry_hosts --hosts-file "${ARGS[@]}" >&2
    fi
    [ "$UNREACH" -eq 0 ] || return 3
    [ ${#DEVS[@]} -eq 0 ] || return 2
    return 0
}

case "${1:-}" in
    here)
        shift; parse "$@"; load_config; check_args
        [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
        collect ;;
    -h|--help|help) usage 0 ;;
    "") usage ;;
    *)
        parse "$@"; load_config
        [ -n "$HOSTS$HOSTS_FILE" ] || die "要給 --hosts 或 --hosts-file"
        check_args
        rc=0; fleet || rc=$?
        exit "$rc" ;;
esac
