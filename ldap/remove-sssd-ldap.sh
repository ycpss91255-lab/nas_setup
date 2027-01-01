#!/usr/bin/env bash
# 移除 install-sssd-ldap.sh 在目標機器上做的 LDAP 登入設定。
#
# 主要用法:在你自己的電腦上執行,不帶參數,依序回答問題。
#   bash remove-sssd-ldap.sh
#
#   1. 目標機器 [SSH_USER@]IP(SSH_USER 可省略,省略就用 ssh 設定;
#      IP 也可以寫 ~/.ssh/config 的名稱),再輸入密碼,可以連續加多台
#   2. 逐台檢查(SSH、sudo、是否裝過),顯示摘要,輸入 y 後全部自動完成
# 第 2 步確認之前,任何機器都不會被修改。
#
# 在目標機器上直接執行:
#   sudo bash remove-sssd-ldap.sh here
#
# 會做的事:
#   - 停用 sssd
#   - 從 /etc/nsswitch.conf 拿掉安裝時加的 sss(安裝前就有的、其他行都不動)
#   - 拿掉 install-home-perms.sh 的 PAM 設定(有裝才拿)
#   - 停用 PAM mkhomedir(只有當初是安裝腳本啟用的才停)
#   - 停用並刪除 SSH 公鑰的離線期限檢查
#   - 刪除 /etc/sudoers.d/90-ldap-groups
#   - 刪除 /etc/sssd/sssd.conf(裡面有查詢帳號密碼)與 sssd 快取(含離線登入用的密碼雜湊);
#     安裝前就有別的 sssd.conf 時還原它,原本有啟用 sssd 就重新啟用
# 不會做的事:移除套件、刪除 /home 底下 LDAP 使用者的家目錄。
#
# 參數
#   --host [SSH_USER@]IP   目標機器,可重複或用逗號 a,b,c。預設執行時詢問
#   --hosts-file 檔案      主機清單,一行一台:名稱 [SSH_USER@IP],# 後面是註解,可重複
#   --jobs N               多台時同時處理的上限,預設 5。修改時先做一台,成功才同時做其他台,
#                          最多同時做一半;一台修改失敗就不再開始還沒做的
#   --yes                  跳過最後的確認
#   -h, --help             顯示這份說明
# 有機器被跳過或失敗時,結束碼是 1;本來就沒裝、不用移除的不算。
set -euo pipefail

# ===== 預設值(可以直接改)=================================================
# 命令列有給的參數優先;沒給就用這裡的值;這裡也空白才會互動詢問。
CFG_HOSTS=""          # --host,例如 admin@192.168.1.21,admin@192.168.1.22
# =========================================================================

SELF="$(readlink -f "${BASH_SOURCE[0]}")"

SSSD_CONF="/etc/sssd/sssd.conf"
SUDOERS_FILE="/etc/sudoers.d/90-ldap-groups"
STATE_DIR="/var/lib/install-sssd-ldap"
STATE_FILE="${STATE_DIR}/state"
SSS_CACHE_DIRS=(/var/lib/sss/db /var/lib/sss/mc)
KEY_CHECK="/usr/local/sbin/ldap-offline-key-check"
KEY_PROFILE="/usr/share/pam-configs/ldap-offline-key"
KEY_STAMPS="/var/lib/ldap-offline-key"

ASSUME_YES=0
ARG_HOSTS=()
ORIG_ARGS=()
JOBS=5
BATCH_VARS=(T_ROOT)
WORK=""
T_HOST=(); T_USER=(); T_SHOW=(); T_ROOT=(); T_RDIR=()
SO=()
REASON=""

die()  { echo "錯誤:$*" >&2; exit 1; }
warn() { echo "警告:$*" >&2; }
log()  { echo "==> $*"; }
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
valid_name() { [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]; }

