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
  --nas NAS            NAS 名稱或 IP(校時)
  --admin NAME         本機管理帳號
  --subnet CIDR        實驗室網段
  --sudo-groups LIST   可以 sudo 的 LDAP 群組,逗號分隔
  --allow-groups LIST  可以登入的 LDAP 群組,逗號分隔;sssd.conf 要完全相同
  --no-shared          這台不應該有共用資料夾
  --ldap-user NAME     用來檢查 LDAP 查詢的帳號(可省略)
  --docker MODE        install = LDAP 帳號可以用 docker,remove = 不可以,skip = 不檢查
  --skip LIST          不檢查的項目:hostname,admin,tailscale,timesync,ldap,folders,docker,syslog,audit

audit 只做安全檢查:
  - 有密碼、而且 SSH 接受密碼登入的本機帳號
  - sudoers(/etc/sudoers 與 /etc/sudoers.d)裡不存在或不是管理用的帳號、群組
  - NOPASSWD
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NAME=""; NAS=""; ADMIN=""; SUBNET=""; SUDO_GROUPS=""; ALLOW_GROUPS=""; LDAP_USER=""; DOCKER=install; SKIP=","; NO_SHARED=0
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
            --ldap-user)   LDAP_USER="${2:?}"; shift 2 ;;
            --docker)      DOCKER="${2:?}"; shift 2 ;;
            --skip)        SKIP=",${2:-},"; shift 2 ;;
            -h|--help)     usage 0 ;;
            *)             die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    [[ "$ADMIN" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "要給 --admin"
    [[ "$SUBNET" =~ ^[0-9.]+/[0-9]+$ ]] || die "要給 --subnet(CIDR)"
    case "$DOCKER" in install|remove|skip) ;; *) die "--docker 只能是 install、remove、skip" ;; esac
}

ok() { echo "  OK   $*"; PASS=$((PASS+1)); }
ng() { echo "  NG   $*"; FAIL=$((FAIL+1)); }
skipped() { [[ "$SKIP" == *",$1,"* ]]; }
result() { local out rc=0; out="$("$@" 2>&1)" || rc=$?; echo "$out" | tail -1; return "$rc"; }

inside_ip() {
    local IFS=. a b c d bits="${SUBNET#*/}" n mask
    read -r a b c d <<< "${SUBNET%/*}"
    n=$(( (a<<24)|(b<<16)|(c<<8)|d ))
    mask=$(( bits == 0 ? 0 : (0xFFFFFFFF << (32-bits)) & 0xFFFFFFFF ))
    n=$(( (n & mask) + (bits >= 31 ? 0 : 1) ))
    echo "$(( (n>>24)&255 )).$(( (n>>16)&255 )).$(( (n>>8)&255 )).$(( n&255 ))"
}

audit_password_ssh() {
    local u hash shell eff found=0 addr
    addr="$(inside_ip)"
    while IFS=: read -r u _ _ _ _ _ shell; do
        case "$shell" in ""|*/nologin|*/false|*/sync) continue ;; esac
        hash="$(awk -F: -v u="$u" '$1==u{print $2}' /etc/shadow 2>/dev/null)"
        case "$hash" in ""|'!'*|'*'*) continue ;; esac
        eff="$("$SSHD" -T -C "user=$u,host=onboard-check,addr=$addr" 2>/dev/null)" || { ng "sshd -T 失敗,無法檢查 $u"; found=1; continue; }
        grep -qx 'authenticationmethods any' <<< "$eff" || continue
        if [ "$u" = root ] && ! grep -qx 'permitrootlogin yes' <<< "$eff"; then continue; fi
        if grep -Eqx '(passwordauthentication|kbdinteractiveauthentication) yes' <<< "$eff"; then
            ng "本機帳號 $u 有密碼,SSH 也接受密碼登入"; found=1
        fi
    done < /etc/passwd
    [ "$found" -eq 1 ] || ok "沒有可以用密碼 SSH 登入的本機帳號"
}

sudoers_files() {
    echo /etc/sudoers
    local f
    for f in /etc/sudoers.d/*; do
        [ -f "$f" ] || continue
        case "$(basename "$f")" in *.*|*~|README) continue ;; esac
        echo "$f"
    done
}

sudo_group_allowed() {
    local g="${1,,}" x
    [ "$g" = sudo ] && return 0
    IFS=',' read -ra _gs <<< "$SUDO_GROUPS"
    for x in "${_gs[@]}"; do [ "${x,,}" = "$g" ] && return 0; done
    return 1
}

audit_sudoers() {
    local f line who p g found=0
    while IFS= read -r f; do
        while IFS= read -r line; do
            [[ "$line" =~ ^[[:space:]]*($|#|@include|Defaults|[A-Z_]+_Alias[[:space:]]) ]] && continue
            [[ "$line" == *NOPASSWD* ]] && { ng "$f:NOPASSWD:$line"; found=1; }
            who="$(sed -E 's/\\ /\x01/g; s/^[[:space:]]*([^[:space:]]+).*/\1/' <<< "$line")"
            IFS=',' read -ra _ps <<< "$who"
            for p in "${_ps[@]}"; do
                p="${p//$'\x01'/ }"
                case "$p" in
                    %admin) getent group admin >/dev/null || continue ; ng "$f:%admin 不是管理用的群組"; found=1 ;;
                    %:*|%*)
                        g="${p#%}"; g="${g#:}"
                        if ! sudo_group_allowed "$g"; then ng "$f:$p 不是管理用的群組"; found=1
                        elif ! getent group "$g" >/dev/null; then ng "$f:$p 群組不存在"; found=1; fi ;;
                    root) ;;
                    "$ADMIN") id "$ADMIN" >/dev/null 2>&1 || { ng "$f:$p 帳號不存在"; found=1; } ;;
                    *)
                        if getent passwd "$p" >/dev/null; then ng "$f:$p 不是管理帳號"
                        else ng "$f:$p 帳號不存在"; fi
                        found=1 ;;
                esac
            done
        done < <(awk '{ if (sub(/\\$/, "")) { buf = buf $0; next } print buf $0; buf = "" }' "$f")
    done < <(sudoers_files)
    [ "$found" -eq 1 ] || ok "sudoers 只有 root、${ADMIN} 與管理用的群組,沒有 NOPASSWD"
}

