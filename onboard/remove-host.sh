#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
用法
  bash onboard/remove-host.sh <名稱> [--user NAME] [選項]

linger 留下的管理程序、桌面背景服務、Docker 服務與登入畫面可放行，自訂的使用者服務會擋。
其他使用者的工作階段、工作程序或執行中的工作容器會擋下移除。
NFS 允許名單只剩這台時，預檢會停止。
Docker socket 權限不符 root:docker 660 時，install-docker-access.sh 會停止。

預設唯讀預覽。執行時必須在終端機重新輸入名稱。
  --apply                  確認後依序移除主機設定、監控、NFS、網路與連線說明清單
  --user NAME              選填，登入主機與 sudo 預設用設定檔的 ADMIN_USER，兩者皆無時停止
  --offline                主機已關機或拆走，略過主機端
  --ip IP                  名稱、NAS 和狀態檔都查不到時指定保留 IP
  --config FILE            預設為 repo 上一層的 conf/onboard.conf
  --add-host-config FILE   預設用 ADD_HOST_CONF 或 repo 上一層的 conf/add-host.conf
  --nas-user NAME          NAS 管理員帳號，預設用 NAS_USER
  --nas-pw-file FILE       NAS 密碼檔（repo 外，600 或 400）
  --sudo-pw-file FILE      主機管理帳號的 sudo 密碼檔（同上）
  --guide-config FILE      publish-guides.sh 的設定檔，移除 SSH_HOSTS、SSH_TEMPLATE 中的紀錄後重建並發佈
                           預設用 PUBLISH_GUIDES_CONF 或 repo 上一層的 conf/publish-guides.conf（存在時）
  -h, --help               顯示說明

在線預覽時，SSH 金鑰登入失敗會提示原因並回傳 1。--apply 在建立遠端暫存目錄前先驗證登入與 sudo。
保留管理帳號、authorized_keys、sudo 設定與密碼。
結束碼 0 預覽通過或全部完成，1 失敗（含 --apply 登入或 sudo 失敗），2 有未涵蓋或沒有清到的項目，3 主機檢查擋下。
TXT
}

die() { echo "錯誤：$*" >&2; exit 1; }

REPO="$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")"
ROOT="${ONBOARD_ROOT:-$REPO}"
CONFDIR="$(dirname "$REPO")/conf"
CONFIG="$CONFDIR/onboard.conf"
AH_CONF="${ADD_HOST_CONF:-$CONFDIR/add-host.conf}"
NAME="" ADMIN="" PROTECT="" IP_ARG="" NAS_USER="" NAS_PW="" SUDO_PW="" GUIDE_CONF=""
APPLY=0 OFFLINE=0 DONE_HOST=0 HERE=0
WORK="" REMOTE="" TEMP=""
HOST_SSH=()

cleanup() {
    local rc=$1
    trap - EXIT
    if [[ ${2:-} == unexpected && $rc != 0 && $rc != 3 ]]; then rc=1; fi
    if [[ -n $REMOTE ]]; then
        "${HOST_SSH[@]}" "rm -rf -- $REMOTE" </dev/null || { echo "無法刪除遠端暫存目錄 $REMOTE" >&2; rc=1; }
    fi
    if [[ -n $TEMP ]]; then rm -f -- "$TEMP" || rc=1; fi
    if [[ -n $WORK ]]; then rm -rf -- "$WORK" || rc=1; fi
    if ((!HERE && (rc == 1 || rc == 3))); then echo "修好後再跑一次同一個指令會接著做" >&2; fi
    exit "$rc"
}
trap 'cleanup "$?" unexpected' EXIT
trap 'exit 1' INT TERM HUP

