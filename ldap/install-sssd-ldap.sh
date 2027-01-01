#!/usr/bin/env bash
# 讓 Debian/Ubuntu 機器(CI runner 主機、叢集節點等)透過 sssd
# 使用 NAS 內建 LDAP 的帳號登入。
#
# 主要用法:在你自己的電腦上執行,不帶參數,依序回答問題。
#   bash install-sssd-ldap.sh
#
#   1. NAS [SCAN_USER@]IP(SCAN_USER 可省略,省略就下一步再問;
#      IP 也可以寫 ~/.ssh/config 的名稱)
#      LDAP 網域(NAS「LDAP 伺服器」頁的「完整網域名稱」,例如 example.com;
#      只打 example 會自動補成 example.com)
#   2. 查詢用的 LDAP 帳號(第 1 步沒寫就問,沒有預設值)與密碼;
#      不是登入目標機器的帳號,登入時大家用自己的 LDAP 帳號
#   3. 勾選可登入的群組(複選),再勾選其中哪些可以 sudo
#   4. 目標機器 [SSH_USER@]IP(SSH_USER 可省略,省略就用 ssh 設定;
#      IP 也可以寫 ~/.ssh/config 的名稱),再輸入密碼,可以連續加多台
#   5. 逐台檢查(SSH、sudo、該機連得到 NAS:636、沒有和 LDAP 使用者同名的
#      本機帳號),顯示摘要,輸入 y 後全部自動完成
# 第 5 步確認之前,任何機器都不會被修改。
#
# 同名帳號:目標機器的 /etc/passwd 有和任何 LDAP 使用者同名(不分大小寫)的本機
# 帳號時,本機帳號優先,那個人登入後會是本機帳號,所以直接中止,不修改任何機器。
#   同一個人 -> 加 --merge-to-ldap NAME,之後由 fix-local-uid.sh 併入 LDAP
#   不同人   -> 改名其中一邊(本機帳號或 LDAP 帳號)後重跑
# 密碼只在執行時輸入,不會存在這台電腦(暫存檔結束時刪除);
# 查詢帳號的密碼會存在目標機器的 /etc/sssd/sssd.conf。
#
# 在單一機器上直接執行:
#   bash install-sssd-ldap.sh install [參數]   # 同樣的問題,只設定這一台
#   bash install-sssd-ldap.sh check   [使用者] # 唯讀檢查狀態
# 移除請用同目錄的 remove-sssd-ldap.sh。
#
# 參數(每個參數會跳過對應的問題)
# 沒給的參數先用腳本最上面「預設值」區塊的值,那裡也空白才會問。
# 密碼沒有參數可以給,一律執行時輸入。
#   --nas [SCAN_USER@]IP   NAS 與查詢用的 LDAP 帳號。IP 可用 ssh 設定名稱(只取 HostName,
#                          不取 ssh 的 User);沒寫 SCAN_USER 會問，沒有預設值
#   --domain DOMAIN        LDAP 網域,例如 example.com(沒有 .xxx 結尾會自動補 .com)
#   --host [SSH_USER@]IP   目標機器,可重複或用逗號 a,b,c。IP 可用 ssh 設定名稱,
#                          沒寫 SSH_USER 時用 ssh 設定的 User(再沒有就是你的使用者名稱)
#   --hosts-file 檔案      主機清單,一行一台:名稱 [SSH_USER@IP],# 後面是註解,可重複
#   --jobs N               多台時同時處理的上限,預設 5。修改時先做一台,成功才同時做其他台,
#                          最多同時做一半;一台修改失敗就不再開始還沒做的
#   --allow-groups LIST    可登入的群組,逗號分隔。預設用選單勾選
#   --sudo-groups LIST     可 sudo 的群組,"" = 不給。預設用選單勾選
#   --merge-to-ldap LIST   這些同名本機帳號不中止,逗號分隔;要再用
#                          fix-local-uid.sh --merge-to-ldap 併入 LDAP(install-all.sh 會自動做)
#   --tls-reqcert MODE     never|allow|try|demand|hard。預設 allow
#   --tls-cacert FILE      (install)驗證 NAS 憑證用的 CA,目標機器上的路徑(見 install-ldap-ca.sh)。
#                          已裝 LDAP CA(/etc/ssl/nas-ldap-ca.pem)又沒給 --tls-reqcert 時,自動沿用 hard 與這張 CA
#   --no-cache-credentials 關閉離線登入快取
#   --offline-days N       連不到 NAS 時離線登入(密碼與 SSH 公鑰)的期限天數，預設 30;
#                          0 = 不過期(場域主機)
#   --yes                  跳過最後的確認
#   --force                (install)連不到 NAS 也繼續
#   -h, --help             顯示這份說明
# 有機器被跳過或失敗時,結束碼是 1。
#
# 範例:
#   bash install-sssd-ldap.sh --nas <SCAN_USER>@<NAS_IP> --domain <LDAP_DOMAIN> \
#        --host <SSH_USER>@<HOST_IP>,<SSH_HOST_ALIAS> \
#        --allow-groups lab-admins --sudo-groups lab-admins
set -euo pipefail

# ===== 預設值(可以直接改)=================================================
# 命令列有給的參數優先;沒給就用這裡的值;這裡也空白才會互動詢問。
CFG_NAS=""            # --nas,NAS 位址,例如 192.168.1.10(可寫成 帳號@IP)
CFG_SCAN_USER=""      # 查詢帳號;空白 = 每次問
CFG_DOMAIN=""         # --domain,例如 example.com
CFG_HOSTS=""          # --host,例如 admin@192.168.1.21,admin@192.168.1.22
CFG_ALLOW_GROUPS=""   # --allow-groups,例如 lab-admins,lab-users
CFG_SUDO_GROUPS=""    # --sudo-groups,例如 lab-admins;none = 不給;空白 = 選單
CFG_YES=0             # 1 = 所有確認自動回答 y
# =========================================================================

SELF="$(readlink -f "${BASH_SOURCE[0]}")"

# --- defaults ---------------------------------------------------------------
NAS_ARG=""               # --nas [SCAN_USER@]IP (asked when empty)
NAS_USER=""              # USER part of --nas
LDAP_HOST=""             # resolved NAS address
LDAP_DOMAIN=""           # --domain (asked when empty)
ARG_HOSTS=()             # --host [SSH_USER@]IP
LDAP_PORT="636"
BASE_DN=""               # derived from LDAP_DOMAIN: <a>.<b> -> dc=<a>,dc=<b>
USER_BASE=""
GROUP_BASE=""
SSSD_DOMAIN=""
ALLOW_GROUPS=""          # empty -> choose interactively
SUDO_GROUPS=""
SUDO_GROUPS_SET=0        # 1 when --sudo-groups was given (even if empty)
ASSUME_YES=0
FORCE=0
# Never offered in the menus: "Domain Users" contains every LDAP account,
# including the bind account, and names with spaces break sudoers.
EXCLUDED_GROUPS=("Domain Users")
BIND_DN=""
BIND_PW_FILE=""          # internal (deploy -> host)
BIND_PW=""
FROM_DEPLOY=0            # internal: install started by deploy on the PC
TLS_REQCERT="allow"
TLS_REQCERT_SET=0
TLS_CACERT=""
NAS_LDAP_CA="/etc/ssl/nas-ldap-ca.pem"
CACHE_CREDS="true"
OFFLINE_DAYS="30"
OFFLINE_DAYS_SET=0
MIN_ID="1000000"
DEFAULT_SHELL="/bin/bash"

# deploy state (PC side)
WORK=""                  # 700 temp dir: askpass helper, password files, sockets
T_HOST=()                # host address as typed (IP or ssh config name)
T_USER=()                # SSH user typed as USER@, empty = ssh config decides
T_SHOW=()                # user@hostname as ssh resolves it, for display
T_ROOT=()                # 1 when that user is root (no sudo needed)
T_CONFLICT=()            # local accounts on the host that shadow LDAP users
T_MERGE=()
T_RDIR=()
ORIG_ARGS=()
JOBS=5
BATCH_VARS=(T_ROOT T_CONFLICT T_MERGE)
LDAP_USERS=()
MERGE=()
SO=()                    # ssh options for the current host (set_so)

SSSD_CONF="/etc/sssd/sssd.conf"
SUDOERS_FILE="/etc/sudoers.d/90-ldap-groups"
STATE_DIR="/var/lib/install-sssd-ldap"
STATE_FILE="${STATE_DIR}/state"
STAMP="$(date +%Y%m%d-%H%M%S)"
PKGS=(sssd sssd-ldap sssd-tools libnss-sss libpam-sss ldap-utils ldb-tools)
KEY_CHECK="/usr/local/sbin/ldap-offline-key-check"
KEY_PROFILE="/usr/share/pam-configs/ldap-offline-key"

die()  { echo "錯誤:$*" >&2; exit 1; }

APT_LOG="/var/log/install-sssd-ldap-apt.log"
# apt_q ARGS...: run apt-get quietly, full output in $APT_LOG, tail on failure
apt_q() {
    if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 \
         apt-get -y -q "$@" </dev/null >>"$APT_LOG" 2>&1; then
        tail -n 20 "$APT_LOG" >&2
        die "apt-get $* 失敗,完整記錄在 $APT_LOG"
    fi
}
warn() { echo "警告:$*" >&2; }
log()  { echo "==> $*"; }

# usage [EXIT_CODE]: print the header comment without the leading "# "
usage() { sed -n '2,/^set -euo/p' "$SELF" | sed '$d' | sed -E 's/^# ?//'; exit "${1:-1}"; }

