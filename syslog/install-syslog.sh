#!/usr/bin/env bash
# 讓目標機器把重要的系統紀錄即時送到 NAS 的 Syslog 伺服器,集中保存。
#
# 送出的紀錄(只送重要的):
#   - 登入與權限:auth、authpriv(SSH 登入、sudo、su 等),全部等級
#   - 系統核心(kern)與其他所有程式:警告(warning)以上
#     (kern 不全送：容器每次啟動/結束都會產生多行 veth/bridge 訊息，跑 k3s/Docker 的節點會灌爆 NAS)
# 用 TCP 傳送;NAS 連不上時先暫存在機器上(最多 200 MB),連回來後自動補送。
# 同時把機器時區設成 --timezone(預設 Asia/Taipei),紀錄時間才會和 NAS 一致。
#
# 主要用法:在你自己的電腦上執行,不帶參數,依序回答問題。
#   bash install-syslog.sh
#
#   1. NAS 位址：建議寫 DNS 名稱(例如 nas.example),也可以寫 IP 或 ~/.ssh/config 的名稱
#   2. 目標機器 [SSH_USER@]IP,再輸入密碼,可以連續加多台
#   3. 檢查每台(SSH、sudo、該機連得到 NAS 的 Syslog 埠),多台時同時進行,顯示摘要,
#      輸入 y 後全部自動完成
# 第 3 步確認之前,任何機器都不會被修改。
#
# 在目標機器上直接執行:
#   sudo bash install-syslog.sh here --nas <NAS_NAME> # 設定這一台
#   bash install-syslog.sh check                      # 唯讀檢查狀態
# 移除請用同目錄的 remove-syslog.sh。
#
# NAS 端要先做(網頁設定):控制台 → 應用服務 → Syslog 伺服器 → 啟用,開 TCP。
#
# 參數(沒給的先用腳本最上面「預設值」區塊的值,那裡也空白才會問)
#   --nas NAME             NAS 位址,建議用 DNS 名稱,原樣寫進設定,NAS 換 IP 不用重跑;
#                          也可以寫 IP;寫 ssh 設定名稱時只取 HostName
#   --port N               NAS 的 Syslog TCP 埠,預設 514
#   --timezone ZONE        機器時區,預設 Asia/Taipei;none = 不改
#   --host [SSH_USER@]IP   目標機器,可重複或用逗號 a,b,c
#   --hosts-file FILE      機器清單,每行「名稱 [SSH 目標]」,可重複
#   --jobs N               多台時同時執行的上限,1 到 50,預設 10
#   --yes                  跳過最後的確認
#   -h, --help             顯示這份說明
set -euo pipefail

# ===== 預設值(可以直接改)=================================================
# 命令列有給的參數優先;沒給就用這裡的值;這裡也空白才會互動詢問。
CFG_NAS=""            # --nas,例如 nas.example
CFG_PORT=514          # --port
CFG_TIMEZONE="Asia/Taipei"  # --timezone;none = 不改時區
CFG_HOSTS=""          # --host,例如 admin@192.168.1.21,admin@192.168.1.22
CFG_YES=0             # 1 = 所有確認自動回答 y
# =========================================================================

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
BATCH="$(dirname "$SELF")/../multi-host/batch.sh"
ALERT_TAGS_FILE="$(dirname "$SELF")/alert-tags.conf"
ALERT_TAGS=()

CONF="/etc/rsyslog.d/90-nas-syslog.conf"
DROPIN="/etc/systemd/system/rsyslog.service.d/10-nas-network-online.conf"
SPOOL="/var/spool/rsyslog"
QUEUE_NAME="nas_fwd"
QUEUE_MAX="200m"
MARK="# managed by install-syslog.sh (nas_setup); remove with remove-syslog.sh"

NAS_ARG=""; NAS_HOST=""; PORT=""; TZONE=""
ASSUME_YES=0
ARG_HOSTS=()
WORK=""
unset pw _v
T_HOST=(); T_USER=(); T_SHOW=(); T_ROOT=(); T_RDIR=()
HOST_FILES=(); JOBS=10
SO=()
REASON=""

die()  { echo "錯誤:$*" >&2; exit 1; }
warn() { echo "警告:$*" >&2; }
log()  { echo "==> $*"; }
usage() { sed -n '2,/^set -euo/p' "$SELF" | sed '$d' | sed -E 's/^# ?//'; exit "${1:-1}"; }
valid_name() { [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]; }

