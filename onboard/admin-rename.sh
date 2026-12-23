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
DROPIN_DIR="/etc/ssh/sshd_config.d"
CRON_DIR="/var/spool/cron/crontabs"
SSHD="$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd)"
NAMECH='A-Za-z0-9_.-'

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

word_re() { echo "(^|[^${NAMECH}])${FROM}([^${NAMECH}]|\$)"; }
has_old() { grep -Eq "$(word_re)" "$1" 2>/dev/null; }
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

swap_dropin() {
    local want prev_old="" prev_new=""
    want="$(dropin_text)"
    if [ ! -e "$OLD_DROPIN" ] && [ "$(cat "$NEW_DROPIN" 2>/dev/null)" = "$want" ]; then
        log "$NEW_DROPIN 已經正確"; return 1
    fi
    if [ -e "$OLD_DROPIN" ]; then backup "$OLD_DROPIN"; prev_old="$(mktemp)"; cp -a "$OLD_DROPIN" "$prev_old"; fi
    if [ -e "$NEW_DROPIN" ]; then backup "$NEW_DROPIN"; prev_new="$(mktemp)"; cp -a "$NEW_DROPIN" "$prev_new"; fi
    log "寫入 $NEW_DROPIN"
    printf '%s\n' "$want" > "$NEW_DROPIN"; chmod 0644 "$NEW_DROPIN"
    [ -z "$prev_old" ] || { log "移除 $OLD_DROPIN"; rm -f "$OLD_DROPIN"; }
    if ! "$SSHD" -t 2>&1; then
        if [ -n "$prev_new" ]; then cat "$prev_new" > "$NEW_DROPIN"; else rm -f "$NEW_DROPIN"; fi
        [ -z "$prev_old" ] || cp -a "$prev_old" "$OLD_DROPIN"
        rm -f "$prev_old" "$prev_new"
        die "sshd -t 檢查失敗,已還原 sshd drop-in,帳號沒有改動"
    fi
    rm -f "$prev_old" "$prev_new"
    return 0
}

fix_sudoers() {
    local files=() f tmps=()
    mapfile -t files < <(old_sudoers)
    [ "${#files[@]}" -gt 0 ] || return 0
    for f in "${files[@]}"; do
        backup "$f"
        tmps+=("$(mktemp)"); cp -a "$f" "${tmps[-1]}"
        log "sudoers:${f} 的 ${FROM} 換成 ${TO}"
        sed -E -i ":a;s/$(word_re)/\\1${TO}\\2/;ta" "$f"
    done
    if ! visudo -c >/dev/null 2>&1; then
        local i; for i in "${!files[@]}"; do cat "${tmps[$i]}" > "${files[$i]}"; done
        rm -f "${tmps[@]}"
        die "visudo -c 檢查失敗,已還原 sudoers"
    fi
    rm -f "${tmps[@]}"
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
    mapfile -t sud < <(old_sudoers)
    mapfile -t sub < <(old_subid)
    if [ "$st" = rename ]; then uid="$(uid_of "$FROM")"; else uid="$(uid_of "$TO")"; fi
    [ "$st" = renamed ] && log "${FROM} 已經改名成 ${TO},補做還沒完成的部分"
    if [[ " ${todo[*]} " == *" home "* ]] && [ -e "/home/$TO" ]; then die "/home/$TO 已經存在,不能把家目錄搬過去"; fi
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
    local f; for f in passwd group shadow gshadow subuid subgid; do backup "/etc/$f"; done
    local reload=0
    swap_dropin && reload=1
    if [ "${#todo[@]}" -gt 0 ]; then
        stop_procs "$uid"
        if [[ " ${todo[*]} " == *" user "* ]]; then log "usermod -l ${TO} ${FROM}"; usermod -l "$TO" "$FROM"; fi
        if [[ " ${todo[*]} " == *" group "* ]]; then log "groupmod -n ${TO} ${FROM}"; groupmod -n "$TO" "$FROM"; fi
        if [[ " ${todo[*]} " == *" home "* ]]; then log "家目錄搬到 /home/${TO}"; usermod -d "/home/$TO" -m "$TO"; fi
    fi
    fix_subid
    fix_sudoers
    fix_cron
    if [ "$reload" -eq 1 ]; then log "重新載入 sshd"; systemctl reload ssh 2>/dev/null || systemctl reload sshd; fi
    check || die "改名後檢查沒有通過"
}

check() {
    local bad=0 in out ia oa f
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
