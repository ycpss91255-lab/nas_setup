#!/usr/bin/env bash
# 新節點一次設定完:LDAP 登入 -> 本機帳號改號 -> NAS 資料夾(~/nas-home、~/nas-lab-share、~/nas-public-share)
# -> 系統紀錄送到 NAS(syslog)與時區 -> 資源監控(node_exporter 容器)-> 拿掉 LDAP 帳號的 rootful docker 權限。
# 依序執行下面六支腳本,參數由這裡轉過去:
#   1. install-sssd-ldap.sh           用本機管理員登入(這時還沒有 LDAP)
#   2. fix-local-uid.sh               用有 sudo 的 LDAP 帳號登入(不能用要改號的帳號自己改自己)
#   3. install-nas-folders.sh         用同一個 LDAP 帳號登入
#   4. ../syslog/install-syslog.sh    用同一個 LDAP 帳號登入(--no-syslog 跳過)
#   5. ../monitor/client/install-node-exporter.sh  用同一個 LDAP 帳號登入(--no-monitor 跳過;機器要已有 docker)
#   6. install-docker-access.sh       用同一個 LDAP 帳號登入(--no-docker-access 跳過;機器要已有 docker)
#                                     預設 remove:拿掉 LDAP 群組在 rootful docker socket 的 ACL(#64)
# 密碼在一開始一次問完(查詢帳號、每台的本機管理員、LDAP 帳號),放在只有你能讀
# 的暫存資料夾給各腳本使用,結束時(含中途失敗)刪除;不寫進命令列、不留在電腦上。
# 任何一步有機器失敗或被跳過就停止,不做後面的步驟;修好後用 --from N 重跑那一步。
# 每支腳本在自己的確認之前都不會修改機器;加 --yes 則所有確認都自動回答 y。
#
# 目標機器有和 LDAP 使用者同名(不分大小寫)的本機帳號時,第 1 步會中止、不修改
# 任何機器(本機帳號優先,那個人登入後會是本機帳號)。
#   同一個人 -> 加 --merge-to-ldap NAME,第 2 步把本機帳號併入 LDAP
#              (userdel 保留家目錄、檔案改成 LDAP 的 uid/gid,詳見 fix-local-uid.sh --help)
#   不同人   -> 改名其中一邊(本機帳號或 LDAP 帳號)後重跑
#
# 執行前在 NAS 網頁先做:把新節點的 IP 加進 homes、lab-share、public-share 的 NFS 主機存取
# (一台一台列節點的 IP,不要開放整個網段);第 4 步需要 NAS 的 Syslog 伺服器已啟用 TCP。
#
# 用法(在你自己的電腦上執行):
#   bash install-all.sh --nas <NAS_IP> --domain <LDAP_DOMAIN> \
#        --host <LOCAL_ADMIN>@<HOST_IP> --ldap-admin <LDAP_USER>
#
#   bash install-all.sh remove --host <LOCAL_ADMIN>@<IP> --ldap-admin <LDAP_USER> \
#        [--no-syslog] [--no-monitor] [--from N] [-y] [--password-stdin]
#   移除從第 N 步往下做到第 1 步(預設從 6 開始,只有 CFG_DOCKER_ACCESS=1 才做第 6 步)。
#   先讀每台本機管理員密碼(第二台起空行沿用前一個),再讀 LDAP 密碼。--from 1 只需本機管理員。
#   不還原時區、已拿掉的 rootful docker 權限或併入 LDAP 的帳號。保留 LDAP 家目錄。
#
# 安裝參數(沒給的先用腳本最上面「預設值」區塊的值,那裡也空白才會問)
#   --nas IP               NAS 位址(IP 或 ssh 設定名稱)
#   --scan-user NAME       查詢用的 LDAP 帳號,沒有預設值;第 1 步要用,沒給就問
#   --domain DOMAIN        LDAP 網域
#   --host [USER@]IP       目標機器與本機管理員,可重複或用逗號 a,b,c
#   --ldap-admin NAME      第 2 步以後每一步用來登入的 LDAP 帳號,不一定要是 NAS 管理員,
#                          只要能登入這些機器並有 sudo(屬於 --sudo-groups 的群組)
#   --allow-groups LIST    可登入的群組(交給 install-sssd-ldap.sh),預設用選單勾選
#   --sudo-groups LIST     可 sudo 的群組(交給 install-sssd-ldap.sh),預設用選單勾選
#   --tls-reqcert MODE     NAS 的 LDAP 憑證檢查(交給 install-sssd-ldap.sh):never|allow|try|demand,
#                          沒給就用那支的預設;目標機器已用 install-ldap-ca.sh
#                          裝好 CA 時不用給,會自動沿用
#   --merge-to-ldap LIST   同名本機帳號併入 LDAP,逗號分隔(交給第 1、2 步);
#                          不能包含 --ldap-admin(第 2 步要用它登入)
#   --personal F:P         預設 homes:nas-home(交給 install-nas-folders.sh),可重複
#   --shared F:P           預設 lab-share:nas-lab-share 與 public-share:nas-public-share(交給 install-nas-folders.sh),可重複
#   --no-syslog            不做第 4 步(syslog 與時區)
#   --timezone ZONE        第 4 步設定的時區,預設 Asia/Taipei;none = 不改
#   --no-monitor           不做第 5 步(資源監控)
#   --no-docker-access     不做第 6 步(LDAP 帳號直接用 docker)
#   --from N               從第 N 步開始(1-6),例如第 1 步做過了就 --from 2
#   -y, --yes              所有確認都自動回答 y(這支開頭的確認也一樣)
#   --password-stdin       密碼從標準輸入逐行讀，不用終端機(要搭配 -y，第 1 步須指定 --scan-user),順序同互動:
#                          查詢帳號、每台機器(第二台起空行 = 沿用前一個輸入)、LDAP 帳號;
#                          --from 2 以後只讀 LDAP 帳號
#   -h, --help             顯示這份說明
#
# 範例:
#   bash install-all.sh --nas <NAS_IP> --domain <LDAP_DOMAIN> \
#        --host <LOCAL_ADMIN>@<HOST_IP>,<LOCAL_ADMIN>@<HOST_IP2> --ldap-admin <LDAP_USER> \
#        --allow-groups lab-admins,lab-users --sudo-groups lab-admins
set -euo pipefail

