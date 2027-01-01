#!/usr/bin/env bash
# 讓所有 LDAP 帳號在目標機器上直接用 docker(不用 sudo、不用加入本機 docker 群組)。
# 先用 install-sssd-ldap.sh 設好 LDAP 登入、機器上已有 docker,再執行這支。
#
# 注意:能連 docker socket 就等同 root 權限。一般帳號請改用
# install-rootless-docker.sh。
#
# 主要用法:在你自己的電腦上執行,不帶參數,依序回答問題。
#   bash install-docker-access.sh
#
#   1. 目標機器 [SSH_USER@]IP(SSH_USER 可省略,省略就用 ssh 設定;
#      IP 也可以寫 ~/.ssh/config 的名稱),再輸入密碼,可以連續加多台
#   2. 逐台檢查(SSH、sudo、docker.socket、群組查得到),顯示摘要,
#      輸入 y 後全部自動完成
# 第 2 步確認之前,任何機器都不會被修改。
#
# 做法
#   docker.socket 加一個 systemd drop-in,socket 建立後用 setfacl 加一條 POSIX ACL,
#   讓指定的 LDAP 群組(預設 Domain Users,所有 LDAP 帳號的主要群組)可以讀寫
#   /run/docker.sock。原本的 root:docker 0660 不變,本機 docker 群組成員照常可用。
#   群組在安裝時換成數字 gid 寫進 drop-in(開機時 sssd 可能還沒起來)。
#   安裝時直接對現有的 socket 加 ACL,不重啟 docker,正在跑的容器不受影響;
#   已登入的人不用重新登入。缺 acl 套件會自動安裝。
#   權限來自 socket 的 ACL,所以 id 看不到 docker 群組;用 getfacl /run/docker.sock 看。
#
# 再執行一次:結果相同(已設定的不再修改);換 --group 會拿掉舊群組的 ACL。
# 有機器被跳過(例如沒有 docker)或失敗時,結束碼是 1。
# 移除:加 --remove(刪 drop-in、拿掉 ACL,同樣不重啟 docker)。要完全撤權,
# 另外排時間重啟 docker 並盤點容器(見 README)。
#
# 在單一機器上直接執行:
#   bash install-docker-access.sh install [參數]   # 只設定這一台
#   bash install-docker-access.sh remove  [參數]   # 只移除這一台
#   bash install-docker-access.sh check            # 唯讀檢查狀態
#
# 參數(每個參數會跳過對應的問題)
# 沒給的參數先用腳本最上面「預設值」區塊的值,那裡也空白才會問(群組空白就用 Domain Users)。
#   --group 名稱          可以用 docker 的 LDAP 群組,預設 Domain Users(所有 LDAP 帳號)
#   --host [SSH_USER@]IP  目標機器,可重複或用逗號 a,b,c。IP 可用 ssh 設定名稱,
#                         沒寫 SSH_USER 時用 ssh 設定的 User(再沒有就是你的使用者名稱)
#   --hosts-file 檔案     目標機器清單,每行「名稱 [SSH 目標]」,# 後面是註解;
#                         清單與 --host 的機器共用一次輸入的密碼
#   --jobs N              多台時同時設定的台數,1 到 50,預設 5
#   --remove              移除設定
#   --yes                 跳過最後的確認
#   -h, --help            顯示這份說明
#
# 範例:
#   bash install-docker-access.sh --host <SSH_USER>@<HOST_IP>
#   bash install-docker-access.sh --remove --host <SSH_USER>@<HOST_IP>
set -euo pipefail

# ===== 預設值(可以直接改)=================================================
# 命令列有給的參數優先;沒給就用這裡的值;這裡也空白才會互動詢問。
CFG_GROUP=""                  # --group,例如 Domain Users
CFG_HOSTS=""                  # --host,例如 <SSH_USER>@<HOST_IP>,<SSH_USER>@<HOST_IP2>
CFG_YES=0                     # 1 = 所有確認自動回答 y
# =========================================================================

SELF="$(readlink -f "${BASH_SOURCE[0]}")"

