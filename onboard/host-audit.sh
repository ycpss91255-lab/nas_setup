#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
設定互動式 Bash 的歷史紀錄時間與主機檔案異動稽核。

用法(在目標機器上執行)
  sudo bash host-audit.sh here [--no-forward]
  sudo bash host-audit.sh check
  sudo bash host-audit.sh remove

  --no-forward   只在本機記錄稽核事件,暫不轉送到 NAS
  remove         移除本腳本的規則和歷史紀錄設定,停用轉送,保留套件
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

APT_LOG=/var/log/host-audit-apt.log
RULES=/etc/audit/rules.d/50-nas-audit.rules
PROFILE=/etc/profile.d/nas-history.sh
BASHRC=/etc/bash.bashrc
SOURCE_LINE=". $PROFILE"
PLUGIN=/etc/audit/plugins.d/syslog.conf
DROPIN=/etc/systemd/system/auditd.service.d/nas-killmode.conf
FILTER=/etc/rsyslog.d/40-nas-audit-filter.conf

apt_q() {
    if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 \
         apt-get -y -q "$@" </dev/null >>"$APT_LOG" 2>&1; then
        tail -n 20 "$APT_LOG" >&2
        die "apt-get $* 失敗,完整記錄在 $APT_LOG"
    fi
}

install_history() {
    cat > "$PROFILE" <<'PROFILE'
if [ -n "${BASH_VERSION:-}" ]; then
    case $- in
        *i*)
            HISTTIMEFORMAT='%F %T '
            shopt -s histappend
            case "${PROMPT_COMMAND:-}" in
                *"history -a"*) ;;
                *) PROMPT_COMMAND="${PROMPT_COMMAND:+$PROMPT_COMMAND
}history -a" ;;
            esac
            ;;
    esac
fi
PROFILE
    chmod 644 "$PROFILE"
    if ! grep -Fxqs "$SOURCE_LINE" "$BASHRC"; then
        if [ -s "$BASHRC" ] && [ -n "$(tail -c 1 "$BASHRC")" ]; then printf '\n' >> "$BASHRC"; fi
        printf '%s\n' "$SOURCE_LINE" >> "$BASHRC"
    fi
}

watch_paths() {
    local key="$1" path
    shift
    for path; do
        [ -e "$path" ] || continue
        printf '%s\n' "-w $(readlink -f "$path") -p wa -k $key"
    done
}

render_rules() {
    echo '-b 8192'
    echo '-a always,exclude -F msgtype=BPF'
    watch_paths sudoers-change /etc/sudoers /etc/sudoers.d
    watch_paths sshd-change /etc/ssh/sshd_config /etc/ssh/sshd_config.d
    watch_paths account-change /etc/passwd /etc/shadow /etc/group /etc/gshadow
    watch_paths systemd-change /etc/systemd /lib/systemd/system
    watch_paths cron-change /etc/crontab /etc/cron.{d,daily,hourly,weekly,monthly} /var/spool/cron
    watch_paths etc-change /etc
}

check_keys() {
    local loaded key
    loaded="$(auditctl -l 2>/dev/null)" || die "auditctl -l 讀不到核心稽核規則"
    while read -r key; do
        grep -Eq -- "(^|[[:space:]])(-k[[:space:]]+|key=)$key([[:space:]]|$)" <<< "$loaded" \
            || die "核心稽核規則缺少 $key"
    done < <(render_rules | awk '$1=="-w" && !seen[$NF]++ {print $NF}')
    grep -Eq -- 'msgtype=BPF' <<< "$loaded" || die "核心稽核規則缺少 BPF 排除規則"
}

rules_loaded() { ( check_keys ) >/dev/null 2>&1; }

settle_rules() {
    local _
    for _ in $(seq 30); do
        [ "$(systemctl show -p ActiveState --value audit-rules 2>/dev/null)" = activating ] || return 0
        sleep 1
    done
}

find_plugin() {
    if [ ! -f "$PLUGIN" ] && [ -f /etc/audisp/plugins.d/syslog.conf ]; then
        PLUGIN=/etc/audisp/plugins.d/syslog.conf
    fi
}

install_filter() {
    local old=''
    if ! command -v rsyslogd >/dev/null; then
        log "未安裝 rsyslogd,略過稽核轉送過濾設定"
        return 0
    fi
    mkdir -p /etc/rsyslog.d
    if [ -f "$FILTER" ]; then
        old="$(mktemp)"
        cp -a "$FILTER" "$old"
    fi
    cat > "$FILTER" <<'CONF'
if ($programname == "audispd" or $programname == "audisp-syslog") and not (re_match($msg, "type=(SYSCALL|PATH|CWD|PROCTITLE|CONFIG_CHANGE|DAEMON_[A-Z_]+) ") and not re_match($msg, "type=SYSCALL .*key=\"?\\(null\\)")) then stop
CONF
    chmod 644 "$FILTER"
    if ! rsyslogd -N1; then
        if [ -n "$old" ]; then
            cp -a "$old" "$FILTER"
            rm -f "$old"
        else
            rm -f "$FILTER"
        fi
        die "rsyslog 設定檢查失敗,已還原"
    fi
    [ -z "$old" ] || rm -f "$old"
    systemctl restart rsyslog
}