audit() { audit_password_ssh; audit_sudoers; }

norm_groups() { tr ',' '\n' <<< "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^$' | tr '[:upper:]' '[:lower:]' | sort -u | paste -sd, -; }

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
        have="$(awk -F= '/^[[:space:]]*simple_allow_groups[[:space:]]*=/{print $2; exit}' /etc/sssd/sssd.conf 2>/dev/null)"
        if [ "$(norm_groups "$have")" = "$(norm_groups "$ALLOW_GROUPS")" ]; then ok "可登入群組是 ${ALLOW_GROUPS}"
        else ng "可登入群組是 ${have:-<沒有設定>},應該是 ${ALLOW_GROUPS}"; fi
        first="${ALLOW_GROUPS%%,*}"
        getent group "$first" >/dev/null 2>&1 && ok "查得到 LDAP 群組 $first" || ng "查不到 LDAP 群組 $first"
    fi
    [ -z "$LDAP_USER" ] || { getent passwd "$LDAP_USER" >/dev/null && ok "查得到 LDAP 帳號 $LDAP_USER" || ng "查不到 LDAP 帳號 $LDAP_USER"; }
}

check_folders() {
    local m any=0
    while read -r m; do
        any=1
        ls "$m" >/dev/null 2>&1 || true
        if findmnt -n -T "$m" -t nfs4,nfs >/dev/null 2>&1; then ok "已掛載 $m"; else ng "沒有掛載 $m"; fi
    done < <(awk -v b="$FSTAB_BEGIN" -v e="$FSTAB_END" 'index($0,b)==1{p=1;next} index($0,e)==1{p=0} p && !/^#/ {print $2}' /etc/fstab)
    [ "$any" -eq 1 ] || ng "/etc/fstab 沒有 NAS 資料夾"
    if [ "$NO_SHARED" -eq 1 ]; then
        if grep -q '^shared[[:space:]]' /etc/nas-folders.conf 2>/dev/null; then ng "還有共用資料夾的設定(/etc/nas-folders.conf)"
        else ok "沒有共用資料夾"; fi
    fi
}

check_docker() {
    local sock=/var/run/docker.sock
    case "$DOCKER" in
        install)
            [ -f "$DOCKER_CONF" ] || { ng "沒有 LDAP 帳號的 docker 權限設定"; return; }
            if getfacl -p "$sock" 2>/dev/null | grep -q '^group:[^:]'; then ok "docker socket 有 LDAP 群組的 ACL"; else ng "docker socket 沒有 LDAP 群組的 ACL"; fi ;;
        remove)
            if [ -f "$DOCKER_CONF" ]; then ng "還有 LDAP 帳號的 docker 權限設定 $DOCKER_CONF"
            elif [ -S "$sock" ] && getfacl -p "$sock" 2>/dev/null | grep -q '^group:[^:]'; then ng "docker socket 還有額外群組的 ACL"
            else ok "LDAP 帳號不能直接用 docker"; fi ;;
    esac
}

check_syslog() {
    [ -f /etc/rsyslog.d/90-nas-syslog.conf ] || { ng "沒有 syslog 轉送設定"; return; }
    systemctl is-active --quiet rsyslog 2>/dev/null || { ng "rsyslog 沒有在執行"; return; }
    logger -p user.notice -t onboard-verify "onboard verify $(hostname) $(date +%FT%T%z)"
    ok "syslog 已送出測試訊息(tag onboard-verify),請到 NAS 的紀錄確認收到"
}

here() {
    echo "==> 驗證 $(hostname)"
    if ! skipped hostname && [ -n "$NAME" ]; then r="$(result bash "$DIR/hostname.sh" check --name "$NAME")" && ok "$r" || ng "$r"; fi
    if ! skipped admin; then r="$(result bash "$DIR/admin-account.sh" check --user "$ADMIN" --subnet "$SUBNET")" && ok "$r" || ng "$r"; fi
    if ! skipped tailscale; then r="$(result bash "$DIR/remove-tailscale.sh" check)" && ok "$r" || ng "$r"; fi
    if ! skipped timesync && [ -n "$NAS" ]; then r="$(result bash "$DIR/time-sync.sh" check --server "$NAS")" && ok "$r" || ng "$r"; fi
    skipped ldap    || check_ldap
    skipped folders || check_folders
    skipped docker  || [ "$DOCKER" = skip ] || check_docker
    skipped syslog  || check_syslog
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