DEFAULT_GROUP="Domain Users"
GROUP=""
ARG_GROUP=""
GROUP_SET=0
ARG_HOSTS=()
T_RDIR=()
BATCH_VARS=(T_ROOT T_INFO)
ASSUME_YES=0
JOBS=5
ONE_PASSWORD=0
FROM_DEPLOY=0
REMOVE=0

UNIT="docker.socket"
DROPIN_DIR="/etc/systemd/system/docker.socket.d"
DROPIN="${DROPIN_DIR}/ldap-docker-access.conf"

WORK=""
T_HOST=(); T_USER=(); T_SHOW=(); T_ROOT=(); T_INFO=()
SO=()
REASON=""

die()  { echo "錯誤:$*" >&2; exit 1; }
warn() { echo "警告:$*" >&2; }
log()  { echo "==> $*"; }
usage() { sed -n '2,/^set -euo/p' "$SELF" | sed '$d' | sed -E 's/^# ?//'; exit "${1:-1}"; }

APT_LOG="/var/log/install-docker-access-apt.log"
apt_q() {
    if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 \
         apt-get -y -q "$@" </dev/null >>"$APT_LOG" 2>&1; then
        tail -n 20 "$APT_LOG" >&2
        die "apt-get $* 失敗,完整記錄在 $APT_LOG"
    fi
}

[ -t 1 ] && printf '\e[?1004l'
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
preset_secret() {
    local f="${INSTALL_ALL_SECRETS:-}/$1"
    [ -n "${INSTALL_ALL_SECRETS:-}" ] && [ -r "$f" ] || return 1
    printf -v "$2" '%s' "$(head -n1 "$f")"
}

valid_name()  { [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]] && [ "$1" != "." ] && [ "$1" != ".." ]; }
valid_group() { [[ "$1" =~ ^[A-Za-z0-9._][A-Za-z0-9._\ -]*$ ]] && [[ "$1" != *" " ]]; }

ssh_resolve() {
    command -v ssh >/dev/null || return 1
    ssh -G "$1" 2>/dev/null | awk -v f="$2" '$1==f {print $2; exit}'
}

parse_opts() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --group)       ARG_GROUP="${2:?}"; GROUP_SET=1; shift 2 ;;
            --host)        IFS=',' read -ra _h <<< "${2:?}"; ARG_HOSTS+=("${_h[@]}"); shift 2 ;;
            --hosts-file)  source "$(dirname "$SELF")/batch.sh"; batch_hosts_file "${2:?}"; ONE_PASSWORD=1; log "目標機器共用一次輸入的密碼"; shift 2 ;;
            --jobs)        JOBS="${2:?}"; [[ "$JOBS" =~ ^([1-9]|[1-4][0-9]|50)$ ]] || die "--jobs 要給 1 到 50 的整數"; shift 2 ;;
            --remove)      REMOVE=1; shift ;;
            --yes|-y)      ASSUME_YES=1; shift ;;
            --from-deploy) FROM_DEPLOY=1; shift ;;
            *)             die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    [ "$REMOVE" -eq 0 ] || [ "$GROUP_SET" -eq 0 ] || die "remove 不接受 --group(拿掉的是全部額外 ACL)"
    [ "$FROM_DEPLOY" -eq 1 ] || apply_defaults
    GROUP="${ARG_GROUP:-$DEFAULT_GROUP}"
    valid_group "$GROUP" || die "群組名稱不正確:$GROUP"
}