# ===== 預設值(可以直接改)=================================================
# 命令列有給的參數優先;沒給就用這裡的值;這裡也空白才會互動詢問。
CFG_NAS=""                    # --nas,例如 192.168.1.10
CFG_SCAN_USER=""              # --scan-user,查詢帳號
CFG_DOMAIN=""                 # --domain,例如 example.com
CFG_HOSTS=""                  # --host,本機管理員@IP,例如 admin@192.168.1.21,admin@192.168.1.22
CFG_LDAP_ADMIN=""             # --ldap-admin,第 2 步以後登入用、有 sudo 的 LDAP 帳號
CFG_ALLOW_GROUPS=""           # --allow-groups,例如 lab-admins,lab-users;空白 = 選單
CFG_SUDO_GROUPS=""            # --sudo-groups,例如 lab-admins;none = 不給;空白 = 選單
CFG_TLS_REQCERT=""            # --tls-reqcert,例如 demand;空白 = install-sssd-ldap.sh 的預設
CFG_PERSONAL="homes:nas-home" # --personal,多個用逗號;--personal/--shared 都沒給才用
CFG_SHARED="lab-share:nas-lab-share,public-share:nas-public-share" # --shared,多個用逗號
CFG_SYSLOG=1                  # 1 = 做第 4 步(syslog);0 = 不做(同 --no-syslog)
CFG_TIMEZONE="Asia/Taipei"    # --timezone,第 4 步設定的時區;none = 不改
CFG_MONITOR=1                 # 1 = 做第 5 步(資源監控);0 = 不做(同 --no-monitor)
CFG_DOCKER_ACCESS=remove      # remove = 第 6 步拿掉 LDAP 群組的 rootful ACL(預設,#64);1 = 舊做法,LDAP 帳號直接用 rootful docker;0 = 不做
CFG_YES=0                     # 1 = 所有確認自動回答 y(同 -y)
# =========================================================================

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
DIR="$(dirname "$SELF")"