# tmux (focus-events on) + fish: focus-in/out sequences (ESC[I / ESC[O) can
# leak into reads. Turn focus reporting off, drain pending input before a
# read and strip those sequences from secrets.
[ -t 1 ] && printf '\e[?1004l'
flush_stdin() {
    [ -t 0 ] || return 0
    local _t; while read -r -t 0.05 -n 4096 _t 2>/dev/null; do :; done; return 0
}
# read_secret VAR PROMPT
read_secret() {
    local _v
    flush_stdin
    read -rsp "$2" _v; echo
    _v="${_v//$'\e[I'/}"; _v="${_v//$'\e[O'/}"
    printf -v "$1" '%s' "$_v"
}
# preset_secret NAME VAR: password prepared by install-all.sh (600 file in a
# 700 temp dir it deletes at exit); 1 = none, ask as usual
preset_secret() {
    local f="${INSTALL_ALL_SECRETS:-}/$1"
    [ -n "${INSTALL_ALL_SECRETS:-}" ] && [ -r "$f" ] || return 1
    printf -v "$2" '%s' "$(head -n1 "$f")"
}

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "==> 需要 root 權限,用 sudo 重新執行..."
        exec sudo bash "$SELF" "$@"
    fi
}

parse_opts() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --nas)                  NAS_ARG="${2:?}"; shift 2 ;;
            --domain)               LDAP_DOMAIN="${2:?}"; shift 2 ;;
            --host)                 IFS=',' read -ra _h <<< "${2:?}"; ARG_HOSTS+=("${_h[@]}"); shift 2 ;;
            --hosts-file)           source "$(dirname "$SELF")/batch.sh"; batch_hosts_file "${2:?}"; shift 2 ;;
            --jobs)                 [[ "${2:?}" =~ ^([1-9]|[1-4][0-9]|50)$ ]] || die "--jobs 要是 1 到 50:$2"; JOBS="$2"; shift 2 ;;
            --allow-groups)         ALLOW_GROUPS="${2:?}"; shift 2 ;;
            --sudo-groups)          SUDO_GROUPS="${2:-}"; SUDO_GROUPS_SET=1; shift 2 ;;
            --merge-to-ldap)        IFS=',' read -ra _m <<< "${2:?}"; MERGE+=("${_m[@]}"); shift 2 ;;
            --tls-reqcert)          TLS_REQCERT="${2:?}"; TLS_REQCERT_SET=1; shift 2 ;;
            --tls-cacert)           TLS_CACERT="${2:?}"; shift 2 ;;
            --no-cache-credentials) CACHE_CREDS="false"; shift ;;
            --offline-days)         OFFLINE_DAYS="${2-}"; OFFLINE_DAYS_SET=1; shift; [ $# -eq 0 ] || shift ;;
            --yes|-y)               ASSUME_YES=1; shift ;;
            --force)                FORCE=1; shift ;;
            # internal, used by deploy when it runs install on a host
            --bind-dn)              BIND_DN="${2:?}"; shift 2 ;;
            --bind-pw-file)         BIND_PW_FILE="${2:?}"; shift 2 ;;
            --from-deploy)          FROM_DEPLOY=1; shift ;;
            *)                      die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    case "$TLS_REQCERT" in never|allow|try|demand|hard) ;; *) die "--tls-reqcert 值不正確:$TLS_REQCERT" ;; esac
    [[ "$OFFLINE_DAYS" =~ ^(0|[1-9][0-9]{0,4})$ ]] && [ "$OFFLINE_DAYS" -le 24855 ] \
        || die "--offline-days 要是 0 到 24855 的整數，不能有前導零(0 = 不過期):${OFFLINE_DAYS}"
    local _n; for _n in "${MERGE[@]}"; do valid_name "$_n" || die "--merge-to-ldap 名稱不正確:$_n"; done
    [ "$FROM_DEPLOY" -eq 1 ] || apply_defaults
}

check_tls_cacert() { [ -z "$TLS_CACERT" ] || [ -r "$TLS_CACERT" ] || die "讀不到 --tls-cacert:$TLS_CACERT"; }

keep_tls() {
    [ "$TLS_REQCERT_SET" -eq 0 ] && [ -z "$TLS_CACERT" ] && [ -r "$NAS_LDAP_CA" ] || return 0
    TLS_REQCERT="hard"; TLS_CACERT="$NAS_LDAP_CA"
    log "這台已裝 LDAP CA,沿用 ldap_tls_reqcert = hard、ldap_tls_cacert = $NAS_LDAP_CA"
}

# apply_defaults: fill what the options did not give from the CFG_* block
apply_defaults() {
    [ -n "$NAS_ARG" ]      || NAS_ARG="$CFG_NAS"
    [ -n "$LDAP_DOMAIN" ]  || LDAP_DOMAIN="$CFG_DOMAIN"
    [ -n "$ALLOW_GROUPS" ] || ALLOW_GROUPS="$CFG_ALLOW_GROUPS"
    if [ ${#ARG_HOSTS[@]} -eq 0 ] && [ -n "$CFG_HOSTS" ]; then IFS=',' read -ra ARG_HOSTS <<< "$CFG_HOSTS"; fi
    if [ "$SUDO_GROUPS_SET" -eq 0 ] && [ -n "$CFG_SUDO_GROUPS" ]; then
        SUDO_GROUPS="$CFG_SUDO_GROUPS"; [ "$SUDO_GROUPS" != "none" ] || SUDO_GROUPS=""
        SUDO_GROUPS_SET=1
    fi
    [ "$CFG_YES" != "1" ] || ASSUME_YES=1
}

nas_reachable() { timeout 5 bash -c "</dev/tcp/${LDAP_HOST}/${LDAP_PORT}" 2>/dev/null; }

valid_name() { [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]; }

# --- LDAP helpers -----------------------------------------------------------
# ldap_query_as DN PASSWORD ldapsearch-args...  (password via a 600 temp file)
ldap_query_as() {
    local dn="$1" pw="$2"; shift 2
    local pwf rc=0; pwf="$(mktemp -p "${WORK:-${TMPDIR:-/tmp}}")"; chmod 600 "$pwf"
    printf '%s' "$pw" > "$pwf"
    local tls=(LDAPTLS_REQCERT="$TLS_REQCERT")
    [ -z "$TLS_CACERT" ] || tls+=(LDAPTLS_CACERT="$TLS_CACERT")
    env "${tls[@]}" ldapsearch -x -LLL -o ldif-wrap=no \
        -H "ldaps://${LDAP_HOST}:${LDAP_PORT}" -D "$dn" -y "$pwf" "$@" || rc=$?
    rm -f "$pwf"
    return "$rc"
}

# stdin: ldapsearch output -> one cn per line (decodes base64 "cn::")
decode_cn() {
    local line
    while IFS= read -r line; do
        case "$line" in
            "cn:: "*) printf '%s\n' "${line#cn:: }" | base64 -d; echo ;;
            "cn: "*)  printf '%s\n' "${line#cn: }" ;;
        esac
    done
}

# ssh_resolve ADDR FIELD: what ssh would use (~/.ssh/config), e.g. hostname/user
ssh_resolve() {
    command -v ssh >/dev/null || return 1
    ssh -G "$1" 2>/dev/null | awk -v f="$2" '$1==f {print $2; exit}'
}

# set_nas "[USER@]ADDR": NAS_USER + LDAP_HOST (ssh config name -> HostName)
set_nas() {
    local arg addr r
    arg="$(echo "$1" | xargs)"
    if [[ "$arg" == *@* ]]; then NAS_USER="${arg%@*}"; addr="${arg##*@}"; else addr="$arg"; fi
    [ -z "$NAS_USER" ] || valid_name "$NAS_USER" || { warn "LDAP 帳號不正確:$NAS_USER"; NAS_USER=""; return 1; }
    [[ "$addr" =~ ^[A-Za-z0-9._-]+$ ]] || { warn "NAS 位址不正確:$addr"; return 1; }
    r="$(ssh_resolve "$addr" hostname || true)"
    LDAP_HOST="${r:-$addr}"
    [ "$LDAP_HOST" = "$addr" ] || log "NAS ${addr} -> ${LDAP_HOST}(來自 ssh 設定)"
}

