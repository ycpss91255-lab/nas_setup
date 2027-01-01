#!/usr/bin/env bash
# 在目標機器用 docker 跑 node_exporter,讓 NAS 上的 Zabbix 來抓 CPU、記憶體、磁碟、網路、溫度。
#
# 只用 docker:不裝套件、不改系統設定、不留任何檔案。主機上只有一個容器
# (nas-node-exporter,開機自動啟動)和它的映像檔。移除用同目錄的 remove-node-exporter.sh。
# 目標機器要已經裝好 docker;登入的帳號要能用 docker(docker 群組或 sudo)。
#
# 主要用法:在你自己的電腦上執行,可以一次多台。
#   bash install-node-exporter.sh --host [SSH_USER@]IP[,[SSH_USER@]IP...]
#   能用 SSH key 登入就直接用;不行才問密碼(sudo 也用同一個密碼)。
#   多台時同時檢查、同時安裝,每台的輸出各自寫在紀錄檔。
#   檢查每台(SSH、docker),顯示摘要,輸入 y 後全部自動完成;確認之前不會改任何機器。
#   ldap/install-all.sh 的第 5 步就是呼叫這支。
#
# 在目標機器上直接執行:
#   bash install-node-exporter.sh here     # 安裝或更新這一台
#   bash install-node-exporter.sh check    # 只看狀態
#
# 裝好後在 NAS 的 Container/monitor/zabbix/nodes.yml 加上這台,再重跑 zabbix-setup 容器(見 monitor/README.md)。
#
# 參數(沒給的先用下面「預設值」區塊的值)
#   --host [SSH_USER@]IP   目標機器,可重複或用逗號 a,b,c
#   --hosts-file FILE      機器清單,每行「名稱 [SSH 目標]」,可重複
#   --jobs N               多台時同時執行的上限,1 到 50,預設 10
#   --port N               node_exporter 的埠,預設 9100
#   --textfile-dir DIR     開啟 textfile collector,讀主機上 DIR 裡的 *.prom(絕對路徑);
#                          也可以用環境變數 NODE_EXPORTER_TEXTFILE_DIR。
#                          沒給時沿用現有容器的設定(重跑不會拿掉)
#   --yes, -y              跳過最後的確認
#   -h, --help             顯示這份說明
set -euo pipefail
export DOCKER_HOST=unix:///var/run/docker.sock
unset DOCKER_CONTEXT

# ===== 預設值(可以直接改)=================================================
CFG_HOSTS=""   # --host,例如 admin@192.168.1.21,admin@192.168.1.22
CFG_PORT=9100  # --port
CFG_TEXTFILE_DIR=""  # --textfile-dir,例如 /var/lib/node-exporter-textfile
CFG_YES=0      # 1 = 最後的確認自動回答 y
# =========================================================================

IMAGE="prom/node-exporter:v1.13.1"
NAME="nas-node-exporter"
FS_EXCLUDE='^(autofs|binfmt_misc|bpf|cgroup2?|configfs|debugfs|devpts|devtmpfs|fusectl|hugetlbfs|iso9660|mqueue|nsfs|overlay|proc|procfs|pstore|rpc_pipefs|securityfs|selinuxfs|squashfs|erofs|sysfs|tracefs|nfs4?)$'
SELF="$(readlink -f "${BASH_SOURCE[0]}")"
BATCH="$(dirname "$SELF")/../../multi-host/batch.sh"

WORK=""
unset pw _v
T_HOST=(); T_USER=(); T_SHOW=(); T_KEY=(); T_SUDO=(); T_RDIR=()
SO=(); REASON=""

die()  { echo "錯誤:$*" >&2; exit 1; }
warn() { echo "警告:$*" >&2; }
log()  { echo "==> $*"; }
usage() { sed -n '2,/^set -euo/p' "$SELF" | sed '$d' | sed -E 's/^# ?//'; exit "${1:-1}"; }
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
# preset_secret NAME VAR:install-all.sh 先問好的密碼;沒有回傳 1
preset_secret() {
    local f="${INSTALL_ALL_SECRETS:-}/$1"
    [ -n "${INSTALL_ALL_SECRETS:-}" ] && [ -r "$f" ] || return 1
    printf -v "$2" '%s' "$(head -n1 "$f")"
}
ssh_resolve() { ssh -G "$1" 2>/dev/null | awk -v f="$2" '$1==f {print $2; exit}'; }