NAS=""; SCAN_USER=""; DOMAIN=""; LDAP_ADMIN=""
WORK=""
HOSTS=(); PERSONAL=(); SHARED=()
ALLOW_GROUPS=""; SUDO_GROUPS=""; SUDO_SET=0
FROM=1; YES=(); SYSLOG=""; TZONE=""; MONITOR=""; DOCKER_ACCESS=""; PW_STDIN=0
MERGE=""; TLS_REQCERT=""

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }
usage() { sed -n '2,/^set -euo/p' "$SELF" | sed '$d' | sed -E 's/^# ?//'; exit "${1:-1}"; }
valid_name() { [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]; }

[ -t 1 ] && printf '\e[?1004l'
# tmux + fish focus sequences: drain before reading, strip from secrets
flush_stdin() {
    [ -t 0 ] || return 0
    local _t; while read -r -t 0.05 -n 4096 _t 2>/dev/null; do :; done; return 0
}
read_secret() {
    local _v
    if [ "${PW_STDIN:-0}" = "1" ]; then
        IFS= read -r _v || _v=""
        printf -v "$1" '%s' "$_v"; return 0
    fi
    flush_stdin
    read -rsp "$2" _v; echo
    _v="${_v//$'\e[I'/}"; _v="${_v//$'\e[O'/}"
    printf -v "$1" '%s' "$_v"
}
cleanup() { [ -n "$WORK" ] && rm -rf "$WORK"; return 0; }
trap cleanup EXIT
# put_secret DIR NAME VALUE (600 file)
put_secret() { ( umask 077; mkdir -p "$1"; printf '%s\n' "$3" > "$1/$2" ); }

join() { local IFS=','; echo "$*"; }
read_local_passwords() {
    last=""
    for h in "${HOSTS[@]}"; do
        if [ -n "$last" ]; then
            read_secret pw "${h} 的密碼(Enter = 沿用前一個輸入):"; pw="${pw:-$last}"
        else
            read_secret pw "${h} 的密碼:"
        fi
        [ -n "$pw" ] || die "密碼是空的"
        put_secret "$S1" "host-${h##*@}" "$pw"; last="$pw"
    done
}
read_ldap_password() {
    read_secret pw "LDAP 帳號 ${LDAP_ADMIN} 的密碼:"; [ -n "$pw" ] || die "密碼是空的"
    for h in "${HOSTS[@]}"; do put_secret "$S23" "host-${h##*@}" "$pw"; done
}