# set_domain DOMAIN: <a>.<b> -> dc=<a>,dc=<b>
set_domain() {
    local d part dn=""
    d="$(echo "$1" | xargs)"
    # forgot the top-level part ("example" instead of "example.com"): add .com
    if [[ "$d" =~ ^[A-Za-z0-9-]+$ ]]; then
        d="${d}.com"
        log "LDAP 網域沒有 .xxx 結尾,自動補成 ${d}"
    fi
    [[ "$d" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || { warn "LDAP 網域格式不正確:$d(格式為 <名稱>.<頂級網域>)"; return 1; }
    IFS='.' read -ra _parts <<< "$d"
    for part in "${_parts[@]}"; do dn+="${dn:+,}dc=${part}"; done
    LDAP_DOMAIN="$d"; SSSD_DOMAIN="$d"; BASE_DN="$dn"
    USER_BASE="ou=people,${BASE_DN}"; GROUP_BASE="ou=group,${BASE_DN}"
}

# Ask for whatever --nas / --domain did not give. Nothing is hard coded.
ask_nas() {
    local a
    if [ -z "$NAS_ARG" ] || [ -z "$LDAP_DOMAIN" ]; then
        printf '\n%s\n' "【NAS】SCAN_USER 是查詢用的 LDAP 帳號,不是登入目標機器的帳號"
    fi
    if [ -n "$NAS_ARG" ]; then
        set_nas "$NAS_ARG" || die "--nas 不正確:$NAS_ARG"
    else
        [ -t 0 ] || die "需要 --nas"
        until read -rp "NAS [SCAN_USER@]IP:" a && [ -n "$a" ] && set_nas "$a"; do :; done
    fi
    [ -n "$NAS_USER" ] || NAS_USER="$CFG_SCAN_USER"
    if [ -n "$LDAP_DOMAIN" ]; then
        set_domain "$LDAP_DOMAIN" || die "--domain 不正確:$LDAP_DOMAIN"
    else
        [ -t 0 ] || die "需要 --domain"
        until read -rp "LDAP 網域(例如 example.com):" a && set_domain "$a"; do :; done
    fi
    log "LDAP:ldaps://${LDAP_HOST}:${LDAP_PORT},base DN ${BASE_DN}"
}

# check_nas: returns 1 (with a message) when this machine cannot reach the NAS
check_nas() {
    log "檢查 $(hostname) -> ${LDAP_HOST}:${LDAP_PORT} 是否連得到"
    nas_reachable && return 0
    warn "$(hostname) 連不到 ${LDAP_HOST}:${LDAP_PORT}"
    return 1
}

# Typed by hand every time (no file/option form). The account is used to
# read groups AND is written into sssd.conf on every host as the bind account.
nas_login() {
    [ -t 0 ] || [ -n "${INSTALL_ALL_SECRETS:-}" ] || die "需要互動式終端機(不支援自動登入)"
    printf '\n%s\n' "【查詢帳號】目標機器用它向 NAS 查詢使用者,密碼會存在每台目標機器"
    local u="$NAS_USER" a try rc
    for try in 1 2 3; do
        if [ -z "$u" ]; then
            read -rp "查詢帳號:" u
        elif [ "$try" -gt 1 ]; then
            # a wrong domain/account also gives "invalid credentials"
            read -rp "要修改 LDAP 網域或查詢帳號嗎?(Enter = 只重新輸入密碼)[y/N] " a
            if [[ "$a" =~ ^[Yy]$ ]]; then
                until read -rp "LDAP 網域 [${LDAP_DOMAIN}]:" a && set_domain "${a:-$LDAP_DOMAIN}"; do :; done
                read -rp "查詢帳號 [${u}]:" a; u="${a:-$u}"
            fi
        else
            echo "查詢帳號:${u}"
        fi
        if ! valid_name "$u"; then warn "帳號名稱不正確:$u"; u=""; continue; fi
        if [ "${u,,}" = "admin" ]; then warn "不能用 admin(它的密碼會被存到每台機器上)"; u=""; continue; fi
        BIND_DN="uid=${u},${USER_BASE}"
        if [ "$try" -eq 1 ] && preset_secret bind BIND_PW; then :; else read_secret BIND_PW "${u} 的密碼:"; fi
        [ -n "$BIND_PW" ] || { warn "密碼是空的"; continue; }
        rc=0
        ldap_query_as "$BIND_DN" "$BIND_PW" -b "$GROUP_BASE" -s base "(objectClass=*)" dn >/dev/null 2>&1 || rc=$?
        case "$rc" in
            0)  log "已登入:${BIND_DN}"; refuse_privileged "$u"; return ;;
            49) warn "${u} 登入失敗(第 ${try}/3 次):LDAP 網域 ${LDAP_DOMAIN}、帳號或密碼其中有錯(LDAP 不會說是哪一個)" ;;
            *)  die "無法連線到 ldaps://${LDAP_HOST}:${LDAP_PORT}(ldapsearch 結束碼 ${rc},TLS 模式 ${TLS_REQCERT})" ;;
        esac
    done
    die "已試 3 次,停止"
}

