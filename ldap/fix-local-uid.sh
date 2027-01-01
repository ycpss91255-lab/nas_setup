#!/usr/bin/env bash
# 把目標機器上和 NAS 本機帳號編號重疊的本機帳號改號,讓 NFS 不會認錯人。
# NFS(sec=sys)只看編號:NAS 本機帳號用 uid 1000 起、群組 100 是 everyone;
# Ubuntu 第一個帳號也是 uid 1000,而且會加入群組 100(users)。
# 在 install-nas-folders.sh 之前執行;那支腳本遇到撞號會停下來。
#
# 主要用法:在你自己的電腦上執行,不帶參數,依序回答問題。
#   bash fix-local-uid.sh
#
#   1. 目標機器 [SSH_USER@]IP(SSH_USER 可省略,省略就用 ssh 設定;
#      IP 也可以寫 ~/.ssh/config 的名稱),再輸入密碼,可以連續加多台
#      SSH_USER 必須是「不需要改號」的帳號,例如有 sudo 的 LDAP 帳號;
#      要改號的帳號在改的時候不能登入中
#   2. 逐台列出要改的帳號與新編號,輸入 y 後全部自動完成
# 第 2 步確認之前,任何機器都不會被修改。
#
# 遠端還原(沒有記錄的機器不用還原,不能搭配 --uid 或 --merge-to-ldap):
#   bash fix-local-uid.sh restore --host [USER@]IP[,..] [--dry-run] [--allow-bind-mounts] [--yes]
# 在目標機器上直接執行:
#   sudo bash fix-local-uid.sh restore [--dry-run] [--allow-bind-mounts]
#   --dry-run 只列出要還原的項目。--merge-to-ldap 已刪除本機帳號與密碼,無法還原。
#   sudo bash fix-local-uid.sh here    # 改這一台
#   sudo bash fix-local-uid.sh bind-mounts [--merge-to-ldap LIST]
#                                     # 唯讀,每行列出一個受影響的來源
#   bash fix-local-uid.sh check        # 唯讀,只列出撞號的帳號
#
# 每個要改的帳號會:
#   - 結束它所有的登入與程式(先 TERM,再 KILL)
#   - usermod -u <新編號>(家目錄裡的檔案會一起改)
#   - 全機本地磁碟上其他屬於舊編號的檔案改成新編號(略過清單裡的目錄不動)
#   - linger 設定保留
# 群組 100(users)的所有成員都會被移出這個群組;主要群組(id -g)是 100 或 0
# 的帳號,主要群組改成自己的同名群組(沒有就建立)。
# 帳號名稱、密碼、sudo 等其他設定都不變。
# 容器裡的使用者編號常常也是 1000,但不屬於主機上的本機帳號,改號與併入 LDAP 都不動:
#   - 檔案:掃描全機時不進入略過清單的目錄,也略過掛在它們底下的掛載點。清單是
#     CFG_SKIP_DIRS(預設 docker、containerd、K3s、kubelet 的資料目錄),加上從設定
#     讀到的 docker data-root 與 k3s data-dir
#   - 程序:cgroup 屬於 docker、K3s 等系統容器的程序不結束(使用者自己跑的 rootless
#     容器在 user.slice 底下,仍算他的程式)
# docker bind mount 的來源不會自動略過,改號或併入 LDAP 可能讓容器看到錯的擁有者。
# 動手前列出受影響的來源(含停止的容器),另外確認。沒有 docker 指令就不檢查。
# 只查系統的 docker,不含 rootless docker、K3s hostPath;來源是 / 的不列。
# 查不到時,here 也要確認,從自己的電腦執行會跳過那台,bind-mounts 會回報錯誤。
# 非互動執行要事先加 --allow-bind-mounts 才能同意,--yes 不算同意。
# 之後新增的本機帳號也從新編號開始、不加入群組 100:
#   /etc/login.defs   UID_MIN、GID_MIN(useradd 用)
#   /etc/adduser.conf FIRST_UID、FIRST_GID、USERS_GID=-1(adduser 用)
#   原檔第一次修改前備份成 <檔名>.bak-fix-local-uid;已經設好就不動。
#
# 併入 LDAP(--merge-to-ldap):本機帳號和同名的 LDAP 帳號是同一個人時,把本機帳號
# 併入 LDAP,之後登入就是 LDAP 帳號。這台要先裝好 LDAP(install-sssd-ldap.sh)。
# 每個列出的帳號會:
#   - 確認本機 /etc/passwd 有(不分大小寫,這台沒有就跳過)、getent -s sss passwd 查得到
#   - 結束它所有的登入與程式(先 TERM,再 KILL)
#   - userdel(不加 -r,家目錄保留);同名的主要群組沒有其他成員就刪除
#   - 本地磁碟上屬於舊 uid 的檔案改成 LDAP 的 uid;舊主要群組是自己的同名群組
#     而且已刪除時,舊 gid 的檔案改成 LDAP 的主要群組(users 等共用群組不動)
#   - 家目錄路徑和 LDAP 的不同就搬過去(LDAP 的路徑已存在就不做)
#   - linger 設定保留
# 併入在改號之前做;不能併入登入用的帳號。
#
# 參數
#   --host [SSH_USER@]IP   目標機器,可重複或用逗號 a,b,c。預設執行時詢問
#   --uid N                第一個新編號,預設 5000;要改多個帳號時依序找下一個沒用過的
#   --merge-to-ldap LIST   要併入 LDAP 的同名本機帳號,逗號分隔(見上面「併入 LDAP」)
#   --yes                  跳過一般確認(here 遇到 bind mount 需要確認時停止)
#   --allow-bind-mounts    同意修改 bind mount 來源裡的檔案
#   -h, --help             顯示這份說明
#
# 範例:
#   bash fix-local-uid.sh --host <LDAP_USER>@<HOST_IP>
#   bash fix-local-uid.sh --host <LDAP_USER>@<HOST_IP> --merge-to-ldap <NAME>
set -euo pipefail

# ===== 預設值(可以直接改)=================================================
# 命令列有給的參數優先;沒給就用這裡的值;這裡也空白才會互動詢問。
CFG_HOSTS=""          # --host,例如 ldapuser@192.168.1.21,ldapuser@192.168.1.22
CFG_UID=5000          # --uid,改號從這個編號開始
CFG_YES=0             # 1 = 同 --yes
CFG_SKIP_DIRS="/var/lib/docker,/var/lib/containerd,/var/lib/rancher,/var/lib/kubelet"  # 掃描全機檔案時略過的目錄,逗號分隔
# =========================================================================

SELF="$(readlink -f "${BASH_SOURCE[0]}")"

RESTORE_DIR="/var/lib/fix-local-uid-restore"
STATE_DIR="/var/lib/fix-local-uid"
CONFLICT_MIN=1000        # NAS local accounts start here
CONFLICT_MAX=4999
NEW_UID_START="$CFG_UID"
NAS_GID=100              # NAS "everyone" == Ubuntu "users"
SKIP_DIRS=()
IFS=',' read -ra _sd <<< "$CFG_SKIP_DIRS"
for _d in "${_sd[@]}"; do
    _d="$(echo "$_d" | xargs)"; _d="${_d%/}"
    [[ "$_d" == /?* ]] && SKIP_DIRS+=("$_d")
done
unset _sd _d

ASSUME_YES=0
ALLOW_BIND_MOUNTS=0
FAILED=0
restoring=0
DRY_RUN=0
ARG_HOSTS=()
MERGE=()
WORK=""
T_HOST=(); T_USER=(); T_SHOW=(); T_ROOT=(); T_PLAN=(); T_BINDS=()
SO=()
REASON=""

die()  { echo "錯誤:$*" >&2; exit 1; }
warn() { echo "警告:$*" >&2; }
log()  { echo "==> $*"; }
usage() {
    sed -n '2,/^set -euo/p' "$SELF" | sed '$d' | sed -E 's/^# ?//'
    exit "${1:-1}"
}

[ "${1:-}" != bind-mounts ] && [ -t 1 ] && printf '\e[?1004l'
flush_stdin() {
    [ -t 0 ] || return 0
    local _t; while read -r -t 0.05 -n 4096 _t 2>/dev/null; do :; done; return 0
}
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
valid_name() { [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]; }