# --- remove on THIS machine (root) ------------------------------------------
is_managed() { head -n1 "$1" 2>/dev/null | grep -q '^# Managed by install-sssd-ldap\.sh'; }
remove_key_check() {
    local rc=0
    grep -qF "$KEY_CHECK" /etc/pam.d/common-account 2>/dev/null || rc=$?
    [ "$rc" -ne 1 ] || [ -e "$KEY_PROFILE" ] || [ -e "$KEY_CHECK" ] || { rm -rf "$KEY_STAMPS"; return 0; }
    log "停用 SSH 公鑰的離線期限"
    DEBIAN_FRONTEND=noninteractive pam-auth-update --package --remove ldap-offline-key || true
    rc=0
    grep -qF "$KEY_CHECK" /etc/pam.d/common-account || rc=$?
    [ "$rc" -eq 1 ] || die "PAM 公鑰離線期限停用失敗(或讀不到 /etc/pam.d/common-account),停止;修好後再執行一次"
    rm -f "$KEY_PROFILE" "$KEY_CHECK"
    rm -rf "$KEY_STAMPS"
}

remove_home_perms() {
    if [ -f /usr/share/pam-configs/nas-home-perms ]; then
        log "拿掉 nas-home-perms(install-home-perms.sh)的 PAM 設定"
        DEBIAN_FRONTEND=noninteractive pam-auth-update --package --remove nas-home-perms || true
    fi
    if [ -e /etc/pam.d/common-session ]; then
        local rc=0
        grep -q nas-home-perms /etc/pam.d/common-session || rc=$?
        [ "$rc" -eq 1 ] || die "nas-home-perms 的 PAM 設定拿不掉或讀取失敗,停止;修好後再執行一次"
    fi
    rm -f /usr/share/pam-configs/nas-home-perms /usr/local/sbin/nas-home-perms /etc/nas-home-perms.conf
}