# The bind account's password sits on every host: it must not be able to log in.
refuse_privileged() {
    local u="$1" users groups line cn="" gid="" hit=0 x="" bad=()
    local -A ids=(["${u,,}"]=1)
    users="$(ldap_query_as "$BIND_DN" "$BIND_PW" -b "$BIND_DN" -s base "(objectClass=*)" uid gidNumber 2>/dev/null)" \
        || die "查不到 ${u} 自己的資料,無法確認它沒有加入群組"
    while IFS= read -r line; do
        case "$line" in
            "uid: "*)       x="${line#uid: }"; [ -z "$x" ] || ids["${x,,}"]=1 ;;
            "gidNumber: "*) gid="${line#gidNumber: }" ;;
        esac
    done <<< "$users"
    [ -n "$x" ] || die "查不到 ${u} 的 uid,無法確認它沒有加入群組"
    [ -n "$gid" ] || die "查不到 ${u} 的主要群組,無法確認它沒有加入群組"
    groups="$(ldap_query_as "$BIND_DN" "$BIND_PW" -b "$GROUP_BASE" "(objectClass=posixGroup)" cn gidNumber memberUid 2>/dev/null)" \
        || die "查不到群組成員,無法確認 ${u} 沒有加入群組"
    grep -q '^dn:' <<< "$groups" || die "查不到任何群組,無法確認 ${u} 沒有加入群組"
    while IFS= read -r line; do
        case "$line" in
            "dn:"*)         cn=""; hit=0 ;;
            "cn: "*|"cn:: "*) [ -n "$cn" ] || cn="$(decode_cn <<< "$line")" ;;
            "gidNumber: "*) [ "${line#gidNumber: }" != "$gid" ] || hit=1 ;;
            "memberUid: "*) x="${line#memberUid: }"; [ -z "${ids[${x,,}]:-}" ] || hit=1 ;;
            "")
                if [ "$hit" -eq 1 ]; then
                    for x in "${EXCLUDED_GROUPS[@]}"; do [ "$cn" != "$x" ] || hit=0; done
                    [ "$hit" -eq 0 ] || bad+=("$cn")
                    hit=0
                fi ;;
        esac
    done <<< "${groups}"$'\n'
    [ ${#bad[@]} -eq 0 ] || die "${u} 屬於群組:${bad[*]}。這個帳號的密碼會存在每台機器上,不能加入任何群組。請在 NAS 另建專用帳號。"
}

# install from deploy: bind password comes in a 600 file from the PC
read_bind_pw_file() {
    [ -r "$BIND_PW_FILE" ] || die "讀不到 $BIND_PW_FILE"
    BIND_PW="$(head -n1 "$BIND_PW_FILE")"
    rm -f "$BIND_PW_FILE"
    [ -n "$BIND_PW" ] || die "sssd 帳號密碼是空的"
}

test_bind() {
    log "從 $(hostname) 測試 LDAP 帳號 ${BIND_DN}"
    ldap_query_as "$BIND_DN" "$BIND_PW" -b "$GROUP_BASE" "(objectClass=posixGroup)" cn >/dev/null 2>&1 \
        || die "從 $(hostname) 登入 LDAP 失敗"
}

fetch_groups() {
    ldap_query_as "$BIND_DN" "$BIND_PW" -b "$GROUP_BASE" "(objectClass=posixGroup)" cn 2>/dev/null \
        | decode_cn | sort -u
}

is_excluded() {
    local g="$1" x
    for x in "${EXCLUDED_GROUPS[@]}"; do [ "$g" = "$x" ] && return 0; done
    valid_name "$g" || return 0
    return 1
}

# pick_groups TITLE CANDIDATE... -> prints chosen groups comma separated
pick_groups() {
    local title="$1"; shift
    local cands=("$@") chosen=() g i
    [ ${#cands[@]} -gt 0 ] || { echo ""; return; }
    if command -v whiptail >/dev/null && [ -t 0 ]; then
        local items=() out
        for g in "${cands[@]}"; do items+=("$g" "" OFF); done
        out="$(whiptail --title "install-sssd-ldap" --separate-output \
              --checklist "$title\n(空白鍵 = 勾選/取消,Enter = 確定)" 20 70 10 \
              "${items[@]}" 3>&1 1>&2 2>&3)" || die "已取消"
        while IFS= read -r g; do [ -n "$g" ] && chosen+=("$g"); done <<< "$out"
    else
        {
            echo
            echo "$title"
            for i in "${!cands[@]}"; do printf '  %2d) %s\n' "$((i+1))" "${cands[$i]}"; done
        } >&2
        local ans n
        read -rp "輸入編號,用逗號分隔(空白 = 都不選):" ans
        IFS=',' read -ra _nums <<< "$ans"
        for n in "${_nums[@]}"; do
            n="$(echo "$n" | xargs)"; [ -n "$n" ] || continue
            [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le ${#cands[@]} ] \
                || die "選項不正確:$n"
            chosen+=("${cands[$((n-1))]}")
        done
    fi
    local IFS=','; echo "${chosen[*]}"
}

require_group() {
    local g x found=0
    g="$(echo "$1" | xargs)"; shift
    for x in "$@"; do [ "$x" = "$g" ] && found=1 && break; done
    [ "$found" -eq 1 ] || die "NAS 上沒有群組 $g"
    ! is_excluded "$g" || die "群組 $g 不能使用(Domain Users 或名稱含空白)"
}

require_login_group() {
    local g x
    g="$(echo "$1" | xargs)"; shift
    for x in "$@"; do [ "$(echo "$x" | xargs)" != "$g" ] || return 0; done
    die "sudo 群組 $g 不在可登入的群組($ALLOW_GROUPS)裡,沒有寫入任何設定。請把它加進 --allow-groups,或從 --sudo-groups 拿掉"
}

# Menus (unless given by options) + every chosen group must exist on the NAS.
choose_groups() {
    local target="$1" all=() offer=() g
    log "從 ${LDAP_HOST} 讀取 LDAP 群組"
    while IFS= read -r g; do [ -n "$g" ] && all+=("$g"); done < <(fetch_groups)
    [ ${#all[@]} -gt 0 ] || die "$GROUP_BASE 底下找不到任何群組"
    for g in "${all[@]}"; do is_excluded "$g" || offer+=("$g"); done
    log "NAS 上的群組:${all[*]}"
    [ ${#offer[@]} -gt 0 ] || die "沒有可選的群組(請先在 NAS 建立,例如 lab-admins)"

    if [ -z "$ALLOW_GROUPS" ]; then
        printf '\n%s\n' "【群組】選哪些群組可以登入、哪些可以 sudo"
        ALLOW_GROUPS="$(pick_groups "哪些群組可以登入「${target}」?" "${offer[@]}")"
    fi
    [ -n "$ALLOW_GROUPS" ] || die "沒有選可登入的群組,這樣 LDAP 使用者都登不進去"

    local req sreq
    IFS=',' read -ra req <<< "$ALLOW_GROUPS"
    for g in "${req[@]}"; do require_group "$g" "${all[@]}"; done

    if [ "$SUDO_GROUPS_SET" -eq 0 ]; then
        SUDO_GROUPS="$(pick_groups "其中哪些群組可以在「${target}」使用 sudo?" "${req[@]}")"
        SUDO_GROUPS_SET=1
    fi
    IFS=',' read -ra sreq <<< "$SUDO_GROUPS"
    for g in "${sreq[@]}"; do
        require_group "$g" "${all[@]}"
        require_login_group "$g" "${req[@]}"
    done
}

# --- install on THIS machine -------------------------------------------------
is_managed() { head -n1 "$1" 2>/dev/null | grep -q '^# Managed by install-sssd-ldap\.sh'; }

# backup FILE: once per install. A re-run keeps the first backup (the one taken
# before this script ever touched the file), so remove restores the original.
backup() {
    local f="$1"
    grep -q "^${f}.bak-sssd-ldap-" "$STATE_FILE" 2>/dev/null && return 0
    grep -qxF "absent=$f" "$STATE_FILE" 2>/dev/null && return 0
    if [ ! -e "$f" ] || is_managed "$f"; then
        echo "absent=$f" >> "$STATE_FILE"
        return 0
    fi
    cp -a "$f" "${f}.bak-sssd-ldap-${STAMP}" || die "無法備份 $f,停止(沒有修改它)"
    echo "$f.bak-sssd-ldap-${STAMP}" >> "$STATE_FILE"
}

init_state() {
    local db managed=0
    [ ! -f "$STATE_FILE" ] || return 0
    if is_managed "$SSSD_CONF"; then managed=1; fi
    {
        echo "recorded=1"
        for db in passwd group shadow; do
            [ "$managed" -eq 0 ] && grep -qE "^${db}:.*\bsss\b" /etc/nsswitch.conf || echo "sss_added=$db"
        done
        if [ "$managed" -eq 0 ] && systemctl is-enabled sssd >/dev/null 2>&1; then echo "sssd_was_enabled=1"; fi
    } > "${STATE_FILE}.new"
    mv "${STATE_FILE}.new" "$STATE_FILE"
}

write_sssd_conf() {
    log "寫入 $SSSD_CONF"
    install -d -m0711 /etc/sssd
    backup "$SSSD_CONF"
    umask 077
    cat > "${SSSD_CONF}.new" <<EOF
# Managed by install-sssd-ldap.sh (${STAMP}). LDAP server: ${LDAP_HOST}.
[sssd]
services = nss, pam
domains = ${SSSD_DOMAIN}

[nss]

[pam]
offline_credentials_expiration = ${OFFLINE_DAYS}
pam_initgroups_scheme = always

[domain/${SSSD_DOMAIN}]
id_provider = ldap
auth_provider = ldap
# Passwords are changed on the NAS, not from Linux.
chpass_provider = none
access_provider = simple
simple_allow_groups = ${ALLOW_GROUPS}

ldap_uri = ldaps://${LDAP_HOST}:${LDAP_PORT}
ldap_schema = rfc2307
ldap_search_base = ${BASE_DN}
ldap_user_search_base = ${USER_BASE}
ldap_group_search_base = ${GROUP_BASE}
ldap_default_bind_dn = ${BIND_DN}
ldap_default_authtok_type = password
ldap_default_authtok = ${BIND_PW}
# allow = encrypted, not verified; hard = verified with ldap_tls_cacert (see --tls-reqcert).
ldap_tls_reqcert = ${TLS_REQCERT}
${TLS_CACERT:+ldap_tls_cacert = ${TLS_CACERT}
}
min_id = ${MIN_ID}
enumerate = false
cache_credentials = ${CACHE_CREDS}
# Used when an LDAP user has no loginShell attribute.
default_shell = ${DEFAULT_SHELL}
fallback_homedir = /home/%u
EOF
    chmod 600 "${SSSD_CONF}.new"
    chown root:root "${SSSD_CONF}.new"
    mv "${SSSD_CONF}.new" "$SSSD_CONF"
    umask 022
}

patch_nsswitch() {
    log "在 /etc/nsswitch.conf 的 passwd、group、shadow 加入 sss"
    local db
    for db in passwd group shadow; do
        if grep -qE "^${db}:" /etc/nsswitch.conf; then
            grep -qE "^${db}:.*\bsss\b" /etc/nsswitch.conf || \
                sed -i -E "s/^(${db}:.*)$/\1 sss/" /etc/nsswitch.conf
        else
            echo "${db}: files sss" >> /etc/nsswitch.conf
        fi
    done
}

enable_mkhomedir() {
    if [ -f /usr/share/pam-configs/mkhomedir ]; then
        if ! grep -q pam_mkhomedir /etc/pam.d/common-session 2>/dev/null; then
            log "啟用 PAM mkhomedir(第一次登入時自動建立家目錄)"
            DEBIAN_FRONTEND=noninteractive pam-auth-update --enable mkhomedir
            echo "mkhomedir_enabled_by_us=1" >> "$STATE_FILE"
        else
            log "PAM mkhomedir 已經啟用"
        fi
    else
        warn "找不到 /usr/share/pam-configs/mkhomedir,家目錄不會自動建立"
    fi
}

write_key_check() {
    log "SSH 公鑰的離線期限(和密碼同一個期限)"
    install -d -m0755 "$(dirname "$KEY_CHECK")"
    cat > "${KEY_CHECK}.new" <<'EOF'
#!/bin/bash -p
set -u
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C
for v in $(compgen -e); do
    case "$v" in PATH|LC_ALL|PAM_SERVICE|PAM_USER|PAM_TYPE|PAM_RHOST) ;; *) unset "$v" 2>/dev/null ;; esac
done
CONF=/etc/sssd/sssd.conf
[ "${PAM_SERVICE:-}" = sshd ] || exit 0
u="${PAM_USER:-}"
[[ "$u" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || exit 1
STAMPS=/var/lib/ldap-offline-key
say() { logger -p authpriv.notice -t ldap-offline-key-check -- "$u: $*" 2>/dev/null || true; }
deny() { say "$*,拒絕"; exit 1; }
FILES=("$CONF")
if [ -e /etc/sssd/conf.d ]; then
    snips="$(find /etc/sssd/conf.d -maxdepth 1 -type f -name '[!.]*.conf' -user root -group root -perm -0400 ! -perm /7077 2>/dev/null)" || deny "讀不到 /etc/sssd/conf.d"
    while IFS= read -r f; do [ -z "$f" ] || FILES+=("$f"); done < <(sort <<< "$snips")
fi
ini() {
    awk -v sec="$1" -v keys="$2" '
        BEGIN { n = split(keys, K, " ") }
        FNR == 1 { s = "" }
        /^[[:space:]]*\[/ { s = $0; sub(/^[[:space:]]*\[[[:space:]]*/, "", s); sub(/[[:space:]]*\].*$/, "", s); next }
        s == sec {
            l = $0; sub(/^[[:space:]]+/, "", l)
            i = index(l, "=")
            if (i > 0) {
                k = tolower(substr(l, 1, i - 1)); sub(/[[:space:]]+$/, "", k)
                for (j = 1; j <= n; j++) if (k == K[j]) { r = substr(l, i + 1); sub(/^[[:space:]]+/, "", r); sub(/[[:space:]]+$/, "", r); V[j] = r }
            }
        }
        END { for (j = 1; j <= n; j++) print V[j] }' "${FILES[@]}"
}
snap() {
    local l=""
    if [ -e /etc/sssd/conf.d ]; then
        l="$(find /etc/sssd/conf.d -maxdepth 1 -type f -name '[!.]*.conf' -user root -group root -perm -0400 ! -perm /7077 2>/dev/null)" || return 1
        [ -z "$l" ] || l="$(sort <<< "$l")"
    fi
    [ "$l" = "$(printf '%s\n' "${FILES[@]:1}")" ] || return 1
    stat -L -c '%n %d %i %s %.9Y %.9Z' -- "${FILES[@]}" 2>/dev/null
}
has_sec() {
    awk -v sec="$1" '
        /^[[:space:]]*\[/ { s = $0; sub(/^[[:space:]]*\[[[:space:]]*/, "", s); sub(/[[:space:]]*\].*$/, "", s); if (s == sec) f = 1 }
        END { exit !f }' "${FILES[@]}"
}
SNAP0="$(snap)" || SNAP0=""
[ -r "$CONF" ] || deny "讀不到 $CONF"
pd="$(ini pam offline_credentials_expiration)" || deny "無法解析 sssd 設定"
if [ -z "$pd" ]; then
    days=0
elif [[ "$pd" =~ ^(0|[1-9][0-9]{0,4})$ ]] && [ "$pd" -le 24855 ]; then
    days="$pd"
else
    deny "offline_credentials_expiration 的值看不懂($pd)"
fi
dom="$(ini sssd domains)" || deny "無法解析 sssd 設定"
dom="${dom%%,*}"; dom="${dom//[[:space:]]/}"
[[ "$dom" =~ ^[A-Za-z0-9._-]+$ ]] || deny "sssd 設定沒有 domains"
sec="domain/${dom}"
cs="$(ini "$sec" case_sensitive)" || cs=""
case "${cs,,}" in
    false) u="${u,,}" ;;
    preserving)
        if pw="$(getent -s sss passwd "$u" 2>/dev/null)"; then
            nm="${pw%%:*}"
            if [[ "$nm" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] && [ "${nm,,}" = "${u,,}" ]; then u="$nm"; fi
        fi ;;
esac
pwf=""
tmp=""
trap '[ -z "$pwf" ] || rm -f "$pwf"; [ -z "$tmp" ] || rm -f "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
online() {
    local uri dn pw rq ca cd st base attr res e=() a
    uri="$(ini "$sec" ldap_uri)"
    [ -n "$uri" ] || return 3
    base="$(ini "$sec" ldap_user_search_base)"; [ -n "$base" ] || base="$(ini "$sec" ldap_search_base)"
    [ -n "$base" ] && [[ "$base" != *"?"* ]] || return 3
    attr="$(ini "$sec" ldap_user_name)"; [ -n "$attr" ] || attr=uid
    a=(-x -LLL -o nettimeout=5 -H "${uri//,/ }" -b "$base" "(${attr}=${u})" 1.1)
    st="$(ini "$sec" ldap_id_use_start_tls | tr '[:upper:]' '[:lower:]')"
    [ "$st" != true ] || a+=(-ZZ)
    dn="$(ini "$sec" ldap_default_bind_dn)"
    [ -n "$dn" ] || return 3
    case "$(ini "$sec" ldap_default_authtok_type | tr '[:upper:]' '[:lower:]')" in ""|password) ;; *) return 3 ;; esac
    pw="$(ini "$sec" ldap_default_authtok)"
    [ -n "$pw" ] || return 3
    pwf="$(umask 077; mktemp /run/ldap-offline-key.XXXXXX)" || return 3
    printf '%s' "$pw" > "$pwf" || return 3
    a+=(-D "$dn" -y "$pwf")
    rq="$(ini "$sec" ldap_tls_reqcert)"; ca="$(ini "$sec" ldap_tls_cacert)"; cd="$(ini "$sec" ldap_tls_cacertdir)"
    e=("LDAPTLS_REQCERT=${rq:-hard}")
    [ -z "$ca" ] || e+=("LDAPTLS_CACERT=$ca")
    [ -z "$cd" ] || e+=("LDAPTLS_CACERTDIR=$cd")
    local rc=0
    res="$(env "${e[@]}" timeout 15 ldapsearch "${a[@]}" 2>/dev/null)" || rc=$?
    case "$rc" in
        0) ;;
        49|51|52|124|245|251|255) return 1 ;;
        1) [ "$st" != true ] || return 1; return 3 ;;
        *) return 3 ;;
    esac
    grep -q '^dn:' <<< "$res" || return 2
}
stamps_ok() { [ -d "$STAMPS" ] && [ ! -L "$STAMPS" ] && [ "$(stat -c '%u %a' "$STAMPS" 2>/dev/null)" = "0 700" ]; }
record_online() {
    local now
    now="$(date +%s)" && [[ "$now" =~ ^[1-9][0-9]{0,11}$ ]] || return 0
    if [ ! -e "$STAMPS" ] && [ ! -L "$STAMPS" ]; then mkdir -m 700 "$STAMPS" 2>/dev/null || return 0; fi
    stamps_ok || { say "$STAMPS 不是 root 擁有、權限 700 的目錄，不記錄線上登入時間"; return 0; }
    [ ! -d "$STAMPS/$u" ] || return 0
    tmp="$(umask 077; mktemp "$STAMPS/.new.XXXXXX")" || return 0
    if printf '%s\n' "$now" > "$tmp"; then mv -f "$tmp" "$STAMPS/$u" || rm -f "$tmp"; else rm -f "$tmp"; fi
    tmp=""
    return 0
}
canon() {
    local x="$1" d
    REPLY=""
    if [[ "$x" == *@* ]]; then
        d="${x##*@}"; x="${x%@*}"
        [ -n "$x" ] && [ "${d,,}" = "${dom,,}" ] || return 1
    fi
    [ "$ci" = 0 ] || x="${x,,}"
    REPLY="$x"
}
split_list() {
    local -n o="$2"
    local x p=() bad=0
    o=()
    IFS=, read -r -a p <<< "$1"
    for x in "${p[@]}"; do
        x="${x#"${x%%[![:space:]]*}"}"; x="${x%"${x##*[![:space:]]}"}"
        [ -n "$x" ] || continue
        if canon "$x"; then o+=("$REPLY"); else bad=1; fi
    done
    return "$bad"
}
has() {
    local x n="$1"; shift
    for x in "$@"; do [ "$x" != "$n" ] || return 0; done
    return 1
}
allowed() {
    local c v ci pres=0 pw nm pg out line g cu unk=0 cfg=() f=() gids=() gs=() au=() ag=() du=() dg=()
    c="$SNAP0"
    [ -n "$c" ] && has_sec "$sec" || return 1
    out="$(ini "$sec" "case_sensitive access_provider simple_allow_users simple_allow_groups simple_deny_users simple_deny_groups" && echo .)" || return 1
    mapfile -t cfg <<< "$out"
    [ "${#cfg[@]}" -eq 7 ] && [ "${cfg[6]}" = . ] || return 1
    case "${cfg[0],,}" in ""|true) ci=0 ;; false) ci=1 ;; preserving) ci=1; pres=1 ;; *) return 1 ;; esac
    split_list "${cfg[4]}" du || return 1
    split_list "${cfg[5]}" dg || return 1
    split_list "${cfg[2]}" au || true
    split_list "${cfg[3]}" ag || true
    case "${cfg[1],,}" in
        ""|permit) [ "$pres" = 1 ] || { [ "$(snap)" = "$c" ] || return 1; return 0; } ;;
        simple) ;;
        *) return 1 ;;
    esac
    pw="$(getent -s sss passwd "$u" 2>/dev/null)" || return 1
    IFS=: read -r nm _ _ pg _ <<< "$pw"
    [[ "$nm" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] && [[ "$pg" =~ ^[0-9]+$ ]] || return 1
    canon "$nm" || return 1; cu="$REPLY"
    canon "$u" && [ "$REPLY" = "$cu" ] || return 1
    if [ "${cfg[1],,}" = simple ]; then
        gids=("$pg")
        if line="$(getent -s sss initgroups "$u" 2>/dev/null)" && read -r -a f <<< "$line" && [ "${#f[@]}" -ge 2 ]; then
            for g in "${f[@]:1}"; do
                if [[ "$g" =~ ^[0-9]+$ ]]; then gids+=("$g"); else unk=1; fi
            done
        else
            unk=1
        fi
        out="$(getent -s sss group "${gids[@]}" 2>/dev/null)" || unk=1
        f=()
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            g="${line%%:*}"
            if [ -n "$g" ] && canon "$g"; then gs+=("$REPLY"); f+=(x); else unk=1; fi
        done <<< "$out"
        [ "${#f[@]}" -ge "${#gids[@]}" ] || unk=1
        ! has "$cu" "${du[@]}" || return 1
        for g in "${gs[@]}"; do ! has "$g" "${dg[@]}" || return 1; done
        [ "${#dg[@]}" -eq 0 ] || [ "$unk" = 0 ] || return 1
        if [ "${#au[@]}" -gt 0 ] || [ "${#ag[@]}" -gt 0 ] || [ -n "${cfg[2]}${cfg[3]}" ]; then
            v=1
            ! has "$cu" "${au[@]}" || v=0
            for g in "${gs[@]}"; do ! has "$g" "${ag[@]}" || v=0; done
            [ "$v" = 0 ] || return 1
        fi
    fi
    [ "$(snap)" = "$c" ] || return 1
    u="$nm"
    return 0
}
orc=0; online || orc=$?
case "$orc" in
    0) if allowed; then record_online; fi; exit 0 ;;
    1) ;;
    2) deny "NAS 上已經沒有這個帳號" ;;
    *) deny "查詢 NAS 的設定不完整，或發生連線以外的錯誤" ;;
