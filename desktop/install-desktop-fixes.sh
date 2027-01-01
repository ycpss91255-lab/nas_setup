#!/usr/bin/env bash
set -euo pipefail

CFG_HOSTS=""
CFG_YES=0

NAME="nas-desktop-fixes"
STATE="/var/lib/$NAME"
MIN_SYSTEMD=246
SELF="$(readlink -f "${BASH_SOURCE[0]}")"
BATCH="$(dirname "$SELF")/../multi-host/batch.sh"
SELF_DIR="$(dirname "$SELF")"

ITEMS=(portal snapdi insights spice fusermount notifier malcontent greeter)
UD="etc/systemd/user"
PAM_NAME="greeter-dynamic-users"
PAM_LINE="pam_succeed_if.so quiet uid >= 60578 uid <= 60705"
SPICE="spice-vdagent.service"

WORK=""
unset pw _v
T_HOST=(); T_USER=(); T_SHOW=(); T_KEY=(); T_SUDO=(); T_RDIR=(); T_TODO=(); T_OUT=()
SO=(); REASON=""

die()  { echo "錯誤:$*" >&2; exit 1; }
warn() { echo "警告:$*" >&2; }
log()  { echo "==> $*"; }
usage() {
    cat <<'EOF'
只給有桌面(gdm3)的 Ubuntu 機器用:根治桌面服務每次登入、登出、開機產生的
warning / DENIED / Failed 雜訊,不停用桌面。說明見 desktop/README.md。

八個項目,每台先判斷適用性(對應的 unit、套件、snap 存在才套用):
  portal      xdg-document-portal 登出時砍不掉 fusermount3(KillMode=process)
  snapdi      snapd-desktop-integration 登出被記為 Failed(SuccessExitStatus=2)
  insights    ubuntu-insights 的 IP 防火牆警告與 AppArmor DENIED(沒同意就不跑)
  spice       spice-vdagent 的 StandardError 警告(實體機才 mask)
  fusermount  fusermount3 的 AppArmor DENIED(改成不記錄)
  notifier    firmware-notifier 在登入畫面與純 SSH 失敗(只在圖形工作階段跑)
  malcontent  dbus 的 Unknown username "malcontent-*"(補建系統帳號)
  greeter     pam_sss 拒絕 gdm-greeter(動態 greeter 帳號跳過 sss 檢查)

主要用法:在你自己的電腦上執行,可以一次多台。
  bash install-desktop-fixes.sh --host [SSH_USER@]IP[,[SSH_USER@]IP...]
  bash install-desktop-fixes.sh --host ... --check    只看狀態,不需要 sudo
  能用 SSH key 登入就直接用;不行才問密碼(sudo 也用同一個密碼)。
  多台時同時檢查、同時執行,每台的輸出各自寫在紀錄檔。
  檢查每台(SSH、是否為桌面機、sudo、各項狀態),顯示摘要,
  輸入 y 後全部自動完成;確認之前不會改任何機器。
  移除用同目錄的 remove-desktop-fixes.sh。

在目標機器上直接執行(repo 整個目錄在機器上):
  sudo bash install-desktop-fixes.sh here     套用這一台
  bash install-desktop-fixes.sh check         只看狀態(已套用 / 待套用 / 不適用)
  sudo bash install-desktop-fixes.sh remove   移除這一台

參數
  --host [SSH_USER@]IP   目標機器,可重複或用逗號 a,b,c
  --hosts-file FILE      機器清單,每行「名稱 [SSH 目標]」,可重複
  --jobs N               多台時同時執行的上限,1 到 50,預設 10
  --check                遠端只看狀態
  --remove               遠端移除(remove-desktop-fixes.sh 會帶這個)
  --src DIR              設定檔目錄,預設是腳本旁邊的 files/
  --yes, -y              跳過最後的確認
  -h, --help             顯示這份說明
EOF
    exit "${1:-1}"
}
valid_name() { [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]; }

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
ssh_resolve() { ssh -G "$1" 2>/dev/null | awk -v f="$2" '$1==f {print $2; exit}'; }

item_title() {
    case "$1" in
        portal)     echo "xdg-document-portal 登出時砍不掉 fusermount3" ;;
        snapdi)     echo "snapd-desktop-integration 登出被記為 Failed" ;;
        insights)   echo "ubuntu-insights 的 IP 防火牆警告與 AppArmor DENIED" ;;
        spice)      echo "spice-vdagent 的 StandardError 警告" ;;
        fusermount) echo "fusermount3 的 AppArmor DENIED" ;;
        notifier)   echo "firmware-notifier 在登入畫面與純 SSH 失敗" ;;
        malcontent) echo "dbus 的 Unknown username malcontent-*" ;;
        greeter)    echo "pam_sss 拒絕 gdm-greeter" ;;
    esac
}