remove_main() {
    local n h pw last script secrets hosts
    local -a steps=() args=() scripts=(
        "" "$DIR/remove-sssd-ldap.sh" "$DIR/fix-local-uid.sh" "$DIR/remove-nas-folders.sh"
        "$DIR/../syslog/remove-syslog.sh" "$DIR/../monitor/client/remove-node-exporter.sh" "$DIR/install-docker-access.sh"
    )
    [ "$CFG_YES" != 1 ] || YES=(--yes)
    SYSLOG="${SYSLOG:-$CFG_SYSLOG}"
    MONITOR="${MONITOR:-$CFG_MONITOR}"
    case "$CFG_DOCKER_ACCESS" in 0|1|remove) ;; *) die "CFG_DOCKER_ACCESS 只能是 remove、1、0" ;; esac
    [[ "$FROM" =~ ^[1-6]$ ]] || die "--from 只能是 1、2、3、4、5、6"
    for ((n=FROM; n>=1; n--)); do
        if { [ "$n" = 6 ] && [ "$CFG_DOCKER_ACCESS" != 1 ]; } ||
           { [ "$n" = 5 ] && [ "$MONITOR" != 1 ]; } ||
           { [ "$n" = 4 ] && [ "$SYSLOG" != 1 ]; }; then
            [ "$FROM_SET" = 0 ] || [ "$FROM" != "$n" ] || die "--from $n 指定的步驟已跳過"
            continue
        fi
        [ -f "${scripts[n]}" ] || die "找不到 ${scripts[n]}"
        steps+=("$n")
    done
    [ ${#HOSTS[@]} -gt 0 ] || die "remove 需要 --host 本機管理員@IP"
    if [ "$FROM" -gt 1 ]; then valid_name "$LDAP_ADMIN" || die "remove 需要有效的 --ldap-admin"; fi
    LDAP_HOSTS=()
    for h in "${HOSTS[@]}"; do
        [[ "$h" =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*@[A-Za-z0-9._][A-Za-z0-9._-]*$ ]] || die "--host 要給本機管理員@IP:$h"
        LDAP_HOSTS+=("${LDAP_ADMIN}@${h##*@}")
    done
    if [ "$PW_STDIN" = 1 ]; then
        [ ${#YES[@]} -gt 0 ] || die "--password-stdin 要搭配 -y"
    else
        [ -t 0 ] || die "需要互動式終端機(或用 --password-stdin -y)"
    fi

    echo "================ 移除摘要 ================"
    for n in "${steps[@]}"; do
        script="${scripts[n]##*/}"
        case "$n" in
            6) script+=" --remove" ;;
            2) script+=" restore" ;;
        esac
        hosts="${LDAP_HOSTS[*]}"
        [ "$n" != 1 ] || hosts="${HOSTS[*]}"
        echo "第 $n 步  $script  用 $hosts 登入"
    done
    echo "本機管理員要能用密碼 SSH 登入，否則第 1 步會失敗。"
    echo "不還原時區，不還原已拿掉的 rootful docker 權限。"
    echo "--merge-to-ldap 併入的帳號無法還原。LDAP 使用者的家目錄保留。"
    echo "要還原家目錄權限，請先在該台執行 sudo bash install-home-perms.sh remove --restore-perms。"
    if [ ${#YES[@]} -eq 0 ]; then
        local a
        read -rp "開始移除?[y/N] " a
        [[ "$a" =~ ^[Yy]$ ]] || die "已中止,沒有修改任何東西"
    fi

    WORK="$(mktemp -d /tmp/install-all.XXXXXX)"; chmod 700 "$WORK"
    S1="$WORK/step1"; S23="$WORK/step23"
    read_local_passwords
    if [ "$FROM" -gt 1 ]; then read_ldap_password; fi
    pw=""; last=""
    SUB_IN=/dev/stdin; [ "$PW_STDIN" = 1 ] && SUB_IN=/dev/null
    for n in "${steps[@]}"; do
        args=()
        secrets="$S23"; hosts="$(join "${LDAP_HOSTS[@]}")"
        case "$n" in
            6) args=(--remove) ;;
            2) args=(restore) ;;
            1) secrets="$S1"; hosts="$(join "${HOSTS[@]}")" ;;
        esac
        args+=(--host "$hosts")
        [ "$n" = 5 ] || args+=("${YES[@]}")
        log "【第 $n 步】${scripts[n]##*/}"
        INSTALL_ALL_SECRETS="$secrets" bash "${scripts[n]}" "${args[@]}" <"$SUB_IN" \
            || die "第 $n 步失敗，停止。修好後用 remove --from $n 重跑,要跳過就用更小的 N(跳過的步驟不會還原)"
    done
    log "全部完成。"
}