esac
case "$(ini "$sec" cache_credentials | tr '[:upper:]' '[:lower:]')" in
    true) ;;
    *) deny "連不到 NAS,這台沒有開離線登入(cache_credentials)" ;;
esac
db="/var/lib/sss/db/cache_${dom}.ldb"
[ -s "$db" ] || deny "連不到 NAS,也沒有 sssd 快取"
out="$(ldbsearch -H "$db" -b "cn=users,cn=${dom},cn=sysdb" "(name=${u}@${dom})" lastOnlineAuth 2>/dev/null)" \
    || deny "連不到 NAS,也讀不到 sssd 快取"
last="$(sed -n 's/^lastOnlineAuth: //p' <<< "$out" | head -n1)"
[[ "$last" =~ ^[1-9][0-9]{0,11}$ ]] || last=""
klast=""
if stamps_ok && [ -f "$STAMPS/$u" ] && [ ! -L "$STAMPS/$u" ] && [ "$(stat -c '%u %a' "$STAMPS/$u" 2>/dev/null)" = "0 600" ]; then
    klast="$(head -n1 "$STAMPS/$u" 2>/dev/null)"
    [[ "$klast" =~ ^[1-9][0-9]{0,11}$ ]] || klast=""
fi
if [ -n "$klast" ] && { [ -z "$last" ] || [ "$klast" -gt "$last" ]; }; then last="$klast"; fi
[ -n "$last" ] || deny "連不到 NAS,沒有在這台連得到 NAS 時登入的紀錄"
now="$(date +%s)" || deny "取不到現在時間"
[[ "$now" =~ ^[1-9][0-9]{0,11}$ ]] || deny "取不到現在時間"
if [ "$days" -gt 0 ] && [ $((last + days * 86400)) -lt "$now" ]; then
    deny "連不到 NAS,上次在這台連得到 NAS 時登入已超過 ${days} 天"