# --- on THIS machine --------------------------------------------------------
# conflicting local accounts: "name uid" per line (only /etc/passwd)
conflict_users() {
    awk -F: -v a="$CONFLICT_MIN" -v b="$CONFLICT_MAX" '$3>=a && $3<=b {print $1, $3}' /etc/passwd
}
# members of group 100 (comma list from /etc/group)
gid100_members() { awk -F: -v g="$NAS_GID" '$3==g {print $4}' /etc/group; }
# human accounts whose PRIMARY group (id -g, /etc/passwd) is 100 or 0: "name gid"
primary_gid_users() {
    awk -F: -v g="$NAS_GID" '$3>=1000 && $3<60000 && ($4==g || $4==0) {print $1, $4}' /etc/passwd
}

# newuser_missing MIN: settings that still let NEW local accounts get a uid/gid
# below MIN or join group 100 (one per line; empty = fine). Also sent to hosts
# with declare -f, so keep it self-contained.
newuser_missing() {
    local min="$1"
    awk -v m="$min" '$1=="UID_MIN"{u=$2+0} $1=="GID_MIN"{g=$2+0}
        END{if(u<m)print "login.defs UID_MIN"; if(g<m)print "login.defs GID_MIN"}' /etc/login.defs 2>/dev/null
    [ -f /etc/adduser.conf ] || return 0
    awk -F= -v m="$min" '/^[ \t]*FIRST_UID=/{u=$2+0} /^[ \t]*FIRST_GID=/{g=$2+0} /^[ \t]*USERS_GID=/{x=$2}
        END{if(u<m)print "adduser.conf FIRST_UID"; if(g<m)print "adduser.conf FIRST_GID"; if(x!="-1")print "adduser.conf USERS_GID"}' /etc/adduser.conf
}

save_restore() (
    local tmp
    umask 077
    install -d -m 700 "$RESTORE_DIR"
    tmp="$(mktemp "$RESTORE_DIR/.tmp.XXXXXX")"
    trap 'rm -f "$tmp"' EXIT
    printf '%s\n' "$2" > "$tmp"
    sync "$tmp" || return 1
    mv -T "$tmp" "$RESTORE_DIR/$1"
)

valid_restore() {
    local line extra
    { IFS= read -r line && ! IFS= read -r extra && [ -z "$extra" ]; } < "$1" || return 1
    case "${1##*/}" in
        uid:*) [[ "$line" =~ ^[0-9]+\ [0-9]+(\ [01])?$ ]] ;;
        gid:*) [[ "$line" =~ ^[0-9]+\ [0-9]+\ [0-9]+\ ([01]|pending)(\ restore)?$ ]] ;;
        member:*) [[ "$line" =~ ^[0-9]+$ ]] ;;
        conf:login.defs|conf:adduser.conf) [[ "$line" =~ ^[a-f0-9]{64}(\ [a-f0-9]{64}){1,2}$ ]] ;;
        *) return 1 ;;
    esac
}

stale_restore() { die "$1 ($rec),請確認後刪除該檔再重跑 restore"; }

digest() { sha256sum < "$1" | cut -d' ' -f1; }

backup_once() {
    local file="$1" bak="$1.bak-fix-local-uid" rec="$RESTORE_DIR/conf:${1##*/}" hash orig
    if [ -f "$rec" ] && valid_restore "$rec"; then
        local previous actual
        read -r hash orig previous < "$rec"
        actual="$(digest "$file")"
        if { [ "$actual" != "$hash" ] && [ "$actual" != "$previous" ]; } ||
           [ ! -f "$bak" ] || [ "$(digest "$bak")" != "$orig" ]; then
            warn "$file 或備份與記錄不符,之後無法自動還原這個檔案"
            rm "$rec"
            printf -v "$2" 0
        fi
    elif [ -e "$bak" ]; then
        if cmp -s "$file" "$bak"; then return 0; fi
        rm -f "$rec"
        warn "$bak 已存在但沒有還原記錄,保留備份,之後無法自動還原這個檔案"
        printf -v "$2" 0
    else
        local tmp
        tmp="$(mktemp "$bak.XXXXXX")"
        cp -a "$file" "$tmp"
        mv -T "$tmp" "$bak"
    fi
}

save_config() {
    local hash orig previous
    if [ "$3" = 0 ]; then
        mv -f "$2" "$1"
        return
    fi
    previous="$(digest "$1")"
    hash="$(digest "$2")"
    orig="$(digest "$1.bak-fix-local-uid")"
    save_restore "conf:${1##*/}" "$hash $orig $previous"
    mv -f "$2" "$1"
    save_restore "conf:${1##*/}" "$hash $orig"
}

# fix_newuser_defaults: new local accounts start at NEW_UID_START, no group 100
fix_newuser_defaults() {
    local miss k save_f=1 save_a=1 f="/etc/login.defs" a="/etc/adduser.conf"
    miss="$(newuser_missing "$NEW_UID_START")"
    [ -n "$miss" ] || return 0
    if grep -q '^login.defs' <<< "$miss"; then
        backup_once "$f" save_f
        f="$(mktemp /etc/login.defs.XXXXXX)"
        cp -a /etc/login.defs "$f"
    fi
    if grep -q '^adduser.conf' <<< "$miss"; then
        backup_once "$a" save_a
        a="$(mktemp /etc/adduser.conf.XXXXXX)"
        cp -a /etc/adduser.conf "$a"
    fi
    while read -r _ k; do
        case "$k" in
            UID_MIN|GID_MIN)
                if grep -qE "^[[:space:]]*${k}[[:space:]]" "$f"; then
                    sed -i -E "s/^[[:space:]]*${k}[[:space:]].*/${k}\t\t\t${NEW_UID_START}/" "$f"
                else echo "${k} ${NEW_UID_START}" >> "$f"; fi ;;
            FIRST_UID|FIRST_GID|USERS_GID)
                local v="$NEW_UID_START"; [ "$k" = USERS_GID ] && v=-1
                if grep -qE "^[[:space:]]*${k}=" "$a"; then
                    sed -i -E "s/^[[:space:]]*${k}=.*/${k}=${v}/" "$a"
                elif grep -qE "^#[[:space:]]*${k}=" "$a"; then
                    sed -i -E "0,/^#[[:space:]]*${k}=/s//${k}=/; s/^${k}=.*/${k}=${v}/" "$a"
                else echo "${k}=${v}" >> "$a"; fi
                # USERS_GID and USERS_GROUP together is a configuration error
                [ "$k" = USERS_GID ] && sed -i -E 's/^([[:space:]]*USERS_GROUP=)/#\1/' "$a" ;;
        esac
    done <<< "$miss"
    if [ "$f" != /etc/login.defs ]; then save_config /etc/login.defs "$f" "$save_f"; fi
    if [ "$a" != /etc/adduser.conf ]; then save_config /etc/adduser.conf "$a" "$save_a"; fi
    log "$(hostname):之後新增的本機帳號從 ${NEW_UID_START} 開始、不加入群組 ${NAS_GID}"
}

# next unused uid >= $1 (also skips numbers in use as a group, to keep it clean)
next_free_uid() {
    local n="$1"
    while getent passwd "$n" >/dev/null || getent group "$n" >/dev/null; do n=$((n+1)); done
    echo "$n"
}

check_tool() {
    local c m p
    local n; n="$(newuser_missing "$NEW_UID_START")"
    c="$(conflict_users)"; m="$(gid100_members)"; p="$(primary_gid_users)"
    [ -z "$(pending_names)" ] || { echo "上次沒做完的帳號(重跑 here 會繼續):"; pending_names | sed 's/^/    /'; }
    [ -z "$n" ] || { echo "新帳號的編號設定還沒改:"; echo "$n" | sed 's/^/    /'; }
    if [ -z "$c$m$p" ]; then log "$(hostname):沒有撞號的本機帳號"; return 0; fi
    [ -z "$c" ] || { echo "uid ${CONFLICT_MIN}–${CONFLICT_MAX} 的本機帳號:"; echo "$c" | sed 's/^/    /'; }
    [ -z "$m" ] || echo "群組 ${NAS_GID} 的成員:$m"
    [ -z "$p" ] || { echo "主要群組(id -g)是 ${NAS_GID} 或 0 的帳號:"; echo "$p" | sed 's/^/    /'; }
    return 0
}