APT_LOG="/var/log/install-syslog-apt.log"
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
# preset_secret NAME VAR: password prepared by install-all.sh; 1 = none
preset_secret() {
    local f="${INSTALL_ALL_SECRETS:-}/$1"
    [ -n "${INSTALL_ALL_SECRETS:-}" ] && [ -r "$f" ] || return 1
    printf -v "$2" '%s' "$(head -n1 "$f")"
}

ssh_resolve() { command -v ssh >/dev/null || return 1; ssh -G "$1" 2>/dev/null | awk -v f="$2" '$1==f {print $2; exit}'; }

set_nas() {
    local addr r
    addr="$(echo "$1" | xargs)"
    [[ "$addr" =~ ^[A-Za-z0-9._-]+$ ]] || { warn "NAS 位址不正確:$addr"; return 1; }
    r="$(ssh_resolve "$addr" hostname || true)"
    NAS_HOST="${r:-$addr}"
    [ "$NAS_HOST" = "$addr" ] || log "NAS ${addr} -> ${NAS_HOST}(來自 ssh 設定)"
}

valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

load_alert_tags() {
    local tag
    ALERT_TAGS=()
    [[ -f "$ALERT_TAGS_FILE" && -r "$ALERT_TAGS_FILE" ]] || die "找不到或無法讀取白名單:$ALERT_TAGS_FILE"
    while IFS= read -r tag || [ -n "$tag" ]; do
        tag="${tag#"${tag%%[![:space:]]*}"}"
        tag="${tag%"${tag##*[![:space:]]}"}"
        [ -n "$tag" ] || continue
        valid_name "$tag" || die "白名單的 tag 不正確:$tag"
        ALERT_TAGS+=("$tag")
    done < "$ALERT_TAGS_FILE"
    [ "${#ALERT_TAGS[@]}" -gt 0 ] || die "白名單沒有任何 tag:$ALERT_TAGS_FILE"
}

# render_conf NAS PORT: the managed rsyslog snippet
render_conf() {
    load_alert_tags
    local tag allowed=""
    for tag in "${ALERT_TAGS[@]}"; do
        allowed+="${allowed:+ or }\$programname == \"$tag\""
    done
    cat <<EOF
$MARK
# 送到 NAS:auth/authpriv 全部,其他(含 kern)warning 以上。NAS 連不上時暫存在 $SPOOL,連回後補送。
# 連不上時 rsyslog 每次重試都記一筆 Err(間隔固定,不會拉長),這些只留在本機,不送 NAS;
# 只送「暫停送出(suspended)」與「恢復(resumed)」各一筆,NAS 才看得出斷線多久,又不會補送上千筆、觸發寄信。
template(name="nas_fwd_gate" type="string" string="<%\$.nas_pri%>%TIMESTAMP:::date-rfc3339% %HOSTNAME% %syslogtag:1:32%%msg:::sp-if-no-1st-sp%%msg%")
if (\$syslogfacility-text == "auth" or \$syslogfacility-text == "authpriv" or \$syslogseverity <= 4
        or (\$programname == "rsyslogd" and \$msg contains "omfwd' resumed"))
   and not (\$programname == "rsyslogd" and (\$msg contains "cannot connect to" or \$msg contains "no working target servers"
        or \$msg contains "cannot resolve hostname" or \$msg contains "seems to have closed connection"
        or \$msg contains "remote server closed connection" or \$msg contains "CheckConnection detected broken connection"))
   and not (\$programname == "rasdaemon" and (\$msg contains "Can't get traces from ras:extlog_mem_event"
        or \$msg contains "Can't get ras:extlog_mem_event traces"))
   and not (\$programname == "dhcpd" and \$msg contains "no free leases")
   and not (\$programname == "kernel" and \$msg contains "brcmf_set_channel: set chanspec" and \$msg contains "fail, reason -52")
   and not (\$programname == "kernel" and \$msg contains "ACPI" and \$msg contains "AE_ALREADY_EXISTS")
   and not (\$programname == "kernel" and ltrim(\$msg) == "")
   and not ((\$programname == "sshd" or \$programname == "sshd-session") and re_match(\$msg, "^ ?(error: )?connect_to .*: unknown host"))
   and not (\$syslogseverity >= 5 and (\$programname == "sshd" or \$programname == "sshd-session")
        and re_match(\$msg, "^ ?(pam_unix[(]sshd:session[)]: session opened for user |Disconnected from user .* port [0-9]+\\\$|Received disconnect from [^ ]+ port [0-9]+:11: disconnected by user\\\$)"))
   and not (\$syslogseverity >= 5 and \$programname == "systemd-logind"
        and re_match(\$msg, "^ ?(New session [^ ]+ of user |Session [^ ]+ logged out[.] Waiting for processes to exit[.]|Removed session )"))
   and not (\$syslogseverity >= 4 and \$programname == "kernel"
        and re_match(\$msg, "^ ?(message repeated [0-9]+ times: [[] )?overlayfs: fs on '.*' does not support file handles, falling back to xino=off[.]?[]]?\\\$"))
   and not (\$syslogseverity >= 4 and (
        (\$programname == "systemd-xdg-autostart-generator" and (\$msg contains "Assignment outside of section" or \$msg contains "is marked executable"))
        or ((\$programname == "pipewire" or \$programname == "pipewire-media-session") and (\$msg contains "mod.rt" or \$msg contains "RTKit"))
        or (\$programname == "pulseaudio" and \$msg contains "cookie")
        or (\$programname == "systemd" and (\$msg contains "xdg-document-portal.service: Failed to kill control group"
            or \$msg contains "snap.snapd-desktop-integration" or \$msg contains "spice-vdagent.service"
            or \$msg contains "Unknown key 'StandardError'" or \$msg contains "ubuntu-insights-collect.service"
            or \$msg contains "Unknown key name 'RestartMode'"))
        or (\$programname == "kernel" and \$msg contains "kauditd_printk_skb"))) then {
    call $QUEUE_NAME
}
ruleset(name="$QUEUE_NAME" queue.type="LinkedList" queue.filename="$QUEUE_NAME"
        queue.spoolDirectory="$SPOOL" queue.maxDiskSpace="$QUEUE_MAX"
        queue.saveOnShutdown="on" queue.size="1000" queue.dequeueBatchSize="128" queue.timeoutShutdown="10") {
    if (\$syslogseverity <= 3 and not ($allowed)) then {
        set \$.nas_pri = \$syslogfacility * 8 + 4;
    } else {
        set \$.nas_pri = \$syslogfacility * 8 + \$syslogseverity;
    }
    action(type="omfwd" target="$1" port="$2" protocol="tcp"
           template="nas_fwd_gate"
           queue.type="LinkedList" queue.filename="$QUEUE_NAME.out"
           queue.spoolDirectory="$SPOOL" queue.maxDiskSpace="$QUEUE_MAX"
           queue.saveOnShutdown="on" queue.size="1000" queue.dequeueBatchSize="128" queue.timeoutShutdown="10"
           action.resumeRetryCount="-1" action.resumeInterval="60")
}
EOF
}

# set_timezone ZONE: 0 = changed, 1 = already set / skipped
set_timezone() {
    local z="$1" cur
    [ -n "$z" ] && [ "$z" != "none" ] || return 1
    [ -f "/usr/share/zoneinfo/$z" ] || die "沒有這個時區:$z(例如 Asia/Taipei)"
    cur="$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || true)"
    [ "$cur" != "$z" ] || return 1
    if command -v timedatectl >/dev/null && [ -d /run/systemd/system ]; then
        timedatectl set-timezone "$z"
    else
        ln -sf "/usr/share/zoneinfo/$z" /etc/localtime
        echo "$z" > /etc/timezone
    fi
    log "時區 ${cur:-未知} -> $z"
    return 0
}

clock_synced() { timedatectl show -p NTPSynchronized --value 2>/dev/null; }

restart_rsyslog() {
    if command -v systemctl >/dev/null && [ -d /run/systemd/system ]; then
        systemctl enable rsyslog >/dev/null 2>&1 || true
        RESTART_ATTEMPTED=1
        systemctl restart rsyslog
    else
        warn "沒有 systemd,請自行重新啟動 rsyslog"
    fi
}

make_spool() {
    local u g
    u="$(awk '$1=="$PrivDropToUser" {print $2}' /etc/rsyslog.conf 2>/dev/null || true)"
    g="$(awk '$1=="$PrivDropToGroup" {print $2}' /etc/rsyslog.conf 2>/dev/null || true)"
    install -d -m 700 -o "${u:-root}" -g "${g:-root}" "$SPOOL"
}

# --- install on THIS machine (root) -----------------------------------------
install_dropin() {
    local tmp
    tmp="$(mktemp)"
    cat > "$tmp" <<'UNIT'
[Unit]
Wants=network-online.target
After=network-online.target
UNIT
    if ! cmp -s "$tmp" "$DROPIN"; then
        install -D -m 644 "$tmp" "$DROPIN"
        log "寫入 $DROPIN"
        if command -v systemctl >/dev/null && [ -d /run/systemd/system ]; then
            systemctl daemon-reload
        fi
    fi
    rm -f "$tmp"
}

rollback_install() {
    set +e
    rm -f "$CONF_TMP"
    if [ "$CONF_SWAPPED" -eq 1 ]; then
        if [ -n "$CONF_OLD" ]; then
            if ! cp -a "$CONF_OLD" "$CONF"; then
                warn "還原 $CONF 失敗，舊設定備份留在 $CONF_OLD，請手動複製回去"
                exit 1
            fi
        elif ! rm -f "$CONF"; then
            warn "還原失敗，請手動刪除新設定檔 $CONF"
            exit 1
        fi
    fi
    [ -z "$CONF_OLD" ] || rm -f "$CONF_OLD"
    if [ "$RESTART_ATTEMPTED" -eq 1 ]; then restart_rsyslog; fi
    if compgen -G "$SPOOL/$QUEUE_NAME.out.*" >/dev/null && ! grep -qs "$QUEUE_NAME\.out" "$CONF"; then
        warn "還有紀錄暫存在 $SPOOL/$QUEUE_NAME.out.*，還原後的設定不會送出，請重跑安裝補送"
    fi
}

install_here() {
    [ "$(id -u)" -eq 0 ] || die "需要 root:sudo bash $SELF here --nas <NAS_NAME>"
    load_alert_tags
    [ -n "$NAS_HOST" ] || die "需要 --nas"
    valid_port "$PORT" || die "--port 不正確:$PORT"

    if ! command -v rsyslogd >/dev/null; then
        log "安裝 rsyslog"
        apt_q update
        apt_q install rsyslog
    fi
    make_spool

    local tz_changed=0
    if set_timezone "$TZONE"; then tz_changed=1; fi

    local tmp
    CONF_OLD=""; CONF_SWAPPED=0
    tmp="$(mktemp)"
    render_conf "$NAS_HOST" "$PORT" > "$tmp"
    if [ -f "$CONF" ] && cmp -s "$tmp" "$CONF"; then
        rm -f "$tmp"
        log "$(hostname):設定已是最新,不需要修改"
        # rsyslog keeps the old timezone until restarted
        if [ "$tz_changed" -eq 1 ]; then
            local check_output hint="時區已經改好，修正設定後要自己執行 sudo systemctl restart rsyslog。"
            if ! check_output="$(rsyslogd -N1 2>&1)"; then
                printf '%s\n' "$check_output" >&2
                die "rsyslog 設定檢查失敗，未重新啟動。$hint"
            fi
            restart_rsyslog || die "重新啟動 rsyslog 失敗。$hint"
        fi
    else
        CONF_TMP="$tmp"
        RESTART_ATTEMPTED=0
        trap rollback_install EXIT
        trap 'exit 143' TERM
        trap 'exit 130' INT
        trap 'exit 129' HUP
        if [ -f "$CONF" ]; then CONF_OLD="$(mktemp)"; cp -a "$CONF" "$CONF_OLD"; fi
        CONF_SWAPPED=1
        install -m 644 "$tmp" "$CONF"
        if ! rsyslogd -N1 >/dev/null 2>&1; then
            rsyslogd -N1 >&2 || true
            die "rsyslog 設定檢查失敗,已還原,沒有修改"
        fi
        log "寫入 $CONF"
        restart_rsyslog
        trap - EXIT TERM INT HUP
        rm -f "$tmp"
        [ -z "$CONF_OLD" ] || rm -f "$CONF_OLD"
    fi
    install_dropin
    if [ "$(clock_synced || true)" = no ]; then
        warn "$(hostname) 的系統時間沒有和校時伺服器同步,送到 NAS 的紀錄時間可能不準。請用 timedatectl 查看並處理(腳本不會改校時設定)"
    fi
    logger -p auth.notice -t nas-syslog "install-syslog: $(hostname) 開始送紀錄到 ${NAS_HOST}:${PORT}"
    log "$(hostname) 完成,已送出一則測試紀錄(auth.notice)"
}

check_tool() {
    echo "--- $DROPIN"; if [ -f "$DROPIN" ]; then cat "$DROPIN"; else echo "(沒有)"; fi
    echo "--- 設定檔";  if [ -f "$CONF" ]; then cat "$CONF"; else echo "(沒有 $CONF)"; fi
    echo "--- rsyslog"; systemctl is-active rsyslog 2>/dev/null || echo "(無法查詢)"
    echo "--- 時區"; timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo "(無法查詢)"
    echo "--- 時間同步"; clock_synced || echo "(無法查詢)"
    echo "--- 暫存佇列(NAS 連不上時才會有檔案)"
    local q found=0
    for q in "$SPOOL/$QUEUE_NAME".*; do [ -e "$q" ] && { ls -la "$q"; found=1; }; done
    [ "$found" -eq 1 ] || echo "(沒有)"
    [ -f "$CONF" ] || return 0
    local t p
    t="$(awk -F'"' '/target=/{for(i=1;i<NF;i++) if($i ~ /target=$/) print $(i+1)}' "$CONF" 2>/dev/null | head -n1)"
    p="$(awk -F'"' '/port=/{for(i=1;i<NF;i++) if($i ~ /port=$/) print $(i+1)}' "$CONF" 2>/dev/null | head -n1)"
    if [ -n "$t" ]; then
        echo "--- 連線 ${t}:${p}"
        if timeout 5 bash -c "</dev/tcp/${t}/${p}" 2>/dev/null; then echo "連得到"; else echo "連不到"; fi
    fi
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
    preset_secret "host-$h" pw || read_secret pw "${ru}@${rh} 的密碼:"
    [ -n "$pw" ] || { warn "密碼是空的"; return 1; }
    i=${#T_HOST[@]}
    T_HOST+=("$h"); T_USER+=("$u"); T_SHOW+=("${ru}@${rh}"); T_ROOT+=(0)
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
    r_ssh "$i" 'command -v apt-get' >/dev/null 2>&1 || { REASON="不是 Debian/Ubuntu(沒有 apt-get)"; return 1; }
    r_ssh "$i" "timeout 5 bash -c '</dev/tcp/${NAS_HOST}/${PORT}'" >/dev/null 2>&1 \
        || { REASON="這台連不到 ${NAS_HOST}:${PORT}(NAS 的 Syslog 伺服器有沒有開 TCP?)"; return 1; }
}

run_on() {
    local i="$1" rdir rc=0 cmd
    rdir="$(r_ssh "$i" 'umask 077; mktemp -d /tmp/nas-syslog.XXXXXX')" || return 1
    T_RDIR[i]="$rdir"
    r_scp "$i" "$rdir" "$SELF" "$ALERT_TAGS_FILE" || { r_ssh "$i" "rm -rf '$rdir'" || true; return 1; }
    cmd="bash $(printf '%q' "$rdir/$(basename "$SELF")") here --nas $(printf '%q' "$NAS_HOST") --port $(printf '%q' "$PORT") --timezone $(printf '%q' "$TZONE")"
    if [ "${T_ROOT[$i]}" -eq 1 ]; then
        r_ssh "$i" "$cmd" || rc=$?
    else
        r_ssh_in "$i" "sudo -S -p '' $cmd" < "${WORK}/pw.$i" || rc=$?
    fi
    r_ssh "$i" "rm -rf '$rdir'" || warn "${T_SHOW[$i]}:無法刪除 $rdir"
    return "$rc"
}

ask_nas() {
    local a
    if [ -n "$NAS_ARG" ]; then
        set_nas "$NAS_ARG" || die "--nas 不正確:$NAS_ARG"
    else
        [ -t 0 ] || die "需要 --nas"
        printf '\n%s\n' "【NAS】NAS 的 DNS 名稱(建議),也可以寫 IP 或 ~/.ssh/config 的名稱"
        until read -rp "NAS 位址:" a && [ -n "$a" ] && set_nas "$a"; do :; done
    fi
    valid_port "$PORT" || die "--port 不正確:$PORT"
}

remote_main() {
    load_alert_tags
    [ -t 0 ] || [ -n "${INSTALL_ALL_SECRETS:-}" ] || die "需要互動式終端機"
    command -v ssh >/dev/null && command -v scp >/dev/null || die "找不到 ssh 或 scp"
    check_ssh_version
    WORK="$(mktemp -d /tmp/nas-syslog-deploy.XXXXXX)"; chmod 700 "$WORK"
    trap cleanup EXIT
    printf '#!/bin/sh\nexec cat "$PW_FILE"\n' > "${WORK}/askpass"
    chmod 700 "${WORK}/askpass"

    ask_nas
    ask_hosts

    local i check=precheck ok=() bad=() results=() names=() args=() failed=0
    echo
    args=(bash "$0" --nas "$NAS_HOST" --port "$PORT" --timezone "$TZONE" --jobs "$JOBS")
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
 送到     :${NAS_HOST}:${PORT}(TCP)
 送出內容 :auth、authpriv 全部;其他程式(含 kern)warning 以上
 斷線時   :暫存在 ${SPOOL}(最多 ${QUEUE_MAX}),連回來後補送
 時區     :${TZONE}
 會修改   :${CONF}、${DROPIN}(沒有 rsyslog 會先安裝)、時區
======================================
EOF
    if [ "$ASSUME_YES" -eq 0 ]; then
        local a; read -rp "確定套用?[y/N] " a
        [[ "$a" =~ ^[Yy]$ ]] || die "已中止,沒有修改任何東西"
    fi

    if [ "$check" = batch_result ]; then batch_run "${ok[@]}"; ok=(); fi
    for i in "${ok[@]}"; do
        echo; log "========== ${T_SHOW[$i]} =========="
        if run_on "$i"; then results+=("完成    ${T_SHOW[$i]}"); else results+=("失敗    ${T_SHOW[$i]}"); failed=1; fi
    done
    echo; log "結果"
    for i in "${results[@]}"; do echo "  $i"; done
    for i in "${bad[@]}";     do echo "  跳過    $i"; done
    echo "NAS 上的紀錄:Syslog 伺服器 → Syslog 檢視器,或共用資料夾裡的 messages 檔"
    if [ "$check" = batch_result ]; then batch_finish "${args[@]}"; exit; fi
    [ "$failed" -eq 0 ] && [ ${#bad[@]} -eq 0 ] || exit 1
}

parse_opts() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --nas)    NAS_ARG="${2:?}"; shift 2 ;;
            --port)   PORT="${2:?}"; shift 2 ;;
            --timezone) TZONE="${2:?}"; shift 2 ;;
            --host)   IFS=',' read -ra _h <<< "${2:?}"; ARG_HOSTS+=("${_h[@]}"); shift 2 ;;
            --hosts-file) HOST_FILES+=("${2:?}"); shift 2 ;;
            --jobs)   [[ "${2:-}" =~ ^([1-9]|[1-4][0-9]|50)$ ]] || die "--jobs 要給 1 到 50"; JOBS="$2"; shift 2 ;;
            --yes|-y) ASSUME_YES=1; shift ;;
            *) die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    [ -n "$NAS_ARG" ] || NAS_ARG="$CFG_NAS"
    [ -n "$PORT" ]    || PORT="$CFG_PORT"
    [ -n "$TZONE" ]   || TZONE="${CFG_TIMEZONE:-none}"
    if [ ${#HOST_FILES[@]} -gt 0 ]; then source "$BATCH"; batch_hosts_files ARG_HOSTS "${HOST_FILES[@]}"; fi
    if [ ${#ARG_HOSTS[@]} -eq 0 ] && [ -n "$CFG_HOSTS" ]; then IFS=',' read -ra ARG_HOSTS <<< "$CFG_HOSTS"; fi
    [ "$CFG_YES" != "1" ] || ASSUME_YES=1
}

main() {
    local cmd="${1:-}"
    case "$cmd" in
        -h|--help|help) usage 0 ;;
        check)          check_tool; return ;;
        here)           shift; parse_opts "$@"
                        [ -n "$NAS_ARG" ] || die "需要 --nas"
                        set_nas "$NAS_ARG" || die "--nas 不正確:$NAS_ARG"
                        install_here; return ;;
    esac
    parse_opts "$@"
    remote_main
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