fi
exit 0
EOF
    chmod 755 "${KEY_CHECK}.new"
    mv "${KEY_CHECK}.new" "$KEY_CHECK"
    cat > "${KEY_PROFILE}.new" <<EOF
Name: SSH offline limit for LDAP users (install-sssd-ldap.sh)
Default: no
Priority: 0
Account-Type: Additional
Account:
	[success=2 default=ignore]	pam_localuser.so
	[success=1 default=ignore]	pam_succeed_if.so quiet service != sshd
	required	pam_exec.so quiet ${KEY_CHECK}
EOF
    chmod 644 "${KEY_PROFILE}.new"
    mv "${KEY_PROFILE}.new" "$KEY_PROFILE"
    DEBIAN_FRONTEND=noninteractive pam-auth-update --enable ldap-offline-key
    grep -Eq "^[[:space:]]*account[[:space:]]+required[[:space:]]+pam_exec\.so[[:space:]]+quiet[[:space:]]+${KEY_CHECK}([[:space:]]|$)" /etc/pam.d/common-account \
        || die "pam-auth-update 沒有加進 /etc/pam.d/common-account"
    awk -v chk="$KEY_CHECK" '
        { l[NR] = $0 }
        $1 == "account" && $0 ~ ("pam_exec\\.so[[:space:]]+quiet[[:space:]]+" chk) { n++; at = NR }
        END {
            if (n != 1) exit 1
            if (l[at - 1] !~ /^[[:space:]]*account[[:space:]]+\[success=1 default=ignore\][[:space:]]+pam_succeed_if\.so[[:space:]]+quiet[[:space:]]+service[[:space:]]+!=[[:space:]]+sshd/) exit 1
            if (l[at - 2] !~ /^[[:space:]]*account[[:space:]]+\[success=2 default=ignore\][[:space:]]+pam_localuser\.so/) exit 1
        }' /etc/pam.d/common-account && return 0
    DEBIAN_FRONTEND=noninteractive pam-auth-update --package --remove ldap-offline-key || true
    die "/etc/pam.d/common-account 裡公鑰期限檢查的三行不完整或順序不對;檢查是否手動改過,再執行 pam-auth-update"
}

write_sudoers() {
    if [ -z "$SUDO_GROUPS" ]; then
        log "沒有 sudo 群組,不寫 sudoers(有舊的 $SUDOERS_FILE 就刪掉)"
        rm -f "$SUDOERS_FILE"
        return
    fi
    log "給這些 LDAP 群組 sudo 權限:$SUDO_GROUPS"
    local tmp g; tmp="$(mktemp)"
    echo "# Managed by install-sssd-ldap.sh (${STAMP})" > "$tmp"
    IFS=',' read -ra _g <<< "$SUDO_GROUPS"
    for g in "${_g[@]}"; do
        g="$(echo "$g" | xargs)"
        valid_name "$g" || die "sudo 群組名稱不能含空白:$g"
        echo "%${g} ALL=(ALL:ALL) ALL" >> "$tmp"
    done
    visudo -cf "$tmp" >/dev/null || { rm -f "$tmp"; die "產生的 sudoers 沒通過 visudo 檢查"; }
    install -m0440 -o root -g root "$tmp" "$SUDOERS_FILE"
    rm -f "$tmp"
}

confirm() {
    cat <<EOF

================ 摘要 ================
 目標機器     :$1
 LDAP         :ldaps://${LDAP_HOST}:${LDAP_PORT}(tls_reqcert=${TLS_REQCERT})
 sssd 帳號    :${BIND_DN}(存在 ${SSSD_CONF},權限 600)
 可登入群組   :${ALLOW_GROUPS}
 sudo 群組    :${SUDO_GROUPS:-<無>}
 併入 LDAP    :${MERGE[*]:-<無>}(同名本機帳號放行,之後由 fix-local-uid.sh 併入)
 離線登入快取 :${CACHE_CREDS}
 離線期限     :$([ "$OFFLINE_DAYS" = 0 ] && echo "不過期" || echo "${OFFLINE_DAYS} 天")
 會修改       :${SSSD_CONF}、/etc/nsswitch.conf、PAM mkhomedir、
               ${SUDOERS_FILE}
======================================
EOF
    [ "$ASSUME_YES" -eq 1 ] && return
    local a; read -rp "確定套用?[y/N] " a
    [[ "$a" =~ ^[Yy]$ ]] || die "已中止,沒有修改任何東西"
}

# Newer sssd packages also ship sssd-nss/pam(-priv).socket. With
# "services = nss, pam" in sssd.conf the responders are started by sssd
# itself, so those sockets fail on every sssd (re)start and log errors
# (err severity -> NAS mail). Mask them; remove-sssd-ldap.sh unmasks.
mask_sssd_sockets() {
    local u
    for u in sssd-nss.socket sssd-pam.socket sssd-pam-priv.socket; do
        systemctl cat "$u" >/dev/null 2>&1 || continue      # not shipped
        [ "$(systemctl is-enabled "$u" 2>/dev/null)" = masked ] && continue
        log "停用 $u(sssd.conf 已由 sssd 自己提供 nss、pam)"
        systemctl stop "$u" >/dev/null 2>&1 || true
        systemctl mask "$u" >/dev/null 2>&1 || { warn "無法停用 $u"; continue; }
        echo "masked_by_us=$u" >> "$STATE_FILE"
    done
}

install_tool() {
    parse_opts "$@"
    if [ "$FROM_DEPLOY" -eq 1 ]; then
        # Groups were chosen on the PC; still validate them against the NAS.
        [ -n "$BIND_DN" ] && [ -n "$BIND_PW_FILE" ] && [ -n "$ALLOW_GROUPS" ] && [ "$SUDO_GROUPS_SET" -eq 1 ] \
            || die "--from-deploy 需要 --bind-dn、--bind-pw-file、--allow-groups、--sudo-groups"
        read_bind_pw_file
    fi
    command -v apt-get >/dev/null || die "只支援 Debian/Ubuntu(apt)"
    WORK="$(mktemp -d "${TMPDIR:-/tmp}/sssd-install.XXXXXX")"
    cleanup_on_exit deploy_cleanup
    keep_tls
    check_tls_cacert

    ask_nas
    if ! check_nas; then
        [ "$FORCE" -eq 1 ] && [ "$FROM_DEPLOY" -eq 0 ] || die "這台連不到 NAS,LDAP 登入會失敗"
        warn "因為 --force,繼續執行"
    fi

    log "安裝 ldap-utils"
    apt_q update
    apt_q install ldap-utils

    if [ "$FROM_DEPLOY" -eq 1 ]; then
        test_bind
        choose_groups "$(hostname)"
    else
        nas_login
        choose_groups "$(hostname)"
        fetch_ldap_users
        split_conflicts < <(cut -d: -f1 /etc/passwd)
        if [ -n "$SPLIT_CONFLICT" ]; then
            echo "這台有和 LDAP 使用者同名的本機帳號:$SPLIT_CONFLICT"; conflict_help
            die "已中止,沒有修改 sssd 設定"
        fi
        [ -z "$SPLIT_MERGE" ] || log "同名帳號 ${SPLIT_MERGE} 之後用 fix-local-uid.sh --merge-to-ldap 併入 LDAP"
    fi
    [ "$FROM_DEPLOY" -eq 1 ] || confirm "$(hostname)"

    install -d -m0700 "$STATE_DIR"
    # keep the state of an earlier install (re-run): it records what to undo
    init_state
    backup /etc/nsswitch.conf
    log "安裝套件:${PKGS[*]}"
    apt_q install "${PKGS[@]}"

    write_sssd_conf
    BIND_PW=""
    patch_nsswitch
    enable_mkhomedir
    write_sudoers
    write_key_check
    mask_sssd_sockets

    log "重新啟動 sssd"
    systemctl enable sssd >/dev/null 2>&1 || true
    systemctl restart sssd
    sss_cache -E 2>/dev/null || true

    if [ "$FROM_DEPLOY" -eq 1 ]; then
        log "$(hostname) 完成"
    else
        log "$(hostname) 完成。檢查:bash $SELF check <LDAP 使用者>"
    fi
    log "SSH:LDAP 使用者用 LDAP 密碼登入,sshd 必須允許 PasswordAuthentication(本腳本不改)。"
    log "     SSH 公鑰不在 LDAP 裡,第一次登入後自己放到 ~/.ssh/authorized_keys。"
}

