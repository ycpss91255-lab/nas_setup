#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
檢查新機器的設定,印出每一項的結果;有任何一項有問題時結束碼非零。只讀取,不修改
(syslog 會送出一筆測試訊息)。

用法(在目標機器上,用 root 執行):
  sudo bash verify.sh here  --admin NAME --subnet CIDR [選項]
  sudo bash verify.sh audit --admin NAME --subnet CIDR [--sudo-groups LIST]

  --name NAME          主機名稱
  --nas NAS            NAS 名稱或 IP(校時、NAS 資料夾的來源)
  --admin NAME         本機管理帳號
  --subnet CIDR        實驗室網段
  --sudo-groups LIST   可以 sudo 的 LDAP 群組,逗號分隔
  --allow-groups LIST  可以登入的 LDAP 群組,逗號分隔;sssd.conf 要完全相同
  --no-shared          這台不應該有共用資料夾
  --no-folders         這台不掛 NAS 資料夾(沒有 NAS 資料夾也算通過)
  --folders LIST       這台應該掛的 NAS 資料夾名稱,逗號分隔;缺少任何一個都列為問題
  --gpu-exporter       檢查 GPU exporter(NVIDIA 9835、Jetson 9101)
  --ldap-user NAME     用來檢查 LDAP 查詢的帳號(可省略)
  --ldap-ca            LDAP 要用 CA 驗證 NAS 憑證(ldap/install-ldap-ca.sh check)
  --docker MODE        remove(預設)= LDAP 帳號不能用 rootful docker,install = 舊做法(socket ACL),skip = 不檢查
  --rootless yes|no    yes(預設)= 用 ../ldap/install-rootless-docker.sh check 檢查(有 --ldap-user 時也檢查該帳號),
                       no = 這台不該有 rootless 設定
  --wifi-group NAME    Wi-Fi 用的 LDAP 群組,預設 lab-wifi;出現在任何主機權限都列為問題
  --device-group NAME  設備用的 LDAP 群組，預設留空不檢查。設定後出現在任何主機權限都列為問題
  --everyone-group NAME 所有 LDAP 帳號都有的群組,預設 Domain Users;出現在登入、sudo 權限列為問題
  --password-login-ok LIST owner 同意保留密碼 SSH 登入的本機帳號,逗號分隔;不列為問題,但會列出
  --skip LIST          不檢查的項目:hostname,admin,tailscale,timesync,apthold,language,ldap,folders,docker,dockergc,sysclean,rootless,syslog,hostaudit,monitor,audit

audit 只做安全檢查:
  - 有密碼、而且 SSH 接受密碼登入的本機帳號
  - sudoers(/etc/sudoers 與它 include 的檔案)裡不存在或不是管理用的帳號、群組(User_Alias 會展開)
  - NOPASSWD、Defaults !authenticate
  - sssd 每個網域都要用 access_provider = simple,且 simple_allow_groups 或 simple_allow_users 至少一份非空
  - Wi-Fi 群組或設備群組出現在 sssd simple_allow_groups、sshd AllowGroups、sudoers、docker socket 的 ACL
  - 所有 LDAP 帳號都有的群組出現在 sssd simple_allow_groups、sshd AllowGroups、sudoers
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NAME=""; NAS=""; ADMIN=""; SUBNET=""; SUDO_GROUPS=""; ALLOW_GROUPS=""; LDAP_USER=""; DOCKER=remove; ROOTLESS=yes; WIFI_GROUP="lab-wifi"; DEVICE_GROUP=""; EVERYONE_GROUP="Domain Users"; SKIP=","; NO_SHARED=0; NO_FOLDERS=0; FOLDERS=""; GPU_EXPORTER=0; PASSWORD_LOGIN_OK=","; LDAP_CA=0
SSHD="$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd)"
DOCKER_CONF="/etc/systemd/system/docker.socket.d/ldap-docker-access.conf"
FSTAB_BEGIN="# BEGIN nas-folders"
FSTAB_END="# END nas-folders"
PASS=0; FAIL=0