# --- 在目標機器上 -------------------------------------------------------------
# 能直接用 docker 就直接用,不行再用 sudo
pick_docker() {
    command -v docker >/dev/null 2>&1 || die "$(hostname) 沒有 docker,請先安裝 docker"
    if docker info >/dev/null 2>&1; then DOCKER=(docker)
    elif sudo docker info >/dev/null; then DOCKER=(sudo docker)
    else die "$(hostname) 無法使用 docker(帳號不在 docker 群組,也不能 sudo)"; fi
}

install_here() {
    local port="$1" tdir="$2" cur out _ args
    pick_docker
    cur="$("${DOCKER[@]}" inspect -f '{{.Config.Image}} {{join .Args " "}} uts={{.HostConfig.UTSMode}}' "$NAME" 2>/dev/null || true)"
    if [ -z "$tdir" ]; then
        tdir="$(sed -nE 's#.*--collector\.textfile\.directory=/host(/[^ ]*).*#\1#p' <<<"$cur")"
        [ -z "$tdir" ] || log "$(hostname):沿用現有的 textfile 目錄 $tdir"
    fi
    args=(--path.rootfs=/host --web.listen-address=":$port" "--collector.filesystem.fs-types-exclude=$FS_EXCLUDE")
    [ -z "$tdir" ] || args+=("--collector.textfile.directory=/host$tdir")
    if [ "$cur" = "$IMAGE ${args[*]} uts=host" ] \
       && [ "$("${DOCKER[@]}" inspect -f '{{.State.Running}}' "$NAME")" = true ]; then
        log "$(hostname):已經在跑($IMAGE,埠 $port${tdir:+,textfile $tdir}),不用改"
    else
        [ -n "$cur" ] && { log "$(hostname):換掉舊的容器($cur)"; "${DOCKER[@]}" rm -f "$NAME" >/dev/null; }
        log "$(hostname):啟動 $NAME($IMAGE,埠 $port${tdir:+,textfile $tdir})"
        # 官方 README 的 docker 做法:用主機網路與 PID,整個根目錄唯讀掛進去
        "${DOCKER[@]}" run -d --name "$NAME" --restart unless-stopped \
            --net host --pid host --uts=host -v /:/host:ro,rslave \
            --log-opt max-size=10m --log-opt max-file=3 \
            "$IMAGE" "${args[@]}" >/dev/null
    fi
    for _ in 1 2 3 4 5; do
        # 先存成變數再比對(直接接 grep -q 會讓 wget 收到 SIGPIPE,pipefail 判成失敗)
        out="$("${DOCKER[@]}" exec "$NAME" wget -qO- "http://127.0.0.1:$port/metrics" 2>/dev/null || true)"
        if grep -q '^node_load1 ' <<<"$out"; then
            log "$(hostname):正常,Zabbix 可以抓 http://<這台的 IP>:$port/metrics"
            return 0
        fi
        sleep 2
    done
    "${DOCKER[@]}" logs --tail 20 "$NAME" >&2 || true
    die "$(hostname):$NAME 沒有回應(埠 $port 被占用?)"
}

check_here() {
    pick_docker
    if "${DOCKER[@]}" inspect "$NAME" >/dev/null 2>&1; then
        "${DOCKER[@]}" inspect -f "$(hostname):{{.Name}} {{.Config.Image}} 執行中={{.State.Running}} 自動啟動={{.HostConfig.RestartPolicy.Name}}" "$NAME"
    else
        echo "$(hostname):沒有安裝 $NAME"
    fi
}

# --- 從你的電腦(SSH key,不行就用密碼)----------------------------------------
cleanup() {
    local s
    [ -n "$WORK" ] && [ -d "$WORK" ] || return 0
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
r_scp()    { local i="$1" dest="$2"; shift 2; set_so "$i"; scp -q "${SO[@]}" -o ControlMaster=no -o BatchMode=yes "$@" "${T_HOST[$i]}:${dest}/"; }

# 先試 SSH key;不行再用密碼(install-all.sh 給的,或現在問)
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
    local i="$1"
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
    T_HOST+=("$h"); T_USER+=("$u"); T_SHOW+=("${ru}@${rh}"); T_KEY+=(0); T_SUDO+=(none)
}

