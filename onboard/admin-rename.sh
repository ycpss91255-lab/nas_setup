#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
把本機管理帳號改名(例如舊名稱改成各機器統一的名稱)。
UID/GID、家目錄內容、密碼、authorized_keys、群組成員都保留。

用法(在目標機器上,用 root 執行,不要用要改名的帳號本人 sudo):
  sudo bash admin-rename.sh here  --from OLD --to NEW --subnet CIDR [--dry-run]
  sudo bash admin-rename.sh check --from OLD --to NEW --subnet CIDR

  --from OLD      現在的帳號名稱
  --to NEW        新的帳號名稱
  --subnet CIDR   允許 SSH 連入的網段,例如 192.0.2.0/24(用來產生新的 sshd drop-in)
  --dry-run       只顯示會做什麼,不修改

會做的事:
  - 改檔前留 *.bak-<日期>(passwd、group、shadow、gshadow、subuid、subgid、要改的 sudoers 與 drop-in)
  - /etc/ssh/sshd_config.d/50-OLD.conf 換成 50-NEW.conf,sshd -t 失敗時還原,不動帳號
  - 停止舊帳號還在執行的程序
  - usermod -l、groupmod -n、家目錄搬到 /home/NEW
  - sudoers、subuid、subgid、crontab 裡的舊名稱換成新名稱(visudo -c 失敗時還原)
  - 重新載入 sshd,最後做 check
可以重複執行:舊帳號已經改名時,只補做還沒完成的部分。
TXT
    exit "${1:-1}"
}

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }

FROM=""; TO=""; SUBNET=""; DRY=0
STAMP="$(date +%Y%m%d)"
SSHD_CONFIG="/etc/ssh/sshd_config"
DROPIN_DIR="/etc/ssh/sshd_config.d"
CRON_DIR="/var/spool/cron/crontabs"
SSHD="$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd)"

parse() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --from)    FROM="${2:?}"; shift 2 ;;
            --to)      TO="${2:?}"; shift 2 ;;
            --subnet)  SUBNET="${2:?}"; shift 2 ;;
            --dry-run) DRY=1; shift ;;
            -h|--help) usage 0 ;;
            *)         die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    local n; for n in "$FROM" "$TO"; do
        [[ "$n" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "帳號名稱不合規則:${n:-<空白>}"
    done
    [ "$FROM" != "$TO" ] || die "--from 和 --to 一樣"
    [[ "$SUBNET" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})/([0-9]|[12][0-9]|3[0-2])$ ]] \
        || die "--subnet 要是 IPv4 CIDR,例如 192.0.2.0/24:${SUBNET:-<空白>}"
    local o; for o in "${BASH_REMATCH[@]:1:4}"; do [ "$o" -le 255 ] || die "--subnet 不合規則:$SUBNET"; done
    [ "${SUBNET#*/}" -gt 0 ] || die "--subnet 不能是 /0"
    [ "$(net_addr)" = "${SUBNET%/*}" ] || die "--subnet 要寫網路位址,例如 $(net_addr)/${SUBNET#*/}"
    OLD_DROPIN="$DROPIN_DIR/50-${FROM}.conf"
    NEW_DROPIN="$DROPIN_DIR/50-${TO}.conf"
}