parse() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --name)        NAME="${2:?}"; shift 2 ;;
            --nas)         NAS="${2:?}"; shift 2 ;;
            --admin)       ADMIN="${2:?}"; shift 2 ;;
            --subnet)      SUBNET="${2:?}"; shift 2 ;;
            --sudo-groups) SUDO_GROUPS="${2:-}"; shift 2 ;;
            --allow-groups) ALLOW_GROUPS="${2:-}"; shift 2 ;;
            --no-shared)   NO_SHARED=1; shift ;;
            --no-folders)  NO_FOLDERS=1; shift ;;
            --folders)     FOLDERS="${2:-}"; shift 2 ;;
            --gpu-exporter) GPU_EXPORTER=1; shift ;;
            --ldap-user)   LDAP_USER="${2:?}"; shift 2 ;;
            --ldap-ca)     LDAP_CA=1; shift ;;
            --docker)      DOCKER="${2:?}"; shift 2 ;;
            --rootless)    ROOTLESS="${2:?}"; shift 2 ;;
            --wifi-group)  WIFI_GROUP="${2:?}"; shift 2 ;;
            --device-group) DEVICE_GROUP="${2:-}"; shift 2 ;;
            --everyone-group) EVERYONE_GROUP="${2:-}"; shift 2 ;;
            --password-login-ok) PASSWORD_LOGIN_OK=",${2:-},"; shift 2 ;;
            --skip)        SKIP=",${2:-},"; shift 2 ;;
            -h|--help)     usage 0 ;;
            *)             die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    [[ "$ADMIN" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "要給 --admin"
    [[ "$SUBNET" =~ ^[0-9.]+/[0-9]+$ ]] || die "要給 --subnet(CIDR)"
    case "$DOCKER" in install|remove|skip) ;; *) die "--docker 只能是 install、remove、skip" ;; esac
    case "$ROOTLESS" in yes|no) ;; *) die "--rootless 只能是 yes、no" ;; esac
}

ok() { echo "  OK   $*"; PASS=$((PASS+1)); }
ng() { echo "  NG   $*"; FAIL=$((FAIL+1)); }
skipped() { [[ "$SKIP" == *",$1,"* ]]; }
result() { local out rc=0; out="$("$@" 2>&1)" || rc=$?; echo "$out" | tail -1; return "$rc"; }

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

audit_password_ssh() {
    local u hash shell eff found=0 kept=0 addr
    while IFS=: read -r u _ _ _ _ _ shell; do
        case "$shell" in ""|*/nologin|*/false|*/sync) continue ;; esac
        hash="$(awk -F: -v u="$u" '$1==u{print $2}' /etc/shadow 2>/dev/null)"
        case "$hash" in ""|'!'*|'*'*) continue ;; esac
        for addr in "$(inside_ip)" "$(outside_ip)"; do
            eff="$("$SSHD" -T -C "user=$u,host=onboard-check,addr=$addr" 2>/dev/null)" || { ng "sshd -T 失敗,無法檢查 $u"; found=1; break; }
            grep -qx 'authenticationmethods any' <<< "$eff" || continue
            grep -Eq "^denyusers( .*)? ${u}( |$)" <<< "$eff" && continue
            if [ "$u" = root ] && ! grep -qx 'permitrootlogin yes' <<< "$eff"; then continue; fi
            if grep -Eqx '(passwordauthentication|kbdinteractiveauthentication) yes' <<< "$eff"; then
                if [[ "$PASSWORD_LOGIN_OK" == *",$u,"* ]]; then ok "本機帳號 $u 可以用密碼 SSH 登入(設定為 owner 同意保留)"; kept=1; break; fi
                ng "本機帳號 $u 有密碼,SSH 從 $addr 也接受密碼登入"; found=1; break
            fi
        done
    done < /etc/passwd
    [ "$found" -eq 1 ] || [ "$kept" -eq 1 ] || ok "沒有可以用密碼 SSH 登入的本機帳號"
}