item_files() {
    case "$1" in
        portal)     echo "$UD/xdg-document-portal.service.d/10-killmode.conf" ;;
        snapdi)     echo "$UD/snap.snapd-desktop-integration.snapd-desktop-integration.service.d/10-exit-status.conf" ;;
        insights)   echo "$UD/ubuntu-insights-collect.service.d/10-local.conf"
                    echo "$UD/ubuntu-insights-upload.service.d/10-local.conf" ;;
        fusermount) echo "etc/apparmor.d/local/fusermount3" ;;
        notifier)   echo "$UD/snap.firmware-updater.firmware-notifier.service.d/10-skip-greeter.conf"
                    echo "$UD/snap.firmware-updater.firmware-notifier.timer.d/10-skip-greeter.conf" ;;
        malcontent) echo "etc/sysusers.d/malcontent-timerd.conf"
                    echo "etc/sysusers.d/malcontent-timer-extension-agent.conf"
                    echo "etc/sysusers.d/malcontent-webd.conf" ;;
        greeter)    echo "usr/share/pam-configs/$PAM_NAME" ;;
    esac
}

all_files() { local it; for it in "${ITEMS[@]}"; do item_files "$it"; done; }

check_src() {
    local f
    [ -d "$SRC" ] || die "找不到設定檔目錄 $SRC"
    while read -r f; do
        [ -f "$SRC/$f" ] || die "設定檔不完整,少了 $SRC/$f"
    done < <(all_files)
}

user_unit_exists() {
    local d
    for d in /etc/systemd/user /usr/local/lib/systemd/user /usr/lib/systemd/user /lib/systemd/user; do
        [ -f "$d/$1" ] && [ ! -L "$d/$1" ] && return 0
    done
    return 1
}