# T_SUDO:none = 直接用 docker;nopw = sudo 不用密碼;pw = sudo 要密碼
precheck() {
    local i="$1" bad="${T_SHOW[$1]%@*} 無法使用 docker(不在 docker 群組,sudo 也失敗)"
    REASON=""
    r_open "$i" || { REASON="SSH 登入失敗"; return 1; }
    r_ssh "$i" 'command -v docker' >/dev/null 2>&1 || { REASON="沒有 docker"; return 1; }
    if r_ssh "$i" 'DOCKER_HOST=unix:///var/run/docker.sock docker info' >/dev/null 2>&1; then T_SUDO[i]=none
    elif r_ssh "$i" 'sudo -n docker info' >/dev/null 2>&1; then T_SUDO[i]=nopw
    else
        get_pw "$i" || { REASON="沒有密碼"; return 1; }
        if [ -n "${MH_OUT:-}" ]; then
            r_ssh_in "$i" "sudo -S -p '' -v" < "${WORK}/pw.$i" >/dev/null 2>&1 \
                || { REASON="$bad"; return 1; }
            bad="docker 服務沒有回應,或 sudo 不允許執行 docker"
        fi
        r_ssh_in "$i" "sudo -S -p '' docker info" < "${WORK}/pw.$i" >/dev/null 2>&1 \
            || { REASON="$bad"; return 1; }
        T_SUDO[i]=pw
    fi
}

run_on() {
    local i="$1" rdir rc=0 cmd
    rdir="$(r_ssh "$i" 'umask 077; mktemp -d /tmp/nas-node-exporter.XXXXXX')" || return 1
    T_RDIR[i]="$rdir"
    r_scp "$i" "$rdir" "$SELF" || { r_ssh "$i" "rm -rf '$rdir'" || true; return 1; }
    cmd="bash $(printf '%q' "$rdir/$(basename "$SELF")") here --port $(printf '%q' "$PORT")"
    [ -z "$TEXTFILE_DIR" ] || cmd+=" --textfile-dir $(printf '%q' "$TEXTFILE_DIR")"
    case "${T_SUDO[$i]}" in
        none) r_ssh "$i" "$cmd" || rc=$? ;;
        nopw) r_ssh "$i" "sudo -n $cmd" || rc=$? ;;
        pw)   r_ssh_in "$i" "sudo -S -p '' $cmd" < "${WORK}/pw.$i" || rc=$? ;;
    esac
    r_ssh "$i" "rm -rf '$rdir'" || warn "${T_SHOW[$i]}:無法刪除 $rdir"
    return "$rc"
}

