#!/usr/bin/env bash
# 移除 install-nas-folders.sh 在目標機器上做的設定。
#
# 主要用法:在你自己的電腦上執行,不帶參數,依序回答問題。
#   bash remove-nas-folders.sh
#
#   1. 目標機器 [SSH_USER@]IP(SSH_USER 可省略,省略就用 ssh 設定;
#      IP 也可以寫 ~/.ssh/config 的名稱),再輸入密碼,可以連續加多台
#   2. 逐台檢查(SSH、sudo、是否裝過),顯示摘要,輸入 y 後全部自動完成
# 第 2 步確認之前,任何機器都不會被修改。
#
# 在目標機器上直接執行:
#   sudo bash remove-nas-folders.sh here
#
# 會做的事:
#   - 停用登入時建立資料夾與連結的 PAM 設定
#   - 卸載 /mnt/nas/ 底下的資料夾,從 /etc/fstab 拿掉
#   - 刪除 /home 底下指向 /mnt/nas/ 的連結(只刪連結本身,含 --remove-shared 拿掉的舊連結)
# 有程式正在使用 /mnt/nas/ 時停止,不強制卸載,也不改任何設定;關閉程式後重跑。
# 不會做的事:刪除 NAS 上的任何資料、移除 nfs-common。
#
# 參數
#   --host [SSH_USER@]IP   目標機器,可重複或用逗號 a,b,c。預設執行時詢問
#   --hosts-file 檔案      目標機器清單,每行「名稱 [SSH 目標]」,# 後面是註解;
#                          清單與 --host 的機器共用一次輸入的密碼
#   --jobs N               多台時同時檢查、移除的台數,1 到 50,預設 5。移除時先做一台,
#                          成功後才同時做,最多總數的一半;有失敗就不再開始下一台
#   --yes                  跳過最後的確認
#   -h, --help             顯示這份說明
set -euo pipefail

# ===== 預設值(可以直接改)=================================================
# 命令列有給的參數優先;沒給就用這裡的值;這裡也空白才會互動詢問。
CFG_HOSTS=""          # --host,例如 admin@192.168.1.21,admin@192.168.1.22
# =========================================================================

SELF="$(readlink -f "${BASH_SOURCE[0]}")"

MNT_BASE="/mnt/nas"
CONF="/etc/nas-folders.conf"
HOOK="/usr/local/sbin/nas-folders-login"
PAM_PROFILE="/usr/share/pam-configs/nas-folders"
FSTAB="/etc/fstab"
FSTAB_BEGIN="# BEGIN nas-folders (managed by install-nas-folders.sh)"
FSTAB_END="# END nas-folders"

ASSUME_YES=0
JOBS=5
ONE_PASSWORD=0
ARG_HOSTS=()
T_RDIR=()
BATCH_VARS=(T_ROOT)
WORK=""
T_HOST=(); T_USER=(); T_SHOW=(); T_ROOT=()
SO=()
REASON=""

die()  { echo "錯誤:$*" >&2; exit 1; }
warn() { echo "警告:$*" >&2; }
log()  { echo "==> $*"; }
usage() { sed -n '2,/^set -euo/p' "$SELF" | sed '$d' | sed -E 's/^# ?//'; exit "${1:-1}"; }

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
valid_name() { [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]; }

installed() { [ -f "$CONF" ] || [ -f "$PAM_PROFILE" ] || grep -qxF "$FSTAB_BEGIN" "$FSTAB"; }

mount_state() {
    local out
    out="$(findmnt -rn -o TARGET,FSTYPE 2>/dev/null)" && [ -n "$out" ] || return 2
    awk -v m="$1" '$1==m && ($2=="nfs" || $2=="nfs4") {f=1} END {exit !f}' <<< "$out"
}