ip2int() { local IFS=.; read -r a b c d <<< "$1"; echo $(( (a<<24)|(b<<16)|(c<<8)|d )); }
int2ip() { echo "$(( ($1>>24)&255 )).$(( ($1>>16)&255 )).$(( ($1>>8)&255 )).$(( $1&255 ))"; }
mask_of() { local bits="$1"; echo $(( bits == 0 ? 0 : (0xFFFFFFFF << (32-bits)) & 0xFFFFFFFF )); }
net_addr() { int2ip $(( $(ip2int "${SUBNET%/*}") & $(mask_of "${SUBNET#*/}") )); }
in_subnet() { local m; m="$(mask_of "${SUBNET#*/}")"; [ $(( $(ip2int "$1") & m )) -eq $(( $(ip2int "${SUBNET%/*}") & m )) ]; }
inside_ip() {
    local base; base=$(( $(ip2int "${SUBNET%/*}") & $(mask_of "${SUBNET#*/}") ))
    if [ "${SUBNET#*/}" -ge 31 ]; then int2ip "$base"; else int2ip $(( base + 1 )); fi
}
outside_ip() { local c; for c in 198.51.100.1 203.0.113.1 192.0.2.1; do in_subnet "$c" || { echo "$c"; return; }; done; }

dropin_text() {
    cat <<TXT
Match User ${TO}
    AuthenticationMethods publickey
    PasswordAuthentication no
    KbdInteractiveAuthentication no
Match User ${TO} Address *,!${SUBNET}
    DenyUsers ${TO}
TXT
}

GRP=0
sudo_xform() {
    awk -v from="$FROM" -v to="$TO" -v grp="$GRP" '
function tok(t, isgrp,   lead, trail, core, neg) {
    match(t, /^[ \t]*/); lead = substr(t, 1, RLENGTH); t = substr(t, RLENGTH + 1)
    match(t, /[ \t]*$/); trail = substr(t, RSTART); core = substr(t, 1, RSTART - 1)
    neg = ""; if (substr(core, 1, 1) == "!") { neg = "!"; core = substr(core, 2) }
    if (isgrp) { if (grp && core == from) core = to }
    else if (core == from) core = to
    else if (grp && core == "%" from) core = "%" to
    return lead neg core trail
}
function list(s, isgrp,   n, a, i, o) {
    n = split(s, a, ","); o = tok(a[1], isgrp)
    for (i = 2; i <= n; i++) o = o "," tok(a[i], isgrp)
    return o
}
function runas(s,   o, m, q, inner, c, pre, post) {
    o = ""
    while (match(s, /[=,][ \t]*\([^)]*\)/)) {
        m = substr(s, RSTART, RLENGTH); pre = substr(s, 1, RSTART - 1); post = substr(s, RSTART + RLENGTH)
        q = index(m, "("); inner = substr(m, q + 1, length(m) - q - 1); c = index(inner, ":")
        if (c) inner = list(substr(inner, 1, c - 1), 0) ":" list(substr(inner, c + 1), 1)
        else inner = list(inner, 0)
        o = o pre substr(m, 1, q) inner ")"; s = post
    }
    return o s
}
function ws(c) { return c == " " || c == "\t" }
function ulen(s,   i, j, n, e) {
    n = length(s); i = 1
    while (i <= n && ws(substr(s, i, 1))) i++
    e = 0
    while (i <= n && !ws(substr(s, i, 1)) && substr(s, i, 1) != ",") {
        while (i <= n && !ws(substr(s, i, 1)) && substr(s, i, 1) != ",") i++
        e = i - 1; j = i
        while (j <= n && ws(substr(s, j, 1))) j++
        if (substr(s, j, 1) != ",") break
        j++
        while (j <= n && ws(substr(s, j, 1))) j++
        i = j
    }
    return e
}
function users(s,   k, u) {
    k = ulen(s)
    if (k) { u = substr(s, 1, k); return list(u, 0) substr(s, k + 1) }
    return s
}
function aliases(s,   n, a, i, o, e) {
    n = split(s, a, ":"); o = ""
    for (i = 1; i <= n; i++) {
        e = index(a[i], "=")
        o = o (i > 1 ? ":" : "") (e ? substr(a[i], 1, e) list(substr(a[i], e + 1), 0) : a[i])
    }
    return o
}
/^[ \t]*(#|$)/ { print; next }
/^[ \t]*(Host_Alias|Cmnd_Alias|Cmd_Alias|@include)/ { print; next }
/^[ \t]*Defaults[:>]/ {
    match($0, /^[ \t]*Defaults[:>]/); p = substr($0, 1, RLENGTH); r = substr($0, RLENGTH + 1)
    print p users(r); next
}
/^[ \t]*Defaults/ { print; next }
/^[ \t]*(User_Alias|Runas_Alias)[ \t]/ {
    print aliases($0); next
}
{
    k = ulen($0)
    if (k) { u = list(substr($0, 1, k), 0); print u runas(substr($0, k + 1)) }
    else print
}' "$1"
}
has_old() { [ -f "$1" ] && ! cmp -s "$1" <(sudo_xform "$1"); }
sudoers_files() {
    local f
    [ -f /etc/sudoers ] && echo /etc/sudoers
    for f in /etc/sudoers.d/*; do
        [ -f "$f" ] || continue
        case "${f##*/}" in *.*|*~) continue ;; esac
        echo "$f"
    done
}
old_sudoers() { local f; while read -r f; do has_old "$f" && echo "$f"; done < <(sudoers_files); }
old_subid() { local f; for f in /etc/subuid /etc/subgid; do grep -q "^${FROM}:" "$f" 2>/dev/null && echo "$f"; done; true; }

backup() { [ -e "$1" ] || return 0; [ -e "$1.bak-$STAMP" ] || cp -a "$1" "$1.bak-$STAMP"; }

vals() { awk -v k="$1" '$1==k{for(i=2;i<=NF;i++) print $i}' <<< "$2"; }
glob_re() { sed -e 's/[][\.^$+(){}|]/\\&/g' -e 's/\*/.*/g' -e 's/?/./g' <<< "$1"; }
glob_match() { local re; re="$(glob_re "$1")"; [[ "$2" =~ ^${re}$ ]]; }
host_match() {
    local pat="$1" addr="$2"
    if [[ "$pat" == */* ]]; then
        [[ "$pat" =~ ^[0-9.]+/([0-9]|[12][0-9]|3[0-2])$ ]] || return 1
        local m; m="$(mask_of "${pat#*/}")"
        [ $(( $(ip2int "$addr") & m )) -eq $(( $(ip2int "${pat%/*}") & m )) ]
    else
        glob_match "$pat" "$addr"
    fi
}
user_match() {
    if [[ "$1" == *@* ]]; then glob_match "${1%%@*}" "$2" && host_match "${1#*@}" "$3"; else glob_match "$1" "$2"; fi
}
any_user() { local p; while read -r p; do [ -n "$p" ] && user_match "$p" "$2" "$3" && return 0; done <<< "$1"; return 1; }
any_group() {
    local list="$1" p g; shift
    while read -r p; do [ -n "$p" ] || continue; for g in "$@"; do glob_match "$p" "$g" && return 0; done; done <<< "$list"
    return 1
}
login_blocked() {
    local name="$1" ia in l; shift
    ia="$(inside_ip)"; in="$(eff "$name" "$ia")"
    l="$(vals denyusers "$in")"; if any_user "$l" "$name" "$ia"; then echo "DenyUsers 擋掉 ${name}"; return 0; fi
    l="$(vals denygroups "$in")"; if any_group "$l" "$@"; then echo "DenyGroups 擋掉 ${name} 的群組"; return 0; fi
    l="$(vals allowusers "$in")"; if [ -n "$l" ] && ! any_user "$l" "$name" "$ia"; then echo "AllowUsers 沒有包含 ${name}"; return 0; fi
    l="$(vals allowgroups "$in")"; if [ -n "$l" ] && ! any_group "$l" "$@"; then echo "AllowGroups 沒有包含 ${name} 的群組"; return 0; fi
    return 1
}
groups_after() {
    local cur="$1" g
    for g in $(id -nG "$cur"); do if [ "$GRP" = 1 ] && [ "$g" = "$FROM" ]; then echo "$TO"; else echo "$g"; fi; done
}

eff() { "$SSHD" -T -C "user=$1,host=onboard-check,addr=$2" 2>/dev/null; }

uid_of() { getent passwd "$1" | cut -d: -f3; }

state() {
    if id "$FROM" >/dev/null 2>&1; then
        id "$TO" >/dev/null 2>&1 && die "${FROM} 和 ${TO} 兩個帳號都存在,不知道要保留哪一個,請手動處理"
        echo rename
    elif id "$TO" >/dev/null 2>&1; then
        echo renamed
    else
        die "${FROM} 和 ${TO} 都不存在"
    fi
}

account_todo() {
    local st="$1" gid home
    local name="$TO"
    if [ "$st" = rename ]; then echo user; name="$FROM"; fi
    gid="$(id -g "$name")"; home="$(getent passwd "$name" | cut -d: -f6)"
    [ "$(getent group "$gid" | cut -d: -f1)" = "$FROM" ] && echo group
    [ "$home" = "/home/$FROM" ] && echo home
    true
}

stop_procs() {
    local uid="$1" i
    pgrep -u "$uid" >/dev/null 2>&1 || return 0
    log "停止 UID ${uid} 還在執行的程序"
    if command -v loginctl >/dev/null 2>&1; then loginctl terminate-user "$uid" 2>/dev/null || true; fi
    pkill -TERM -u "$uid" 2>/dev/null || true
    for i in $(seq 1 20); do pgrep -u "$uid" >/dev/null 2>&1 || return 0; sleep 0.5; done
    pkill -KILL -u "$uid" 2>/dev/null || true
    for i in $(seq 1 10); do pgrep -u "$uid" >/dev/null 2>&1 || return 0; sleep 0.5; done
    die "UID ${uid} 的程序停不掉:$(pgrep -u "$uid" -a | head -5 | tr '\n' ';')"
}

add_new_dropin() {
    local want prev=""
    want="$(dropin_text)"
    if [ "$(cat "$NEW_DROPIN" 2>/dev/null)" = "$want" ]; then log "$NEW_DROPIN 已經正確"; return 0; fi
    if [ -e "$NEW_DROPIN" ]; then backup "$NEW_DROPIN"; prev="$(mktemp)"; cp -a "$NEW_DROPIN" "$prev"; fi
    log "寫入 $NEW_DROPIN"
    printf '%s\n' "$want" > "$NEW_DROPIN"; chmod 0644 "$NEW_DROPIN"
    if ! "$SSHD" -t 2>&1; then
        if [ -n "$prev" ]; then cat "$prev" > "$NEW_DROPIN"; else rm -f "$NEW_DROPIN"; fi
        rm -f "$prev"
        die "sshd -t 檢查失敗,已還原 ${NEW_DROPIN},帳號沒有改動"
    fi
    rm -f "$prev"
}

reload_sshd() {
    log "重新載入 sshd"
    systemctl reload ssh 2>/dev/null || systemctl reload sshd || die "sshd 重新載入失敗;修好後重跑,會再重新載入"
}

remove_old_dropin() {
    [ -e "$OLD_DROPIN" ] || return 0
    local prev; backup "$OLD_DROPIN"; prev="$(mktemp)"; cp -a "$OLD_DROPIN" "$prev"
    log "移除 $OLD_DROPIN"
    rm -f "$OLD_DROPIN"
    if ! "$SSHD" -t 2>&1; then
        cp -a "$prev" "$OLD_DROPIN"; rm -f "$prev"
        die "移除 ${OLD_DROPIN} 後 sshd -t 失敗,已放回;帳號已經改名成 ${TO}"
    fi
    rm -f "$prev"
}

SUD_FILES=(); SUD_NEW=()
prepare_sudoers() {
    local f t
    mapfile -t SUD_FILES < <(old_sudoers)
    for f in "${SUD_FILES[@]}"; do
        t="$(mktemp)"; sudo_xform "$f" > "$t"; SUD_NEW+=("$t")
        visudo -c -f "$t" >/dev/null 2>&1 || { rm -f "${SUD_NEW[@]}"; die "${f} 換名後的內容 visudo 檢查失敗,沒有修改任何東西"; }
    done
}

apply_sudoers() {
    [ "${#SUD_FILES[@]}" -gt 0 ] || return 0
    local i olds=()
    for i in "${!SUD_FILES[@]}"; do
        backup "${SUD_FILES[$i]}"
        olds+=("$(mktemp)"); cp -a "${SUD_FILES[$i]}" "${olds[-1]}"
        log "sudoers:${SUD_FILES[$i]} 的 ${FROM} 換成 ${TO}"
        cat "${SUD_NEW[$i]}" > "${SUD_FILES[$i]}"
    done
    if ! visudo -c >/dev/null 2>&1; then
        for i in "${!SUD_FILES[@]}"; do cat "${olds[$i]}" > "${SUD_FILES[$i]}"; done
        rm -f "${olds[@]}" "${SUD_NEW[@]}"
        die "帳號已經改名成 ${TO},但 sudoers 換名後 visudo -c 失敗,已把 sudoers 還原成舊名稱;請手動修正 sudoers 後重跑"
    fi
    rm -f "${olds[@]}" "${SUD_NEW[@]}"
}

fix_subid() {
    local f
    for f in $(old_subid); do
        backup "$f"
        if grep -q "^${TO}:" "$f"; then
            log "${f}:已有 ${TO},移除 ${FROM} 的行"; sed -i "/^${FROM}:/d" "$f"
        else
            log "${f}:${FROM} 換成 ${TO}"; sed -i "s/^${FROM}:/${TO}:/" "$f"
        fi
    done
}

fix_cron() {
    [ -e "$CRON_DIR/$FROM" ] || return 0
    [ -e "$CRON_DIR/$TO" ] && die "$CRON_DIR 裡 ${FROM} 和 ${TO} 都有 crontab,請手動合併"
    log "crontab 改名"
    mv "$CRON_DIR/$FROM" "$CRON_DIR/$TO"
    chown "$TO" "$CRON_DIR/$TO" 2>/dev/null || true
}

here() {
    [ "$DRY" -eq 1 ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    [ "${SUDO_USER:-}" != "$FROM" ] || die "不能用 ${FROM} 本人 sudo 執行(會停掉自己的連線),請用其他帳號或主控台的 root"
    local st todo=() uid sub=() sud=()
    st="$(state)"
    mapfile -t todo < <(account_todo "$st")
    if [[ " ${todo[*]} " == *" group "* ]] || { [ "$st" = renamed ] && ! getent group "$FROM" >/dev/null; }; then GRP=1; fi
    mapfile -t sud < <(old_sudoers)
    mapfile -t sub < <(old_subid)
    if [ "$st" = rename ]; then uid="$(uid_of "$FROM")"; else uid="$(uid_of "$TO")"; fi
    [ "$uid" -ge 1000 ] || die "UID ${uid} 是 root 或系統帳號,不處理"
    grep -Eiq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SSHD_CONFIG" \
        || die "$SSHD_CONFIG 沒有 Include /etc/ssh/sshd_config.d/*.conf,drop-in 不會生效;沒有修改任何東西"
    local cur="$FROM" why grps=()
    [ "$st" = renamed ] && cur="$TO"
    mapfile -t grps < <(groups_after "$cur")
    if why="$(login_blocked "$TO" "${grps[@]}")"; then die "改名後 ${TO} 會登入不了:${why};先調整 sshd 設定,沒有修改任何東西"; fi
    [ "$st" = renamed ] && log "${FROM} 已經改名成 ${TO},補做還沒完成的部分"
    if [[ " ${todo[*]} " == *" home "* ]] && [ -e "/home/$TO" ]; then die "/home/$TO 已經存在,不能把家目錄搬過去"; fi
    if [[ " ${todo[*]} " == *" group "* ]] && getent group "$TO" >/dev/null; then die "已經有 ${TO} 這個群組,不能把 ${FROM} 群組改名過去;沒有修改任何東西"; fi
    if [ -e "$CRON_DIR/$FROM" ] && [ -e "$CRON_DIR/$TO" ]; then die "$CRON_DIR 裡 ${FROM} 和 ${TO} 都有 crontab,請先手動合併;沒有修改任何東西"; fi
    if [ "$DRY" -eq 1 ]; then
        echo "  (dry-run) 帳號:${todo[*]:-不用改}"
        echo "  (dry-run) $OLD_DROPIN → $NEW_DROPIN:"; dropin_text | sed 's/^/    /'
        echo "  (dry-run) sudoers:${sud[*]:-不用改}"
        echo "  (dry-run) subuid/subgid:${sub[*]:-不用改}"
        pgrep -u "$uid" >/dev/null 2>&1 && echo "  (dry-run) 會停止 UID ${uid} 的程序"
        return 0
    fi
    "$SSHD" -t || die "目前的 sshd 設定就有錯,先修好再執行"
    if [ "${#sud[@]}" -gt 0 ]; then visudo -c >/dev/null 2>&1 || die "目前的 sudoers 就有錯,先修好再執行"; fi
    prepare_sudoers
    local f; for f in passwd group shadow gshadow subuid subgid; do backup "/etc/$f"; done
    add_new_dropin
    reload_sshd
    if [ "${#todo[@]}" -gt 0 ]; then
        stop_procs "$uid"
        if [[ " ${todo[*]} " == *" user "* ]]; then log "usermod -l ${TO} ${FROM}"; usermod -l "$TO" "$FROM" || die "usermod -l 失敗,${OLD_DROPIN} 保留"; fi
        if [[ " ${todo[*]} " == *" group "* ]]; then log "groupmod -n ${TO} ${FROM}"; groupmod -n "$TO" "$FROM" || die "groupmod -n 失敗,帳號已改名;重跑會補做"; fi
        if [[ " ${todo[*]} " == *" home "* ]]; then log "家目錄搬到 /home/${TO}"; usermod -d "/home/$TO" -m "$TO" || die "搬家目錄失敗,帳號已改名;重跑會補做"; fi
    fi
    apply_sudoers
    fix_subid
    fix_cron
    remove_old_dropin
    reload_sshd
    check || die "改名後檢查沒有通過"
}

check() {
    local bad=0 in out ia oa f
    getent group "$FROM" >/dev/null || GRP=1
    id "$FROM" >/dev/null 2>&1 && { echo "${FROM} 還存在"; bad=1; }
    id "$TO" >/dev/null 2>&1 || { echo "沒有 ${TO} 這個帳號"; return 1; }
    [ "$(getent group "$(id -g "$TO")" | cut -d: -f1)" != "$FROM" ] || { echo "${TO} 的主要群組還叫 ${FROM}"; bad=1; }
    [ "$(getent passwd "$TO" | cut -d: -f6)" != "/home/$FROM" ] || { echo "${TO} 的家目錄還是 /home/${FROM}"; bad=1; }
    [ ! -e "$OLD_DROPIN" ] || { echo "$OLD_DROPIN 還在"; bad=1; }
    [ "$(cat "$NEW_DROPIN" 2>/dev/null)" = "$(dropin_text)" ] || { echo "$NEW_DROPIN 不存在或內容不對"; bad=1; }
    for f in $(old_sudoers); do echo "${f} 還有 ${FROM}"; bad=1; done
    for f in $(old_subid); do echo "${f} 還有 ${FROM}"; bad=1; done
    [ ! -e "$CRON_DIR/$FROM" ] || { echo "$CRON_DIR/$FROM 還在"; bad=1; }
    ia="$(inside_ip)"; oa="$(outside_ip)"
    in="$(eff "$TO" "$ia")"; out="$(eff "$TO" "$oa")"
    grep -qx 'authenticationmethods publickey' <<< "$in" || { echo "${TO} 從網段內登入沒有限制只能用 key"; bad=1; }
    awk -v u="$TO" '$1=="denyusers"{for(i=2;i<=NF;i++) if($i==u) f=1} END{exit !f}' <<< "$out" || { echo "${TO} 從網段外的連線沒有被拒絕"; bad=1; }
    local grps=() why
    mapfile -t grps < <(id -nG "$TO" | tr ' ' '\n')
    if why="$(login_blocked "$TO" "${grps[@]}")"; then echo "${TO} 從網段內登入不了:${why}"; bad=1; fi
    [ "$bad" -eq 0 ] && echo "${FROM} 已改名成 ${TO}:只能用 key、只接受 ${SUBNET}"
    return "$bad"
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
    here)  parse "$@"; here ;;
    check) parse "$@"; check ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