remote_main() {
    local h i a check=precheck ok=() bad=() results=() names=() args=()
    command -v ssh >/dev/null && command -v scp >/dev/null || die "找不到 ssh 或 scp"
    WORK="$(mktemp -d /tmp/nas-node-exporter-deploy.XXXXXX)"; chmod 700 "$WORK"
    trap cleanup EXIT
    printf '#!/bin/sh\nexec cat "$PW_FILE"\n' > "${WORK}/askpass"; chmod 700 "${WORK}/askpass"

    for h in "${HOSTS[@]}"; do add_host "$h"; done
    echo
    args=(bash "$0" --port "$PORT" --jobs "$JOBS")
    [ -z "$TEXTFILE_DIR" ] || args+=(--textfile-dir "$TEXTFILE_DIR")
    [ "$ASSUME_YES" -eq 0 ] || args+=(--yes)
    if [ ${#T_HOST[@]} -gt 1 ]; then
        source "$BATCH"
        log "同時檢查 ${#T_HOST[@]} 台"
        batch_check; check=batch_result
    fi
    for i in "${!T_HOST[@]}"; do
        [ "$check" = batch_result ] || log "檢查 ${T_SHOW[$i]}"
        if "$check" "$i"; then ok+=("$i"); else bad+=("${T_SHOW[$i]}:$REASON"); fi
    done
    echo
    for i in "${ok[@]}";  do echo "  通過    ${T_SHOW[$i]}"; done
    for i in "${bad[@]}"; do echo "  跳過    $i"; done
    if [ ${#ok[@]} -eq 0 ] && [ "$check" = batch_result ]; then B_STATUS=0; batch_finish "${args[@]}" || true; fi
    [ ${#ok[@]} -gt 0 ] || die "沒有可以設定的機器,沒有修改任何東西"

    for i in "${ok[@]}"; do names+=("${T_SHOW[$i]}"); done
    cat <<EOF

================ 摘要 ================
 目標機器 :${names[*]}
 會建立   :docker 容器 ${NAME}(${IMAGE},開機自動啟動),埠 ${PORT}${TEXTFILE_DIR:+,textfile ${TEXTFILE_DIR}}
 不會修改 :套件、系統設定、檔案
======================================
EOF
    if [ "$ASSUME_YES" -eq 0 ]; then
        read -rp "確定套用?[y/N] " a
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
    echo "記得把這些機器加進 NAS 的 Container/monitor/zabbix/nodes.yml,再重跑 zabbix-setup 容器"
    if [ "$check" = batch_result ]; then batch_finish "${args[@]}"; return; fi
    for i in "${results[@]}" "${bad[@]}"; do [[ "$i" == 完成* ]] || return 1; done
}

MODE=remote; PORT=""; HOSTS=(); HOST_FILES=(); JOBS=10; ASSUME_YES=0; TEXTFILE_DIR="${NODE_EXPORTER_TEXTFILE_DIR:-}"
while [ $# -gt 0 ]; do
    case "$1" in
        here|check) MODE="$1" ;;
        --host) [ $# -ge 2 ] || die "--host 要給值"; IFS=, read -ra h <<<"$2"; HOSTS+=("${h[@]}"); shift ;;
        --hosts-file) [ $# -ge 2 ] || die "--hosts-file 要給值"; HOST_FILES+=("$2"); shift ;;
        --jobs) [[ "${2:-}" =~ ^([1-9]|[1-4][0-9]|50)$ ]] || die "--jobs 要給 1 到 50"; JOBS="$2"; shift ;;
        --port) [ $# -ge 2 ] || die "--port 要給值"; PORT="$2"; shift ;;
        --textfile-dir) [ $# -ge 2 ] || die "--textfile-dir 要給值"; TEXTFILE_DIR="$2"; shift ;;
        --yes|-y) ASSUME_YES=1 ;;
        -h|--help) usage 0 ;;
        *) die "不認得的參數:$1(-h 看說明)" ;;
    esac
    shift
done
PORT="${PORT:-$CFG_PORT}"
if ! [[ "$PORT" =~ ^[0-9]+$ ]] || [ "$PORT" -lt 1 ] || [ "$PORT" -gt 65535 ]; then die "埠不對:$PORT"; fi
[ "$CFG_YES" != "1" ] || ASSUME_YES=1
TEXTFILE_DIR="${TEXTFILE_DIR:-$CFG_TEXTFILE_DIR}"
if [ -n "$TEXTFILE_DIR" ] && ! [[ "$TEXTFILE_DIR" =~ ^/[A-Za-z0-9._/-]*$ && "$TEXTFILE_DIR" != *..* ]]; then
    die "textfile 目錄要是絕對路徑(只能有英數字、. _ - /):$TEXTFILE_DIR"
fi

case "$MODE" in
    here)  install_here "$PORT" "$TEXTFILE_DIR" ;;
    check) check_here ;;
    remote)
        if [ ${#HOST_FILES[@]} -gt 0 ]; then source "$BATCH"; batch_hosts_files HOSTS "${HOST_FILES[@]}"; fi
        if [ ${#HOSTS[@]} -eq 0 ] && [ -n "$CFG_HOSTS" ]; then IFS=, read -ra HOSTS <<<"$CFG_HOSTS"; fi
        [ ${#HOSTS[@]} -gt 0 ] || usage 1
        remote_main
        ;;
esac