REMOVE=0; FROM_SET=0
if [ "${1:-}" = remove ]; then REMOVE=1; FROM=6; shift; fi
while [ $# -gt 0 ]; do
    if [ "$REMOVE" = 1 ]; then
        case "$1" in
            --host|--ldap-admin|--no-syslog|--no-monitor|--from|--yes|-y|--password-stdin|-h|--help) ;;
            *) die "remove 不接受 $1" ;;
        esac
    fi
    case "$1" in
        --nas)          NAS="${2:?}"; shift 2 ;;
        --scan-user)    SCAN_USER="${2:?}"; shift 2 ;;
        --domain)       DOMAIN="${2:?}"; shift 2 ;;
        --host)         [[ "${2:?}" != *[$'\n\r']* ]] || die "--host 不能含換行"
                        IFS=',' read -ra _h <<< "$2"; HOSTS+=("${_h[@]}"); shift 2 ;;
        --ldap-admin)   LDAP_ADMIN="${2:?}"; shift 2 ;;
        --allow-groups) ALLOW_GROUPS="${2:?}"; shift 2 ;;
        --sudo-groups)  SUDO_GROUPS="${2:-}"; SUDO_SET=1; shift 2 ;;
        --tls-reqcert)  TLS_REQCERT="${2:?}"; shift 2 ;;
        --merge-to-ldap) MERGE="${MERGE:+${MERGE},}${2:?}"; shift 2 ;;
        --personal)     PERSONAL+=("${2:?}"); shift 2 ;;
        --shared)       SHARED+=("${2:?}"); shift 2 ;;
        --no-syslog)    SYSLOG=0; shift ;;
        --no-monitor)   MONITOR=0; shift ;;
        --no-docker-access) DOCKER_ACCESS=0; shift ;;
        --timezone)     TZONE="${2:?}"; shift 2 ;;
        --from)         FROM_SET=1; FROM="${2:?}"; shift 2 ;;
        --yes|-y)       YES=(--yes); shift ;;
        --password-stdin) PW_STDIN=1; shift ;;
        -h|--help)      usage 0 ;;
        *)              die "不認得的參數:$1(請看 --help)" ;;
    esac
done