# fix_primary_gid USER: primary group -> a group of its own (same name; created
# if missing). usermod -g also moves the home files of the old primary group.
fix_primary_gid() {
    local u="$1" g gid created=0 prev_uid prev_old prev_gid prev_created pending rec="$RESTORE_DIR/gid:$1" old uid
    old="$(id -g "$u")"; uid="$(id -u "$u")"
    if getent group "$u" >/dev/null; then
        g="$u"; gid="$(getent group "$u" | cut -d: -f3)"
        [ "$gid" != "$NAS_GID" ] && [ "$gid" != 0 ] || die "$u 的同名群組編號是 $gid,請手動處理"
    else
        gid="$(id -u "$u")"
        getent group "$gid" >/dev/null && gid="$(next_free_uid "$NEW_UID_START")"
        created=1; g="$u"
    fi
    if [ -f "$rec" ] && valid_restore "$rec"; then
        read -r prev_uid prev_old prev_gid prev_created pending < "$rec"
        [ -z "$pending" ] || die "$u:還原尚未完成,請重跑 restore"
    fi
    if [ "$created" = 0 ]; then
        if [ "${prev_uid:-} ${prev_old:-} ${prev_gid:-}" = "$uid $old $gid" ] &&
           [[ "$prev_created" = pending || "$prev_created" = 1 ]]; then
            created=1
        fi
        save_restore "gid:$u" "$uid $old $gid $created"
    else
        save_restore "gid:$u" "$uid $old $gid pending"
        groupadd -g "$gid" "$u"
        save_restore "gid:$u" "$uid $old $gid 1"
        log "$u:建立群組 $g($gid)"
    fi
    usermod -g "$g" "$u"
    log "$u:主要群組改成 $g($gid)"
}

# writable local filesystems (no network / virtual / read-only mounts)
local_mounts() {
    local m
    findmnt -rn -o TARGET,FSTYPE,OPTIONS | awk '$3 !~ /^ro(,|$)/ && $2 !~ /^(nfs|nfs4|cifs|smb3|fuse\..*|autofs|proc|sysfs|devtmpfs|devpts|tmpfs|cgroup2?|securityfs|pstore|bpf|debugfs|tracefs|configfs|fusectl|mqueue|hugetlbfs|efivarfs|binfmt_misc|overlay|squashfs|nsfs|ramfs|rpc_pipefs)$/ {print $1}' | sort -u \
        | while IFS= read -r m; do skipped_dir "$m" || printf '%s\n' "$m"; done
}