# --- remove on THIS machine (root) ------------------------------------------
remove_here() {
    [ "$(id -u)" -eq 0 ] || die "需要 root:sudo bash $SELF here"
    if ! installed; then
        log "$(hostname) 沒有安裝過,不需要移除"
        return 0
    fi

    # mount points from the fstab block (also when $CONF is gone)
    local mnts=() restore=() m a u state active enabled masked rc err prev tmp kind f r d t
    local entries out mounted
    entries="$(awk -v b="$FSTAB_BEGIN" -v e="$FSTAB_END" '$0==b{p=1;next} $0==e{p=0} p && !/^#/' "$FSTAB")" || die "無法讀取 $FSTAB,設定都沒有改"
    while read -r _ m _; do
        [[ "$m" == "$MNT_BASE"/* ]] && mnts+=("$m")
    done <<< "$entries"
    if [ "${#mnts[@]}" -eq 0 ]; then
        out="$(findmnt -rn -o TARGET,FSTYPE 2>/dev/null)" && [ -n "$out" ] ||
            die "無法查詢掛載狀態(findmnt 失敗),設定都沒有改"
        mounted="$(awk -v base="$MNT_BASE/" 'index($1,base)==1 && ($2=="nfs" || $2=="nfs4") {print $1}' <<< "$out")"
        [ -z "$mounted" ] || die "$FSTAB 裡沒有 nas-folders 的掛載設定,但以下掛載點仍掛著,設定都沒有改,請先手動 umount 後重跑:
$mounted"
    fi

    log "卸載 ${MNT_BASE}/ 底下的資料夾"
    for m in "${mnts[@]}"; do
        a="$(systemd-escape -p --suffix=automount "$m")"
        u="$(systemd-escape -p --suffix=mount "$m")"
        active=0; masked=0; err=""
        state="$(systemctl show -p ActiveState --value "$a" 2>/dev/null)" || state=""
        if [ "$state" = active ]; then
            active=1
            restore+=("$m")
        fi
        rc=0; mount_state "$m" || rc=$?
        enabled="$(systemctl is-enabled "$u" 2>/dev/null)" || true
        if [ -z "$state" ]; then
            err="無法查詢 $a 的狀態,設定都沒有改"
        elif [ "$rc" -eq 2 ]; then
            err="無法查詢掛載狀態(findmnt 失敗),設定都沒有改"
        elif [ -z "$enabled" ]; then
            err="無法查詢 $u 的狀態,設定都沒有改"
        elif [ "$enabled" != masked-runtime ] && ! systemctl mask --runtime "$u" >/dev/null 2>&1; then
            err="無法暫時停用 $u,設定都沒有改"
        else
            [ "$enabled" = masked-runtime ] || masked=1
            systemctl stop "$u" >/dev/null 2>&1 || true
            rc=0; mount_state "$m" || rc=$?
            if [ "$rc" -eq 0 ]; then
                err="使用中,沒有卸載:$m。設定都沒有改,關閉使用它們的程式後重跑(關不掉就重新開機後重跑)"
            elif [ "$rc" -ne 1 ]; then
                err="無法查詢掛載狀態(findmnt 失敗),設定都沒有改"
            elif [ "$active" -eq 1 ]; then
                systemctl stop "$a" >/dev/null 2>&1 || err="無法停止 $a,設定都沒有改"
            fi
        fi
        if [ "$masked" -eq 1 ] && ! systemctl unmask --runtime "$u" >/dev/null 2>&1; then
            warn "無法解除 $u 的遮罩,請手動執行 systemctl unmask --runtime $(printf %q "$u")"
            err="${err:-無法解除 $u 的遮罩,設定都沒有改}"
        fi
        [ -n "$err" ] || continue
        for prev in "${restore[@]}"; do
            a="$(systemd-escape -p --suffix=automount "$prev")"
            systemctl start "$a" >/dev/null 2>&1 ||
                warn "無法還原 $prev 的 automount,請手動執行 systemctl start $(printf %q "$a")"
        done
        die "$err"
    done

    log "停用 PAM 登入設定"
    if [ -f "$PAM_PROFILE" ]; then
        DEBIAN_FRONTEND=noninteractive pam-auth-update --remove nas-folders || true
        rm -f "$PAM_PROFILE"
    fi
    grep -qF "$HOOK" /etc/pam.d/common-session 2>/dev/null \
        && warn "/etc/pam.d/common-session 還有 $HOOK,請手動檢查"
    rm -f "$HOOK"

    # links in homes that point into the mounts (only the link itself)
    if [ -f "$CONF" ]; then
        while read -r kind f r; do
            case "$kind" in personal|shared|link) ;; retired) r="$f"; f="" ;; *) continue ;; esac
            for d in /home/*/; do
                d="${d%/}"
                [ -L "$d/$r" ] || continue
                t="$(readlink "$d/$r")"
                if { [ -z "$f" ] && [[ "$t" == "$MNT_BASE/"* ]]; } || [ "$t" = "$MNT_BASE/$f" ] || [[ "$t" == "$MNT_BASE/$f/"* ]]; then
                    rm -f "$d/$r" && log "刪除連結 $d/$r"
                fi
            done
        done < <(grep -v '^#' "$CONF")
    fi

    log "從 $FSTAB 拿掉"
    tmp="$(mktemp)"
    awk -v b="$FSTAB_BEGIN" -v e="$FSTAB_END" '$0==b{skip=1;next} $0==e{skip=0;next} !skip' "$FSTAB" > "$tmp"
    cat "$tmp" > "$FSTAB"; rm -f "$tmp"
    systemctl daemon-reload
    for m in "${mnts[@]}"; do
        findmnt -n "$m" >/dev/null 2>&1 || rmdir "$m" 2>/dev/null || true
    done
    rmdir "$MNT_BASE" 2>/dev/null || true

    rm -f "$CONF"
    log "$(hostname) 移除完成。NAS 上的資料沒有動。"
    log "nfs-common 保留,要移除可執行:apt purge nfs-common"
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
    { [ "$ONE_PASSWORD" = 1 ] && [ -r "${WORK}/pw.0" ] && pw="$(head -n1 "${WORK}/pw.0")"; } || read_secret pw "${ru}@${rh} 的密碼:"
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
    local i="$1" rc=0
    REASON=""
    r_open "$i" || { REASON="SSH 密碼登入失敗"; return 1; }
    if [ "$(r_ssh "$i" 'id -u' 2>/dev/null)" = "0" ]; then
        T_ROOT[i]=1
    elif ! r_ssh_in "$i" "sudo -S -p '' -v" < "${WORK}/pw.$i" >/dev/null 2>&1; then
        REASON="${T_SHOW[$i]%@*} 無法使用 sudo(密碼錯誤或沒有 sudo 權限)"; return 1
    fi
    local out="" cmd
    cmd="sh -c $(printf '%q' "if [ -f '$CONF' ] || [ -f '$PAM_PROFILE' ] || grep -qxF '$FSTAB_BEGIN' '$FSTAB'; then echo installed; else r=\$?; [ \$r -ne 1 ] || echo absent; fi")"
    if [ "${T_ROOT[$i]}" -eq 1 ]; then
        out="$(r_ssh "$i" "$cmd" 2>/dev/null)" || rc=$?
    else
        out="$(r_ssh_in "$i" "sudo -S -p '' $cmd" < "${WORK}/pw.$i" 2>/dev/null)" || rc=$?
    fi
    [ "$rc" -ne 255 ] || { REASON="SSH 連線中斷"; return 1; }
    case "$out" in
        installed) return 0 ;;
        absent) return 2 ;;
        *) REASON="無法確認有沒有安裝過(連線、sudo 或檢查指令失敗)"; return 1 ;;
    esac
}