# fill what the options did not give from the CFG_* block
[ -n "$NAS" ]          || NAS="$CFG_NAS"
[ -n "$SCAN_USER" ]    || SCAN_USER="$CFG_SCAN_USER"
[ -n "$DOMAIN" ]       || DOMAIN="$CFG_DOMAIN"
[ -n "$LDAP_ADMIN" ]   || LDAP_ADMIN="$CFG_LDAP_ADMIN"
[ -n "$ALLOW_GROUPS" ] || ALLOW_GROUPS="$CFG_ALLOW_GROUPS"
if [ "$REMOVE" = 0 ] && [ ${#HOSTS[@]} -eq 0 ] && [ -n "$CFG_HOSTS" ]; then
    [[ "$CFG_HOSTS" != *[$'\n\r']* ]] || die "CFG_HOSTS 不能含換行"
    IFS=',' read -ra HOSTS <<< "$CFG_HOSTS"
fi
_hosts=()
for h in "${HOSTS[@]}"; do
    h="${h#"${h%%[![:space:]]*}"}"; h="${h%"${h##*[![:space:]]}"}"
    [ -z "$h" ] || _hosts+=("$h")
done
HOSTS=("${_hosts[@]}")
if [ "$REMOVE" = 1 ]; then remove_main; exit 0; fi
if [ "$SUDO_SET" -eq 0 ] && [ -n "$CFG_SUDO_GROUPS" ]; then
    SUDO_GROUPS="$CFG_SUDO_GROUPS"; [ "$SUDO_GROUPS" != "none" ] || SUDO_GROUPS=""; SUDO_SET=1
fi
if [ ${#PERSONAL[@]} -eq 0 ] && [ ${#SHARED[@]} -eq 0 ]; then
    [ -z "$CFG_PERSONAL" ] || IFS=',' read -ra PERSONAL <<< "$CFG_PERSONAL"
    [ -z "$CFG_SHARED" ]   || IFS=',' read -ra SHARED   <<< "$CFG_SHARED"
fi
[ -n "$TLS_REQCERT" ]  || TLS_REQCERT="$CFG_TLS_REQCERT"
case "$TLS_REQCERT" in ""|never|allow|try|demand) ;; *) die "--tls-reqcert 值不正確:$TLS_REQCERT" ;; esac
[ "$CFG_YES" != "1" ] || YES=(--yes)
[ -n "$SYSLOG" ] || SYSLOG="$CFG_SYSLOG"
[ -n "$TZONE" ]  || TZONE="${CFG_TIMEZONE:-none}"
SYSLOG_SH="$(readlink -f "$DIR/../syslog/install-syslog.sh" 2>/dev/null || true)"
[ -n "$MONITOR" ] || MONITOR="$CFG_MONITOR"
MONITOR_SH="$(readlink -f "$DIR/../monitor/client/install-node-exporter.sh" 2>/dev/null || true)"
[ -n "$DOCKER_ACCESS" ] || DOCKER_ACCESS="$CFG_DOCKER_ACCESS"

[[ "$FROM" =~ ^[1-6]$ ]] || die "--from 只能是 1、2、3、4、5、6"
if [ "$FROM" -eq 1 ] && [ -z "$SCAN_USER" ]; then
    [ -t 0 ] && [ "$PW_STDIN" != 1 ] || die "要給 --scan-user 指定查詢帳號"
fi
if [ "$PW_STDIN" = "1" ]; then
    [ ${#YES[@]} -gt 0 ] || die "--password-stdin 要搭配 -y"
    [ "$FROM" -gt 1 ] || { [ -n "$ALLOW_GROUPS" ] && [ "$SUDO_SET" -eq 1 ]; } || die "--password-stdin 時 --allow-groups、--sudo-groups 要用參數給"
else
    [ -t 0 ] || die "需要互動式終端機(密碼要當下輸入;或用 --password-stdin -y)"
fi
for s in install-sssd-ldap.sh fix-local-uid.sh install-nas-folders.sh; do
    [ -f "$DIR/$s" ] || die "同目錄找不到 $s"
done
if [ "$SYSLOG" = "1" ]; then
    [ -n "$SYSLOG_SH" ] && [ -f "$SYSLOG_SH" ] || die "找不到 ../syslog/install-syslog.sh(不需要 syslog 就加 --no-syslog)"
fi
if [ "$MONITOR" = "1" ]; then
    [ -n "$MONITOR_SH" ] && [ -f "$MONITOR_SH" ] || die "找不到 ../monitor/client/install-node-exporter.sh(不需要監控就加 --no-monitor)"
fi
case "$DOCKER_ACCESS" in 0|1|remove) ;; *) die "CFG_DOCKER_ACCESS 只能是 remove、1、0" ;; esac
if [ "$DOCKER_ACCESS" != "0" ]; then
    [ -f "$DIR/install-docker-access.sh" ] || die "同目錄找不到 install-docker-access.sh(不需要就加 --no-docker-access)"
fi
[ "$FROM" -ne 4 ] || [ "$SYSLOG" = "1" ] || die "--from 4 是 syslog,但加了 --no-syslog"
[ "$FROM" -ne 5 ] || [ "$MONITOR" = "1" ] || die "--from 5 是資源監控,但加了 --no-monitor"
[ "$FROM" -ne 6 ] || [ "$DOCKER_ACCESS" != "0" ] || die "--from 6 是 docker 權限,但加了 --no-docker-access"

stop_at() { die "第 $1 步有機器失敗或被跳過${2:-},停止,後面的步驟沒有執行。修好後用 --from $1 重跑;暫時不處理的機器就從 --host 拿掉"; }
ask() { local v; [ "$PW_STDIN" != "1" ] || die "--password-stdin 時 $2 要用參數給"; read -rp "$1" v; [ -n "$v" ] || die "$2 不能空白"; printf '%s' "$v"; }
[ -n "$NAS" ]        || NAS="$(ask "NAS IP:" "NAS")"
if [ "$FROM" -le 1 ]; then
    [ -n "$SCAN_USER" ] || SCAN_USER="$(ask "查詢帳號:" "--scan-user")"
    valid_name "$SCAN_USER" || die "查詢帳號名稱不正確:$SCAN_USER"
    [ -n "$DOMAIN" ] || DOMAIN="$(ask "LDAP 網域(例如 example.com):" "LDAP 網域")"
fi
if [ ${#HOSTS[@]} -eq 0 ]; then
    while :; do
        HOSTS+=("$(ask "目標機器 [本機管理員@]IP:" "目標機器")")
        read -rp "還要加其他機器嗎?[y/N] " a; [[ "$a" =~ ^[Yy]$ ]] || break
    done
fi
for h in "${HOSTS[@]}"; do
    [[ "$h" != *[[:space:]]* ]] || die "--host 的項目中間有空白:$h"
done
[ -n "$LDAP_ADMIN" ] || LDAP_ADMIN="$(ask "第 2 步以後登入用的 LDAP 帳號(要有 sudo):" "LDAP 帳號")"
valid_name "$LDAP_ADMIN" || die "LDAP 帳號不正確:$LDAP_ADMIN"
if [ -n "$MERGE" ]; then
    IFS=',' read -ra _mg <<< "$MERGE"
    for m in "${_mg[@]}"; do
        valid_name "$m" || die "--merge-to-ldap 名稱不正確:$m"
        [ "${m,,}" != "${LDAP_ADMIN,,}" ] || die "--merge-to-ldap 不能包含 --ldap-admin ${LDAP_ADMIN}(第 2 步要用它登入,登入後會是本機帳號);請改用另一個有 sudo 的 LDAP 帳號"
    done
fi
[ ${#PERSONAL[@]} -gt 0 ] || [ ${#SHARED[@]} -gt 0 ] || die "沒有要對應的資料夾(--personal / --shared)"

# same machines with the LDAP admin as SSH user (drop the local admin part)
LDAP_HOSTS=()
for h in "${HOSTS[@]}"; do LDAP_HOSTS+=("${LDAP_ADMIN}@${h##*@}"); done

cat <<EOF

================ 摘要 ================
 NAS          :${NAS}
 目標機器     :${HOSTS[*]}
 第 1 步      :install-sssd-ldap.sh     用 ${HOSTS[*]} 登入$([ "$FROM" -gt 1 ] && echo "(跳過)")
 第 2 步      :fix-local-uid.sh         用 ${LDAP_ADMIN} 登入$([ "$FROM" -gt 2 ] && echo "(跳過)")
 第 3 步      :install-nas-folders.sh   用 ${LDAP_ADMIN} 登入$([ "$FROM" -gt 3 ] && echo "(跳過)")
 第 4 步      :install-syslog.sh        $([ "$SYSLOG" = "1" ] && echo "用 ${LDAP_ADMIN} 登入,時區 ${TZONE}" || echo "(不做)")$([ "$SYSLOG" = "1" ] && [ "$FROM" -gt 4 ] && echo "(跳過)")
 第 5 步      :install-node-exporter.sh $([ "$MONITOR" = "1" ] && echo "用 ${LDAP_ADMIN} 登入,docker 容器 nas-node-exporter" || echo "(不做)")$([ "$MONITOR" = "1" ] && [ "$FROM" -gt 5 ] && echo "(跳過)")
 第 6 步      :install-docker-access.sh $(case "$DOCKER_ACCESS" in 1) echo "用 ${LDAP_ADMIN} 登入,所有 LDAP 帳號(Domain Users)直接用 docker,等同 root 權限" ;; remove) echo "用 ${LDAP_ADMIN} 登入,拿掉 LDAP 群組的 rootful docker ACL" ;; *) echo "(不做)" ;; esac)
 併入 LDAP    :${MERGE:-<無>}
 對應         :$(for p in "${PERSONAL[@]}"; do printf '%s(每人一個) ' "$p"; done)$(for p in "${SHARED[@]}"; do printf '%s(大家共用) ' "$p"; done)
 NAS 要先做   :這些機器的 IP 已加進 homes、lab-share、public-share 的 NFS 主機存取$([ "$SYSLOG" = "1" ] && echo ";Syslog 伺服器已啟用 TCP")
======================================
$([ ${#YES[@]} -gt 0 ] && echo "--yes:所有確認自動回答 y" || echo "每支腳本開始前還會各自顯示摘要並確認。")
EOF
if [ ${#YES[@]} -eq 0 ]; then
    read -rp "開始?[y/N] " a
    [[ "$a" =~ ^[Yy]$ ]] || die "已中止,沒有修改任何東西"
fi

# --- all passwords now, once ------------------------------------------------
WORK="$(mktemp -d /tmp/install-all.XXXXXX)"; chmod 700 "$WORK"
S1="$WORK/step1"; S23="$WORK/step23"
printf '\n%s\n' "【密碼】流程共用"
if [ "$FROM" -le 1 ]; then
    read_secret pw "查詢帳號 ${SCAN_USER} 的密碼:"; [ -n "$pw" ] || die "密碼是空的"
    put_secret "$S1" bind "$pw"
    read_local_passwords
fi
read_ldap_password
pw=""; last=""
SUB_IN=/dev/stdin; [ "$PW_STDIN" = "1" ] && SUB_IN=/dev/null

if [ "$FROM" -le 1 ]; then
    echo; log "【第 1 步】LDAP 登入(install-sssd-ldap.sh)"
    args=(--nas "${SCAN_USER}@${NAS}" --domain "$DOMAIN" --host "$(join "${HOSTS[@]}")")
    [ -z "$TLS_REQCERT" ] || args+=(--tls-reqcert "$TLS_REQCERT")
    [ -z "$ALLOW_GROUPS" ] || args+=(--allow-groups "$ALLOW_GROUPS")
    [ "$SUDO_SET" -eq 0 ] || args+=(--sudo-groups "$SUDO_GROUPS")
    [ -z "$MERGE" ] || args+=(--merge-to-ldap "$MERGE")
    INSTALL_ALL_SECRETS="$S1" bash "$DIR/install-sssd-ldap.sh" "${args[@]}" "${YES[@]}" <"$SUB_IN" || stop_at 1
fi

if [ "$FROM" -le 2 ]; then
    echo; log "【第 2 步】本機帳號改號(fix-local-uid.sh),用 ${LDAP_ADMIN} 登入"
    args=(--host "$(join "${LDAP_HOSTS[@]}")")
    [ -z "$MERGE" ] || args+=(--merge-to-ldap "$MERGE")
    INSTALL_ALL_SECRETS="$S23" bash "$DIR/fix-local-uid.sh" "${args[@]}" "${YES[@]}" <"$SUB_IN" || stop_at 2
fi

if [ "$FROM" -le 3 ]; then
    echo; log "【第 3 步】NAS 資料夾(install-nas-folders.sh),用 ${LDAP_ADMIN} 登入"
    args=(--nas "$NAS" --host "$(join "${LDAP_HOSTS[@]}")")
    for p in "${PERSONAL[@]}"; do args+=(--personal "$p"); done
    for p in "${SHARED[@]}";   do args+=(--shared "$p"); done
    INSTALL_ALL_SECRETS="$S23" bash "$DIR/install-nas-folders.sh" "${args[@]}" "${YES[@]}" <"$SUB_IN" || stop_at 3
fi

if [ "$SYSLOG" = "1" ] && [ "$FROM" -le 4 ]; then
    echo; log "【第 4 步】系統紀錄送到 NAS、時區(install-syslog.sh),用 ${LDAP_ADMIN} 登入"
    INSTALL_ALL_SECRETS="$S23" bash "$SYSLOG_SH" --nas "$NAS" --timezone "$TZONE" --host "$(join "${LDAP_HOSTS[@]}")" "${YES[@]}" <"$SUB_IN" \
        || stop_at 4
fi

if [ "$MONITOR" = "1" ] && [ "$FROM" -le 5 ]; then
    echo; log "【第 5 步】資源監控(install-node-exporter.sh),用 ${LDAP_ADMIN} 登入"
    INSTALL_ALL_SECRETS="$S23" bash "$MONITOR_SH" --host "$(join "${LDAP_HOSTS[@]}")" "${YES[@]}" <"$SUB_IN" \
        || stop_at 5 "(機器有沒有 docker?)"
fi

if [ "$DOCKER_ACCESS" != "0" ]; then
    rm_arg=(); [ "$DOCKER_ACCESS" != remove ] || rm_arg=(--remove)
    echo; log "【第 6 步】docker 權限(install-docker-access.sh ${rm_arg[*]}),用 ${LDAP_ADMIN} 登入"
    INSTALL_ALL_SECRETS="$S23" bash "$DIR/install-docker-access.sh" "${rm_arg[@]}" --host "$(join "${LDAP_HOSTS[@]}")" "${YES[@]}" <"$SUB_IN" \
        || stop_at 6 "(機器有沒有 docker?)"
fi

echo; log "全部完成。"