container_data_dirs() {
    sed -nE 's/.*"data-root"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' /etc/docker/daemon.json 2>/dev/null || true
    sed -nE "s/^[[:space:]]*[\"']?data-dir[\"']?[[:space:]]*:[[:space:]]*[\"']?([^\"'[:space:]#]+).*/\1/p" \
        /etc/rancher/k3s/config.yaml /etc/rancher/k3s/config.yaml.d/*.yaml 2>/dev/null || true
    cat /etc/systemd/system/k3s*.service /etc/systemd/system/k3s*.service.d/*.conf 2>/dev/null | tr -d "\\\\\"'" | tr '\n=' '  ' \
        | grep -oE -- '(--data-dir|[[:space:]]-d)[[:space:]]+/[^[:space:]]+' | awk '{print $2}' || true
}

complete_skip_dirs() {
    local d r
    while IFS= read -r d; do d="${d%/}"; [[ "$d" == /?* ]] && SKIP_DIRS+=("$d"); done < <(container_data_dirs)
    for d in "${SKIP_DIRS[@]}"; do
        r="$(readlink -f "$d" 2>/dev/null || true)"
        [ -z "$r" ] || [ "$r" = "$d" ] || [ "$r" = / ] || SKIP_DIRS+=("$r")
    done
}

skipped_dir() {
    local d
    for d in "${SKIP_DIRS[@]}"; do
        case "${1%/}/" in "$d"/*) return 0 ;; esac
    done
    return 1
}

bind_sources() {
    command -v docker >/dev/null || return 0
    docker ps -aq | xargs -r docker inspect --type container \
        --format '{{range .Mounts}}{{if eq .Type "bind"}}{{println .Source}}{{end}}{{end}}' \
        | sed '/^$/d' | LC_ALL=C sort -u
}

affected_binds() {
    local sources src real hit x m u uid gid owner tests=("$@") pr=() all=() locals=() roots=() SKIP_DIRS=("${SKIP_DIRS[@]}")
    while IFS= read -r x; do
        IFS=: read -r m u uid gid hit < "$STATE_DIR/$x" || true
        [[ "$uid" =~ ^[0-9]+$ ]] || continue
        tests+=(${tests[0]+-o} -uid "$uid")
        if [ "$m" = merge ] && [ "${hit##*:}" = "$u" ] && [[ "$gid" =~ ^[0-9]+$ ]]; then tests+=(-o -gid "$gid"); fi
    done < <(pending_names)
    [ ${#plan[@]} -gt 0 ] || [ ${#mplan[@]} -gt 0 ] || [ ${#tests[@]} -gt 0 ] || return 0
    sources="$(bind_sources)" || return 1
    [ -n "$sources" ] || return 0
    complete_skip_dirs
    for x in "${SKIP_DIRS[@]}"; do pr+=(-path "$x" -prune -o); done
    mapfile -t all < <(findmnt -rn -o TARGET | awk '{print $1}')
    mapfile -t locals < <(local_mounts)
    [ ${#all[@]} -gt 0 ] || return 1
    for x in "${plan[@]}"; do
        read -r _ uid _ <<< "$x"
        tests+=(${tests[0]+-o} -uid "$uid")
    done
    for x in "${mplan[@]}"; do
        IFS=: read -r u uid gid _ <<< "$x"
        tests+=(${tests[0]+-o} -uid "$uid")
        if awk -F: -v u="$u" -v g="$gid" '
            FILENAME=="/etc/group" && $3==g {
                if ($1!=u || ($4!="" && $4!=u)) exit 1
                own=1
            }
            FILENAME=="/etc/passwd" && $4==g && $1!=u {exit 1}
            END {if (!own) exit 1}' /etc/group /etc/passwd; then
            tests+=(-o -gid "$gid")
        fi
    done
    while IFS= read -r src; do
        [ "$src" != / ] && [ -e "$src" ] || continue
        real="$(readlink -f "$src")"
        ! skipped_dir "$real" || continue
        owner=""; roots=()
        for m in "${all[@]}"; do
            case "$real/" in "${m%/}/"*) [ ${#m} -lt ${#owner} ] || owner="$m" ;; esac
        done
        for m in "${locals[@]}"; do
            [ "$m" != "$owner" ] || roots+=("$real")
            case "$m" in "$real"/*) roots+=("$m") ;; esac
        done
        [ ${#roots[@]} -gt 0 ] || continue
        hit="$(find "${roots[@]}" -xdev -ignore_readdir_race "${pr[@]}" \( "${tests[@]}" \) -print -quit)" || return 1
        [ -z "$hit" ] || printf '%s\n' "$src"
    done <<< "$sources"
}

confirm_binds() {
    local a
    [ "$ALLOW_BIND_MOUNTS" -eq 0 ] || return 0
    if [ ! -t 0 ] || { [ "$1" = here ] && [ "$ASSUME_YES" -eq 1 ]; }; then
        die "沒有修改任何東西。確認可以改之後,單獨執行 fix-local-uid.sh 並加 --allow-bind-mounts;由 onboard.sh 或 install-all.sh 呼叫時,做完再重跑原本的步驟"
    fi
    read -rp "容器裡可能會看到錯的擁有者,確定繼續?[y/N] " a && [[ "$a" =~ ^[Yy]$ ]] \
        || die "已中止,沒有修改任何東西"
}

owned_files() {
    local m d rc=0 pr=() SKIP_DIRS=("${SKIP_DIRS[@]}")
    complete_skip_dirs
    for d in "${SKIP_DIRS[@]}"; do pr+=(${pr[0]+-o} -path "$d"); done
    while IFS= read -r m; do
        if [ ${#pr[@]} -gt 0 ]; then
            find "$m" -xdev -ignore_readdir_race \( "${pr[@]}" \) -prune -o "$1" "$2" -print0 2>/dev/null || rc=1
        else
            find "$m" -xdev -ignore_readdir_race "$1" "$2" -print0 2>/dev/null || rc=1
        fi
    done < <(local_mounts)
    wait "$!" || rc=1
    return "$rc"
}

proc_cgroup() { cat "/proc/$1/cgroup" 2>/dev/null; }

in_container() {
    proc_cgroup "$1" | grep -v '/user\.slice/' \
        | grep -qE '/(docker|kubepods|cri-containerd|containerd|k8s\.io|crio|libpod|nerdctl)[-/.]'
}

user_pids() {
    local p
    for p in $(pgrep -u "$1" || true); do in_container "$p" || echo "$p"; done
}

stop_user() {
    local u="$1" old="$2" i
    loginctl terminate-user "$u" 2>/dev/null || true
    for i in 1 2 3 4 5; do [ -n "$(user_pids "$old")" ] || break; sleep 1; done
    if [ -n "$(user_pids "$old")" ]; then
        # shellcheck disable=SC2046
        kill -TERM $(user_pids "$old") 2>/dev/null || true; sleep 2
        # shellcheck disable=SC2046
        kill -KILL $(user_pids "$old") 2>/dev/null || true; sleep 1
    fi
    [ -z "$(user_pids "$old")" ]
}

state_save() {
    install -d -m 755 "$STATE_DIR"
    printf '%s\n' "$2" > "$STATE_DIR/$1:tmp"
    sync "$STATE_DIR/$1:tmp"
    mv "$STATE_DIR/$1:tmp" "$STATE_DIR/$1"
}
state_clear() { rm -f "$STATE_DIR/$1"; rmdir "$STATE_DIR" 2>/dev/null || true; }
pending_names() (
    local f
    shopt -s dotglob
    for f in "$STATE_DIR"/*; do
        case "$f" in *:*) continue ;; esac
        [ ! -f "$f" ] || basename "$f"
    done
)

fix_user() {
    local u="$1" old="$2" new="$3" linger=0
    log "$u:uid $old -> $new"
    [ -e "/var/lib/systemd/linger/$u" ] && linger=1
    if [ "$restoring" = 1 ]; then
        linger="${saved_linger:-$linger}"
        save_restore "uid:$u" "$new $old $linger"
    else
        local first="$old" last pending kind rest recorded
        if [ -f "$RESTORE_DIR/uid:$u" ] && valid_restore "$RESTORE_DIR/uid:$u"; then
            read -r first last pending < "$RESTORE_DIR/uid:$u"
            [ -z "$pending" ] || die "$u:還原尚未完成,請重跑 restore"
            [ "$last" = "$old" ] || first="$old"
        fi
        save_restore "uid:$u" "$first $new"
        for kind in member gid; do
            if [ -f "$RESTORE_DIR/$kind:$u" ] && valid_restore "$RESTORE_DIR/$kind:$u"; then
                read -r recorded rest < "$RESTORE_DIR/$kind:$u"
                [ "$recorded" = "$old" ] || continue
                save_restore "$kind:$u" "$new${rest:+ $rest}"
            fi
        done
        state_save "$u" "fix:$u:$old:$new:$linger"
    fi
    [ "$linger" -eq 0 ] || loginctl disable-linger "$u" 2>/dev/null || true
    stop_user "$u" "$old" || die "$u 還有程式在執行,沒有改號"
    usermod -u "$new" "$u"
    fix_user_files "$u" "$old" "$new" "$linger"
}

fix_user_files() {
    local u="$1" old="$2" new="$3" linger="$4" bad=0
    reown -uid "$old" chown "$new"
    [ "$REOWN_N" -eq 0 ] || log "$u:家目錄以外另外改了 $REOWN_N 個檔案的擁有者"
    [ "$linger" -eq 0 ] || loginctl enable-linger "$u" 2>/dev/null || { bad=1; warn "$u:linger 設定失敗,請檢查後重跑"; }
    [ "$REOWN_BAD" -eq 0 ] || { bad=1; warn "$u:有 $REOWN_BAD 個檔案改不了,請檢查後重跑(find / -xdev -uid $old)"; }
    if [ "$bad" -ne 0 ]; then FAILED=1
    elif [ "$restoring" = 1 ]; then rm "$RESTORE_DIR/uid:$u"
    else state_clear "$u"; fi
}

merge_check() {
    local n l ent ln ou og oh lu lg lh
    for n in "$@"; do
        l="$(awk -F: -v n="$n" 'tolower($1)==tolower(n) {print $1; exit}' /etc/passwd)"
        [ -n "$l" ] || continue
        ent="$(getent -s sss passwd "$n" || getent -s sss passwd "$l")" || { echo "ERR ${l}:LDAP 查不到 ${n}(這台裝好 LDAP 了嗎?)"; continue; }
        IFS=: read -r ln _ lu lg _ lh _ <<< "$ent"
        IFS=: read -r _ _ ou og _ oh _ < <(awk -F: -v l="$l" '$1==l' /etc/passwd)
        [ "$ou" -ge 1000 ] || { echo "ERR ${l}:本機 uid ${ou} 是系統帳號,不併入"; continue; }
        if [ "$oh" != "$lh" ] && [ -e "$lh" ]; then echo "ERR ${l}:LDAP 的家目錄 ${lh} 已經存在,本機家目錄 ${oh} 搬不過去"; continue; fi
        echo "OK:${l}:${ou}:${og}:${oh}:${lu}:${lg}:${lh}:${ln}"
    done
}

reown() {
    local test="$1" old="$2" cmd="$3" new="$4" f
    REOWN_N=0; REOWN_BAD=0
    while IFS= read -r -d '' f; do
        if "$cmd" -h "$new" "$f" 2>/dev/null; then REOWN_N=$((REOWN_N+1))
        elif [ -e "$f" ] || [ -L "$f" ]; then REOWN_BAD=$((REOWN_BAD+1)); warn "改不了:$f"; fi
    done < <(owned_files "$test" "$old")
    if ! wait "$!"; then
        REOWN_BAD=$((REOWN_BAD+1))
        warn "掃描檔案失敗(find $test $old),請檢查後重跑"
    fi
}

merge_user() {
    local l ou og lu lg linger=0 gname
    IFS=: read -r l ou og _ lu lg _ <<< "$1"
    log "$l:併入 LDAP,uid $ou -> $lu,主要群組 $og -> $lg"
    [ -e "/var/lib/systemd/linger/$l" ] && linger=1
    gname="$(awk -F: -v g="$og" '$3==g {print $1; exit}' /etc/group)"
    state_save "$l" "merge:$1:$linger:$gname"
    [ "$linger" -eq 0 ] || loginctl disable-linger "$l" 2>/dev/null || true
    stop_user "$l" "$ou" || die "$l 還有程式在執行,沒有併入"
    userdel "$l"
    log "$l:刪除本機帳號(家目錄保留)"
    merge_user_files "$1:$linger:$gname"
}

merge_user_files() {
    local l ou og oh lu lg lh ln linger gname gid name bad=0
    IFS=: read -r l ou og oh lu lg lh ln linger gname <<< "$1"
    rm -f "$RESTORE_DIR/uid:$l" "$RESTORE_DIR/gid:$l" "$RESTORE_DIR/member:$l"
    if [ "$gname" = "$l" ]; then
        gid="$(awk -F: -v l="$l" -v g="$og" '$1==l && $3!=g {print $3; exit}' /etc/group)"
        [ -z "$gid" ] || die "$l:群組 $l 的編號現在是 $gid,不是記錄裡的 $og。請手動處理後重跑"
        name="$(awk -F: -v l="$l" -v g="$og" '$3==g && $1!=l {print $1; exit}' /etc/group)"
        [ -z "$name" ] || die "$l:舊群組編號 $og 現在是 $name 的,分不出檔案是誰的。請手動處理後重跑"
    fi
    if [ "$gname" = "$l" ] && awk -F: -v g="$l" '$1==g {f=1} END {exit !f}' /etc/group; then
        if [ -z "$(awk -F: -v g="$l" '$1==g {print $4}' /etc/group)" ] && ! awk -F: -v g="$og" '$4==g {f=1} END {exit !f}' /etc/passwd; then
            groupdel "$l"
        else
            warn "$l:本機群組 $l 還有其他成員,保留"
        fi
    fi
    reown -uid "$ou" chown "$lu"
    log "$l:${REOWN_N} 個檔案的擁有者改成 $lu"
    [ "$REOWN_BAD" -eq 0 ] || { bad=1; warn "$l:有 $REOWN_BAD 個檔案擁有者改不了,請檢查後重跑(find / -xdev -uid $ou)"; }
    if [ "$gname" = "$l" ] && ! awk -F: -v g="$og" '$3==g {f=1} END {exit !f}' /etc/group; then
        log "$l:本機群組 $l 已刪除"
        reown -gid "$og" chgrp "$lg"
        log "$l:${REOWN_N} 個檔案的群組改成 $lg"
        [ "$REOWN_BAD" -eq 0 ] || { bad=1; warn "$l:有 $REOWN_BAD 個檔案群組改不了,請檢查後重跑(find / -xdev -gid $og)"; }
    else
        log "$l:舊主要群組 ${gname:-$og} 保留(共用群組或還有其他成員),檔案群組不動"
    fi
    if [ "$oh" != "$lh" ] && [ -d "$oh" ] && [ -e "$lh" ]; then
        bad=1; warn "$l:$oh 還沒搬到 $lh,但 $lh 已經存在。請手動合併、移開 $oh 後重跑"
    elif [ "$oh" != "$lh" ] && [ -d "$oh" ]; then
        mkdir -p "$(dirname "$lh")"
        mv "$oh" "$lh"
        log "$l:家目錄 $oh 搬到 $lh"
    fi
    sss_cache -u "$ln" 2>/dev/null || true
    [ "$linger" -eq 0 ] || loginctl enable-linger "$ln" 2>/dev/null || { bad=1; warn "$ln:linger 設定失敗,請檢查後重跑"; }
    getent passwd "$ln" || warn "$ln:getent passwd 查不到,請檢查 sssd"
    if [ "$bad" -eq 0 ]; then state_clear "$l"; else FAILED=1; fi
}

resume_pending() {
    local n kind rest u old new linger cur owner
    while IFS= read -r n; do
        IFS=: read -r kind rest < "$STATE_DIR/$n" || die "讀不懂 $STATE_DIR/$n,請手動處理"
        IFS=: read -r u old new linger _ <<< "$rest"
        [ "$u" = "$n" ] || die "讀不懂 $STATE_DIR/$n,請手動處理"
        cur="$(awk -F: -v u="$u" '$1==u {print $3}' /etc/passwd)"
        if [ "$cur" = "$old" ]; then
            if [ "$kind" = merge ]; then IFS=: read -r _ _ _ _ _ _ _ _ linger _ <<< "$rest"; fi
            [ "$linger" != 1 ] || loginctl enable-linger "$u" 2>/dev/null || die "$u:linger 恢復失敗,請檢查後重跑"
            state_clear "$n"
            continue
        fi
        owner="$(awk -F: -v i="$old" '$3==i {print $1; exit}' /etc/passwd)"
        [ -z "$owner" ] || die "$u 上次沒做完,但舊編號 $old 現在是 $owner 的,分不出檔案是誰的。請手動處理後刪除 $STATE_DIR/$n"
        log "$u:繼續上次沒做完的部分"
        case "$kind" in
            fix)   [ "$cur" = "$new" ] || die "$u 的 uid 是 ${cur:-(沒有這個帳號)},不是 $new。請手動處理後刪除 $STATE_DIR/$n"
                   fix_user_files "$u" "$old" "$new" "$linger" ;;
            merge) [ -z "$cur" ] || die "$u 又有本機帳號(uid $cur)。請手動處理後刪除 $STATE_DIR/$n"
                   merge_user_files "$rest" ;;
            *)     die "讀不懂 $STATE_DIR/$n,請手動處理" ;;
        esac
    done < <(pending_names)
}

restore_uid_free() {
    local uid="$1" owner
    owner="$(awk -F: -v i="$uid" '$3==i {print $1}' /etc/passwd)"
    [ -z "$owner" ] || stale_restore "uid $uid 已被 $owner 使用"
    if owner="$(getent passwd "$uid")"; then
        stale_restore "uid $uid 已被 ${owner%%:*} 使用"
    else
        [ "$?" = 2 ] || die "無法確認 uid $uid 是否有人使用"
    fi
}

restore_tool() {
    local dry=0 restoring=1 binds plan=() mplan=() rec u cur uid old new saved_linger created gid group members pending
    local file bak hash orig previous actual found=0 nas_group home group_tests=()
    local -A targets=()
    [ "$(id -u)" -eq 0 ] || die "需要 root:sudo bash $SELF restore"
    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run) dry=1 ;;
            --allow-bind-mounts) ALLOW_BIND_MOUNTS=1 ;;
            *) die "restore 只接受 --dry-run 和 --allow-bind-mounts" ;;
        esac
        shift
    done
    [ -z "$(pending_names)" ] || die "上次 here 沒做完,請先重跑 here"
    nas_group="$(awk -F: -v g="$NAS_GID" '$3==g {print $1}' /etc/group)"
    for rec in "$RESTORE_DIR"/{conf,gid,member,uid}:*; do
        [ -f "$rec" ] || continue
        found=1
        valid_restore "$rec" || stale_restore "讀不懂記錄"
        u="${rec##*:}"
        case "${rec##*/}" in
            conf:*) continue ;;
            uid:*)
                read -r old uid saved_linger < "$rec"
                [ -z "${targets[$old]:-}" ] || stale_restore "$u 和 ${targets[$old]} 要還原成同一個 uid $old,停止"
                targets[$old]="$u"
                plan+=("$u $uid")
                ;;
            gid:*)
                read -r uid old new created pending < "$rec"
                IFS=: read -r gid home < <(awk -F: -v u="$u" '$1==u {print $4 ":" $6}' /etc/passwd) || stale_restore "$u:找不到本機帳號"
                if [ "$gid" = "$new" ] && [ -d "$home" ]; then
                    home="$(readlink -f -- "$home" | sed 's/[][?*\\]/\\&/g')"
                    group_tests+=(${group_tests[0]+-o} \( -gid "$new" \( -path "$home" -o -path "${home%/}/*" \) \))
                fi
                [ "$gid" = "$new" ] || { [ "$gid" = "$old" ] && [ "$pending" = restore ]; } ||
                    stale_restore "$u:主要群組與記錄不符,若主要群組尚未改完請先重跑 here"
                [ "$old" != "$NAS_GID" ] || [ -n "$nas_group" ] || stale_restore "找不到本機群組 $NAS_GID"
                [ "$created" != pending ] || stale_restore "$u:無法確認同名群組由誰建立,請先重跑 here"
                group="$(awk -F: -v u="$u" '$1==u {print $3}' /etc/group)"
                if [ "$created" = 1 ] && [ "$group" != "$new" ]; then
                    [ -z "$group" ] && [ "$gid" = "$old" ] || stale_restore "$u:同名群組與記錄不符"
                fi
                ;;
            member:*)
                read -r uid < "$rec"
                cur="$(id -u "$u" 2>/dev/null)" || stale_restore "$u:找不到帳號,LDAP 帳號請先確認 LDAP 連得上"
                [ "$cur" = "$uid" ] || stale_restore "$u:目前 uid $cur 與記錄 $uid 不符"
                [ -n "$nas_group" ] || stale_restore "找不到本機群組 $NAS_GID"
                continue
                ;;
        esac
        cur="$(awk -F: -v u="$u" '$1==u {print $3}' /etc/passwd)"
        [[ "$cur" =~ ^[0-9]+$ ]] || stale_restore "$u:找不到本機帳號"
        [ "$u" != "${SUDO_USER:-}" ] && [ "$cur" != "${SUDO_UID:-}" ] || die "$u:不能還原執行 sudo 的本人"
        if [[ "${rec##*/}" = uid:* ]]; then
            if [ -n "$saved_linger" ] && [ "$cur" = "$old" ]; then
                restore_uid_free "$uid"
                continue
            fi
            restore_uid_free "$old"
        fi
        [ "$cur" = "$uid" ] || stale_restore "$u:目前 uid $cur 與記錄 $uid 不符"
    done
    [ "$found" = 1 ] || die "沒有可還原的記錄"
    if [ "${cmd:-}" = bind-mounts ]; then
        affected_binds "${group_tests[@]}" || echo "查不到受影響的 bind mount 來源"
        return
    fi
    if ! binds="$(affected_binds "${group_tests[@]}")"; then
        warn "查不到受影響的 bind mount 來源"
        [ "$dry" = 1 ] || confirm_binds here
    elif [ -n "$binds" ]; then
        warn "以下 bind mount 來源裡的檔案會改擁有者或群組:"
        printf '%s\n' "$binds" >&2
        [ "$dry" = 1 ] || confirm_binds here
    fi

    for file in /etc/login.defs /etc/adduser.conf; do
        rec="$RESTORE_DIR/conf:${file##*/}"
        [ -f "$rec" ] || continue
        bak="$file.bak-fix-local-uid"
        read -r hash orig previous < "$rec"
        actual="$(digest "$file")" || actual=""
        if [ "$actual" = "$orig" ] && [ ! -e "$bak" ]; then
            log "$file 已還原"
        elif { [ "$actual" != "$hash" ] && [ "$actual" != "${previous:-未知}" ]; } || [ ! -f "$bak" ] || [ "$(digest "$bak")" != "$orig" ]; then
            warn "$file 或備份已變更或不存在,跳過並保留記錄 $rec,若記錄已過期,請確認後刪除該檔再重跑 restore"
            FAILED=1
            continue
        else
            log "還原 $file"
            [ "$dry" = 1 ] || mv -f "$bak" "$file"
        fi
        [ "$dry" = 1 ] || rm "$rec"
    done
    for rec in "$RESTORE_DIR"/gid:*; do
        [ -f "$rec" ] || continue
        u="${rec##*:}"
        read -r uid old new created pending < "$rec"
        gid="$(id -g "$u")"
        group="$(awk -F: -v u="$u" '$1==u {print $3}' /etc/group)"
        [ "$gid" = "$new" ] || [ "$gid" = "$old" ] || die "$u:主要群組已變更,停止"
        if [ "$gid" = "$new" ]; then
            log "$u:主要群組 $new -> $old"
            if [ "$dry" = 0 ]; then
                save_restore "gid:$u" "$uid $old $new $created restore"
                usermod -g "$old" "$u"
            fi
        fi
        if [ "$created" = 1 ] && [ "$group" = "$new" ]; then
            members="$(awk -F: -v u="$u" '$1==u {print $4}' /etc/group)"
            if [ -n "$members" ] || awk -F: -v g="$new" -v u="$u" '$4==g && $1!=u {f=1} END {exit !f}' /etc/passwd; then
                warn "$u:同名群組還有成員,保留"
            else
                log "刪除同名群組 $u"
                [ "$dry" = 1 ] || groupdel "$u"
            fi
        fi
        [ "$dry" = 1 ] || rm "$rec"
    done
    for rec in "$RESTORE_DIR"/member:*; do
        [ -f "$rec" ] || continue
        u="${rec##*:}"
        if [[ ",$(gid100_members)," != *",$u,"* ]]; then
            log "$u:加回群組 $NAS_GID"
            [ "$dry" = 1 ] || gpasswd -a "$u" "$nas_group"
        fi
        [ "$dry" = 1 ] || rm "$rec"
    done
    for rec in "$RESTORE_DIR"/uid:*; do
        [ -f "$rec" ] || continue
        u="${rec##*:}"
        read -r old new saved_linger < "$rec"
        if [ -n "$saved_linger" ] && [ "$(id -u "$u")" = "$old" ]; then
            log "$u:繼續還原檔案與 linger"
            if [ "$dry" = 0 ]; then fix_user_files "$u" "$new" "$old" "$saved_linger"; fi
        elif [ "$dry" = 1 ]; then
            log "$u:還原 uid $new -> $old"
        else
            fix_user "$u" "$new" "$old"
        fi
    done
    if [ "$dry" = 0 ] && [ "$FAILED" = 0 ]; then
        rm -f "$RESTORE_DIR"/.tmp.*
        rmdir "$RESTORE_DIR"
    fi
    return "$FAILED"
}