check_name() {
    [[ $NAME =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "名稱不合規則（小寫英數字與 -）"
    [[ -n $ADMIN ]] || die "請指定 --user 或設定檔的 ADMIN_USER"
    local account
    for account in "$ADMIN" "$PROTECT"; do
        [[ -n $account ]] || continue
        [[ $account =~ ^[a-zA-Z_][a-zA-Z0-9_.-]*$ ]] || die "管理帳號不正確"
        case "$account" in nas-gpu-exporter|malcontent-webd|malcontent-timer-ext-agent|malcontent-timerd) die "管理帳號與服務帳號同名" ;; esac
    done
}

check_protected_account() {
    local account=$1 role=$2 name groups linger=/etc/rootless-docker/auto-linger
    getent passwd "$account" >/dev/null || return 0
    if ! getent -s files passwd "$account" >/dev/null; then
        echo "${role}必須是本機帳號，移除 SSSD 後將無法登入" >&2
        exit 3
    fi
    if [[ -f $linger ]]; then
        while read -r name || [[ -n $name ]]; do
            [[ $name == "$account" ]] || continue
            echo "${role}列在 rootless Docker 的自動 linger 名單，請先從 $linger 移除該帳號" >&2
            exit 3
        done < "$linger"
    fi
    if ! groups="$(id -Gn "$account")"; then
        echo "無法查詢${role}的群組，停止移除" >&2
        exit 3
    fi
    if [[ " $groups " == *" nas-gpu-exporter "* ]]; then
        echo "${role}是 nas-gpu-exporter 群組成員，停止移除" >&2
        exit 3
    fi
}

check_sudo_rules() {
    local rules=/etc/sudoers.d/90-ldap-groups groups extra
    [[ -e $rules ]] || return 0
    groups="$(id -Gn "$ADMIN")" || die "無法查詢管理帳號的群組"
    if [[ -n $PROTECT ]] && getent -s files passwd "$PROTECT" >/dev/null; then
        extra="$(id -Gn "$PROTECT")" || die "無法查詢 ADMIN_USER 的群組"
        groups+=" $extra"
    fi
    if ! awk -v groups="$groups" '
        BEGIN {n=split(groups, names); for (i=1; i<=n; i++) protected["%" tolower(names[i])]=1}
        /^[[:space:]]*$/ || /^# Managed by install-sssd-ldap[.]sh / {next}
        !/^%[A-Za-z0-9._-]+ ALL=\(ALL:ALL\) ALL$/ || (tolower($1) in protected) {exit 1}
    ' "$rules"; then
        echo "無法確認移除 $rules 不影響管理帳號的 sudo 權限，停止移除" >&2
        exit 3
    fi
}

homes() {
    if [[ -d /home ]]; then find /home -mindepth 1 -maxdepth 1 -type d -printf '%p（擁有者 %u）\n'; fi
}

check_host() {
    local actual users uid_min processes sessions="" shims containers blocked=0
    local candidates id account class rootless other moby
    actual="$(hostname)"
    if [[ $actual != "$NAME" ]]; then
        echo "hostname 不符，預期 $NAME，實際 $actual" >&2
        if [[ $1 == here ]]; then exit 3; fi
        exit 1
    fi
    if [[ $1 == here ]] && ! getent -s files passwd "$ADMIN" >/dev/null; then
        echo "管理帳號 $ADMIN 必須是本機帳號，移除 SSSD 後 LDAP 帳號將無法登入" >&2
        exit 3
    fi
    uid_min="$(awk '$1=="UID_MIN" && $2 ~ /^[0-9]+$/ {print $2; exit}' /etc/login.defs 2>/dev/null)" || uid_min=""
    local uid_filter='function eligible(uid, name) {
        return uid >= min && uid != 65534 && name != a &&
            (uid < 60578 || uid > 60705) && (uid < 61184 || uid > 65519)
    }'
    processes="$(ps -eo uid=,user:256=,unit=,uunit=,comm= | awk -v min="${uid_min:-1000}" -v a="$ADMIN" "$uid_filter"'
        $3 == ("user@" $1 ".service") && ($4 == "init.scope" || $4 ~ /^(dbus|dbus-broker|pipewire|pipewire-pulse|wireplumber|filter-chain|docker|at-spi-dbus-bus|gpg-agent|ssh-agent|gnome-keyring-daemon|xdg-desktop-portal|xdg-desktop-portal-gnome|xdg-desktop-portal-gtk|xdg-document-portal|xdg-permission-store|gvfs-daemon|gvfs-metadata|gvfs-udisks2-volume-monitor|gvfs-gphoto2-volume-monitor|gvfs-mtp-volume-monitor|gvfs-afc-volume-monitor|gvfs-goa-volume-monitor)\.service$/) {next}
        eligible($1, $2) && !seen[$2]++ {print $2}')"
    if command -v loginctl >/dev/null; then
        candidates="$(loginctl list-sessions --no-legend | awk -v min="${uid_min:-1000}" -v a="$ADMIN" "$uid_filter"'
            NF>=3 && eligible($2, $3) {print $1, $3}')"
        while read -r id account; do
            [[ -n $id ]] || continue
            class="$(loginctl show-session "$id" -p Class --value)" || class=""
            case $class in greeter|manager|manager-early) continue ;; esac
            sessions+="${sessions:+ }$account"
        done <<< "$candidates"
    fi
    users="$(who | awk -v a="$ADMIN" 'NF && $1!=a {print}')"
    shims="$(ps -eo user=,args= | awk '$2 ~ /(^|\/)containerd-shim(-[^ ]*)?$/ {print}')"
    rootless="$(awk 'NF && $1!="root"' <<< "$shims")"
    other="$(awk '$1=="root" && !/[[:space:]]-namespace[[:space:]]+moby([[:space:]]|$)/' <<< "$shims")"
    moby="$(awk '$1=="root" && /[[:space:]]-namespace[[:space:]]+moby([[:space:]]|$)/' <<< "$shims")"
    if [[ -n $users ]]; then echo "其他登入者：$users"; blocked=1; fi
    if [[ -n $processes ]]; then echo "仍有程序的帳號：$processes"; blocked=1; fi
    if [[ -n $sessions ]]; then echo "其他工作階段：$sessions"; blocked=1; fi
    if ((blocked)); then
        printf '%s\n' "$users" "$processes" "${sessions// /$'\n'}" |
            awk 'NF && !seen[$1]++ {print "可用 loginctl terminate-user " $1 " 結束該帳號的程序"}'
    fi
    if [[ -n $rootless ]]; then echo "rootless 容器：$rootless"; blocked=1; fi
    if [[ -n $other ]]; then echo "其他系統容器：$other"; blocked=1; fi
    if [[ -n $moby && ! -S /var/run/docker.sock ]]; then
        echo "沒有 Docker socket，仍有 moby 容器：$moby"
        blocked=1
    fi
    if [[ $1 == here ]]; then
        export DOCKER_HOST=unix:///var/run/docker.sock
        unset DOCKER_CONTEXT
        if [[ -S /var/run/docker.sock ]]; then
            command -v docker >/dev/null || die "缺少 docker，無法檢查執行中的容器"
            containers="$(docker ps --format '{{.Names}}' | awk 'NF && $0!="nas-node-exporter" && $0!="nas-gpu-exporter"')" ||
                die "無法檢查系統 Docker 容器"
            if [[ -n $containers ]]; then echo "執行中的容器：$containers"; blocked=1; fi
        fi
    else
        homes
    fi
    if ((blocked)); then exit 3; fi
}

module() {
    echo "執行 $*"
    bash "$ROOT/$1" "${@:2}" </dev/null || die "$1 失敗"
}