# --- deploy from YOUR PC (password SSH, no keys needed) ---------------------
cleanup_on_exit() {
    trap "$1" EXIT
    trap 'trap "" INT TERM HUP; exit 129' HUP
    trap 'trap "" INT TERM HUP; exit 130' INT
    trap 'trap "" INT TERM HUP; exit 143' TERM
}

# One ControlMaster connection per host: the password is used once to log
# in (through an askpass helper reading a 600 file, so it is never on a
# command line), every later ssh/scp reuses that connection.
deploy_cleanup() {
    trap "" INT TERM HUP
    local s
    [ -n "$WORK" ] && [ -d "$WORK" ] || return 0
    find "$WORK" -mindepth 1 -maxdepth 1 -type f -delete 2>/dev/null || true
    for s in "${!T_RDIR[@]}"; do drop_rdir "$s"; done
    for s in "$WORK"/cm-*; do
        [ ! -S "$s" ] || ssh -o ControlPath="$s" -O exit _ >/dev/null 2>&1 || true
    done
    rm -rf "$WORK"
}

check_ssh_version() {
    local v maj min
    v="$(ssh -V 2>&1)"
    [[ "$v" =~ OpenSSH_([0-9]+)\.([0-9]+) ]] || die "看不懂 ssh 版本:$v"
    maj="${BASH_REMATCH[1]}"; min="${BASH_REMATCH[2]}"
    { [ "$maj" -gt 8 ] || { [ "$maj" -eq 8 ] && [ "$min" -ge 4 ]; }; } \
        || die "這台電腦需要 OpenSSH 8.4 以上(SSH_ASKPASS_REQUIRE),目前是 $v"
}

# set_so INDEX -> SO = ssh options for that host
set_so() {
    SO=(-o "ControlPath=${WORK}/cm-$1")
    [ -z "${T_USER[$1]}" ] || SO+=(-o "User=${T_USER[$1]}")
    SO+=(-o ConnectTimeout=8 -o ServerAliveInterval=15 -o ServerAliveCountMax=4
        -o StrictHostKeyChecking=accept-new
        -o "PreferredAuthentications=password,keyboard-interactive"
        -o NumberOfPasswordPrompts=1)
}

# r_open INDEX: log in once with the password, keep the master connection
r_open() {
    set_so "$1"
    SSH_ASKPASS="${WORK}/askpass" SSH_ASKPASS_REQUIRE=force DEPLOY_PW_FILE="${WORK}/pw.$1" \
        ssh "${SO[@]}" -o ControlMaster=yes -o ControlPersist=30m -fN "${T_HOST[$1]}" </dev/null
}

# r_ssh INDEX CMD: run over the existing master (never prompts, stdin from
# /dev/null so it cannot eat what you type); r_ssh_in passes stdin through.
r_ssh() {
    local i="$1"; shift
    set_so "$i"
    ssh -n "${SO[@]}" -o ControlMaster=no -o BatchMode=yes "${T_HOST[$i]}" "$@"
}
r_ssh_in() {
    local i="$1"; shift
    set_so "$i"
    ssh "${SO[@]}" -o ControlMaster=no -o BatchMode=yes "${T_HOST[$i]}" "$@"
}

r_scp() {
    local i="$1" dest="$2"; shift 2
    set_so "$i"
    scp -q "${SO[@]}" -o ControlMaster=no -o BatchMode=yes "$@" "${T_HOST[$i]}:${dest}/"
}