here_tool() {
    [ "$(id -u)" -eq 0 ] || die "需要 root:sudo bash $SELF $1"
    local me="${SUDO_USER:-}" u uid new next="$NEW_UID_START" members x line
    local plan=() mplan=()
    local -A merged=()
    local binds
    local rec pending
    for rec in "$RESTORE_DIR"/{uid,gid,member,conf}:*; do
        [ -f "$rec" ] || continue
        if ! valid_restore "$rec"; then
            warn "$rec 記錄不完整,這次修改時改記現況"
            continue
        fi
        case "${rec##*/}" in
            member:*|conf:*) continue ;;
            uid:*) read -r _ _ pending < "$rec" ;;
            gid:*) read -r _ _ _ _ pending < "$rec" ;;
        esac
        [ -n "$pending" ] || continue
        if cut -d: -f1 /etc/passwd | grep -xF -- "${rec##*:}" >/dev/null; then
            die "${rec##*:}:還原尚未完成,請重跑 restore"
        fi
        warn "${rec##*:}:帳號已不存在,略過還原記錄 $rec"
    done
    if [ ${#MERGE[@]} -gt 0 ]; then
        while IFS= read -r line; do
            case "$line" in
                ERR\ *) die "${line#ERR }" ;;
                OK:*)    mplan+=("${line#OK:}") ;;
            esac
        done < <(merge_check "${MERGE[@]}")
        for x in "${mplan[@]}"; do
            u="${x%%:*}"
            merged["$u"]=1
            [ "$1" != bind-mounts ] || continue
            [ "${u,,}" != "${me,,}" ] || die "$u 就是現在執行這支腳本的帳號,不能併入自己。請用另一個有 sudo 的帳號執行"
            who | awk '{print $1}' | grep -qx "$u" && warn "$u 目前有登入,會被強制登出"
        done
    fi
    while read -r u uid; do
        [ -n "$u" ] || continue
        [ -z "${merged[$u]:-}" ] || continue
        if [ "$1" = bind-mounts ]; then plan+=("$u $uid"); continue; fi
        [ "$u" = "$me" ] && die "$u 就是現在執行這支腳本的帳號,不能替自己改號。請用另一個有 sudo 的帳號(例如有 sudo 的 LDAP 帳號)執行"
        who | awk '{print $1}' | grep -qx "$u" && warn "$u 目前有登入,會被強制登出"
        new="$(next_free_uid "$next")"; next=$((new+1))
        plan+=("$u $uid $new")
    done < <(conflict_users)
    if ! binds="$(affected_binds)"; then
        [ "$1" != bind-mounts ] || die "查不到受影響的 bind mount 來源"
        warn "查不到受影響的 bind mount 來源"
        confirm_binds here
    elif [ "$1" = bind-mounts ]; then
        [ -z "$binds" ] || printf '%s\n' "$binds"
        return 0
    elif [ -n "$binds" ]; then
        warn "以下 bind mount 來源裡的檔案會改擁有者或群組:"
        printf '%s\n' "$binds" >&2
        confirm_binds here
    fi
    resume_pending
    members="$(gid100_members)"
    local pgu; pgu="$(primary_gid_users)"
    if [ ${#plan[@]} -eq 0 ] && [ ${#mplan[@]} -eq 0 ] && [ -z "$members" ] && [ -z "$pgu" ]; then
        if [ -z "$(newuser_missing "$NEW_UID_START")" ]; then log "$(hostname):沒有撞號的本機帳號,不需要修改"; return "$FAILED"; fi
        fix_newuser_defaults; return "$FAILED"
    fi

    for x in "${mplan[@]}"; do merge_user "$x"; done
    members="$(gid100_members)"
    for x in "${plan[@]}"; do
        # shellcheck disable=SC2086
        fix_user $x
    done
    if [ -n "$members" ]; then
        IFS=',' read -ra _m <<< "$members"
        for u in "${_m[@]}"; do
            [ -n "$u" ] || continue
            [ -z "${merged[$u]:-}" ] || continue
            if uid="$(id -u "$u" 2>/dev/null)"; then save_restore "member:$u" "$uid"; fi
            gpasswd -d "$u" "$(getent group "$NAS_GID" | cut -d: -f1)" >/dev/null && log "$u:移出群組 ${NAS_GID}"
        done
    fi
    # after the uid changes: primary group 100 / 0
    while read -r u _; do [ -n "$u" ] && fix_primary_gid "$u"; done < <(primary_gid_users)
    fix_newuser_defaults
    log "結果:"; check_tool
    for x in "${plan[@]}"; do id "${x%% *}"; done
    return "$FAILED"
}

# --- remote (from YOUR PC, password SSH) -------------------------------------
cleanup() {
    local s
    [ -n "$WORK" ] && [ -d "$WORK" ] || return 0
    for s in "$WORK"/cm-*; do
        [ ! -S "$s" ] || ssh -o ControlPath="$s" -O exit _ >/dev/null 2>&1 || true
    done
    rm -rf "$WORK"
}

check_ssh_version() {
    local v
    v="$(ssh -V 2>&1)"
    [[ "$v" =~ OpenSSH_([0-9]+)\.([0-9]+) ]] || die "看不懂 ssh 版本:$v"
    { [ "${BASH_REMATCH[1]}" -gt 8 ] || { [ "${BASH_REMATCH[1]}" -eq 8 ] && [ "${BASH_REMATCH[2]}" -ge 4 ]; }; } \
        || die "這台電腦需要 OpenSSH 8.4 以上(SSH_ASKPASS_REQUIRE),目前是 $v"
}

ssh_resolve() { ssh -G "$1" 2>/dev/null | awk -v f="$2" '$1==f {print $2; exit}'; }

set_so() {
    SO=(-o "ControlPath=${WORK}/cm-$1")
    [ -z "${T_USER[$1]}" ] || SO+=(-o "User=${T_USER[$1]}")
    SO+=(-o ConnectTimeout=8
        -o StrictHostKeyChecking=accept-new
        -o "PreferredAuthentications=password,keyboard-interactive"
        -o NumberOfPasswordPrompts=1)
}
r_open() {
    set_so "$1"
    SSH_ASKPASS="${WORK}/askpass" SSH_ASKPASS_REQUIRE=force PW_FILE="${WORK}/pw.$1" \
        ssh "${SO[@]}" -o ControlMaster=yes -o ControlPersist=30m -fN "${T_HOST[$1]}" </dev/null
}
r_ssh()    { local i="$1"; shift; set_so "$i"; ssh -n "${SO[@]}" -o ControlMaster=no -o BatchMode=yes "${T_HOST[$i]}" "$@"; }
r_ssh_in() { local i="$1"; shift; set_so "$i"; ssh    "${SO[@]}" -o ControlMaster=no -o BatchMode=yes "${T_HOST[$i]}" "$@"; }
r_scp()    { local i="$1" dest="$2"; shift 2; set_so "$i"; scp -q "${SO[@]}" -o ControlMaster=no -o BatchMode=yes "$@" "${T_HOST[$i]}:${dest}/"; }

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
    T_HOST+=("$h"); T_USER+=("$u"); T_SHOW+=("${ru}@${rh}"); T_ROOT+=(0); T_PLAN+=("")
    ( umask 077; printf '%s\n' "$pw" > "${WORK}/pw.$i" )
}