dropin_unit() {
    local rel="$1" dir
    dir="$(basename "$(dirname "$rel")")"
    case "$rel" in "$UD"/*.d/*) echo "${dir%.d}" ;; *) echo "" ;; esac
}

file_applies() {
    local rel="$1" unit
    case "$rel" in
        etc/sysusers.d/*) [ ! -e "/usr/lib/sysusers.d/$(basename "$rel")" ] ;;
        *) unit="$(dropin_unit "$rel")"
           [ -z "$unit" ] || user_unit_exists "$unit" ;;
    esac
}

pkg_version() { dpkg-query -W -f='${Status} ${Version}\n' "$1" 2>/dev/null | awk '$3=="installed"{print $4}'; }
systemd_version() { systemctl --version 2>/dev/null | awk 'NR==1{print $2+0}'; }
pam_module() {
    local d
    for d in /usr/lib/*/security /lib/*/security /usr/lib/security /lib/security; do
        [ -f "$d/$1" ] && return 0
    done
    return 1
}

platform_reason() {
    local id="" v dm=""
    [ -r /etc/os-release ] && id="$(sed -n 's/^ID=//p' /etc/os-release | tr -d "\"'")"
    [ "$id" = ubuntu ] || { echo "不是 Ubuntu(ID=${id:-未知})"; return; }
    command -v systemctl >/dev/null 2>&1 || { echo "沒有 systemd"; return; }
    v="$(systemd_version)"
    [ -n "$v" ] && [ "$v" -ge "$MIN_SYSTEMD" ] || { echo "systemd ${v:-未知} 太舊(需要 $MIN_SYSTEMD 以上)"; return; }
    [ -n "$(pkg_version gdm3)" ] || { echo "沒有安裝 gdm3,不是桌面機"; return; }
    if [ -L /etc/systemd/system/display-manager.service ]; then
        dm="$(basename "$(readlink -f /etc/systemd/system/display-manager.service)")"
    elif [ -r /etc/X11/default-display-manager ]; then
        dm="$(basename "$(head -n1 /etc/X11/default-display-manager)").service"
    fi
    case "$dm" in
        gdm3.service|gdm.service) ;;
        "") echo "沒有設定 display manager,不是桌面機" ;;
        *)  echo "display manager 是 ${dm%.service},不是 gdm3" ;;
    esac
}

item_na() {
    local it="$1" f any=0 v
    case "$it" in
        spice)
            user_unit_exists "$SPICE" || { echo "沒有 $SPICE"; return 0; }
            v="$(systemd-detect-virt --vm 2>/dev/null || true)"
            [ -z "$v" ] || [ "$v" = none ] || { echo "這台是虛擬機($v),SPICE 可能需要它"; return 0; }
            return 1 ;;
        fusermount)
            [ -f /etc/apparmor.d/fusermount3 ] || { echo "沒有 AppArmor profile fusermount3"; return 0; }
            grep -q 'include if exists <local/fusermount3>' /etc/apparmor.d/fusermount3 \
                || { echo "fusermount3 profile 沒有引用 local/fusermount3"; return 0; }
            command -v apparmor_parser >/dev/null 2>&1 || { echo "沒有 apparmor_parser"; return 0; }
            return 1 ;;
        malcontent)
            compgen -G '/usr/share/dbus-1/system.d/org.freedesktop.Malcontent*.conf' >/dev/null \
                || { echo "沒有 malcontent 的 dbus 設定"; return 0; } ;;
        greeter)
            command -v pam-auth-update >/dev/null 2>&1 || { echo "沒有 pam-auth-update"; return 0; }
            pam_module pam_succeed_if.so || { echo "沒有 pam_succeed_if.so"; return 0; }
            v="$(pkg_version gdm3)"
            dpkg --compare-versions "${v:-0}" ge 50~ || { echo "gdm3 ${v:-未知} 未驗證(需要 50 以上)"; return 0; }
            [ "$(systemd_version)" -ge 258 ] || { echo "systemd 258 以下沒有 greeter 的動態帳號範圍"; return 0; }
            grep -q 'pam_sss\.so' /etc/pam.d/common-account 2>/dev/null \
                || { echo "common-account 沒有 pam_sss(沒有用 sssd)"; return 0; } ;;
    esac
    while read -r f; do file_applies "$f" && any=1; done < <(item_files "$it")
    if [ "$any" -eq 0 ]; then
        case "$it" in
            malcontent) echo "malcontent 套件已提供帳號" ;;
            *) echo "沒有對應的 unit($(item_files "$it" | while read -r f; do dropin_unit "$f"; done | sort -u | paste -sd,))" ;;
        esac
        return 0
    fi
    return 1
}

conf_users() { awk '$1=="u"{print $2}' "$@"; }

item_done() {
    local it="$1" f
    case "$it" in
        spice) [ "$(readlink "/$UD/$SPICE" 2>/dev/null)" = /dev/null ]; return ;;
    esac
    while read -r f; do
        file_applies "$f" || continue
        cmp -s "$SRC/$f" "/$f" || return 1
    done < <(item_files "$it")
    case "$it" in
        malcontent)
            while read -r f; do getent passwd "$f" >/dev/null || return 1
            done < <(item_files malcontent | while read -r r; do file_applies "$r" && conf_users "$SRC/$r"; done) ;;
        greeter)
            grep -qF "$PAM_LINE" /etc/pam.d/common-account 2>/dev/null || return 1 ;;
    esac
    return 0
}

item_present() {
    local it="$1" f
    case "$it" in
        spice) [ "$(readlink "/$UD/$SPICE" 2>/dev/null)" = /dev/null ]; return ;;
    esac
    while read -r f; do [ -e "/$f" ] && return 0; done < <(item_files "$it")
    [ "$it" = greeter ] && grep -qF "$PAM_LINE" /etc/pam.d/common-account 2>/dev/null && return 0
    return 1
}

sha_note() {
    local it="$1" f out=()
    [ "$it" = spice ] && { if [ -L "/$UD/$SPICE" ]; then echo "mask -> $(readlink "/$UD/$SPICE")"; else echo "沒有 mask"; fi; return; }
    while read -r f; do
        file_applies "$f" || continue
        if [ -f "/$f" ]; then
            if cmp -s "$SRC/$f" "/$f"; then out+=("$(basename "$f") $(sha256sum "/$f" | cut -c1-8)=repo")
            else out+=("$(basename "$f") $(sha256sum "/$f" | cut -c1-8)!=repo $(sha256sum "$SRC/$f" | cut -c1-8)"); fi
        else
            out+=("$(basename "$f") 沒有")
        fi
    done < <(item_files "$it")
    echo "${out[*]:-}"
}

status_line() {
    local it="$1" na
    if na="$(item_na "$it")"; then
        if item_present "$it"; then printf '  %-6s %-11s %s(%s;但機器上有這項的設定)\n' "不適用" "$it" "$(item_title "$it")" "$na"
        else printf '  %-6s %-11s %s(%s)\n' "不適用" "$it" "$(item_title "$it")" "$na"; fi
    elif item_done "$it"; then
        printf '  %-6s %-11s %s [%s]\n' "已套用" "$it" "$(item_title "$it")" "$(sha_note "$it")"
    else
        printf '  %-6s %-11s %s [%s]\n' "待套用" "$it" "$(item_title "$it")" "$(sha_note "$it")"
    fi
}

check_here() {
    local r it extra=""
    check_src
    r="$(platform_reason)"
    if [ -n "$r" ]; then
        echo "$(hostname):不是適用的桌面機 —— $r"
        echo "  這支腳本只給有桌面(gdm3)的 Ubuntu 機器用,這台不需要套用。"
        for it in "${ITEMS[@]}"; do
            ! item_present "$it" || printf '  %-6s %-11s %s(不是桌面機;但機器上有這項的設定)\n' "不適用" "$it" "$(item_title "$it")"
        done
        return 2
    fi
    echo "$(hostname):Ubuntu 桌面機(gdm3 $(pkg_version gdm3)、systemd $(systemd_version))"
    for it in "${ITEMS[@]}"; do status_line "$it"; done
    if command -v snap >/dev/null 2>&1; then
        extra="$(snap list snapd-desktop-integration 2>/dev/null | awk 'NR==2{print $3}')"
        [ -z "$extra" ] || echo "  資訊   snapd-desktop-integration revision $extra(舊版退出碼是 143,見 README 已知限制)"
    fi
    return 0
}

aa_active() { [ -d /sys/kernel/security/apparmor ] && command -v apparmor_parser >/dev/null 2>&1; }
aa_reload() {
    if aa_active; then
        apparmor_parser -r /etc/apparmor.d/fusermount3 || die "apparmor_parser -r /etc/apparmor.d/fusermount3 失敗"
        log "重新載入 AppArmor profile fusermount3"
    else
        warn "AppArmor 沒有啟用,略過 apparmor_parser -r(下次載入 profile 時生效)"
    fi
}
dbus_reload() {
    if [ -d /run/systemd/system ] && systemctl is-active --quiet dbus 2>/dev/null; then
        systemctl reload dbus && log "重新載入 dbus 設定"
    fi
}

put_file() {
    local rel="$1"
    if [ -f "/$rel" ] && cmp -s "$SRC/$rel" "/$rel"; then return 1; fi
    if [ -e "/$rel" ] && [ ! -e "$STATE/backup/$rel" ]; then
        install -d -m 700 "$(dirname "$STATE/backup/$rel")"
        cp -a "/$rel" "$STATE/backup/$rel"
        log "原本的 /$rel 備份到 $STATE/backup/$rel"
    fi
    install -d -m 755 "$(dirname "/$rel")"
    install -m 644 -o root -g root "$SRC/$rel" "/$rel"
    log "寫入 /$rel"
}

put_item_files() {
    local it="$1" f changed=1
    while read -r f; do
        file_applies "$f" || continue
        put_file "$f" && changed=0
    done < <(item_files "$it")
    return "$changed"
}

pam_files() { find /etc/pam.d -maxdepth 1 -name 'common-*' -type f | sort; }

apply_greeter() {
    local bk="$STATE/pam-backup" f
    put_file "usr/share/pam-configs/$PAM_NAME" || true
    grep -qF "$PAM_LINE" /etc/pam.d/common-account && return 0
    rm -rf "$bk"; install -d -m 700 "$bk/pam.d" "$bk/var-lib-pam"
    cp -a /etc/pam.d/common-* "$bk/pam.d/"
    cp -a /var/lib/pam/. "$bk/var-lib-pam/"
    trap '' TERM
    DEBIAN_FRONTEND=noninteractive pam-auth-update --enable "$PAM_NAME" || true
    local bad=""
    grep -qF "$PAM_LINE" /etc/pam.d/common-account || bad="common-account 沒有加上這一行"
    if [ -z "$bad" ] && ! diff -q <(grep -vF "$PAM_LINE" /etc/pam.d/common-account) "$bk/pam.d/common-account" >/dev/null; then
        bad="common-account 除了新的一行還有其他變動"
    fi
    if [ -z "$bad" ]; then
        while read -r f; do
            [ "$(basename "$f")" = common-account ] && continue
            cmp -s "$f" "$bk/pam.d/$(basename "$f")" || { bad="$(basename "$f") 也被改動"; break; }
        done < <(pam_files)
    fi
    if [ -n "$bad" ]; then
        cp -a "$bk/pam.d/." /etc/pam.d/
        cp -a "$bk/var-lib-pam/." /var/lib/pam/
        rm -f "/usr/share/pam-configs/$PAM_NAME"
        die "pam-auth-update 結果不如預期($bad),已還原 PAM 設定(/etc/pam.d 有手動修改時 pam-auth-update 不會改)"
    fi
    trap - TERM
    log "pam-auth-update 啟用 $PAM_NAME(common-account 只多一行)"
}

apply_item() {
    local it="$1" f files=()
    case "$it" in
        spice)
            install -d -m 700 "$STATE"; touch "$STATE/spice-masked"
            systemctl --global mask --quiet "$SPICE" && log "mask 使用者服務 $SPICE(--global)" ;;
        fusermount)
            if put_item_files fusermount; then aa_reload; fi ;;
        malcontent)
            put_item_files malcontent || true
            while read -r f; do file_applies "$f" && files+=("/$f"); done < <(item_files malcontent)
            systemd-sysusers "${files[@]}"
            log "systemd-sysusers 建立 $(conf_users "${files[@]}" | paste -sd' ')"
            dbus_reload ;;
        greeter)
            apply_greeter ;;
        *)
            put_item_files "$it" || true ;;
    esac
}

require_root() { [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo bash $SELF $1)"; }

install_here() {
    local r it n=0 reload_user=0
    require_root here
    check_src
    r="$(platform_reason)"
    [ -z "$r" ] || die "$(hostname) 不是適用的桌面機:$r。這支腳本只給有桌面(gdm3)的 Ubuntu 機器用,沒有修改任何東西"
    install -d -m 700 "$STATE"
    for it in "${ITEMS[@]}"; do
        if [ "$it" = malcontent ] && [ "$reload_user" -eq 1 ]; then
            log "透過 system manager 重新載入執行中的 user manager"
            systemctl reload 'user@*.service' || warn "重新載入 user manager 失敗，請手動執行 sudo systemctl reload 'user@*.service'"
        fi
        if item_na "$it" >/dev/null; then continue; fi
        if item_done "$it"; then continue; fi
        log "套用 $it:$(item_title "$it")"
        apply_item "$it"; n=$((n + 1))
        case "$it" in
            portal|snapdi|insights|spice|notifier) reload_user=1 ;;
        esac
    done
    rmdir "$STATE" 2>/dev/null || true
    if [ "$n" -eq 0 ]; then log "$(hostname):全部適用的項目都已套用,不用改"
    else
        log "$(hostname):套用 $n 項"
    fi
    check_here
}

remove_file() {
    local rel="$1" dir
    [ -e "/$rel" ] || return 1
    if ! cmp -s "$SRC/$rel" "/$rel"; then
        warn "/$rel 和 repo 的內容不同,保留不刪"
        return 1
    fi
    if [ -e "$STATE/backup/$rel" ]; then
        cp -a "$STATE/backup/$rel" "/$rel"; rm -f "$STATE/backup/$rel"
        log "還原原本的 /$rel"
    else
        rm -f "/$rel"
        log "刪除 /$rel"
    fi
    dir="$(dirname "/$rel")"
    case "$rel" in "$UD"/*.d/*|etc/sysusers.d/*) rmdir "$dir" 2>/dev/null || true ;; esac
    return 0
}

remove_item() {
    local it="$1" f u changed=1 users=()
    case "$it" in
        spice)
            if [ "$(readlink "/$UD/$SPICE" 2>/dev/null)" = /dev/null ]; then
                if [ -e "$STATE/spice-masked" ]; then
                    systemctl --global unmask --quiet "$SPICE" && log "unmask 使用者服務 $SPICE(--global)"
                else
                    warn "沒有這支腳本 mask $SPICE 的記錄(原本就 mask,或是舊版腳本裝的),保留。要恢復就執行:sudo systemctl --global unmask $SPICE"
                fi
            fi
            rm -f "$STATE/spice-masked" ;;
        greeter)
            if [ -f "/usr/share/pam-configs/$PAM_NAME" ] && cmp -s "$SRC/usr/share/pam-configs/$PAM_NAME" "/usr/share/pam-configs/$PAM_NAME"; then
                DEBIAN_FRONTEND=noninteractive pam-auth-update --remove "$PAM_NAME" || true
                rm -f "/usr/share/pam-configs/$PAM_NAME"
                log "pam-auth-update 移除 $PAM_NAME"
            fi
            ! grep -qF "$PAM_LINE" /etc/pam.d/common-account || warn "/etc/pam.d/common-account 還有 $PAM_LINE,請手動檢查"
            rm -rf "$STATE/pam-backup" ;;
        malcontent)
            while read -r f; do
                if [ ! -e "/$f" ] || ! cmp -s "$SRC/$f" "/$f"; then continue; fi
                if [ ! -e "/usr/lib/sysusers.d/$(basename "$f")" ]; then
                    while read -r u; do users+=("$u"); done < <(conf_users "/$f")
                fi
                remove_file "$f" || true
            done < <(item_files malcontent)
            for u in "${users[@]}"; do
                if getent passwd "$u" >/dev/null; then userdel "$u" && log "刪除系統帳號 $u"; fi
                if getent group "$u" >/dev/null; then groupdel "$u" || true; fi
            done
            [ ${#users[@]} -eq 0 ] || dbus_reload ;;
        *)
            while read -r f; do remove_file "$f" && changed=0; done < <(item_files "$it")
            [ "$it" != fusermount ] || [ "$changed" -ne 0 ] || aa_reload ;;
    esac
}

remove_here() {
    local i
    require_root remove
    check_src
    for (( i=${#ITEMS[@]}-1; i>=0; i-- )); do
        item_present "${ITEMS[$i]}" || continue
        log "移除 ${ITEMS[$i]}:$(item_title "${ITEMS[$i]}")"
        remove_item "${ITEMS[$i]}"
    done
    if [ -d "$STATE" ]; then
        find "$STATE" -depth -type d -empty -delete 2>/dev/null || true
        [ ! -d "$STATE" ] || warn "$STATE 還有檔案,請手動檢查"
    fi
    log "$(hostname):移除完成;使用者服務的設定在下次登入時恢復原狀"
}

cleanup() {
    local s i
    [ -n "$WORK" ] && [ -d "$WORK" ] || return 0
    for i in "${!T_RDIR[@]}"; do
        [ -n "${T_RDIR[$i]}" ] || continue
        r_ssh "$i" "rm -rf '${T_RDIR[$i]}'" >/dev/null 2>&1 || [ -z "${B_NAMES:-}" ] \
            || warn "${T_SHOW[$i]} 的 ${T_RDIR[$i]} 沒有刪除,請登入確認"
    done
    for s in "$WORK"/cm-*; do
        [ ! -S "$s" ] || ssh -o ControlPath="$s" -O exit _ >/dev/null 2>&1 || true
    done
    rm -rf "$WORK"
}

set_so() {
    SO=(-o "ControlPath=${WORK}/cm-$1" -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new)
    [ -z "${T_USER[$1]}" ] || SO+=(-o "User=${T_USER[$1]}")
}
r_ssh()    { local i="$1"; shift; set_so "$i"; ssh -n "${SO[@]}" -o ControlMaster=no -o BatchMode=yes "${T_HOST[$i]}" "$@"; }
r_ssh_in() { local i="$1"; shift; set_so "$i"; ssh    "${SO[@]}" -o ControlMaster=no -o BatchMode=yes "${T_HOST[$i]}" "$@"; }

r_open() {
    local i="$1"
    [ ! -S "${WORK}/cm-$i" ] || return 0
    set_so "$i"
    if [ ! -e "${WORK}/nokey.$i" ] \
       && ssh "${SO[@]}" -o BatchMode=yes -o ControlMaster=yes -o ControlPersist=30m -fN "${T_HOST[$i]}" </dev/null 2>"${WORK}/key.$i"; then
        T_KEY[i]=1; return 0
    fi
    [ -z "${MH_OUT:-}" ] || batch_no_key "$i" || return 1
    check_ssh_version
    get_pw "$i" || return 1
    set_so "$i"
    SSH_ASKPASS="${WORK}/askpass" SSH_ASKPASS_REQUIRE=force PW_FILE="${WORK}/pw.$i" \
        ssh "${SO[@]}" -o "PreferredAuthentications=password,keyboard-interactive" -o NumberOfPasswordPrompts=1 \
            -o ControlMaster=yes -o ControlPersist=30m -fN "${T_HOST[$i]}" </dev/null
}
check_ssh_version() {
    local v
    v="$(ssh -V 2>&1)"
    [[ "$v" =~ OpenSSH_([0-9]+)\.([0-9]+) ]] || die "看不懂 ssh 版本:$v"
    { [ "${BASH_REMATCH[1]}" -gt 8 ] || { [ "${BASH_REMATCH[1]}" -eq 8 ] && [ "${BASH_REMATCH[2]}" -ge 4 ]; }; } \
        || die "用密碼登入時,這台電腦需要 OpenSSH 8.4 以上(SSH_ASKPASS_REQUIRE),目前是 $v。也可以改用 SSH key"
}
get_pw() {
    local i="$1" pw
    [ -s "${WORK}/pw.$i" ] && return 0
    [ -z "${MH_OUT:-}" ] || exit 3
    preset_secret "host-${T_HOST[$i]}" pw || read_secret pw "${T_SHOW[$i]} 的密碼:"
    [ -n "$pw" ] || { warn "密碼是空的"; return 1; }
    ( umask 077; printf '%s\n' "$pw" > "${WORK}/pw.$i" )
}

add_host() {
    local arg h u="" rh ru
    arg="$(echo "$1" | xargs)"
    if [[ "$arg" == *@* ]]; then u="${arg%@*}"; h="${arg##*@}"; else h="$arg"; fi
    [[ "$h" =~ ^[A-Za-z0-9._-]+$ ]] || die "位址不正確:$h"
    [ -z "$u" ] || valid_name "$u" || die "使用者名稱不正確:$u"
    rh="$(ssh_resolve "$h" hostname || true)"; rh="${rh:-$h}"
    ru="${u:-$(ssh_resolve "$h" user || true)}"; ru="${ru:-$(id -un)}"
    T_HOST+=("$h"); T_USER+=("$u"); T_SHOW+=("${ru}@${rh}"); T_KEY+=(0); T_SUDO+=(nopw); T_RDIR+=(""); T_TODO+=("")
}

upload() {
    local i="$1" rdir
    : > "$WORK/left.$i"
    rdir="$(r_ssh "$i" 'umask 077; mktemp -d /tmp/nas-desktop-fixes.XXXXXX')" || return 1
    T_RDIR[i]="$rdir"
    rm -f "$WORK/left.$i"
    tar -C "$SELF_DIR" -cf - "$(basename "$SELF")" | r_ssh_in "$i" "tar -xf - -C '$rdir'" || return 1
    tar -C "$SRC" -cf - . | r_ssh_in "$i" "mkdir '$rdir/files' && tar -xf - -C '$rdir/files'" || return 1
}

remote_cmd() { printf 'bash %q %s --src %q' "${T_RDIR[$1]}/$(basename "$SELF")" "$2" "${T_RDIR[$1]}/files"; }

precheck() {
    local i="$1" out rc=0
    REASON=""
    r_open "$i" || { REASON="SSH 登入失敗"; return 1; }
    [ -n "${T_RDIR[$i]}" ] || upload "$i" || { REASON="無法上傳腳本"; return 1; }
    out="$(r_ssh "$i" "$(remote_cmd "$i" check)" 2>&1)" || rc=$?
    if [ "$MODE" = check ]; then
        if [ -n "${MH_OUT:-}" ]; then T_OUT[i]="$out"; else echo "$out"; fi
        [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ] || { REASON="check 失敗(結束碼 $rc)"; return 1; }
        return 0
    fi
    case "$rc" in
        0) ;;
        2) [ "$MODE" = remove ] || { REASON="不是適用的桌面機:$(sed -n '1s/^[^—]*—— //p' <<<"$out")"; return 1; } ;;
        *) REASON="check 失敗(結束碼 $rc):$(tail -n1 <<<"$out")"; return 1 ;;
    esac
    if [ "$MODE" = remove ]; then
        T_TODO[i]="$(awk '$1=="已套用"||/但機器上有這項的設定/{print $2}' <<<"$out" | paste -sd, -)"
    else
        T_TODO[i]="$(awk '$1=="待套用"{print $2}' <<<"$out" | paste -sd, -)"
    fi
    if r_ssh "$i" 'sudo -n true' >/dev/null 2>&1; then T_SUDO[i]=nopw
    else
        get_pw "$i" || { REASON="沒有密碼"; return 1; }
        r_ssh_in "$i" "sudo -S -p '' true" < "${WORK}/pw.$i" >/dev/null 2>&1 \
            || { REASON="${T_SHOW[$i]%@*} 不能 sudo"; return 1; }
        T_SUDO[i]=pw
    fi
}

run_on() {
    local i="$1" cmd
    cmd="$(remote_cmd "$i" "$( [ "$MODE" = remove ] && echo remove || echo here )")"
    case "${T_SUDO[$i]}" in
        nopw) r_ssh "$i" "sudo -n $cmd" ;;
        pw)   r_ssh_in "$i" "sudo -S -p '' $cmd" < "${WORK}/pw.$i" ;;
    esac
}

remote_main() {
    local h i a check=precheck ok=() bad=() results=() names=() args=() verb
    { command -v ssh && command -v tar; } >/dev/null || die "找不到 ssh 或 tar"
    check_src
    WORK="$(mktemp -d /tmp/nas-desktop-fixes-deploy.XXXXXX)"; chmod 700 "$WORK"
    trap cleanup EXIT
    printf '%s\n' '#!/bin/sh' "exec cat \"\$PW_FILE\"" > "${WORK}/askpass"; chmod 700 "${WORK}/askpass"

    for h in "${HOSTS[@]}"; do add_host "$h"; done
    echo
    if [ ${#T_HOST[@]} -gt 1 ]; then
        source "$BATCH"
        log "同時檢查 ${#T_HOST[@]} 台"
        batch_check; check=batch_result
    fi
    args=(bash "$0" --src "$SRC" --jobs "$JOBS")
    [ "$MODE" = remote ] || args+=("--$MODE")
    [ "$ASSUME_YES" -eq 0 ] || args+=(--yes)
    for i in "${!T_HOST[@]}"; do
        [ "$check" = batch_result ] || log "檢查 ${T_SHOW[$i]}"
        if "$check" "$i"; then ok+=("$i"); else bad+=("${T_SHOW[$i]}:$REASON"); fi
    done
    if [ "$MODE" = check ]; then
        for i in "${!T_OUT[@]}"; do echo "${T_OUT[$i]}"; done
        for i in "${bad[@]}"; do echo "  失敗    $i"; done
        if [ "$check" = batch_result ]; then batch_finish "${args[@]}"; return; fi
        [ ${#bad[@]} -eq 0 ]; return
    fi
    echo
    for i in "${ok[@]}";  do echo "  通過    ${T_SHOW[$i]}(要處理:${T_TODO[$i]:-無})"; done
    for i in "${bad[@]}"; do echo "  跳過    $i"; done
    if [ ${#ok[@]} -eq 0 ] && [ "$check" = batch_result ]; then B_STATUS=0; batch_finish "${args[@]}" || true; fi
    [ ${#ok[@]} -gt 0 ] || die "沒有可以處理的機器,沒有修改任何東西"

    for i in "${ok[@]}"; do names+=("${T_SHOW[$i]}"); done
    if [ "$MODE" = remove ]; then verb="移除"; else verb="套用"; fi
    cat <<EOF

================ 摘要 ================
 目標機器 :${names[*]}
 動作     :${verb}桌面雜訊修正(每台要處理的項目列在上面)
 會修改   :/etc/systemd/user 的 drop-in、spice-vdagent 的 --global mask、
            /etc/apparmor.d/local/fusermount3、/etc/sysusers.d/malcontent-*.conf 與系統帳號、
            /usr/share/pam-configs/${PAM_NAME} 與 /etc/pam.d/common-account
 不會修改 :套件、snap、已登入使用者正在跑的服務
======================================
EOF
    if [ "$ASSUME_YES" -eq 0 ]; then
        read -rp "確定${verb}?[y/N] " a
        [[ "$a" =~ ^[Yy]$ ]] || die "已中止,沒有修改任何東西"
    fi
    if [ "$check" = batch_result ]; then batch_run "${ok[@]}"; ok=(); fi
    for i in "${ok[@]}"; do
        echo; log "========== ${T_SHOW[$i]} =========="
        if run_on "$i"; then results+=("完成    ${T_SHOW[$i]}"); else results+=("失敗    ${T_SHOW[$i]}"); fi
    done
    echo; log "結果"
    for i in "${results[@]}"; do echo "  $i"; done
    for i in "${bad[@]}";     do echo "  跳過    $i"; done
    if [ "$check" = batch_result ]; then batch_finish "${args[@]}"; return; fi
    for i in "${results[@]}" "${bad[@]}"; do [[ "$i" == 完成* ]] || return 1; done
}

MODE=remote; HOSTS=(); HOST_FILES=(); JOBS=10; ASSUME_YES=0; SRC=""; LOCAL=""
while [ $# -gt 0 ]; do
    case "$1" in
        here|check|remove) LOCAL="$1" ;;
        --check)  MODE=check ;;
        --remove) MODE=remove ;;
        --host) [ $# -ge 2 ] || die "--host 要給值"; IFS=, read -ra h <<<"$2"; HOSTS+=("${h[@]}"); shift ;;
        --hosts-file) [ $# -ge 2 ] || die "--hosts-file 要給值"; HOST_FILES+=("$2"); shift ;;
        --jobs) [[ "${2:-}" =~ ^([1-9]|[1-4][0-9]|50)$ ]] || die "--jobs 要給 1 到 50"; JOBS="$2"; shift ;;
        --src)  [ $# -ge 2 ] || die "--src 要給值"; SRC="$2"; shift ;;
        --yes|-y) ASSUME_YES=1 ;;
        -h|--help) usage 0 ;;
        *) die "不認得的參數:$1(-h 看說明)" ;;
    esac
    shift
done
[ "$CFG_YES" != "1" ] || ASSUME_YES=1
SRC="$(readlink -f "${SRC:-$SELF_DIR/files}")"

case "$LOCAL" in
    here)   install_here ;;
    check)  check_here ;;
    remove) remove_here ;;
    "")
        if [ ${#HOST_FILES[@]} -gt 0 ]; then source "$BATCH"; batch_hosts_files HOSTS "${HOST_FILES[@]}"; fi
        if [ ${#HOSTS[@]} -eq 0 ] && [ -n "$CFG_HOSTS" ]; then IFS=, read -ra HOSTS <<<"$CFG_HOSTS"; fi
        [ ${#HOSTS[@]} -gt 0 ] || usage 1
        remote_main
        ;;
esac