remove_here() {
    [ "$(id -u)" -eq 0 ] || die "需要 root:sudo bash $SELF here"
    remove_key_check
    remove_home_perms
    if [ ! -f "$STATE_FILE" ] && ! is_managed "$SSSD_CONF"; then
        log "$(hostname) 沒有安裝紀錄,也沒有 install-sssd-ldap.sh 寫的 $SSSD_CONF,不需要移除"
        return 0
    fi
    local orig recorded=0
    orig="$(sed -n "s|^\(${SSSD_CONF}\.bak-sssd-ldap-.*\)|\1|p" "$STATE_FILE" 2>/dev/null | head -n1 || true)"
    local lost=0 pending=0
    if [ -f "$SSSD_CONF" ] \
        && grep -qxF "restored=$(sha256sum < "$SSSD_CONF" | cut -d' ' -f1)" "$STATE_FILE" 2>/dev/null; then pending=1; fi
    if [ -n "$orig" ] && [ ! -f "$orig" ] && [ "$pending" -eq 0 ]; then lost=1; fi
    if [ ! -f "$orig" ] || is_managed "$orig"; then orig=""; fi
    if grep -qx "recorded=1" "$STATE_FILE" 2>/dev/null; then recorded=1; fi
    local keep=0
    if [ -L "$SSSD_CONF" ] || { [ -e "$SSSD_CONF" ] && ! is_managed "$SSSD_CONF"; }; then keep=1; fi

    if [ "$lost" -eq 1 ] && [ "$keep" -eq 0 ]; then warn "安裝前的設定備份不見了,沒有還原 $SSSD_CONF"; fi
    if [ "$lost" -eq 1 ] && [ "$keep" -eq 1 ] && { [ "$recorded" -eq 0 ] || grep -qx "sssd_was_enabled=1" "$STATE_FILE"; }; then
        warn "安裝前 sssd 有啟用(或沒有記錄),這次不更動;需要的話執行 systemctl enable --now sssd"
    fi

    if [ "$keep" -eq 1 ]; then
        warn "$SSSD_CONF 是符號連結或不是 install-sssd-ldap.sh 寫的,連同 sssd 服務、快取與 nsswitch 的 sss 都保留"
    else
        log "停用 sssd"
        systemctl disable --now sssd >/dev/null 2>&1 || true
        case "$(systemctl is-active sssd 2>/dev/null)" in
            inactive|failed|unknown) ;;
            *) die "sssd 還在執行或查不到狀態,停止移除" ;;
        esac
        ! systemctl is-enabled sssd >/dev/null 2>&1 || die "sssd 還是啟用的,停止移除"
    fi
    local u
    if [ -f "$STATE_FILE" ]; then
        while read -r u; do
            log "恢復 $u(當初是安裝腳本停用的)"
            systemctl unmask "$u" >/dev/null 2>&1 || true
        done < <(sed -n 's/^masked_by_us=//p' "$STATE_FILE")
    fi

    log "刪除 $SUDOERS_FILE"
    rm -f "$SUDOERS_FILE"

    if [ -f "$STATE_FILE" ] && grep -q "mkhomedir_enabled_by_us=1" "$STATE_FILE"; then
        log "停用 PAM mkhomedir(當初是安裝腳本啟用的)"
        DEBIAN_FRONTEND=noninteractive pam-auth-update --package --remove mkhomedir || true
        local rc=0
        grep -q pam_mkhomedir /etc/pam.d/common-session || rc=$?
        [ "$rc" -eq 1 ] || die "PAM mkhomedir 停用失敗或讀取失敗,停止;修好後再執行一次"
    fi

    local db dbs=(passwd group shadow)
    if [ "$keep" -eq 1 ]; then
        dbs=()
    elif [ "$recorded" -eq 1 ]; then
        mapfile -t dbs < <(sed -n 's/^sss_added=//p' "$STATE_FILE")
    elif [ -n "$orig" ] || [ "$lost" -eq 1 ]; then
        dbs=()
    fi
    log "從 /etc/nsswitch.conf 拿掉安裝時加的 sss:${dbs[*]:-(沒有)}"
    for db in "${dbs[@]}"; do
        sed -i -E "s/^(${db}:.*)[[:space:]]+sss\b/\1/" /etc/nsswitch.conf
    done

    local d f
    for f in "$SSSD_CONF".bak-sssd-ldap-* "${SSSD_CONF}.new"; do
        [ ! "$SSSD_CONF" -ef "$f" ] || continue
        if is_managed "$f"; then rm -f "$f"; fi
    done
    while IFS= read -r f; do rm -f "$f"; done < <(grep '^/etc/nsswitch\.conf\.bak-sssd-ldap-' "$STATE_FILE" 2>/dev/null)
    if [ "$keep" -eq 0 ]; then
        log "刪除 $SSSD_CONF 與 sssd 快取"
        rm -f "$SSSD_CONF"
        for d in "${SSS_CACHE_DIRS[@]}"; do
            [ -d "$d" ] && find "$d" -mindepth 1 -maxdepth 1 -type f -delete
        done
    fi

    if [ "$keep" -eq 0 ] && [ -n "$orig" ] && [ ! -e "$SSSD_CONF" ]; then
        log "還原安裝前的 $SSSD_CONF"
        local sum
        sum="$(sha256sum < "$orig")" || die "讀不到 $orig,沒有還原"
        echo "restored=${sum%% *}" >> "$STATE_FILE"
        mv "$orig" "$SSSD_CONF"
        pending=1
    fi
    if [ "$pending" -eq 1 ] && [ -e "$SSSD_CONF" ]; then
        if grep -qx "sssd_was_enabled=1" "$STATE_FILE"; then
            log "重新啟用 sssd(安裝前就有啟用)"
            systemctl enable --now sssd >/dev/null 2>&1 || die "還原後 sssd 啟動失敗,請看 systemctl status sssd"
        elif [ "$recorded" -eq 0 ]; then
            warn "舊版的安裝紀錄沒有記 sssd 原本是否啟用;需要的話執行 systemctl enable --now sssd"
        fi
    fi

    rm -rf "$STATE_DIR"
    if [ "$keep" -eq 1 ]; then
        log "$(hostname) 移除完成。sssd 與它的設定保留,LDAP 使用者能不能登入由現在的設定決定。"
    else
        log "$(hostname) 移除完成。這個 LDAP 的使用者已無法登入;本機帳號不受影響。"
    fi
    log "套件保留,要移除可執行:apt purge sssd sssd-ldap sssd-tools libnss-sss libpam-sss ldb-tools"
    log "/home 底下 LDAP 使用者的家目錄沒有刪除。"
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
    SO+=(-o ConnectTimeout=8 -o ServerAliveInterval=15 -o ServerAliveCountMax=4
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

# add_host "[USER@]ADDR": 1 = bad password input, 2 = bad address
add_host() {
    local arg h u="" pw i rh ru
    arg="$(echo "$1" | xargs)"
    if [[ "$arg" == *@* ]]; then u="${arg%@*}"; h="${arg##*@}"; else h="$arg"; fi
    [[ "$h" =~ ^[A-Za-z0-9._-]+$ ]] || { warn "位址不正確:$h"; return 2; }
    [ -z "$u" ] || valid_name "$u" || { warn "使用者名稱不正確:$u"; return 2; }
    rh="$(ssh_resolve "$h" hostname || true)"; rh="${rh:-$h}"
    ru="${u:-$(ssh_resolve "$h" user || true)}"; ru="${ru:-$(id -un)}"
    [ "$rh" = "$h" ] || log "${h} -> ${ru}@${rh}(來自 ssh 設定)"
    read_secret pw "${ru}@${rh} 的密碼:"
    [ -n "$pw" ] || { warn "密碼是空的"; return 1; }
    i=${#T_HOST[@]}
    T_HOST+=("$h"); T_USER+=("$u"); T_SHOW+=("${ru}@${rh}"); T_ROOT+=(0)
    ( umask 077; printf '%s\n' "$pw" > "${WORK}/pw.$i" )
}

ask_hosts() {
    local h more rc
    printf '\n%s\n' "【目標機器】輸入目標機器的本機帳號(要有 sudo),不是 LDAP 帳號"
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
    local i="$1"
    REASON=""
    r_open "$i" || { REASON="SSH 密碼登入失敗"; return 1; }
    if [ "$(r_ssh "$i" 'id -u' 2>/dev/null)" = "0" ]; then
        T_ROOT[i]=1
    elif ! r_ssh_in "$i" "sudo -S -p '' -v" < "${WORK}/pw.$i" >/dev/null 2>&1; then
        REASON="${T_SHOW[$i]%@*} 無法使用 sudo(密碼錯誤或沒有 sudo 權限)"; return 1
    fi
    local cmd="sh -c 'if [ -f $STATE_FILE ]; then echo installed; elif [ ! -e $SSSD_CONF ]; then echo absent; elif l=\$(head -n1 $SSSD_CONF); then case \"\$l\" in \"# Managed by install-sssd-ldap\"*) echo installed ;; *) echo absent ;; esac; fi'"
    local out=""
    if [ "${T_ROOT[$i]}" -eq 1 ]; then
        out="$(r_ssh "$i" "$cmd" 2>/dev/null)" || out=""
    else
        out="$(r_ssh_in "$i" "sudo -S -p '' $cmd" < "${WORK}/pw.$i" 2>/dev/null)" || out=""
    fi
    case "$out" in
        installed) return 0 ;;
        absent) REASON="沒有安裝紀錄,也沒有 install-sssd-ldap.sh 寫的 $SSSD_CONF,不需要移除"; return 2 ;;
        *) REASON="無法確認有沒有安裝(連線或 sudo 失敗)"; return 1 ;;
    esac
}