batch_settings() { :; }

run_on() {
    local i="$1" rdir rc=0 cmd
    rdir="$(r_ssh "$i" 'umask 077; mktemp -d /tmp/nas-folders-rm.XXXXXX')" || return 1
    T_RDIR[$i]="$rdir"
    r_scp "$i" "$rdir" "$SELF" || { r_ssh "$i" "rm -rf '$rdir'" || true; return 1; }
    cmd="bash $(printf '%q' "$rdir/$(basename "$SELF")") here"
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
    WORK="$(mktemp -d /tmp/nas-folders-remove.XXXXXX)"; chmod 700 "$WORK"
    trap cleanup EXIT
    printf '#!/bin/sh\nexec cat "$PW_FILE"\n' > "${WORK}/askpass"
    chmod 700 "${WORK}/askpass"

    ask_hosts

    local i rc ok=() bad=() fine=() results=() names=() failed=0
    echo
    if [ ${#T_HOST[@]} -gt 1 ]; then
        # shellcheck source-path=SCRIPTDIR source=batch.sh
        source "$(dirname "$SELF")/batch.sh"
        batch_check || exit $?
    fi
    for i in "${!T_HOST[@]}"; do
        [ ${#T_HOST[@]} -gt 1 ] || log "檢查 ${T_SHOW[$i]}"
        rc=0
        if [ ${#T_HOST[@]} -gt 1 ]; then batch_result "$i" || rc=$?; else precheck "$i" || rc=$?; fi
        case "$rc" in
            0) ok+=("$i") ;;
            2) fine+=("${T_SHOW[$i]}") ;;
            *) bad+=("${T_SHOW[$i]}:$REASON") ;;
        esac
    done
    echo
    for i in "${ok[@]}";  do echo "  通過    ${T_SHOW[$i]}"; done
    for i in "${fine[@]}"; do echo "  不用移除  $i(沒有安裝過)"; done
    for i in "${bad[@]}"; do echo "  跳過    $i"; done
    if [ ${#ok[@]} -eq 0 ]; then
        [ ${#T_HOST[@]} -eq 1 ] || batch_report
        [ ${#bad[@]} -eq 0 ] && { log "都不需要移除"; exit 0; }
        die "沒有可以移除的機器,沒有修改任何東西"
    fi

    for i in "${ok[@]}"; do names+=("${T_SHOW[$i]}"); done
    cat <<EOF

================ 摘要 ================
 目標機器 :${names[*]}
 會移除   :PAM 登入設定、/mnt/nas 掛載與 fstab 設定、家目錄裡指向 /mnt/nas 的連結
 不會動   :NAS 上的資料、nfs-common
======================================
EOF
    if [ "$ASSUME_YES" -eq 0 ]; then
        local a; read -rp "確定移除?[y/N] " a
        [[ "$a" =~ ^[Yy]$ ]] || die "已中止,沒有修改任何東西"
    fi

    if [ ${#T_HOST[@]} -gt 1 ]; then batch_run run_on "${ok[@]}"
    else
        for i in "${ok[@]}"; do
            echo; log "========== ${T_SHOW[$i]} =========="
            if run_on "$i"; then results+=("完成    ${T_SHOW[$i]}"); else results+=("失敗    ${T_SHOW[$i]}"); failed=1; fi
        done
    fi
    echo; log "結果"
    for i in "${results[@]}"; do echo "  $i"; done
    for i in "${bad[@]}";     do echo "  跳過    $i"; done
    if [ ${#T_HOST[@]} -gt 1 ]; then batch_report; [ -z "$BATCH_SIGNAL" ] || exit "$BATCH_SIGNAL"; fi
    for i in "${results[@]}"; do [[ "$i" == 完成* ]] || failed=1; done
    [ "$failed" -eq 0 ] && [ ${#bad[@]} -eq 0 ] || exit 1
}

main() {
    case "${1:-}" in
        here)           remove_here; return ;;
        -h|--help|help) usage 0 ;;
    esac
    while [ $# -gt 0 ]; do
        case "$1" in
            --host) IFS=',' read -ra _h <<< "${2:?}"; ARG_HOSTS+=("${_h[@]}"); shift 2 ;;
            --hosts-file)  source "$(dirname "$SELF")/batch.sh"; batch_hosts_file "${2:?}"; ONE_PASSWORD=1; log "目標機器共用一次輸入的密碼"; shift 2 ;;
            --jobs)        JOBS="${2:?}"; [[ "$JOBS" =~ ^([1-9]|[1-4][0-9]|50)$ ]] || die "--jobs 要給 1 到 50 的整數"; shift 2 ;;
            --yes|-y) ASSUME_YES=1; shift ;;
            *) die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    if [ ${#ARG_HOSTS[@]} -eq 0 ] && [ -n "$CFG_HOSTS" ]; then IFS=',' read -ra ARG_HOSTS <<< "$CFG_HOSTS"; fi
    remote_main
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