configure_plugin() {
    local active="$1"
    [ -f "$PLUGIN" ] || die "找不到 audisp-syslog 設定檔 $PLUGIN"
    [ -e /etc/audit/syslog.conf.bak-nas ] || cp -a "$PLUGIN" /etc/audit/syslog.conf.bak-nas
    sed -i -E '/^[[:space:]]*(active|args)[[:space:]]*=/d' "$PLUGIN"
    local args='LOG_INFO LOG_AUTHPRIV'
    [[ "$(auditctl -v 2>/dev/null)" =~ version[[:space:]]+([0-9]+) ]] && [ "${BASH_REMATCH[1]}" -ge 4 ] && args+=' interpret'
    printf 'active = %s\nargs = %s\n' "$active" "$args" >> "$PLUGIN"
}

restart_auditd() {
    systemctl restart auditd 2>/dev/null || service auditd restart || \
        auditctl --signal reload || die "無法重新載入 auditd 設定"
}

here() {
    local cmdline status
    cmdline="$(cat /proc/cmdline)"
    [[ ! "$cmdline" =~ (^|[[:space:]])audit=0([[:space:]]|$) ]] || die "核心不支援稽核(audit=0)"
    if ! command -v auditctl >/dev/null || { [ ! -x /usr/sbin/audisp-syslog ] && [ ! -x /sbin/audisp-syslog ]; }; then
        log "安裝 auditd"
        apt_q update
        apt_q install auditd
        if [ ! -x /usr/sbin/audisp-syslog ] && [ ! -x /sbin/audisp-syslog ]; then
            apt_q install audispd-plugins
        fi
    fi
    status="$(auditctl -s 2>/dev/null)" || die "核心不支援稽核或無法讀取狀態(auditctl -s)"
    grep -Eq '^enabled[[:space:]]+[12]([[:space:]]|$)' <<< "$status" || die "核心不支援稽核或尚未啟用"
    find_plugin
    install_filter
    configure_plugin "$1"
    mkdir -p /etc/audit/rules.d
    render_rules > "$RULES"
    mkdir -p "$(dirname "$DROPIN")"
    printf '[Service]\nKillMode=mixed\n' > "$DROPIN"
    systemctl daemon-reload
    systemctl enable --now auditd
    restart_auditd
    settle_rules
    rules_loaded || augenrules --load || die "載入稽核規則失敗"
    check_keys
    install_history
    log "已設定主機稽核與 Bash 歷史紀錄(syslog 轉送 $1)"
}

check() {
    systemctl is-active --quiet auditd 2>/dev/null || die "auditd 沒有在執行"
    check_keys
    find_plugin
    grep -Eqs '^[[:space:]]*active[[:space:]]*=[[:space:]]*yes[[:space:]]*$' "$PLUGIN" || die "稽核轉送未啟用"
    pgrep -x audisp-syslog >/dev/null 2>&1 || die "audisp-syslog 沒有在執行"
    [ -f "$DROPIN" ] || die "缺少 $DROPIN"
    [ -f "$FILTER" ] || die "缺少 $FILTER"
    [ -f "$PROFILE" ] || die "缺少 $PROFILE"
    grep -Fxqs "$SOURCE_LINE" "$BASHRC" || die "$BASHRC 缺少 Bash 歷史紀錄設定"
    echo "主機稽核規則、syslog 轉送與 Bash 歷史紀錄設定正常"
}

remove() {
    if [ -f "$BASHRC" ]; then
        sed -i '\|^\. /etc/profile\.d/nas-history\.sh$|d' "$BASHRC"
    fi
    rm -f "$PROFILE"
    rm -f "$RULES"
    rm -f "$DROPIN"
    systemctl daemon-reload
    find_plugin
    if [ -f "$PLUGIN" ]; then
        configure_plugin no
        if systemctl is-active --quiet auditd; then restart_auditd; settle_rules; fi
    fi
    if [ -f "$FILTER" ]; then
        rm -f "$FILTER"
        if command -v rsyslogd >/dev/null; then systemctl restart rsyslog; fi
    fi
    if auditctl -l 2>/dev/null | grep -Eq -- '-k (sudoers|sshd|account|systemd|cron|etc)-change'; then
        augenrules --load || die "重新載入稽核規則失敗"
    fi
    log "已移除主機稽核設定"
}

case "${1:-}" in
    -h|--help|help) usage 0 ;;
    here|check|remove) ;;
    *) usage ;;
esac
[ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
case "$1" in
    here)
        if [ "$#" -eq 1 ]; then here yes
        elif [ "$#" -eq 2 ] && [ "$2" = --no-forward ]; then here no
        else usage; fi ;;
    check|remove) [ "$#" -eq 1 ] || usage; "$1" ;;
esac