run_on() {
    local i="$1" rdir rc=0
    rdir="$(r_ssh "$i" 'umask 077; mktemp -d /tmp/sssd-ldap-rm.XXXXXX')" || return 1
    [[ "$rdir" =~ ^/tmp/sssd-ldap-rm\.[A-Za-z0-9]{6}$ ]] || { warn "遠端 mktemp 路徑不正確"; return 1; }
    T_RDIR[$i]="$rdir"
    r_scp "$i" "$rdir" "$SELF" || { r_ssh "$i" "rm -rf '$rdir'" || true; return 1; }
    local cmd; cmd="bash $(printf '%q' "$rdir/$(basename "$SELF")") here"
    if [ "${T_ROOT[$i]}" -eq 1 ]; then
        r_ssh "$i" "$cmd" || rc=$?
    else
        r_ssh_in "$i" "sudo -S -p '' $cmd" < "${WORK}/pw.$i" || rc=$?
    fi
    r_ssh "$i" "rm -rf '$rdir'" || warn "${T_SHOW[$i]}:無法刪除 $rdir"
    unset "T_RDIR[$i]"
    return "$rc"
}

remote_main() {
    [ -t 0 ] || die "需要互動式終端機"
    command -v ssh >/dev/null && command -v scp >/dev/null || die "找不到 ssh 或 scp"
    check_ssh_version
    WORK="$(mktemp -d /tmp/sssd-remove.XXXXXX)"; chmod 700 "$WORK"
    trap cleanup EXIT
    printf '#!/bin/sh\nexec cat "$PW_FILE"\n' > "${WORK}/askpass"
    chmod 700 "${WORK}/askpass"

    ask_hosts

    local i rc ok=() bad=() fine=() results=() names=()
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
        case "$rc" in
            0) ok+=("$i") ;;
            2) fine+=("${T_SHOW[$i]}:$REASON") ;;
            *) bad+=("${T_SHOW[$i]}:$REASON") ;;
        esac
    done
    echo
    for i in "${ok[@]}";  do echo "  通過    ${T_SHOW[$i]}"; done
    for i in "${fine[@]}"; do echo "  不用移除  $i"; done
    for i in "${bad[@]}"; do echo "  跳過    $i"; done
    if [ ${#ok[@]} -eq 0 ]; then
        [ ${#T_HOST[@]} -eq 1 ] || batch_report
        [ ${#bad[@]} -gt 0 ] || { log "都不需要移除"; return 0; }
        die "沒有可以移除的機器,沒有修改任何東西"
    fi

    for i in "${ok[@]}"; do names+=("${T_SHOW[$i]}"); done
    cat <<EOF

================ 摘要 ================
 目標機器 :${names[*]}
 會移除   :LDAP 登入設定(sssd 停用、nsswitch 還原、sudo 設定、
           sssd.conf 與快取);套件與家目錄保留
 移除後   :LDAP 使用者無法登入這些機器,本機帳號不受影響
======================================
EOF
    if [ "$ASSUME_YES" -eq 0 ]; then
        local a; read -rp "確定移除?[y/N] " a
        [[ "$a" =~ ^[Yy]$ ]] || die "已中止,沒有修改任何東西"
    fi

    if [ ${#T_HOST[@]} -gt 1 ]; then batch_run run_on "${ok[@]}"
    else
        i="${ok[0]}"
        echo; log "========== ${T_SHOW[$i]} =========="
        if run_on "$i"; then results+=("完成    ${T_SHOW[$i]}"); else results+=("失敗    ${T_SHOW[$i]}"); fi
    fi
    echo; log "結果"
    for i in "${results[@]}"; do echo "  $i"; done
    for i in "${bad[@]}";     do echo "  跳過    $i"; done
    if [ ${#T_HOST[@]} -gt 1 ]; then batch_report; [ -z "$BATCH_SIGNAL" ] || exit "$BATCH_SIGNAL"; fi
    [ ${#bad[@]} -eq 0 ] || return 1
    for i in "${results[@]}"; do [[ "$i" == 完成* ]] || return 1; done
}

main() {
    case "${1:-}" in
        here)           remove_here; return ;;
        -h|--help|help) usage 0 ;;
    esac
    ORIG_ARGS=("$@")
    while [ $# -gt 0 ]; do
        case "$1" in
            --host) IFS=',' read -ra _h <<< "${2:?}"; ARG_HOSTS+=("${_h[@]}"); shift 2 ;;
            --hosts-file) source "$(dirname "$SELF")/batch.sh"; batch_hosts_file "${2:?}"; shift 2 ;;
            --jobs) [[ "${2:?}" =~ ^([1-9]|[1-4][0-9]|50)$ ]] || die "--jobs 要是 1 到 50:$2"; JOBS="$2"; shift 2 ;;
            --yes|-y) ASSUME_YES=1; shift ;;
            *) die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    if [ ${#ARG_HOSTS[@]} -eq 0 ] && [ -n "$CFG_HOSTS" ]; then IFS=',' read -ra ARG_HOSTS <<< "$CFG_HOSTS"; fi
    remote_main
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