ask_hosts() {
    local h more rc
    printf '\n%s\n' "【目標機器】用不需要改號的帳號登入(要有 sudo),例如有 sudo 的 LDAP 帳號"
    if [ ${#ARG_HOSTS[@]} -gt 0 ]; then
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

precheck() {
    local i="$1" me uid c m p n x y keep mg="" line pend merge_result
    REASON=""
    r_open "$i" || { REASON="SSH 密碼登入失敗"; return 1; }
    me="$(r_ssh "$i" 'id -un' 2>/dev/null)" || { REASON="無法讀取登入帳號(SSH 失敗)"; return 1; }
    uid="$(r_ssh "$i" 'id -u' 2>/dev/null)" || { REASON="無法讀取登入 uid(SSH 失敗)"; return 1; }
    if [ "$uid" = "0" ]; then
        T_ROOT[i]=1
    elif ! r_ssh_in "$i" "sudo -S -p '' -v" < "${WORK}/pw.$i" >/dev/null 2>&1; then
        REASON="${me} 無法使用 sudo(密碼錯誤或沒有 sudo 權限)"; return 1
    fi
    if [ "$restoring" = 1 ]; then
        local cmd out
        cmd="bash -c '[ ! -d $RESTORE_DIR ] || ls $RESTORE_DIR >/dev/null || exit 1; for rec in $RESTORE_DIR/{conf,gid,member,uid}:*; do [ -f \"\$rec\" ] || continue; echo present; exit 0; done; echo absent'"
        if [ "${T_ROOT[$i]}" -eq 1 ]; then
            out="$(r_ssh "$i" "$cmd")" || out=""
        else
            out="$(r_ssh_in "$i" "sudo -S -p '' $cmd" < "${WORK}/pw.$i")" || out=""
        fi
        case "$out" in
            present)
                T_PLAN[i]="有還原記錄"
                if [ "$DRY_RUN" = 0 ]; then
                    T_BINDS[i]="$(remote_script "$i" "bind-mounts --restore")" || { REASON="無法檢查還原的容器掛載"; return 1; }
                fi
                return 0 ;;
            absent) return 2 ;;
            *) REASON="無法檢查還原記錄"; return 1 ;;
        esac
    fi
    c="$(r_ssh "$i" "awk -F: '\$3>=${CONFLICT_MIN} && \$3<=${CONFLICT_MAX} {print \$1 \"(\" \$3 \")\"}' /etc/passwd" 2>/dev/null | tr '\n' ' ')" || { REASON="無法讀取撞號帳號(SSH 失敗)"; return 1; }
    m="$(r_ssh "$i" "awk -F: '\$3==${NAS_GID} {print \$4}' /etc/group" 2>/dev/null)" || { REASON="無法讀取群組成員(SSH 失敗)"; return 1; }
    p="$(r_ssh "$i" "awk -F: '\$3>=1000 && \$3<60000 && (\$4==${NAS_GID} || \$4==0) {print \$1}' /etc/passwd" 2>/dev/null | tr '\n' ' ')" || { REASON="無法讀取主要群組(SSH 失敗)"; return 1; }
    n="$(r_ssh "$i" "$(declare -f newuser_missing); newuser_missing ${NEW_UID_START}" 2>/dev/null | tr '\n' ' ')" || { REASON="無法讀取新帳號設定(SSH 失敗)"; return 1; }
    pend="$(r_ssh "$i" "STATE_DIR=$STATE_DIR; $(declare -f pending_names); pending_names" 2>/dev/null | tr '\n' ' ')" || { REASON="無法讀取上次沒做完的記錄(SSH 失敗)"; return 1; }
    if [ ${#MERGE[@]} -gt 0 ]; then
        merge_result="$(r_ssh "$i" "$(declare -f merge_check); merge_check $(printf '%q ' "${MERGE[@]}")" 2>/dev/null)" || { REASON="無法檢查併入 LDAP 的帳號(SSH 失敗)"; return 1; }
        while IFS= read -r line; do
            case "$line" in
                ERR\ *) REASON="${line#ERR }"; return 1 ;;
                OK:*)    x="${line#OK:}"; x="${x%%:*}"
                         [ "${x,,}" != "${me,,}" ] || { REASON="登入用的 ${me} 自己就要併入 LDAP;請改用另一個有 sudo 的帳號"; return 1; }
                         mg+="$x "; keep=""
                         for y in $c; do [ "${y%%(*}" = "$x" ] || keep+="$y "; done
                         c="$keep"; keep=""
                         IFS=',' read -ra _mm <<< "$m"
                         for y in "${_mm[@]}"; do [ "$y" = "$x" ] || keep+="${keep:+,}$y"; done
                         m="$keep" ;;
            esac
        done <<< "$merge_result"
    fi
    [ -n "$c$m$p$n$mg$pend" ] || { REASON="沒有撞號的本機帳號,不需要修改"; return 2; }
    for x in $c; do
        [ "${x%%(*}" = "$me" ] && { REASON="登入用的 ${me} 自己就要改號;請改用另一個有 sudo 的帳號"; return 1; }
    done
    if [ -n "$c$mg$pend" ]; then
        T_BINDS[i]="$(remote_script "$i" bind-mounts)" || { REASON="查不到受影響的 bind mount 來源"; return 1; }
    fi
    T_PLAN[i]="${pend:+繼續上次沒做完的:${pend} }併入 LDAP:${mg:-無}  改號:${c:-無}  移出群組 ${NAS_GID}:${m:-無}  主要群組改掉:${p:-無}  新帳號設定:$([ -n "$n" ] && echo 要改 || echo 已設好)"
    T_PLAN[i]+="${T_BINDS[i]:+  受影響的 bind mount 來源:${T_BINDS[i]}}"
}