here() {
    local check_only=0 left
    ((EUID == 0)) || die "here 需要 root"
    while (($#)); do
        case "$1" in
            --check-only) check_only=1; shift; continue ;;
            --name) NAME="${2:?}" ;;
            --admin) ADMIN="${2:?}" ;;
            --protect) PROTECT="${2:?}" ;;
            *) die "here 不接受 $1" ;;
        esac
        shift 2
    done
    check_name
    check_host here
    check_protected_account "$ADMIN" 登入管理帳號
    if [[ -n $PROTECT ]]; then check_protected_account "$PROTECT" 備援管理帳號; fi
    if ((check_only)); then
        if head -n1 /etc/sssd/sssd.conf 2>/dev/null | grep -q '^# Managed by install-sssd-ldap[.]sh'; then
            echo "狀態檔記錄主機端已移除，但主機仍有上線設定，可能已重新上線；請確認後刪除狀態檔再重跑" >&2
            exit 3
        fi
        return 0
    fi
    check_sudo_rules
    module monitor/client/remove-gpu-exporter.sh here
    module monitor/client/remove-node-exporter.sh here
    if [[ -e /etc/audit/rules.d/50-nas-audit.rules || -e /etc/profile.d/nas-history.sh ||
          -e /etc/systemd/system/auditd.service.d/nas-killmode.conf || -e /etc/rsyslog.d/40-nas-audit-filter.conf ]]; then
        module onboard/host-audit.sh remove
    else
        echo "已經沒有主機稽核設定"
    fi
    module onboard/sshd-log.sh remove
    module syslog/remove-syslog.sh here
    if [[ -x /usr/local/bin/lab-device ]]; then
        echo "執行 lab-device remove-all"
        /usr/local/bin/lab-device remove-all </dev/null || die "移除外接設備授權失敗"
        rm -f /usr/local/bin/lab-device
    else
        for left in /etc/lab-device/config /etc/lab-device/devices.csv /var/lib/lab-device/state.json /etc/udev/rules.d/71-lab-device.rules \
                    /etc/systemd/system/lab-device-sync.service /etc/systemd/system/lab-device-sync.timer; do
            [[ ! -e $left ]] || die "還有 $left，但缺少外接設備授權程式。請先執行 sudo bash onboard/device-access.sh here --group <群組> 裝回，再重跑"
        done
        echo "已經沒有外接設備授權"
    fi
    module onboard/docker-gc.sh remove
    module ldap/install-docker-access.sh remove --yes
    module ldap/install-rootless-docker.sh remove
    module ldap/remove-nas-folders.sh here
    module ldap/install-home-perms.sh remove
    module desktop/remove-desktop-fixes.sh here
    if [[ -e /etc/ssl/nas-ldap-ca.pem ]]; then
        module ldap/install-ldap-ca.sh remove
    else
        echo "已經沒有 LDAP CA"
    fi
    module ldap/remove-sssd-ldap.sh here
    module onboard/apt-hold.sh remove
    echo "保留，沒有刪"
    homes
    if [[ -d /var/lib/rootless-docker ]]; then echo "/var/lib/rootless-docker 存在"; else echo "/var/lib/rootless-docker 不存在"; fi
}

if [[ ${1:-} == here && ( ${2:-} == --name || ${2:-} == --admin || ${2:-} == --check-only ) ]]; then
    HERE=1
    shift
    here "$@"
    exit 0
fi

while (($#)); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --apply) APPLY=1 ;;
        --offline) OFFLINE=1 ;;
        --user|--ip|--config|--add-host-config|--nas-user|--nas-pw-file|--sudo-pw-file|--guide-config)
            [[ -n ${2:-} && $2 != --* ]] || die "$1 要給值"
            case "$1" in
                --user) ADMIN=$2 ;;
                --ip) IP_ARG=$2 ;;
                --config) CONFIG=$2 ;;
                --add-host-config) AH_CONF=$2 ;;
                --nas-user) NAS_USER=$2 ;;
                --nas-pw-file) NAS_PW=$2 ;;
                --sudo-pw-file) SUDO_PW=$2 ;;
                --guide-config) GUIDE_CONF=$2 ;;
            esac
            shift ;;
        -*) die "不認得的參數 $1" ;;
        *) [[ -z $NAME ]] || die "一次只能移除一台主機"; NAME=$1 ;;
    esac
    shift
done
[[ -n $NAME ]] || die "需要主機名稱，請看 --help"

declare -A A=() C=()
read_config() {
    local line value
    [[ -f $2 && -r $2 ]] || die "讀不到設定檔 $2"
    while IFS= read -r line || [[ -n $line ]]; do
        [[ $line =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]] || continue
        value=${BASH_REMATCH[2]}
        value=${value%"${value##*[! ]}"}
        if [[ $1 == A ]]; then A[${BASH_REMATCH[1]}]=$value; else C[${BASH_REMATCH[1]}]=$value; fi
    done < "$2"
}

read_config A "$AH_CONF"
[[ ${A[DHCP_MODE]:-helper} == helper ]] || die "需要 DHCP_MODE=helper，api 模式會再問密碼與驗證碼"
read_config C "$CONFIG"
ADMIN=${ADMIN:-${C[ADMIN_USER]:-}}
if [[ ${C[ADMIN_USER]:-} != "$ADMIN" ]]; then PROTECT=${C[ADMIN_USER]:-}; fi
check_name
NAS_USER=${NAS_USER:-${A[NAS_USER]:-}}
[[ ${A[NAS_SSH]:-} != *@* ]] || die "NAS_SSH 請使用主機名稱或 SSH 別名，nas-nfs-access.sh 的 --nas 不接受 @"
if [[ -z $GUIDE_CONF ]]; then
    GUIDE_CONF="${PUBLISH_GUIDES_CONF:-$CONFDIR/publish-guides.conf}"
    [[ -f $GUIDE_CONF ]] || GUIDE_CONF=""