# add_host "[USER@]ADDR": ADDR may be an ssh config name; without USER@ the
# ssh config User applies. Asks the password. 1 = bad password input,
# 2 = bad address (retrying the same text will not help).
add_host() {
    local arg h u="" pw i rh ru
    arg="$(echo "$1" | xargs)"
    if [[ "$arg" == *@* ]]; then u="${arg%@*}"; h="${arg##*@}"; else h="$arg"; fi
    [[ "$h" =~ ^[A-Za-z0-9._-]+$ ]] || { warn "位址不正確:$h"; return 2; }
    [ -z "$u" ] || valid_name "$u" || { warn "使用者名稱不正確:$u"; return 2; }
    rh="$(ssh_resolve "$h" hostname || true)"; rh="${rh:-$h}"
    ru="${u:-$(ssh_resolve "$h" user || true)}"; ru="${ru:-$(id -un)}"
    [ "$rh" = "$h" ] || log "${h} -> ${ru}@${rh}(來自 ssh 設定)"
    preset_secret "host-$h" pw || read_secret pw "${ru}@${rh} 的密碼:"
    [ -n "$pw" ] || { warn "密碼是空的"; return 1; }
    i=${#T_HOST[@]}
    T_HOST+=("$h"); T_USER+=("$u"); T_SHOW+=("${ru}@${rh}"); T_ROOT+=(0); T_CONFLICT+=(""); T_MERGE+=("")
    ( umask 077; printf '%s\n' "$pw" > "${WORK}/pw.$i" )
}

ask_hosts() {
    local h more
    printf '\n%s\n' "【目標機器】輸入目標機器的本機帳號(要有 sudo),不是 LDAP 帳號"
    if [ ${#ARG_HOSTS[@]} -gt 0 ]; then
        local rc
        for h in "${ARG_HOSTS[@]}"; do
            while :; do
                rc=0; add_host "$h" || rc=$?
                [ "$rc" -eq 0 ] && break
                [ "$rc" -eq 2 ] && die "--host 不正確:$h"
            done
        done
        return
    fi
    while :; do
        read -rp "目標機器 [SSH_USER@]IP:" h
        add_host "$h" || continue
        read -rp "還要加其他機器嗎?[y/N] " more
        [[ "$more" =~ ^[Yy]$ ]] || break
    done
}

# precheck INDEX -> 0 ok, else 1 with REASON set (no subshell: sets T_ROOT)
REASON=""
precheck() {
    local i="$1" h="${T_HOST[$1]}"
    REASON=""
    if ! r_open "$i"; then REASON="SSH 密碼登入失敗"; return 1; fi
    ssh-keygen -lF "${T_SHOW[$i]##*@}" 2>/dev/null | grep -v '^#' | sed 's/^/    host key: /' >&2 || true
    r_ssh "$i" 'command -v apt-get' >/dev/null 2>&1 || { REASON="不是 Debian/Ubuntu(沒有 apt-get)"; return 1; }
    if [ "$(r_ssh "$i" 'id -u' 2>/dev/null)" = "0" ]; then
        T_ROOT[i]=1
    elif ! r_ssh_in "$i" "sudo -S -p '' -v" < "${WORK}/pw.$i" >/dev/null 2>&1; then
        REASON="${T_SHOW[$i]%@*} 無法使用 sudo(密碼錯誤或沒有 sudo 權限)"; return 1
    fi
    r_ssh "$i" "timeout 5 bash -c '</dev/tcp/${LDAP_HOST}/${LDAP_PORT}'" >/dev/null 2>&1 \
        || { REASON="這台連不到 ${LDAP_HOST}:${LDAP_PORT}(LDAP 登入會失敗)"; return 1; }
    check_conflicts "$i" || return 1
    return 0
}

fetch_ldap_users() {
    local line m rc=0 out
    LDAP_USERS=()
    out="$(ldap_query_as "$BIND_DN" "$BIND_PW" -b "$USER_BASE" "(objectClass=posixAccount)" uid 2>/dev/null)" || rc=$?
    [ "$rc" -eq 0 ] || die "查不到 LDAP 使用者清單(ldapsearch 結束碼 ${rc}),無法檢查同名帳號"
    while IFS= read -r line; do
        case "$line" in
            "uid:: "*) m="$(printf '%s\n' "${line#uid:: }" | base64 -d)" ;;
            "uid: "*)  m="${line#uid: }" ;;
            *) continue ;;
        esac
        [ -n "$m" ] && LDAP_USERS+=("$m")
    done <<< "$out"
    [ ${#LDAP_USERS[@]} -gt 0 ] || die "LDAP 使用者清單是空的(${USER_BASE}),無法檢查同名帳號"
    local -A have=()
    for m in "${LDAP_USERS[@]}"; do have["${m,,}"]=1; done
    for m in "${MERGE[@]}"; do
        [ -n "${have[${m,,}]:-}" ] || die "--merge-to-ldap ${m} 不是 LDAP 使用者"
    done
}

split_conflicts() {
    local n
    local -A ldap=() merge=()
    SPLIT_CONFLICT=""; SPLIT_MERGE=""
    for n in "${LDAP_USERS[@]}"; do ldap["${n,,}"]=1; done
    for n in "${MERGE[@]}"; do merge["${n,,}"]=1; done
    while IFS= read -r n; do
        [ -n "$n" ] && [ -n "${ldap[${n,,}]:-}" ] || continue
        if [ -n "${merge[${n,,}]:-}" ]; then SPLIT_MERGE+="$n "; else SPLIT_CONFLICT+="$n "; fi
    done
    SPLIT_CONFLICT="${SPLIT_CONFLICT% }"; SPLIT_MERGE="${SPLIT_MERGE% }"
    return 0
}

conflict_help() {
    cat >&2 <<EOF
同名的本機帳號會蓋掉 LDAP 帳號(本機帳號優先,登入後是本機 uid 與家目錄)。
  同一個人 -> 加 --merge-to-ldap NAME[,NAME],之後由 fix-local-uid.sh 併入 LDAP
  不同人   -> 改名其中一邊(本機帳號或 LDAP 帳號)後重跑
EOF
}

check_conflicts() {
    local i="$1" names
    names="$(r_ssh "$i" 'cut -d: -f1 /etc/passwd' 2>/dev/null)" || { REASON="讀不到 /etc/passwd"; return 1; }
    split_conflicts <<< "$names"
    T_CONFLICT[i]="$SPLIT_CONFLICT"; T_MERGE[i]="$SPLIT_MERGE"
}

drop_rdir() {
    r_ssh "$1" "rm -rf '${T_RDIR[$1]}'" \
        || warn "${T_HOST[$1]}:無法刪除 ${T_RDIR[$1]}(裡面可能有 sssd 帳號密碼,請手動刪除!)" || true
    unset "T_RDIR[$1]"
}

# run_on INDEX: copy script + bind password, run install, clean up
run_on() {
    local i="$1" rdir cmd rc=0 base
    base="$(basename "$SELF")"
    rdir="$(r_ssh "$i" 'umask 077; mktemp -d /tmp/sssd-ldap.XXXXXX')" || return 1
    [[ "$rdir" =~ ^/tmp/sssd-ldap\.[A-Za-z0-9]{6}$ ]] || { warn "遠端 mktemp 路徑不正確"; return 1; }
    T_RDIR[$i]="$rdir"
    r_scp "$i" "$rdir" "$SELF" "${WORK}/bindpw" || { drop_rdir "$i"; return 1; }

    cmd="bash $(printf '%q' "$rdir/$base") install --from-deploy --yes"
    cmd+=" --nas $(printf '%q' "$LDAP_HOST")"
    cmd+=" --domain $(printf '%q' "$LDAP_DOMAIN")"
    cmd+=" --allow-groups $(printf '%q' "$ALLOW_GROUPS")"
    cmd+=" --sudo-groups $(printf '%q' "$SUDO_GROUPS")"
    cmd+=" --bind-dn $(printf '%q' "$BIND_DN")"
    cmd+=" --bind-pw-file $(printf '%q' "$rdir/bindpw")"
    [ "$TLS_REQCERT_SET" -eq 0 ] || cmd+=" --tls-reqcert $(printf '%q' "$TLS_REQCERT")"
    [ -z "$TLS_CACERT" ] || cmd+=" --tls-cacert $(printf '%q' "$TLS_CACERT")"
    [ "$CACHE_CREDS" = "false" ] && cmd+=" --no-cache-credentials"
    [ "$OFFLINE_DAYS_SET" -eq 0 ] || cmd+=" --offline-days $(printf '%q' "$OFFLINE_DAYS")"

    if [ "${T_ROOT[$i]}" -eq 1 ]; then
        r_ssh "$i" "$cmd" || rc=$?
    else
        # first stdin line = sudo password; with NOPASSWD it is simply unread
        r_ssh_in "$i" "sudo -S -p '' $cmd" < "${WORK}/pw.$i" || rc=$?
    fi
    drop_rdir "$i"
    return "$rc"
}

deploy_tool() {
    ORIG_ARGS=("$@")
    parse_opts "$@"
    [ "$FROM_DEPLOY" -eq 0 ] || die "--from-deploy 是內部用參數"
    [ -z "$TLS_CACERT" ] || die "從這台電腦設定多台時不支援 --tls-cacert:先在每台用 install-ldap-ca.sh 裝 CA,再用 install 模式或 onboard"
    [ "$(id -u)" -ne 0 ] || warn "在這台電腦執行不需要 root"
    [ -t 0 ] || [ -n "${INSTALL_ALL_SECRETS:-}" ] || die "需要互動式終端機"
    command -v ldapsearch >/dev/null || die "這台電腦沒有 ldapsearch:sudo apt install ldap-utils"
    command -v ssh >/dev/null && command -v scp >/dev/null || die "找不到 ssh 或 scp"
    check_ssh_version

    WORK="$(mktemp -d /tmp/sssd-deploy.XXXXXX)"; chmod 700 "$WORK"
    cleanup_on_exit deploy_cleanup
    printf '#!/bin/sh\nexec cat "$DEPLOY_PW_FILE"\n' > "${WORK}/askpass"
    chmod 700 "${WORK}/askpass"

    # 1-3: NAS, lookup/bind account, groups
    ask_nas
    check_nas || die "這台電腦連不到 NAS"
    nas_login
    choose_groups "目標機器"
    fetch_ldap_users
    ( umask 077; printf '%s\n' "$BIND_PW" > "${WORK}/bindpw" )
    BIND_PW=""

    # 4: target hosts
    ask_hosts

    # 5: checks
    local i rc ok=() bad=() results=()
    echo
    if [ ${#T_HOST[@]} -gt 1 ]; then
        # shellcheck source-path=SCRIPTDIR source=batch.sh
        source "$(dirname "$SELF")/batch.sh"
        batch_check || exit $?
    fi
    for i in "${!T_HOST[@]}"; do
        rc=0
        if [ ${#T_HOST[@]} -gt 1 ]; then batch_result "$i" || rc=$?
        else log "檢查 ${T_SHOW[$i]}"; precheck "$i" || rc=$?; fi
        if [ "$rc" -eq 0 ]; then ok+=("$i"); else bad+=("${T_SHOW[$i]}:$REASON"); fi
    done
    echo
    local blocked=0
    for i in "${ok[@]}"; do
        if [ -n "${T_CONFLICT[$i]}" ]; then
            echo "  同名    ${T_SHOW[$i]}  和 LDAP 使用者同名的本機帳號:${T_CONFLICT[$i]}"
            blocked=1
        else
            echo "  通過    ${T_SHOW[$i]}"
        fi
        [ -z "${T_MERGE[$i]}" ] || echo "          併入 LDAP(--merge-to-ldap,fix-local-uid.sh 處理):${T_MERGE[$i]}"
    done
    for i in "${bad[@]}"; do echo "  跳過    $i"; done
    if [ "$blocked" -eq 1 ]; then
        echo; conflict_help
        [ ${#T_HOST[@]} -eq 1 ] || batch_report
        die "有同名的本機帳號,已中止,沒有修改任何機器"
    fi
    [ ${#ok[@]} -gt 0 ] || [ ${#T_HOST[@]} -eq 1 ] || batch_report
    [ ${#ok[@]} -gt 0 ] || die "沒有可以設定的機器,沒有修改任何東西"

    local names=()
    for i in "${ok[@]}"; do names+=("${T_SHOW[$i]}"); done
    confirm "${names[*]}"

    # 6: automatic from here
    if [ ${#T_HOST[@]} -gt 1 ]; then batch_run run_on "${ok[@]}"
    else
        i="${ok[0]}"
        echo; log "========== ${T_HOST[$i]} =========="
        if run_on "$i"; then results+=("完成    ${T_HOST[$i]}"); else results+=("失敗    ${T_HOST[$i]}"); fi
    fi

    echo; log "結果"
    for i in "${results[@]}"; do echo "  $i"; done
    for i in "${bad[@]}";     do echo "  跳過    $i"; done
    echo "到目標機器上檢查:getent passwd <LDAP 使用者>、id <LDAP 使用者>,再試 ssh <LDAP 使用者>@<機器>"
    if [ ${#T_HOST[@]} -gt 1 ]; then batch_report; [ -z "$BATCH_SIGNAL" ] || exit "$BATCH_SIGNAL"; fi
    [ ${#bad[@]} -eq 0 ] || return 1
    for i in "${results[@]}"; do [[ "$i" == 完成* ]] || return 1; done
}

# --- check (on this machine) ---------------------------------------
check_tool() {
    local u="${1:?用法:check <LDAP 使用者>}" dom
    dom="$(sed -nE 's/^domains[[:space:]]*=[[:space:]]*([^,[:space:]]+).*/\1/p' "$SSSD_CONF" 2>/dev/null | head -n1 || true)"
    echo "--- sssd 服務";   systemctl is-active sssd || true
    echo "--- 網域狀態"
    if [ -n "$dom" ]; then sssctl domain-status "$dom" 2>&1 | head -20 || true; else echo "(沒有 $SSSD_CONF)"; fi
    echo "--- getent passwd $u"; getent passwd "$u" || echo "(找不到)"
    echo "--- id $u";           id "$u" 2>&1 || true
    echo "--- 登入限制";  grep -E "^(access_provider|simple_allow_groups|ldap_tls_reqcert|ldap_tls_cacert|ldap_default_bind_dn)" "$SSSD_CONF" 2>/dev/null || echo "(沒有 $SSSD_CONF)"
    echo "--- sudoers";        cat "$SUDOERS_FILE" 2>/dev/null || echo "(沒有)"
}

main() {
    local cmd="${1:-}"; [ $# -gt 0 ] && shift
    case "$cmd" in
        -h|--help|help)   usage 0 ;;
        ""|deploy)        deploy_tool "$@" ;;
        -*)               deploy_tool "$cmd" "$@" ;;
        install)          require_root install "$@"; install_tool "$@" ;;
        check)            require_root check "$@";   check_tool "$@" ;;
        remove|uninstall) die "移除請用 remove-sssd-ldap.sh" ;;
        *)                usage ;;
    esac
}

# allow `source` for testing the helpers
if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