remote_script() {
    local i="$1" rdir rc=0 cmd
    rdir="$(r_ssh "$i" 'umask 077; mktemp -d /tmp/fix-uid.XXXXXX')" || return 1
    r_scp "$i" "$rdir" "$SELF" || { r_ssh "$i" "rm -rf '$rdir'" || true; return 1; }
    cmd="bash $(printf '%q' "$rdir/$(basename "$SELF")")"
    cmd+=" $2"
    [ "$restoring" = 1 ] || cmd+=" --uid ${NEW_UID_START}"
    [ ${#MERGE[@]} -eq 0 ] || cmd+=" --merge-to-ldap $(IFS=','; printf '%q' "${MERGE[*]}")"
    if [ "${T_ROOT[$i]}" -eq 1 ]; then
        r_ssh "$i" "$cmd" || rc=$?
    else
        r_ssh_in "$i" "sudo -S -p '' $cmd" < "${WORK}/pw.$i" || rc=$?
    fi
    r_ssh "$i" "rm -rf '$rdir'" || warn "${T_SHOW[$i]}:無法刪除 $rdir"
    return "$rc"
}

run_on() {
    local cmd=here
    if [ "$restoring" = 1 ]; then
        cmd=restore
        [ "$DRY_RUN" = 0 ] || cmd+=" --dry-run"
    fi
    if [ "$ALLOW_BIND_MOUNTS" -eq 1 ] || [ -n "${T_BINDS[$1]:-}" ]; then cmd+=" --allow-bind-mounts"; fi
    remote_script "$1" "$cmd"
}

remote_main() {
    [ -t 0 ] || [ -n "${INSTALL_ALL_SECRETS:-}" ] || die "需要互動式終端機"
    command -v ssh >/dev/null || die "找不到 ssh"
    command -v scp >/dev/null || die "找不到 scp"
    check_ssh_version
    WORK="$(mktemp -d /tmp/fix-uid.XXXXXX)"; chmod 700 "$WORK"
    trap cleanup EXIT
    printf '#!/bin/sh\nexec cat "$PW_FILE"\n' > "${WORK}/askpass"
    chmod 700 "${WORK}/askpass"

    ask_hosts

    local i rc ok=() bad=() fine=() results=() names=() failed=0
    echo
    for i in "${!T_HOST[@]}"; do
        log "檢查 ${T_SHOW[$i]}"
        rc=0; precheck "$i" || rc=$?
        case "$rc" in
            0) ok+=("$i") ;;
            2) fine+=("${T_SHOW[$i]}") ;;
            *) bad+=("${T_SHOW[$i]}:$REASON") ;;
        esac
    done
    echo
    for i in "${ok[@]}";   do echo "  通過    ${T_SHOW[$i]}  ${T_PLAN[$i]}"; done
    for i in "${fine[@]}"; do
        if [ "$restoring" = 1 ]; then echo "  不用還原  $i(沒有還原記錄)"; else echo "  不用改  $i(沒有撞號的本機帳號)"; fi
    done
    for i in "${bad[@]}";  do echo "  跳過    $i"; done
    if [ "$restoring" = 1 ] && [ "$DRY_RUN" = 0 ] && [ "$ALLOW_BIND_MOUNTS" = 0 ] && [ ${#bad[@]} -gt 0 ]; then
        die "有機器未通過檢查，整批停止還原，沒有修改任何東西。請修好問題、從 --host 移除未通過的機器，或加上 --allow-bind-mounts 後重跑"
    fi
    if [ ${#ok[@]} -eq 0 ]; then
        [ ${#bad[@]} -eq 0 ] && { [ "$restoring" = 1 ] || log "都不需要改號"; exit 0; }
        die "沒有可以修改的機器,沒有修改任何東西"
    fi

    local binds=""
    for i in "${ok[@]}"; do
        names+=("${T_SHOW[$i]}")
        [ -z "${T_BINDS[$i]:-}" ] || binds+=" 受影響的 bind mount 來源(${T_SHOW[$i]}):${T_BINDS[$i]}"$'\n'
    done
    if [ "$restoring" = 1 ]; then
        echo "還原摘要  ${names[*]}"
        printf '%s' "$binds"
        echo "依記錄還原本機帳號編號、群組與新增帳號設定。併入 LDAP 的帳號無法還原。"
        if [ "$DRY_RUN" = 1 ]; then echo "只列出要還原的項目。"; else echo "會強制登出要改號的帳號,舊編號可能與 NAS 撞號。"; fi
    else
        cat <<EOF

================ 摘要 ================
 目標機器 :${names[*]}
 新編號   :從 ${NEW_UID_START} 起找沒用過的
 會做     :強制登出要改號的帳號、usermod -u、本地磁碟上舊編號的檔案改擁有者、
           群組 ${NAS_GID} 的成員移出該群組;
           之後新增的本機帳號從 ${NEW_UID_START} 開始、不加入群組 ${NAS_GID}
           (/etc/login.defs、/etc/adduser.conf,原檔備份 .bak-fix-local-uid)
 不會動   :帳號名稱、密碼、sudo 權限
$([ ${#MERGE[@]} -eq 0 ] || echo " 併入 LDAP:${MERGE[*]}(強制登出、userdel 保留家目錄、檔案改成 LDAP 的 uid/gid)")
${binds}======================================
EOF
    fi
    [ -z "$binds" ] || confirm_binds remote
    if [ "$ASSUME_YES" -eq 0 ] && [ "$DRY_RUN" = 0 ]; then
        local a; read -rp "確定修改?[y/N] " a
        [[ "$a" =~ ^[Yy]$ ]] || die "已中止,沒有修改任何東西"
    fi

    for i in "${ok[@]}"; do
        echo; log "========== ${T_SHOW[$i]} =========="
        if run_on "$i"; then results+=("完成    ${T_SHOW[$i]}"); else results+=("失敗    ${T_SHOW[$i]}"); failed=1; fi
    done
    echo; log "結果"
    for i in "${results[@]}"; do echo "  $i"; done
    for i in "${bad[@]}";     do echo "  跳過    $i"; done
    [ "$DRY_RUN" = 1 ] || echo "改號的帳號請重新登入確認。"
    [ "$failed" -eq 0 ] && [ ${#bad[@]} -eq 0 ] || exit 1
}

main() {
    local cmd="${1:-}"
    case "$cmd" in
        -h|--help|help) usage 0 ;;
        restore)
            shift
            local arg
            for arg in "$@"; do
                if [ "$arg" = --host ]; then restoring=1; break; fi
            done
            if [ "$restoring" = 0 ]; then restore_tool "$@"; return; fi ;;
        check)          check_tool; return ;;
        bind-mounts)
            shift
            if [ "${1:-}" = --restore ]; then shift; restore_tool "$@"; return; fi ;;
        here) shift ;;
    esac
    while [ $# -gt 0 ]; do
        case "$1" in
            --host)  IFS=',' read -ra _h <<< "${2:?}"; ARG_HOSTS+=("${_h[@]}"); shift 2 ;;
            --dry-run) [ "$restoring" = 1 ] || die "--dry-run 只能搭配 restore"; DRY_RUN=1; shift ;;
            --uid)   [ "$restoring" = 0 ] || die "restore 不能搭配 --uid"
                     NEW_UID_START="${2:?}"; shift 2 ;;
            --merge-to-ldap) [ "$restoring" = 0 ] || die "restore 不能搭配 --merge-to-ldap"
                             IFS=',' read -ra _m <<< "${2:?}"; MERGE+=("${_m[@]}"); shift 2 ;;
            --allow-bind-mounts) ALLOW_BIND_MOUNTS=1; shift ;;
            --yes|-y) ASSUME_YES=1; shift ;;
            *) die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    [ "$CFG_YES" != "1" ] || ASSUME_YES=1
    if [ "$restoring" = 1 ]; then
        [ ${#ARG_HOSTS[@]} -gt 0 ] || die "--host 不能空白"
        remote_main
        return
    fi
    if [ "$cmd" != here ] && [ "$cmd" != bind-mounts ]; then
        if [ ${#ARG_HOSTS[@]} -eq 0 ] && [ -n "$CFG_HOSTS" ]; then IFS=',' read -ra ARG_HOSTS <<< "$CFG_HOSTS"; fi
    fi
    for x in "${MERGE[@]}"; do valid_name "$x" || die "--merge-to-ldap 名稱不正確:$x"; done
    [[ "$NEW_UID_START" =~ ^[0-9]+$ ]] && [ "$NEW_UID_START" -gt "$CONFLICT_MAX" ] && [ "$NEW_UID_START" -lt 60000 ] \
        || die "--uid 要介於 $((CONFLICT_MAX+1)) 和 59999 之間"
    if [ "$cmd" = here ] || [ "$cmd" = bind-mounts ]; then here_tool "$cmd"; else remote_main; fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