fi
GUIDE_HOSTS="" GUIDE_TEMPLATE=""
PUBLISHER="$ROOT/onboard/publish-guides.sh"
if [[ -n $GUIDE_CONF ]]; then
    [[ -f $GUIDE_CONF && -r $GUIDE_CONF ]] || die "讀不到連線說明設定檔 $GUIDE_CONF"
    GUIDE_CONF="$(readlink -f -- "$GUIDE_CONF")" || die "無法解析 $GUIDE_CONF"
    guide_base="$(dirname -- "$GUIDE_CONF")"
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        [[ $line =~ ^(SSH_HOSTS|SSH_TEMPLATE)=(.*)$ ]] || continue
        value=${BASH_REMATCH[2]}
        case $value in
            \~/*) value="$HOME/${value:2}" ;;
            /*) ;;
            *) value="$guide_base/$value" ;;
        esac
        if [[ ${BASH_REMATCH[1]} == SSH_HOSTS ]]; then GUIDE_HOSTS=$value; else GUIDE_TEMPLATE=$value; fi
    done < "$GUIDE_CONF"
    [[ -n $GUIDE_HOSTS ]] || die "$GUIDE_CONF 缺少 SSH_HOSTS"
    [[ -n $GUIDE_TEMPLATE ]] || die "$GUIDE_CONF 缺少 SSH_TEMPLATE"
    if [[ -n ${A[HOSTS_LIST]:-} ]]; then
        hosts_list=${A[HOSTS_LIST]}
        if [[ $hosts_list == \~/* ]]; then hosts_list="$HOME/${hosts_list:2}"; fi
        network_path="$(readlink -f -- "$hosts_list")" || die "無法解析 HOSTS_LIST"
        guide_path="$(readlink -f -- "$GUIDE_HOSTS")" || die "無法解析 SSH_HOSTS"
        [[ $network_path != "$guide_path" ]] || die "SSH_HOSTS 不可與 HOSTS_LIST 是同一個檔案"
    fi
fi
[[ ${A[NAS_SSH]:-} =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || die "NAS_SSH 不正確"
[[ ${A[HOSTS_PREFIX]:-} =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || die "HOSTS_PREFIX 不正確"
ALIAS="${A[HOSTS_PREFIX]}.$NAME"

outside_repo() {
    local d path
    path="$(readlink -f -- "$1")" || die "無法確認路徑 $1"
    for d in "$REPO" "$ROOT"; do
        [[ $path/ != "$(readlink -f -- "$d")"/* ]] || die "密碼檔不能放在 repo 裡"
    done
}
for f in "$NAS_PW" "$SUDO_PW"; do
    [[ -n $f ]] || continue
    [[ -f $f && -r $f && -s $f ]] || die "密碼檔為空或讀不到 $f"
    outside_repo "$f"
    case "$(stat -c %a -- "$f")" in 600|400) ;; *) die "密碼檔權限要是 600 或 400" ;; esac
    [[ -n $(head -n1 -- "$f") ]] || die "密碼檔第一行不能是空的"
done

rssh() { ssh -o BatchMode=yes -o ConnectTimeout=10 "${A[NAS_SSH]}" "$@" </dev/null; }

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/remove-host"
STATE="$STATE_DIR/$NAME"
saved="" completed="" st_exists=0 st_net="" st_pub=""
if [[ -e $STATE || -L $STATE ]]; then
    st_exists=1
    [[ -f $STATE && ! -L $STATE && -O $STATE && $(stat -c %a "$STATE") == 600 ]] || die "狀態檔必須屬於目前帳號且權限為 600"
    st_line="$(cat -- "$STATE")" || die "無法讀取狀態檔"
    [[ $st_line != *$'\n'* && $st_line =~ ^([0-9.]+)\ (done|pending)(\ net)?(\ publish)?$ ]] ||
        die "狀態檔 $STATE 內容不對，請確認舊紀錄已不適用後刪除該檔再重跑"
    saved=${BASH_REMATCH[1]} completed=${BASH_REMATCH[2]}
    [[ -z ${BASH_REMATCH[3]} ]] || st_net=1
    [[ -z ${BASH_REMATCH[4]} ]] || st_pub=1
fi
GUIDE_PY='
import re
import sys

name, source, kind = sys.argv[1:4]
name = name.encode()
separator = re.compile(rb"^\s*\|\s*:?-+:?\s*\|")
table = False
found = False
out = []
with open(source, "rb") as src:
    for line in src:
        drop = False
        if kind == "hosts":
            drop = line.split(None, 1)[:1] == [name]
        elif not table and separator.match(line):
            table = True
        elif not line.strip():
            table = False
        elif table and line.startswith(b"|"):
            drop = line.split(b"|")[1].strip(b" \t\r\n\v\f`") == name
        found = found or drop
        if not drop:
            out.append(line)
if len(sys.argv) > 4:
    with open(sys.argv[4], "wb") as dst:
        dst.write(b"".join(out))
else:
    print(int(found))
'
find_guides() {
    local f kind match
    guide_files=()
    guide_status=未涵蓋
    pub_status=""
    [[ -n $GUIDE_CONF ]] || return 0
    guide_status=已經沒有
    for f in "$GUIDE_HOSTS" "$GUIDE_TEMPLATE"; do
        [[ -f $f && ! -L $f && -r $f ]] || die "無法讀取一般檔案 $f"
        kind=hosts
        if [[ $f == "$GUIDE_TEMPLATE" ]]; then kind=template; fi
        match="$(python3 -c "$GUIDE_PY" "$NAME" "$f" "$kind")" || die "讀取 $f 失敗"
        if [[ $match == 1 ]]; then
            guide_files+=("$f")
            guide_status=要做
        fi
    done
    if [[ $guide_status == 要做 || -n $st_pub ]]; then
        pub_status=未涵蓋
        if [[ -f $PUBLISHER ]]; then pub_status=要做; fi
    fi
}
pub_status=""
find_guides

network=(bash "$ROOT/network/add-host.sh" remove "$NAME" --config "$AH_CONF")
plan="$("${network[@]}" --dry-run </dev/null)" || { echo "$plan"; die "add-host 預檢失敗"; }
network_status=要做
if [[ $plan == *"沒有 $NAME 的設定，沒有變更"* ]]; then network_status=已經沒有; fi
if [[ -n $st_net && $network_status == 要做 ]]; then
    die "狀態檔 $STATE 記錄上次已拿掉網路設定，但現在又有 $NAME 的紀錄，可能已重新上線；請確認舊紀錄已不適用後刪除該檔再重跑"
fi
plan_field() {
    awk -v key="$1:" '/^(IP|MAC):/ {
        for (i=1; i<=NF; i++) if (index($i, key)==1) {
            value=substr($i, length(key)+1)
            if (value!="無") print value
        }
    }' <<< "$2"
}
plan_ip="$(plan_field IP "$plan")"
plan_mac="$(plan_field MAC "$plan")"
resolved="$(getent hosts "$ALIAS" 2>/dev/null | awk 'NR==1{print $1}' || true)"
IP=${plan_ip:-${resolved:-${IP_ARG:-$saved}}}
readd_hint() {
    [[ ! -f $HOME/.ssh/known_hosts ]] || echo "主機重裝後若要用同名重新上線，請先執行 ssh-keygen -R $ALIAS"
}

clean_known() {
    local known="$HOME/.ssh/known_hosts" rc=0
    [[ -f $known ]] || return 0
    TEMP="$(mktemp "$known.XXXXXX")"
    python3 - "$known" "$TEMP" "$@" <<'PY' || rc=$?
import base64
import hashlib
import hmac
import sys

source, dest, *names = sys.argv[1:]
names = {n.lower() for n in names}
changed = False
with open(source, encoding='utf-8', errors='surrogateescape') as src:
    lines = src.read().splitlines(keepends=True)
out = []
for line in lines:
    fields = line.split(None, 1)
    if len(fields) < 2 or fields[0].startswith(('#', '@')):
        out.append(line)
        continue
    hosts = fields[0]
    if hosts.startswith('|1|'):
        parts = hosts.split('|')
        try:
            salt, digest = base64.b64decode(parts[2]), base64.b64decode(parts[3])
        except Exception:
            out.append(line)
            continue
        if any(hmac.compare_digest(hmac.new(salt, n.encode(), hashlib.sha1).digest(), digest) for n in names):
            changed = True
        else:
            out.append(line)
        continue
    entries = hosts.split(',')
    kept = [h for h in entries if h.lower() not in names]
    if len(kept) == len(entries):
        out.append(line)
        continue
    changed = True
    if kept:
        start = line.index(hosts)
        out.append(line[:start] + ','.join(kept) + line[start + len(hosts):])
if not changed:
    sys.exit(3)
with open(dest, 'w', encoding='utf-8', errors='surrogateescape') as dst:
    dst.write(''.join(out))
PY
    if ((rc == 3)); then
        rm -f -- "$TEMP"
    elif ((rc == 0)); then
        cp -p -- "$known" "$known.old" || die "備份 $known 失敗"
        chmod --reference="$known" "$TEMP"
        mv -fT -- "$TEMP" "$known" || die "寫入 $known 失敗"
        echo "已從 $known 拿掉 $* 的舊主機金鑰（備份在 $known.old）"
    else
        die "無法從 $known 拿掉這台的主機金鑰"
    fi
    TEMP=""
}

if [[ -z $IP && $network_status == 已經沒有 && $st_exists == 0 ]]; then
    [[ ${A[DNS_HOSTS]:-} =~ ^/[A-Za-z0-9._/-]+$ ]] || die "DNS_HOSTS 不正確"
    gone_dns="$(rssh "cat ${A[DNS_HOSTS]}")" || die "讀不到 NAS DNS"
    awk -v name="$NAME" -v alias="$ALIAS" -v fqdn="$NAME.${A[DOMAIN]:-}" '
        {sub(/#.*/, ""); for(i=2;i<=NF;i++) if($i==name || $i==alias || $i==fqdn) exit 1}
    ' <<< "$gone_dns" || die "查不到 IP，但 NAS DNS 還有 $NAME 的紀錄，請加 --ip IP"
    gone_dhcp_conf=${A[DHCPD_CONF]:-}
    if [[ -z $gone_dhcp_conf ]]; then
        [[ ${A[DHCP_IF]:-} =~ ^[A-Za-z0-9._-]+$ ]] || die "DHCP_IF 不正確"
        gone_dhcp_conf="/etc/dhcp/dhcpd_${A[DHCP_IF]}.conf"
    fi
    [[ $gone_dhcp_conf =~ ^/[A-Za-z0-9._/-]+$ ]] || die "DHCPD_CONF 不正確"
    gone_dhcp="$(rssh "cat $gone_dhcp_conf")" || die "讀不到 NAS DHCP 設定 $gone_dhcp_conf"
    awk -v name="$NAME" '
        {line=$0; gsub(/[{};"]/, " ", line); n=split(line, w, " ")
         for(i=1;i<n;i++) if((w[i]=="host" || w[i]=="#dev_name" || w[i]=="dev_name") && w[i+1]==name) exit 1}
    ' <<< "$gone_dhcp" || die "查不到 IP，但 NAS DHCP 還有 $NAME 的保留，請加 --ip IP"
    [[ $guide_status != 要做 ]] || die "查不到 IP，但 SSH 連線說明清單還有 $NAME，請加 --ip IP"
    gone_rc=0
    if [[ $guide_status == 未涵蓋 || ! -f $ROOT/monitor/zabbix/add-node.sh ]]; then gone_rc=2; fi
    if ((APPLY && gone_rc == 0)); then clean_known "$ALIAS"; fi
    echo "已移除 $NAME：DHCP、DNS、SSH 設定、主機清單都沒有這台，也沒有未完成的狀態檔"
    echo "查不到 IP，未核對 NFS 允許名單與 Zabbix"
    if [[ $guide_status == 未涵蓋 ]]; then echo "未涵蓋　SSH 連線說明清單（沒有設定檔，無法核對）"; fi
    if [[ ! -f $ROOT/monitor/zabbix/add-node.sh ]]; then echo "未涵蓋　Zabbix 與 nodes.yml（缺少 add-node.sh，無法核對）"; fi
    if ((gone_rc)); then readd_hint; fi
    cleanup "$gone_rc"
fi
[[ -n $IP ]] || die "查不到 $ALIAS，請加 --ip IP"
[[ -z $saved || $saved == "$IP" ]] || die "狀態檔 $STATE 的 IP $saved 與目前的 $IP 不同，請確認舊紀錄已不適用後刪除該檔再重跑"
[[ -z $resolved || $resolved == "$IP" ]] || die "getent 的 IP $resolved 與 add-host 的 $IP 不同"
[[ $IP =~ ^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$ ]] || die "IPv4 格式不正確 $IP"
for octet in ${IP//./ }; do ((10#$octet <= 255)) || die "IPv4 格式不正確 $IP"; done
[[ -z $IP_ARG || $IP_ARG == "$IP" ]] || die "--ip 與查到的 $IP 不同"
if [[ $saved == "$IP" && $completed == "done" ]]; then DONE_HOST=1; fi
check_ip_owner() {
    local dns dhcpd_conf dhcpd
    [[ ${A[DNS_HOSTS]:-} =~ ^/[A-Za-z0-9._/-]+$ ]] || die "DNS_HOSTS 不正確"
    dns="$(rssh "cat ${A[DNS_HOSTS]}")" || die "讀不到 NAS DNS"
    awk -v ip="$IP" -v alias="$ALIAS" -v fqdn="$NAME.${A[DOMAIN]:-}" '
        {sub(/#.*/, "")}
        $1==ip {for(i=2;i<=NF;i++) if($i!=alias && $i!=fqdn) exit 1}
    ' <<< "$dns" || die "$IP 在 NAS DNS 屬於別的名稱"
    dhcpd_conf=${A[DHCPD_CONF]:-}
    if [[ -z $dhcpd_conf ]]; then
        [[ ${A[DHCP_IF]:-} =~ ^[A-Za-z0-9._-]+$ ]] || die "DHCP_IF 不正確"
        dhcpd_conf="/etc/dhcp/dhcpd_${A[DHCP_IF]}.conf"
    fi
    [[ $dhcpd_conf =~ ^/[A-Za-z0-9._/-]+$ ]] || die "DHCPD_CONF 不正確"
    dhcpd="$(rssh "cat $dhcpd_conf")" || die "讀不到 NAS DHCP 設定 $dhcpd_conf"
    python3 -c '
import re
import shlex
import sys

ip, name = sys.argv[1:]
config = re.sub(r"(?m)^([^#\n]*)#dev_name[ \t]+(\"[^\"\n]*\")[ \t]*;?", r"\1 dev_name \2;", sys.stdin.read())
tokens = shlex.shlex(config, posix=True, punctuation_chars="{};")
tokens.whitespace_split = True
statement = []
blocks = []
host = None
for token in tokens:
    if token[0:1] not in ("{", "}", ";"):
        statement.append(token)
        continue
    for mark in token:
        if mark == "{":
            blocks.append(host)
            if statement[:1] == ["host"]:
                host = {"name": statement[1], "matched": False}
        elif mark == "}":
            parent = blocks.pop()
            if host is not parent and host["matched"] and host["name"] != name:
                sys.exit(f"NAS DHCP 保留 IP {ip} 的 host 區塊屬於別的名稱")
            host = parent
        elif host is not None:
            if statement[:1] == ["dev_name"]:
                host["name"] = statement[1]
            elif statement == ["fixed-address", ip]:
                host["matched"] = True
        statement.clear()
if blocks:
    sys.exit("DHCP 設定的區塊未結束")
' "$IP" "$NAME" <<< "$dhcpd" || die "NAS DHCP 預檢失敗"
}
check_ip_owner

echo "移除預覽 $NAME（$IP）"
echo "$plan"

exports="$(rssh 'cat /etc/exports')" || die "讀不到 NAS 的 /etc/exports"
links="$(rssh 'for l in /share/*; do if [ -L "$l" ]; then echo "${l##*/} $(readlink "$l")"; fi; done')" ||
    die "讀不到 NAS 的共用資料夾名稱"
shares="$(python3 -c '
import ipaddress
import posixpath
import re
import shlex
import sys

ip = ipaddress.IPv4Address(sys.argv[1])
names = {}
for link in filter(None, sys.argv[2].splitlines()):
    name, target = link.split(" ", 1)
    names[posixpath.join("/share", target)] = name
shares = {}
remaining = set()
for line in sys.stdin:
    fields = shlex.split(line, comments=True)
    if not fields:
        continue
    known = fields[0] in names or posixpath.dirname(fields[0]) == "/share/NFSv=4"
    share = names.get(fields[0], fields[0].split("/")[-1])
    for client in fields[1:]:
        host = client.partition("(")[0]
        if host and not host.startswith("-") and host != str(ip):
            remaining.add(share)
        if "/" in host:
            try:
                network = ipaddress.ip_network(host, strict=False)
            except ValueError:
                sys.exit(f"{fields[0]} 無法判讀 NFS 網段 {host}")
            if ip in network:
                sys.exit(f"{fields[0]} {host} 網段仍允許這個 IP，要先決定怎麼處理")
        elif host == str(ip):
            if not known:
                sys.exit(f"{fields[0]} 對不到 NAS 的共用資料夾名稱")
            if not re.fullmatch(r"[A-Za-z0-9._-]+", share):
                sys.exit("NFS 資料夾名稱無法交給 nas-nfs-access.sh")
            shares[share] = None
for share in shares:
    if share not in remaining:
        sys.exit(f"{share} 拿掉 {ip} 後 NFS 允許名單會變空，請先調整名單")
print(",".join(shares))
' "$IP" "$links" <<< "$exports")" || die "NFS 預檢失敗"
zabbix="$ROOT/monitor/zabbix/add-node.sh"
z_status=未涵蓋
if [[ -f $zabbix ]]; then z_status=要做; fi
nfs_status=已經沒有
if [[ -n $shares ]]; then nfs_status=要做; fi

port_open() {
    if command -v nc >/dev/null; then
        nc -z -w 8 "$IP" 22 </dev/null 2>/dev/null
    elif command -v timeout >/dev/null; then
        timeout 8 bash -c "exec 3<>/dev/tcp/$IP/22" 2>/dev/null
    else
        die "找不到 nc 或 timeout，無法探測 22 埠"
    fi
}

probe_host() {
    local target=$IP g warning identity=${C[SSH_IDENTITY]:-} rc=0
    HOST_SSH=(ssh -o BatchMode=yes -o PreferredAuthentications=publickey -o ControlPath=none -o ConnectTimeout=8 -o UpdateHostKeys=no)
    HOST_SSH+=(-o "HostName=$IP" -o "HostKeyAlias=$ALIAS")
    g="$(ssh -G "$NAME" 2>/dev/null)" || die "無法讀取 SSH 設定"
    if awk -v alias="$ALIAS" -v name="$NAME" '
        $1=="hostkeyalias" && $2==alias {found=1}
        $1=="hostname" && $2!=name {found=1}
        END{exit !found}' <<< "$g"; then
        target=$NAME
    fi
    if [[ -n $identity ]]; then
        if [[ $identity == \~/* ]]; then identity="$HOME/${identity:2}"; fi
        HOST_SSH+=(-i "$identity")
    fi
    if [[ $ADMIN == "${C[ADMIN_USER]:-}" ]]; then
        HOST_SSH+=(-o IdentitiesOnly=no)
    elif [[ -n $identity ]]; then
        HOST_SSH+=(-o IdentitiesOnly=yes)
    fi
    HOST_SSH+=("$ADMIN@$target")
    {
        echo 'set -euo pipefail'
        declare -f homes check_host
        printf 'NAME=%q ADMIN=%q\n' "$NAME" "$ADMIN"
        if ((!APPLY)); then
            echo 'getent -s files passwd "$ADMIN" >/dev/null || echo "登入帳號不是本機帳號，--apply 會因此停下，要改用本機管理帳號" >&2'
        fi
        echo 'check_host preview'
    } | "${HOST_SSH[@]}" 'bash -s' || rc=$?
    case $rc in
        0|3) blocked=$rc ;;
        255)
            if port_open; then
                warning="22 埠可連線，但 SSH 登入失敗，請檢查帳號與金鑰"
            else
                warning="22 埠連不上，確認主機已關機或拆走後加 --offline 重跑"
            fi
            if ((APPLY)); then die "$warning"; fi
            echo "提示：$warning" >&2
            blocked=1
            host_status=未檢查 ;;
        *) die "主機端唯讀檢查失敗" ;;
    esac
}

report() {
    echo "$host_status　主機端"
    echo "$z_status　Zabbix 與 nodes.yml"
    echo "$nfs_status　NFS 允許名單 ${shares:-}"
    echo "$network_status　DHCP、DNS、SSH 設定與主機清單"
    echo "$guide_status　SSH 連線說明清單 ${guide_files[*]}"
    if [[ -n $pub_status ]]; then echo "$pub_status　SSH 連線說明重建與發佈（publish-guides.sh）"; fi
}

keep_list() {
    echo "保留不還原（沒有移除功能，需要時依 onboard/README.md 手動處理）"
    echo "  mdns　avahi-daemon、libnss-mdns 套件與 allow-interfaces 設定"
    echo "  noise　主機降噪停用或遮罩的服務"
    echo "  time-sync　只向 NAS 校時的 chrony 或 systemd-timesyncd 設定"
    echo "  設備對應表　請在管理端手動刪掉 $NAME 的列，不要用 deploy.sh remove，它會把程式裝回主機"
}

blocked=0
host_status=要做
if ((OFFLINE)); then
    if port_open; then die "22 埠可連線，不能使用 --offline"; fi
else
    echo "保留不刪的家目錄"
    probe_host
fi
if ((DONE_HOST)) && [[ $host_status != 未檢查 ]]; then
    host_status="完成（上次已處理）"
elif ((OFFLINE)); then
    host_status="沒有清到（離線）"
fi
report
echo "保留不刪：/home 下的家目錄、/var/lib/rootless-docker、NAS 上的使用者資料、人用的本機帳號（含管理帳號與備援帳號）"
echo "GPU exporter 會刪除自己建立的 nas-gpu-exporter 系統帳號，桌面修正會刪除補建的 malcontent 系統帳號"
keep_list
((blocked == 0)) || exit "$blocked"
((APPLY)) || exit 0

ask_secret() {
    local secret
    printf '%s' "$1 密碼：" >&4
    IFS= read -rs secret <&4 || die "讀不到密碼"
    echo >&4
    [[ -n $secret ]] || die "密碼不能是空的"
    if [[ -z $WORK ]]; then
        WORK="$(mktemp -d /tmp/remove-host.XXXXXX)"
        outside_repo "$WORK"
    fi
    (umask 077; printf '%s\n' "$secret" > "$WORK/$2")
}

{ exec 4<>/dev/tty; } 2>/dev/null || die "沒有終端機，必須在終端機重新輸入主機名稱"
printf '%s' "請重新輸入主機名稱：" >&4
IFS= read -r answer <&4 || die "讀不到名稱"
[[ $answer == "$NAME" ]] || die "名稱不符，沒有修改"
if [[ -n $shares || $z_status == 要做 ]]; then
    if [[ -z $NAS_PW ]]; then
        printf '%s' "NAS 帳號 [$NAS_USER]：" >&4
        IFS= read -r answer <&4 || die "讀不到 NAS 帳號"
        NAS_USER=${answer:-$NAS_USER}
        ask_secret NAS nas
        NAS_PW="$WORK/nas"
    fi
    [[ $NAS_USER =~ ^[A-Za-z0-9._-]+$ ]] || die "請用 --nas-user 指定有效的 NAS 帳號"
    command -v setsid >/dev/null || die "找不到 setsid"
fi
if [[ $OFFLINE == 0 && -z $SUDO_PW ]]; then
    ask_secret "$ADMIN 的 sudo" sudo
    SUDO_PW="$WORK/sudo"
fi
exec 4>&-

save_state() {
    (umask 077; mkdir -p -- "$STATE_DIR")
    TEMP="$(mktemp "$STATE_DIR/.$NAME.XXXXXX")"
    if [[ -n ${1:-} ]]; then completed=$1; fi
    printf '%s %s%s%s\n' "$IP" "$completed" "${st_net:+ net}" "${st_pub:+ publish}" > "$TEMP"
    mv -fT -- "$TEMP" "$STATE"
    TEMP=""
}

remove_remote() {
    local dir rc=0 mode=here
    if ((DONE_HOST)); then mode="here --check-only"; fi
    head -n1 -- "$SUDO_PW" | "${HOST_SSH[@]}" "sudo -S -k -p '' bash -c '(( EUID == 0 ))'" ||
        die "主機 sudo 預檢失敗，主機與 NAS 尚未修改"
    dir="$("${HOST_SSH[@]}" 'mktemp -d /tmp/remove-host.XXXXXX' </dev/null)" || die "主機端建立暫存目錄失敗"
    [[ $dir =~ ^/tmp/remove-host\.[a-zA-Z0-9]{6}$ ]] || die "主機端暫存目錄不正確"
    REMOTE=$dir
    tar --exclude='*.pw' --exclude='*.key' --exclude=onboard.conf --exclude='*.bak-*' \
        -cf - -C "$ROOT" onboard ldap desktop syslog monitor/client tools/images-common.sh |
        "${HOST_SSH[@]}" "tar -xf - -C $dir" || die "複製主機端腳本失敗"
    head -n1 -- "$SUDO_PW" | "${HOST_SSH[@]}" "sudo -S -p '' bash $dir/onboard/remove-host.sh $mode --name $NAME --admin $ADMIN${PROTECT:+ --protect $PROTECT}" || rc=$?
    if ((rc == 3)); then exit 3; fi
    ((rc == 0)) || die "主機端移除或 sudo 失敗，NAS 尚未修改"
    if ((!DONE_HOST)); then save_state "done"; fi
    "${HOST_SSH[@]}" "rm -rf -- $dir" </dev/null || die "主機端刪除暫存目錄失敗"
    REMOTE=""
}

if ((!OFFLINE)); then
    remove_remote
    if ((!DONE_HOST)); then host_status=完成; fi
elif ((!DONE_HOST)); then
    save_state pending
fi

latest="$("${network[@]}" --dry-run </dev/null)" || die "add-host 複查失敗，請重新預覽"
latest_ip="$(plan_field IP "$latest")"
latest_mac="$(plan_field MAC "$latest")"
[[ $latest_ip == "$plan_ip" && $latest_mac == "$plan_mac" ]] || die "IP 或 MAC 已變更，請重新預覽"
check_ip_owner

auth=(--user "$NAS_USER" --password-file "$NAS_PW" --yes)
if [[ $z_status == 要做 ]]; then
    setsid -w bash "$zabbix" remove --host "$NAME" --config "$AH_CONF" "${auth[@]}" </dev/null || die "add-node.sh 失敗"
    z_status=完成
fi
if [[ -n $shares ]]; then
    setsid -w bash "$ROOT/ldap/nas-nfs-access.sh" remove --config "$AH_CONF" --ip "$IP" --share "$shares" "${auth[@]}" </dev/null ||
        die "nas-nfs-access.sh 失敗"
    nfs_status=完成
fi
"${network[@]}" --yes </dev/null || die "add-host.sh 失敗"
if [[ $network_status == 要做 ]]; then network_status=完成; fi
st_net=1
save_state
find_guides
if ((${#guide_files[@]})); then
    st_pub=1
    save_state
fi
for f in "${guide_files[@]}"; do
    backup="$f.bak-remove-host-$(date +%Y%m%d-%H%M%S-%N)"
    (umask 077; set -C; cat -- "$f" > "$backup") || die "備份 $f 失敗"
    TEMP="$(mktemp "$f.XXXXXX")"
    kind=hosts
    if [[ $f == "$GUIDE_TEMPLATE" ]]; then kind=template; fi
    python3 -c "$GUIDE_PY" "$NAME" "$backup" "$kind" "$TEMP" || die "更新 $f 失敗"
    chmod --reference="$f" "$TEMP"
    mv -fT -- "$TEMP" "$f" || die "寫入 $f 失敗"
    TEMP=""
    echo "已備份 $backup"
    guide_status=完成
done
if [[ $pub_status == 要做 ]]; then
    bash "$PUBLISHER" --config "$GUIDE_CONF" </dev/null ||
        die "SSH 連線說明重建或發佈失敗，清單已更新；已簽章的腳本需要重新簽章時也會停在這裡，請依上面的訊息處理"
    pub_status=完成
    st_pub=""
    save_state
fi

final_rc=0
if [[ $host_status == 沒有清到* || $z_status == 未涵蓋 || $guide_status == 未涵蓋 || $pub_status == 未涵蓋 ]]; then
    final_rc=2
fi
if ((final_rc)); then
    [[ ! -f $HOME/.ssh/known_hosts ]] || echo "還有沒完成的項目，保留 $HOME/.ssh/known_hosts 裡 $ALIAS、$IP 的主機金鑰供之後續跑"
    readd_hint
else
    clean_known "$ALIAS" "$IP"
fi

echo "移除結果 $NAME（$IP）"
report
if [[ $pub_status == 未涵蓋 ]]; then
    echo "缺少 publish-guides.sh，請在有這支腳本的版本手動重建與發佈"
    printf '  bash onboard/publish-guides.sh --config %q\n' "$GUIDE_CONF"
fi
keep_list
if ((final_rc)); then
    cleanup 2
fi
rm -f -- "$STATE" || die "無法刪除狀態檔 $STATE"
cleanup 0