apply_defaults() {
    [ -n "$ARG_GROUP" ] || ARG_GROUP="$CFG_GROUP"
    if [ ${#ARG_HOSTS[@]} -eq 0 ] && [ -n "$CFG_HOSTS" ]; then IFS=',' read -ra ARG_HOSTS <<< "$CFG_HOSTS"; fi
    [ "$CFG_YES" != "1" ] || ASSUME_YES=1
}

socket_path() {
    systemctl show "$UNIT" -p Listen --value 2>/dev/null | awk '$2=="(Stream)" && $1 ~ /^\// {print $1; exit}'
}

group_gid() {
    local g
    g="$(getent group "$1" | cut -d: -f3)" || return 1
    [[ "$g" =~ ^[0-9]+$ ]] || return 1
    echo "$g"
}

dropin_gid() {
    [ -f "$DROPIN" ] || return 1
    sed -nE 's/.* -m g:([0-9]+):rw .*/\1/p' "$DROPIN" | head -n1
}

has_acl() {
    local out
    out="$(getfacl -cpn "$2" 2>/dev/null)" || die "getfacl 讀不到 $2,無法確認 ACL"
    grep -q "^group:$1:" <<< "$out"
}

drop_acl() {
    has_acl "$1" "$2" || return 0
    setfacl -x "g:$1" "$2" || true
    ! has_acl "$1" "$2" || die "$2 上 gid $1 的 ACL 拿不掉,停止;這個群組還能用 docker,修好後再執行一次"
}

node_check() {
    systemctl cat "$UNIT" >/dev/null 2>&1 || die "$(hostname) 沒有 ${UNIT}(沒有裝 docker?)"
    [ -n "$(socket_path)" ] || die "$(hostname) 的 ${UNIT} 沒有 unix socket"
}

confirm() {
    echo
    echo "================ 摘要 ================"
    echo " 目標機器 :$1"
    if [ "$REMOVE" -eq 1 ]; then
        echo " 動作     :移除 LDAP 帳號的 docker 權限"
        echo " 會修改   :刪除 ${DROPIN}、拿掉 docker socket 上的 ACL"
    else
        echo " 動作     :群組 ${GROUP} 的成員可以直接用 docker(等同 root 權限)"
        echo " 會修改   :${DROPIN}、docker socket 的 ACL"
        echo " 會安裝   :acl(沒有才裝)"
    fi
    echo " 不會重啟 :docker、docker.socket(容器不受影響)"
    echo "======================================"
    [ "$ASSUME_YES" -eq 1 ] && return
    local a; read -rp "確定套用?[y/N] " a
    [[ "$a" =~ ^[Yy]$ ]] || die "已中止,沒有修改任何東西"
}

install_tool() {
    parse_opts "$@"
    [ "$REMOVE" -eq 0 ] || die "install 不接受 --remove,移除請用 remove 子命令"
    node_check
    local gid sock old setfacl want
    gid="$(group_gid "$GROUP")" || die "$(hostname) 查不到群組 ${GROUP}(LDAP 設好了嗎?)"
    [ "$gid" -gt 0 ] || die "群組 ${GROUP} 的 gid 是 0"
    sock="$(socket_path)"
    old="$(dropin_gid || true)"
    [ "$FROM_DEPLOY" -eq 1 ] || confirm "$(hostname)"

    if ! command -v setfacl >/dev/null; then
        log "安裝 acl"
        apt_q update
        apt_q install acl
    fi
    setfacl="$(command -v setfacl)"
    want="$(printf '[Socket]\nExecStartPost=-%s -m g:%s:rw %s\n' "$setfacl" "$gid" "$sock")"
    if [ -S "$sock" ] && [ -n "$old" ] && [ "$old" != "$gid" ]; then
        log "拿掉舊群組 gid ${old} 的 ACL"
        drop_acl "$old" "$sock"
    fi
    if [ -f "$DROPIN" ] && [ "$(cat "$DROPIN")" = "$want" ]; then
        log "${DROPIN} 已是最新"
    else
        log "寫入 ${DROPIN}"
        install -d -m0755 "$DROPIN_DIR"
        printf '%s\n' "$want" > "$DROPIN"
        chmod 644 "$DROPIN"
        systemctl daemon-reload
    fi
    if [ -S "$sock" ]; then
        if getfacl -cpn "$sock" 2>/dev/null | grep -qx "group:${gid}:rw-"; then
            log "${sock} 的 ACL 已設定(群組 ${GROUP},gid ${gid})"
        else
            log "對 ${sock} 加上 ACL(群組 ${GROUP},gid ${gid})"
            setfacl -m "g:${gid}:rw" "$sock"
            getfacl -cpn "$sock" 2>/dev/null | grep -qx "group:${gid}:rw-" || die "${sock} 的 ACL 沒有加上"
        fi
    else
        warn "${sock} 還不存在,docker.socket 下次啟動時會加上 ACL"
    fi
    log "$(hostname) 完成。群組 ${GROUP} 的成員現在就能用 docker,不用重新登入。"
}

named_acl() {
    [ -n "$1" ] && [ -S "$1" ] || return 0
    local out
    if command -v getfacl >/dev/null; then
        out="$(getfacl -cpn "$1" 2>/dev/null)" || die "getfacl 讀不到 $1,無法確認 ACL"
        grep -E '^(user|group):[^:]+:' <<< "$out" || true
    elif [[ "$(ls -ld "$1")" =~ ^.{10}\+ ]]; then
        echo "(沒有 getfacl,看不到內容)"
    fi
}

clear_acl() {
    local sock="$1" extra left gid
    extra="$(named_acl "$sock")"
    [ -n "$extra" ] || return 0
    log "拿掉 ${sock} 上額外的 ACL:${extra//$'\n'/ }"
    gid="$(dropin_gid || true)"
    if [ -n "$gid" ]; then
        command -v setfacl >/dev/null || die "沒有 setfacl,拿不掉 ${sock} 的 ACL;先執行 apt install acl"
        drop_acl "$gid" "$sock"
    fi
    if command -v setfacl >/dev/null && command -v getfacl >/dev/null; then setfacl -b "$sock" || true; fi
    left="$(named_acl "$sock")"
    [ -z "$left" ] || die "${sock} 的 ACL 沒有拿掉(${left//$'\n'/ }),${DROPIN} 保留;修好 setfacl 後重跑 remove"
}

socket_mode_ok() {
    local v
    [ -S "$1" ] || return 0
    v="$(stat -Lc '%U:%G %a' "$1")" || die "讀不到 $1 的擁有者與權限"
    [ "$v" = "root:docker 660" ] || die "$1 是 ${v},應該是 root:docker 660(docker 群組以外的帳號可能還連得上);ACL 已處理,權限請管理員確認後修正"
}

remove_tool() {
    parse_opts "$@"
    [ "$GROUP_SET" -eq 0 ] || die "remove 不接受 --group(拿掉的是全部額外 ACL)"
    REMOVE=1
    local sock extra paths loaded=0
    sock="$(socket_path || true)"
    if [ -z "$sock" ]; then
        sock=/run/docker.sock
        warn "讀不到 ${UNIT} 的 socket 路徑,檢查 ${sock}"
    fi
    extra="$(named_acl "$sock")"
    if paths="$(systemctl show "$UNIT" -p DropInPaths --value 2>/dev/null)"; then
        ! grep -qF "$DROPIN" <<< "$paths" || loaded=1
    else
        warn "讀不到 ${UNIT} 載入的 drop-in,當成還載入著"
        loaded=1
    fi
    if [ ! -f "$DROPIN" ] && [ -z "$extra" ] && [ "$loaded" -eq 0 ]; then
        socket_mode_ok "$sock"
        log "$(hostname) 沒有 ${DROPIN},docker socket 也沒有額外的 ACL,不用移除"
        return 0
    fi
    [ "$FROM_DEPLOY" -eq 1 ] || confirm "$(hostname)"
    clear_acl "$sock"
    if [ -f "$DROPIN" ]; then
        log "刪除 ${DROPIN}"
        rm -f "$DROPIN"
        rmdir "$DROPIN_DIR" 2>/dev/null || true
        loaded=1
    fi
    if [ "$loaded" -eq 1 ]; then
        systemctl daemon-reload || die "systemctl daemon-reload 失敗,systemd 還載入著舊的 drop-in;修好後重跑 remove"
        paths="$(systemctl show "$UNIT" -p DropInPaths --value 2>/dev/null)" || die "daemon-reload 後讀不到 ${UNIT} 載入的 drop-in,無法確認;修好後重跑 remove"
        ! grep -qF "$DROPIN" <<< "$paths" || die "daemon-reload 後 systemd 還載入著 ${DROPIN};修好後重跑 remove"
        sock="$(socket_path || true)"
        [ -n "$sock" ] || sock=/run/docker.sock
        clear_acl "$sock"
    fi
    socket_mode_ok "$sock"
    log "$(hostname) 已移除。docker socket 是 root:docker 660、沒有額外的 ACL:之後的新連線只有 root 與本機 docker 群組能建立。"
    log "已經連上 rootful docker 的連線,以及之前用 rootful docker 建立的容器不受影響;要完全撤權請另外排時間重啟 docker 並盤點容器(見 README)。"
}

check_tool() {
    local sock
    echo "--- ${DROPIN}"; cat "$DROPIN" 2>/dev/null || echo "(沒有)"
    sock="$(socket_path || true)"
    echo "--- ${sock:-docker socket}"
    if [ -n "$sock" ] && [ -S "$sock" ]; then
        ls -l "$sock"
        if command -v getfacl >/dev/null; then getfacl -p "$sock" 2>/dev/null; else echo "(沒有 getfacl)"; fi
    else
        echo "(沒有)"
    fi
    echo "--- docker 群組"; getent group docker || echo "(沒有)"
}

deploy_cleanup() {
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
    preset_secret "host-$h" pw || { [ "$ONE_PASSWORD" = 1 ] && [ -r "${WORK}/pw.0" ] && pw="$(head -n1 "${WORK}/pw.0")"; } || read_secret pw "${ru}@${rh} 的密碼:"
    [ -n "$pw" ] || { warn "密碼是空的"; return 1; }
    i=${#T_HOST[@]}
    T_HOST+=("$h"); T_USER+=("$u"); T_SHOW+=("${ru}@${rh}"); T_ROOT+=(0); T_INFO+=("")
    ( umask 077; printf '%s\n' "$pw" > "${WORK}/pw.$i" )
}

ask_hosts() {
    local h more rc
    printf '\n%s\n' "【目標機器】登入用的帳號要有 sudo(本機管理員或有 sudo 的 LDAP 帳號都可以)"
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
    [ -t 0 ] || die "需要 --host"
    while :; do
        read -rp "目標機器 [SSH_USER@]IP:" h
        add_host "$h" || continue
        read -rp "還要加其他機器嗎?[y/N] " more
        [[ "$more" =~ ^[Yy]$ ]] || break
    done
}

precheck() {
    local i="$1" q gid
    REASON=""
    r_open "$i" || { REASON="SSH 密碼登入失敗"; return 1; }
    ssh-keygen -lF "${T_SHOW[$i]##*@}" 2>/dev/null | grep -v '^#' | sed 's/^/    host key: /' >&2 || true
    if [ "$(r_ssh "$i" 'id -u' 2>/dev/null)" = "0" ]; then
        T_ROOT[i]=1
    elif ! r_ssh_in "$i" "sudo -S -p '' -v" < "${WORK}/pw.$i" >/dev/null 2>&1; then
        REASON="${T_SHOW[$i]%@*} 無法使用 sudo(密碼錯誤或沒有 sudo 權限)"; return 1
    fi
    r_ssh "$i" "systemctl cat ${UNIT}" >/dev/null 2>&1 || { REASON="沒有 ${UNIT}(沒有裝 docker?)"; return 1; }
    [ "$REMOVE" -eq 1 ] && return 0
    r_ssh "$i" 'command -v setfacl || command -v apt-get' >/dev/null 2>&1 \
        || { REASON="沒有 setfacl,也沒有 apt-get 可以安裝"; return 1; }
    printf -v q '%q' "$GROUP"
    gid="$(r_ssh "$i" "getent group $q | cut -d: -f3" 2>/dev/null || true)"
    [[ "$gid" =~ ^[0-9]+$ ]] && [ "$gid" -gt 0 ] || { REASON="查不到群組 ${GROUP}(LDAP 設好了嗎?)"; return 1; }
    T_INFO[i]="gid ${gid}"
    return 0
}

batch_settings() {
    if [ "$REMOVE" -eq 1 ]; then printf -- '--remove '; else printf -- '--group %q ' "$GROUP"; fi
}

run_on() {
    local i="$1" rdir cmd rc=0
    rdir="$(r_ssh "$i" 'umask 077; mktemp -d /tmp/docker-access.XXXXXX')" || return 1
    T_RDIR[$i]="$rdir"
    r_scp "$i" "$rdir" "$SELF" || { r_ssh "$i" "rm -rf '$rdir'" || true; return 1; }
    if [ "$REMOVE" -eq 1 ]; then
        cmd="bash $(printf '%q' "$rdir/$(basename "$SELF")") remove --from-deploy --yes"
    else
        cmd="bash $(printf '%q' "$rdir/$(basename "$SELF")") install --from-deploy --yes --group $(printf '%q' "$GROUP")"
    fi
    if [ "${T_ROOT[$i]}" -eq 1 ]; then
        r_ssh "$i" "$cmd" || rc=$?
    else
        r_ssh_in "$i" "sudo -S -p '' $cmd" < "${WORK}/pw.$i" || rc=$?
    fi
    r_ssh "$i" "rm -rf '$rdir'" || warn "${T_SHOW[$i]}:無法刪除 $rdir"
    unset "T_RDIR[$i]"
    return "$rc"
}

deploy_tool() {
    parse_opts "$@"
    [ "$FROM_DEPLOY" -eq 0 ] || die "--from-deploy 是內部用參數"
    [ -t 0 ] || [ -n "${INSTALL_ALL_SECRETS:-}" ] || die "需要互動式終端機"
    command -v ssh >/dev/null && command -v scp >/dev/null || die "找不到 ssh 或 scp"
    check_ssh_version

    WORK="$(mktemp -d /tmp/docker-access-deploy.XXXXXX)"; chmod 700 "$WORK"
    trap deploy_cleanup EXIT
    printf '#!/bin/sh\nexec cat "$PW_FILE"\n' > "${WORK}/askpass"
    chmod 700 "${WORK}/askpass"

    ask_hosts

    local i ok=() bad=() results=() names=()
    echo
    if [ ${#T_HOST[@]} -gt 1 ]; then
        # shellcheck source-path=SCRIPTDIR source=batch.sh
        source "$(dirname "$SELF")/batch.sh"
        batch_check || exit $?
    fi
    for i in "${!T_HOST[@]}"; do
        [ ${#T_HOST[@]} -gt 1 ] || log "檢查 ${T_SHOW[$i]}"
        if { if [ ${#T_HOST[@]} -gt 1 ]; then batch_result "$i"; else precheck "$i"; fi; }; then ok+=("$i"); else bad+=("${T_SHOW[$i]}:$REASON"); fi
    done
    echo
    for i in "${ok[@]}";  do echo "  通過    ${T_SHOW[$i]} ${T_INFO[$i]}"; done
    for i in "${bad[@]}"; do echo "  跳過    $i"; done
    if [ ${#ok[@]} -eq 0 ]; then
        [ ${#T_HOST[@]} -eq 1 ] || batch_report
        die "沒有可以設定的機器,沒有修改任何東西"
    fi

    for i in "${ok[@]}"; do names+=("${T_SHOW[$i]}"); done
    confirm "${names[*]}"

    if [ ${#T_HOST[@]} -gt 1 ]; then batch_run --parallel run_on "${ok[@]}"
    else
        for i in "${ok[@]}"; do
            echo; log "========== ${T_SHOW[$i]} =========="
            if run_on "$i"; then results+=("完成    ${T_SHOW[$i]}"); else results+=("失敗    ${T_SHOW[$i]}"); fi
        done
    fi
    echo; log "結果"
    for i in "${results[@]}"; do echo "  $i"; done
    for i in "${bad[@]}";     do echo "  跳過    $i"; done
    [ "$REMOVE" -eq 1 ] || echo "用 LDAP 帳號登入目標機器後,檢查:docker ps"
    if [ ${#T_HOST[@]} -gt 1 ]; then batch_report; [ -z "$BATCH_SIGNAL" ] || exit "$BATCH_SIGNAL"; fi
    [ ${#bad[@]} -eq 0 ] || return 1
    for i in "${results[@]}"; do [[ "$i" == 完成* ]] || return 1; done
}

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "==> 需要 root 權限,用 sudo 重新執行..."
        exec sudo bash "$SELF" "$@"
    fi
}

main() {
    local cmd="${1:-}"; [ $# -gt 0 ] && shift
    case "$cmd" in
        -h|--help|help) usage 0 ;;
        ""|deploy)      deploy_tool "$@" ;;
        -*)             deploy_tool "$cmd" "$@" ;;
        install)        require_root install "$@"; install_tool "$@" ;;
        remove)         require_root remove "$@";  REMOVE=1; remove_tool "$@" ;;
        check)          check_tool ;;
        *)              usage ;;
    esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