SEEN=","
sudoers_walk() {
    local f="$1" depth="${2:-0}" line p d g
    [ -f "$f" ] || return 0
    [[ "$SEEN" == *",$f,"* ]] && return 0
    [ "$depth" -lt 8 ] || return 0
    SEEN="${SEEN}${f},"
    echo "$f"
    while IFS= read -r line; do
        if [[ "$line" =~ ^[[:space:]]*[@#]include[[:space:]]+(.+)$ ]]; then
            p="${BASH_REMATCH[1]}"; p="${p%"${p##*[![:space:]]}"}"; p="${p#\"}"; p="${p%\"}"
            [[ "$p" == /* ]] || p="$(dirname "$f")/$p"
            sudoers_walk "$p" $((depth+1))
        elif [[ "$line" =~ ^[[:space:]]*[@#]includedir[[:space:]]+(.+)$ ]]; then
            d="${BASH_REMATCH[1]}"; d="${d%"${d##*[![:space:]]}"}"; d="${d#\"}"; d="${d%\"}"
            [[ "$d" == /* ]] || d="$(dirname "$f")/$d"
            for g in "$d"/*; do
                [ -f "$g" ] || continue
                case "$(basename "$g")" in *.*|*~|README) continue ;; esac
                sudoers_walk "$g" $((depth+1))
            done
        fi
    done < "$f"
}

sudoers_files() { SEEN=","; sudoers_walk /etc/sudoers; }

sudo_group_allowed() {
    local g="${1,,}" x
    [ "$g" = sudo ] && return 0
    IFS=',' read -ra _gs <<< "$SUDO_GROUPS"
    for x in "${_gs[@]}"; do [ "${x,,}" = "$g" ] && return 0; done
    return 1
}

sudoers_lines() { awk '{ if (sub(/\\$/, "")) { buf = buf $0; next } print buf $0; buf = "" }' "$1"; }

declare -A UALIAS=()
collect_aliases() {
    local f line def name members
    while IFS= read -r f; do
        while IFS= read -r line; do
            [[ "$line" =~ ^[[:space:]]*User_Alias[[:space:]]+(.*)$ ]] || continue
            IFS=':' read -ra _defs <<< "${BASH_REMATCH[1]}"
            for def in "${_defs[@]}"; do
                name="$(sed -E 's/^[[:space:]]*([A-Z0-9_]+)[[:space:]]*=.*/\1/' <<< "$def")"
                members="$(sed -E 's/^[^=]*=[[:space:]]*//; s/[[:space:]]//g' <<< "$def")"
                [ -n "$name" ] && UALIAS["$name"]="$members"
            done
        done < <(sudoers_lines "$f")
    done < <(sudoers_files)
}

check_principal() {
    local f="$1" p="$2" depth="${3:-0}" g m
    [[ "$p" != '!'* ]] || return 0
    if [ -n "${UALIAS[$p]+x}" ] && [ "$depth" -lt 4 ]; then
        IFS=',' read -ra _ms <<< "${UALIAS[$p]}"
        for m in "${_ms[@]}"; do check_principal "$f" "$m" $((depth+1)) || return 1; done
        return 0
    fi
    case "$p" in
        %admin) getent group admin >/dev/null || return 0; ng "$f:%admin 不是管理用的群組"; return 1 ;;
        %:*|%*)
            g="${p#%}"; g="${g#:}"
            if ! sudo_group_allowed "$g"; then ng "$f:$p 不是管理用的群組"; return 1
            elif ! getent group "$g" >/dev/null; then ng "$f:$p 群組不存在"; return 1; fi ;;
        root) ;;
        "$ADMIN") id "$ADMIN" >/dev/null 2>&1 || { ng "$f:$p 帳號不存在"; return 1; } ;;
        *)
            if getent passwd "$p" >/dev/null; then ng "$f:$p 不是管理帳號"; else ng "$f:$p 帳號不存在"; fi
            return 1 ;;
    esac
}

audit_sudoers() {
    local f line who p found=0
    UALIAS=(); collect_aliases
    while IFS= read -r f; do
        while IFS= read -r line; do
            if [[ "$line" =~ ^[[:space:]]*Defaults ]]; then
                [[ "$line" == *'!authenticate'* ]] && { ng "$f:Defaults !authenticate(sudo 不用密碼):$line"; found=1; }
                continue
            fi
            [[ "$line" =~ ^[[:space:]]*($|#|@include|(User|Runas|Host|Cmnd)_Alias[[:space:]]) ]] && continue
            [[ "$line" == *NOPASSWD* ]] && { ng "$f:NOPASSWD:$line"; found=1; }
            who="$(sed -E 's/\\ /\x01/g; s/^[[:space:]]*([^[:space:]]+).*/\1/' <<< "$line")"
            IFS=',' read -ra _ps <<< "$who"
            for p in "${_ps[@]}"; do
                p="${p//$'\x01'/ }"
                check_principal "$f" "$p" || found=1
            done
        done < <(sudoers_lines "$f")
    done < <(sudoers_files)
    [ "$found" -eq 1 ] || ok "sudoers 只有 root、${ADMIN} 與管理用的群組,沒有 NOPASSWD"
}

sssd_domains() {
    local LC_ALL=C f
    local -a files=(/etc/sssd/sssd.conf)
    [ -r /etc/sssd/sssd.conf ] || return 0
    while IFS= read -r f; do files+=("$f"); done < <(find /etc/sssd/conf.d -maxdepth 1 -type f -name '[!.]*.conf' \
        -user root -group root -perm -0400 ! -perm /7077 2>/dev/null | sort)
    awk '
        function trim(s) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); return s }
        FNR == 1 { section = "" }
        /^[[:space:]]*[#;]/ { next }
        /^[[:space:]]*\[/ {
            section = $0
            sub(/^[[:space:]]*\[[[:space:]]*/, "", section)
            sub(/[[:space:]]*\].*$/, "", section)
            if (section ~ /^domain\/[^\/]+$/) { if (!(section in domains)) order[++n] = section; domains[section] = 1 }
            next
        }
        section in domains && (pos = index($0, "=")) {
            key = tolower(trim(substr($0, 1, pos - 1)))
            value[section,key] = trim(substr($0, pos + 1))
        }
        END {
            for (i = 1; i <= n; i++) { d = order[i]
                printf "%s\034%s\034%s\034%s\n", d, value[d,"access_provider"], value[d,"simple_allow_groups"], value[d,"simple_allow_users"]
            }
        }' "${files[@]}"
}

audit_login_allowlist() {
    local domain provider groups users found=0 count=0
    [ -r /etc/sssd/sssd.conf ] || return 0
    while IFS=$'\034' read -r domain provider groups users; do
        count=$((count + 1))
        if [[ ${provider,,} != simple ]]; then
            ng "sssd $domain 的 access_provider 應為 simple，目前為 ${provider:-未設定}"
            found=1
        elif [[ ! $groups$users =~ [^,[:space:]] ]]; then
            ng "sssd $domain 的 simple_allow_groups 和 simple_allow_users 都是空的"
            found=1
        fi
    done < <(sssd_domains)
    [ "$count" -gt 0 ] || { ng "sssd 的設定讀不到任何網域"; found=1; }
    [ "$found" -eq 1 ] || ok "sssd 每個網域都用 simple 限制登入帳號或群組"
}

group_in_list() {
    local x
    IFS=',' read -ra _lx <<< "$1"
    for x in "${_lx[@]}"; do
        x="${x#"${x%%[![:space:]]*}"}"; x="${x%"${x##*[![:space:]]}"}"; x="${x//\"/}"
        [ "${x,,}" = "${2,,}" ] && return 0
        x="${x%%@*}"
        [ "${x,,}" = "${2,,}" ] && return 0
        [ -n "$3" ] && [ "$x" = "$3" ] && return 0
    done
    return 1
}

sshd_config_groups() {
    local file directive item path IFS=
    file="$(realpath -e -- "$1" 2>/dev/null)" || return 0
    [[ -f $file && -r $file && ! ${seen[$file]+yes} ]] || return 0
    seen[$file]=1
    while IFS=' ' read -r directive item; do
        if [ "$directive" = allowgroups ]; then
            printf '%s\n' "$item"
        else
            [[ $item == /* ]] || item="/etc/ssh/$item"
            for path in $item; do
                sshd_config_groups "$path"
            done
        fi
    done < <(awk '
        {
            sub(/#.*/, "")
            sub(/^[[:space:]]+/, "")
            if (!match(tolower($0), /^(allowgroups|include)[[:space:]=]/)) next
            key = tolower(substr($0, 1, RLENGTH - 1))
            sub(/^[^[:space:]=]+[[:space:]]*=?[[:space:]]*/, "")
            while (match($0, /"[^"]*"|[^"[:space:]]+/)) {
                item = substr($0, RSTART, RLENGTH)
                gsub(/"/, "", item)
                if (item != "") print key, item
                $0 = substr($0, RSTART + RLENGTH)
            }
        }' "$file")
}

sshd_groups() {
    local -A seen=()
    sshd_config_groups /etc/ssh/sshd_config
    "$SSHD" -T 2>/dev/null | sed -nE 's/^allowgroups[[:space:]]+//Ip' || true
}

group_matches_sshd() {
    local pattern="${1,,}"
    [[ $pattern != !* ]] || return 1
    [ -n "$3" ] && [ "$1" = "$3" ] && return 0
    pattern="$(sed 's/[][\.^$+(){}|]/\\&/g; s/\*/.*/g; s/?/./g' <<< "$pattern")"
    [[ ${2,,} =~ ^${pattern}$ ]]
}

group_in_sudoers_line() {
    local v="${1%%##*}" w="${2,,}"
    [[ $v == *=* ]] || return 1
    if [[ $v =~ ^[[:space:]]*User_Alias[[:space:]] ]]; then
        v="$(sed -E 's/^[[:space:]]*User_Alias[[:space:]]+//; s/(^|:)[[:space:]]*[A-Z][A-Z0-9_]*[[:space:]]*=/ /g' <<< "$v")"
    else
        v="${v%%=*}"
    fi
    v="$(sed -E 's/#([^0-9].*)?$//; s/\\ / /g; s/"//g; s/![[:space:]]+/!/g; s/!!//g; s/,/ /g; s/[[:space:]]+/ /g' <<< "$v")"
    v=" ${v,,} "
    [[ "$v" == *" %${w} "* || "$v" == *" %:${w} "* ]] && return 0
    [ -n "$3" ] && [[ "$v" == *" %#$3 "* || "$v" == *" %:#$3 "* ]]
}

audit_group_absent() {
    local w="$1" label="$2" docker="$3" gid="" found=0 f line v sock=/var/run/docker.sock
    [ -n "$w" ] || return 0
    gid="$(getent group "$w" 2>/dev/null | cut -d: -f3 || true)"
    while IFS=$'\034' read -r _ _ v _; do
        if group_in_list "$v" "$w" "$gid"; then
            ng "${label} ${w} 在 sssd 的 simple_allow_groups"; found=1
        fi
    done < <(sssd_domains)
    while IFS= read -r v; do
        if group_matches_sshd "$v" "$w" "$gid"; then
            ng "${label} ${w} 在 sshd 的 AllowGroups"; found=1; break
        fi
    done < <(sshd_groups)
    while IFS= read -r f; do
        while IFS= read -r line; do
            [[ "$line" =~ ^[[:space:]]*($|#[^0-9]|#$|Defaults|@include|(Runas|Host|Cmnd)_Alias[[:space:]]) ]] && continue
            if group_in_sudoers_line "$line" "$w" "$gid"; then
                ng "${label} ${w} 在 sudoers(${f})"; found=1
            fi
        done < <(sudoers_lines "$f")
    done < <(sudoers_files)
    if [ "$docker" = 1 ] && { [ -e "$sock" ] || command -v getfacl >/dev/null 2>&1; }; then
        if { [ -n "$gid" ] && getfacl -pn "$sock" 2>/dev/null | grep -q "^group:${gid}:"; } \
            || getfacl -p "$sock" 2>/dev/null | grep -iqF "group:${w}:"; then
            ng "${label} ${w} 在 docker socket 的 ACL"; found=1
        fi
    fi
    [ "$found" -eq 1 ] && return 0
    if [ "$docker" = 1 ]; then ok "${label} ${w} 沒有主機登入、sudo、docker 權限"
    else ok "${label} ${w} 沒有主機登入、sudo 權限"; fi
}

audit_wifi_group() {
    audit_group_absent "$WIFI_GROUP" "Wi-Fi 群組" 1
    audit_group_absent "$DEVICE_GROUP" "設備群組" 1
    [ "${EVERYONE_GROUP,,}" = "${WIFI_GROUP,,}" ] || audit_group_absent "$EVERYONE_GROUP" "所有 LDAP 帳號都有的群組" 0
}

audit() { audit_password_ssh; audit_sudoers; audit_login_allowlist; audit_wifi_group; }

norm_groups() { tr ',' '\n' <<< "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^$' | tr '[:upper:]' '[:lower:]' | sort -u | paste -sd, -; }

check_program() {
    local installed="$1" label="$2"; shift 2
    [ -e "$installed" ] || return 0
    if "$@" 2>/dev/null | cmp -s - "$installed"; then ok "${label}和 repo 版本相同"
    else ng "${label}($installed)和 repo 版本不同,要重跑安裝"; fi
}

check_ldap() {
    systemctl is-active --quiet sssd 2>/dev/null && ok "sssd 執行中" || ng "sssd 沒有在執行"
    local d st have first
    if command -v sssctl >/dev/null 2>&1; then
        d="$(sssctl domain-list 2>/dev/null | head -1 || true)"
        if [ -n "$d" ]; then
            st="$(sssctl domain-status -o "$d" 2>/dev/null || true)"
            if grep -qi 'offline' <<< "$st"; then ng "LDAP 網域 $d 離線"; fi
        fi
    fi
    if [ -n "$ALLOW_GROUPS" ]; then
        IFS=$'\034' read -r _ _ have _ < <(sssd_domains) || true
        if [ "$(norm_groups "$have")" = "$(norm_groups "$ALLOW_GROUPS")" ]; then ok "可登入群組是 ${ALLOW_GROUPS}"
        else ng "可登入群組是 ${have:-<沒有設定>},應該是 ${ALLOW_GROUPS}"; fi
        first="${ALLOW_GROUPS%%,*}"
        getent group "$first" >/dev/null 2>&1 && ok "查得到 LDAP 群組 $first" || ng "查不到 LDAP 群組 $first"
    fi
    [ -z "$LDAP_USER" ] || { getent passwd "$LDAP_USER" >/dev/null && ok "查得到 LDAP 帳號 $LDAP_USER" || ng "查不到 LDAP 帳號 $LDAP_USER"; }
    if [ "$LDAP_CA" -eq 1 ]; then r="$(result bash "$DIR/../ldap/install-ldap-ca.sh" check)" && ok "$r" || ng "$r"; fi
    check_program /usr/local/sbin/ldap-offline-key-check "SSH 公鑰的離線檢查程式" \
        bash -c 'source "$1"; key_check_content' _ "$DIR/../ldap/install-sssd-ldap.sh"
}

addrs() { { getent ahosts "$1" 2>/dev/null || true; } | awk '{print $1}' | sort -u; }

check_folders() {
    local m src f want host host_ips nas_ips live live_src live_addr nas="" any=0 have=","
    if [ -n "$NAS" ]; then nas="$(ssh -G "$NAS" 2>/dev/null | awk '$1=="hostname"{print $2; exit}')" || true; nas="${nas:-$NAS}"; fi
    while read -r m src; do
        any=1
        [ "$m" != "/mnt/nas/${src##*:/}" ] || have+="${src##*:/},"
        ls "$m" >/dev/null 2>&1 || true
        host="${src%%:/*}"; host_ips="$(addrs "$host")"; nas_ips="$host_ips"
        [ -z "$nas" ] || [ "$host" = "$nas" ] || nas_ips="$(addrs "$nas")"
        live="$(findmnt -rn -M "$m" -t nfs4,nfs -o SOURCE,OPTIONS 2>/dev/null | tail -1)" || true
        live_src="${live%% *}"
        live_addr="$(tr ', ' '\n\n' <<< "$live" | sed -n 's/^addr=//p')"
        if [ -z "$live" ]; then ng "沒有掛載 $m"
        elif [ -z "$host_ips" ] || [ -z "$nas_ips" ]; then ng "查不到 $([ -z "$host_ips" ] && echo "$host" || echo "$nas") 的位址,無法核對 $m 的來源"
        elif ! grep -qxFf <(echo "$nas_ips") <<< "$host_ips"; then ng "/etc/fstab 的 $m 來源是 $host,不是設定的 NAS $nas"
        elif [ "${live_src#*:}" = "${src#*:}" ] && grep -qxF -- "$live_addr" <<< "$host_ips" && grep -qxF -- "$live_addr" <<< "$nas_ips"; then ok "已掛載 $m"
        else ng "$m 實際掛載的是 $live_src($live_addr),和 /etc/fstab 的 $src 或設定的 NAS 不同"; fi
    done < <(awk -v b="$FSTAB_BEGIN" -v e="$FSTAB_END" 'index($0,b)==1{p=1;next} index($0,e)==1{p=0} p && !/^#/ {print $2, $1}' /etc/fstab)
    IFS=, read -ra want <<< "$FOLDERS"
    for f in "${want[@]}"; do [[ "$have" == *",$f,"* ]] || ng "/etc/fstab 沒有 NAS 資料夾 $f"; done
    if [ "$NO_FOLDERS" -eq 1 ]; then
        [ "$any" -eq 0 ] && ok "這台不掛 NAS 資料夾" || ng "這台不應該掛 NAS 資料夾,但 /etc/fstab 還有"
    else
        [ "$any" -eq 1 ] || ng "/etc/fstab 沒有 NAS 資料夾"
    fi
    if [ "$NO_SHARED" -eq 1 ]; then
        if grep -q '^shared[[:space:]]' /etc/nas-folders.conf 2>/dev/null; then ng "還有共用資料夾的設定(/etc/nas-folders.conf)"
        else ok "沒有共用資料夾"; fi
    fi
    check_program /usr/local/sbin/nas-folders-login "登入時處理 NAS 資料夾的程式" \
        bash -c 'source "$1"; HOOK=/dev/fd/3; write_hook 3>&1 >/dev/null' _ "$DIR/../ldap/install-nas-folders.sh"
}

docker_issues() {
    local dg u uid min
    dg="$(getent group docker | cut -d: -f3)"; [ -n "$dg" ] || return 0
    while read -r u; do
        [ -n "$u" ] || continue
        if ! uid="$(id -u "$u" 2>/dev/null)"; then echo "本機 docker 群組的成員 ${u} 查不到(LDAP 連不到?),無法確認它不是 LDAP 帳號"; continue; fi
        [ "$uid" -lt 1000000 ] || echo "LDAP 帳號在本機 docker 群組(等同 root):$u"
    done < <(getent group docker | cut -d: -f4 | tr ',' '\n' | sort -u)
    while read -r u; do
        [ -n "$u" ] && echo "LDAP 帳號的主要群組是本機 docker 群組(等同 root):$u"
    done < <(getent passwd | awk -F: -v g="$dg" '$4 == g && $3 >= 1000000 {print $1}')
    [ -r /etc/sssd/sssd.conf ] || return 0
    min="$(awk '/^[[:space:]]*\[domain\// { d++; c = d; has[d] = 0; next }
         /^[[:space:]]*\[/ { c = 0; next }
         c && /^[[:space:]]*min_id[[:space:]]*=/ { v = $0; sub(/^[^=]*=[[:space:]]*/, "", v); sub(/[[:space:]].*$/, "", v); val[c] = v; has[c] = 1 }
         END { m = ""; for (i = 1; i <= d; i++) { x = has[i] ? val[i] + 0 : 1; if (m == "" || x < m) m = x } print m }' /etc/sssd/sssd.conf)"
    if [ -n "$min" ] && [ "$dg" -ge "$min" ]; then
        echo "docker 群組的 gid ${dg} 在 sssd 的 LDAP id 範圍內(min_id ${min}),sssd 不列舉帳號,無法確認沒有 LDAP 帳號以它為主要群組"
    fi
}

check_docker() {
    local sock=/var/run/docker.sock u bad=""
    case "$DOCKER" in
        install)
            [ -f "$DOCKER_CONF" ] || { ng "沒有 LDAP 帳號的 docker 權限設定"; return; }
            if getfacl -p "$sock" 2>/dev/null | grep -q '^group:[^:]'; then ok "docker socket 有 LDAP 群組的 ACL"; else ng "docker socket 沒有 LDAP 群組的 ACL"; fi ;;
        remove)
            if [ -f "$DOCKER_CONF" ]; then ng "還有 LDAP 帳號的 docker 權限設定 $DOCKER_CONF"
            elif [ -S "$sock" ] && ! getfacl -p "$sock" >/dev/null 2>&1; then ng "getfacl 讀不到 docker socket 的 ACL(沒有 acl 套件?),無法確認"
            elif [ -S "$sock" ] && getfacl -p "$sock" 2>/dev/null | grep -qE '^(user|group):[^:]'; then ng "docker socket 還有額外使用者或群組的 ACL(install-docker-access.sh remove)"
            else ok "LDAP 帳號不能直接用 docker"; fi
            if [ -S "$sock" ]; then
                if [ "$(stat -Lc '%U:%G %a' "$sock")" = "root:docker 660" ]; then ok "docker socket 是 root:docker 660"
                else ng "docker socket 是 $(stat -Lc '%U:%G %a' "$sock"),應該是 root:docker 660"; fi
            fi
            bad="$(docker_issues)"
            if [ -z "$bad" ]; then ok "本機 docker 群組沒有 LDAP 帳號"
            else while IFS= read -r u; do ng "$u"; done <<< "$bad"; fi ;;
    esac
}

check_rootless() {
    local line args=(check) rc=0 out
    if [ "$ROOTLESS" = no ]; then
        if [ -e /usr/local/sbin/lab-rootless-docker ]; then ng "這台不應該有 rootless docker 的設定(/usr/local/sbin/lab-rootless-docker)"
        else ok "這台沒有 rootless docker 的設定"; fi
        return
    fi
    [ -z "$LDAP_USER" ] || args+=(--user "$LDAP_USER")
    out="$(bash "$DIR/../ldap/install-rootless-docker.sh" "${args[@]}" 2>&1)" || rc=$?
    while IFS= read -r line; do
        case "$line" in
            "  OK   "*) ok "rootless:${line#  OK   }" ;;
            "  NG   "*) ng "rootless:${line#  NG   }" ;;
            "  --   "*) echo "  --   rootless:${line#  --   }" ;;
        esac
    done <<< "$out"
    [ "$rc" -eq 0 ] || grep -q '^  NG   ' <<< "$out" || ng "rootless:check 失敗:$(tail -n1 <<< "$out")"
}

check_syslog() {
    [ -f /etc/rsyslog.d/90-nas-syslog.conf ] || { ng "沒有 syslog 轉送設定"; return; }
    systemctl is-active --quiet rsyslog 2>/dev/null || { ng "rsyslog 沒有在執行"; return; }
    logger -p auth.notice -t onboard-verify "onboard verify $(hostname) $(date +%FT%T%z)"
    ok "syslog 已送出測試訊息(tag onboard-verify),請到 NAS 的紀錄確認收到"
}

port_open() { timeout 3 bash -c "</dev/tcp/127.0.0.1/$1" 2>/dev/null; }

check_monitor() {
    if port_open 9100; then ok "node-exporter 在 9100 有回應"; else ng "node-exporter 的 9100 沒有回應"; fi
    [ "$GPU_EXPORTER" -eq 1 ] || return 0
    local port=9835
    [ ! -e /etc/nv_tegra_release ] || port=9101
    if port_open "$port"; then ok "GPU exporter 在 $port 有回應"; else ng "GPU exporter 的 $port 沒有回應"; fi
}

here() {
    echo "==> 驗證 $(hostname)"
    if ! skipped hostname && [ -n "$NAME" ]; then r="$(result bash "$DIR/hostname.sh" check --name "$NAME")" && ok "$r" || ng "$r"; fi
    if ! skipped admin; then r="$(result bash "$DIR/admin-account.sh" check --user "$ADMIN" --subnet "$SUBNET")" && ok "$r" || ng "$r"; fi
    if ! skipped tailscale; then r="$(result bash "$DIR/remove-tailscale.sh" check)" && ok "$r" || ng "$r"; fi
    if ! skipped timesync && [ -n "$NAS" ]; then r="$(result bash "$DIR/time-sync.sh" check --server "$NAS")" && ok "$r" || ng "$r"; fi
    if ! skipped apthold; then r="$(result bash "$DIR/apt-hold.sh" check)" && ok "$r" || ng "$r"; fi
    if ! skipped language; then r="$(result bash "$DIR/language.sh" check)" && ok "$r" || ng "$r"; fi
    skipped ldap    || check_ldap
    skipped folders || check_folders
    skipped docker  || [ "$DOCKER" = skip ] || check_docker
    skipped dockergc || { r="$(result bash "$DIR/docker-gc.sh" check)" && ok "$r" || ng "$r"; }
    skipped sysclean || { r="$(result bash "$DIR/system-clean.sh" check)" && ok "$r" || ng "$r"; }
    skipped rootless || check_rootless
    skipped syslog  || check_syslog
    skipped hostaudit || { r="$(result bash "$DIR/host-audit.sh" check)" && ok "$r" || ng "$r"; }
    skipped monitor || check_monitor
    skipped audit   || audit
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
    here)  parse "$@"; here ;;
    audit) parse "$@"; audit ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
echo "==> 驗證結果:${PASS} 項通過、${FAIL} 項有問題"
[ "$FAIL" -eq 0 ]
