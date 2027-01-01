#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
設定互動式 Bash 的歷史紀錄時間與主機檔案異動稽核。

用法(在目標機器上執行)
  sudo bash host-audit.sh here [--no-forward]
  sudo bash host-audit.sh check
  sudo bash host-audit.sh refresh
  sudo bash host-audit.sh remove

  --no-forward   只在本機記錄稽核事件,暫不轉送到 NAS
  refresh        新增或刪除本機帳號後更新稽核規則,不動轉送與歷史紀錄;沒有規則檔時不做事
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
STOP_LINE="$(cat <<'CONF'
if ($programname == "audispd" or $programname == "audisp-syslog") and not (re_match($msg, "type=(SYSCALL|PATH|CWD|PROCTITLE|CONFIG_CHANGE|DAEMON_[A-Z_]+) ") and not re_match($msg, "^ ?type=SYSCALL .* key=\"?[(]null[)]\"? ?\$")) then stop
CONF
)"

apt_q() {
    if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 \
         apt-get -y -q "$@" </dev/null >>"$APT_LOG" 2>&1; then
        tail -n 20 "$APT_LOG" >&2
        die "apt-get $* 失敗,完整記錄在 $APT_LOG"
    fi
}

install_history() {
    local content
    content="$(cat <<'PROFILE'
if [ -n "${BASH_VERSION:-}" ]; then
    case $- in
        *i*)
            HISTTIMEFORMAT='%F %T '
            shopt -s histappend
            __nas_hook='__nas_rc=$?; history -a; case $- in *e*) ;; *) (exit "$__nas_rc") ;; esac'
            if eval '(( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1) ))' &&
                [[ "$(declare -p PROMPT_COMMAND 2>/dev/null)" == "declare -a"* ]]; then
                eval 'for __nas_cmd in "${PROMPT_COMMAND[@]}"; do
                    case "$__nas_cmd" in
                        *"history -a"*) __nas_hook=; break ;;
                    esac
                done
                if [ -n "$__nas_hook" ]; then PROMPT_COMMAND+=("$__nas_hook"); fi'
                unset __nas_cmd
            else
                case "${PROMPT_COMMAND:-}" in
                    *"history -a"*) ;;
                    *) PROMPT_COMMAND="${PROMPT_COMMAND:+$PROMPT_COMMAND
}$__nas_hook" ;;
                esac
            fi
            unset __nas_hook
            ;;
    esac
fi
PROFILE
)"
    if ! cmp -s "$PROFILE" <<< "$content"; then
        printf '%s\n' "$content" > "$PROFILE"
        chmod 644 "$PROFILE"
    fi
    if ! grep -Fxqs "$SOURCE_LINE" "$BASHRC"; then
        if [ -s "$BASHRC" ] && [ -n "$(tail -c 1 "$BASHRC")" ]; then printf '\n' >> "$BASHRC"; fi
        printf '%s\n' "$SOURCE_LINE" >> "$BASHRC"
    fi
}

watch_paths() {
    local key="$1" path resolved
    shift
    for path; do
        if [ "$key" = crit ] || { [ "$key" = critdir ] && [ -d "$path" ]; }; then
            [ -e "$path" ] || [ -d "${path%/*}" ] || continue
            resolved="$(readlink -f "$path")" || continue
            [ -d "${resolved%/*}" ] || continue
            printf '%s\n' "-w $resolved -p wa -k crit-$resolved"
        elif [ -e "$path" ]; then
            printf '%s\n' "-w $(readlink -f "$path") -p wa -k $key"
        fi
    done
}

render_rules() {
    render_all_rules | awk '$1 != "-w" || !seen[$2]++'
}

render_all_rules() {
    echo '-b 8192'
    echo '-a always,exclude -F msgtype=BPF'
    echo '-i'
    local name uid home shell
    watch_paths crit /etc/{sudoers,passwd,shadow,group,gshadow,ssh/sshd_config,nsswitch.conf,nftables.conf}
    watch_paths critdir /etc/{sudoers.d,ssh/sshd_config.d,pam.d,sssd,nftables.d,audit}
    while IFS=: read -r name _ uid _ _ home shell; do
        if [[ "$name" = root || ( "$uid" -ge 1000 && "${shell##*/}" != nologin && "${shell##*/}" != false ) ]]; then
            watch_paths crit "$home/.ssh/authorized_keys"
        fi
    done < /etc/passwd
    watch_paths systemd-change /etc/systemd /lib/systemd/system
    watch_paths cron-change /etc/crontab /etc/cron.{d,daily,hourly,weekly,monthly} /var/spool/cron
    watch_paths etc-change /etc
}

check_watches() {
    local loaded watches flag path key
    loaded="$(auditctl -l 2>/dev/null)" || die "auditctl -l 讀不到核心稽核規則"
    watches="$(awk '{
        path=key=""
        for (i=1; i<=NF; i++) {
            if ($i=="-w") path=$(i+1)
            if ($i ~ /^(path|dir)=/) path=substr($i,index($i,"=")+1)
            if ($i=="-k") key=$(i+1)
            if ($i ~ /^key=/) key=substr($i,5)
        }
        sub(/\/$/, "", path)
        if (path && key) print key, path
    }' <<< "$loaded")"
    while read -r flag path _ _ _ key; do
        [ "$flag" = -w ] || continue
        grep -Fxq -- "$key ${path%/}" <<< "$watches" || die "核心稽核規則缺少 $key $path"
    done <<< "$1"
    grep -Eq -- 'msgtype=BPF' <<< "$loaded" || die "核心稽核規則缺少 BPF 排除規則"
}

rules_loaded() { ( check_watches "$1" ) >/dev/null 2>&1; }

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

render_filter() {
    local destination
    destination="$(sed -nE 's/^[[:space:]]*action\(type="omfwd" (target="[^"]+" port="[0-9]+").*/\1/p' /etc/rsyslog.d/90-nas-syslog.conf 2>/dev/null)" || destination=''
    if [[ -z "$destination" || "$destination" == *$'\n'* ]]; then
        [ "$1" = no ] || return 1
        printf '%s\n' "$STOP_LINE"
        return 0
    fi
    cat <<'CONF'
template(name="nas-crit-change" type="string"
    string="<83>%TIMESTAMP% %HOSTNAME% nas-crit-change: %HOSTNAME%: critical file changed: %$!path% by %$!user% (%$!comm%); further changes on this host within 5 min are logged only")
if ($programname == "audispd" or $programname == "audisp-syslog")
    and re_match($msg, "^ ?type=SYSCALL ")
    and re_match($msg, " success=yes ")
    and re_match($msg, " key=\"?crit-")
    and not re_match($msg, " ppid=1 .* auid=(unset|4294967295|-1) .* exe=\"?/usr/(bin|lib/cargo/bin/coreutils)/ch(own|mod)\"? (.* )?key=\"?crit-/etc/sssd([\"[:space:]]|\$)") then {
    set $!path = re_extract($msg, " key=\"?crit-([^\" ]+)", 0, 1, "");
    set $!user = re_extract($msg, " auid=([^ ]+)", 0, 1, "");
    if ($!user == "" or $!user == "unset" or $!user == "4294967295" or $!user == "-1") then {
        set $!user = re_extract($msg, " uid=([^ ]+)", 0, 1, "");
    }
    set $!user = re_extract($!user, "^unknown[(]([0-9]+)[)]\$", 0, 1, $!user);
    if ($!user == "") then {
        set $!user = "unknown user";
    } else if (re_match($!user, "^[0-9]+\$")) then {
        set $!user = "uid " & $!user;
    }
    set $!comm = re_extract($msg, " comm=\"?([^\" ]+)", 0, 1, "");
CONF
    printf '    action(type="omfwd" %s protocol="tcp" template="nas-crit-change"\n' "$destination"
    cat <<'CONF'
           action.execOnlyOnceEveryInterval="300"
           queue.type="LinkedList" queue.filename="nas-crit-change"
           queue.saveOnShutdown="on" action.resumeRetryCount="-1")
}
if ($programname == "audispd" or $programname == "audisp-syslog") and $syslogfacility-text == "authpriv"
    and re_match($msg, "^ ?type=(SYSCALL|CWD|PATH|PROCTITLE) ") then {
    set $.nas_event = re_extract($msg, "msg=audit[(]([^)]+)[)]", 0, 1, "");
    if (re_match($msg, "^ ?type=SYSCALL ")) then {
        set $/nas_audit_skip = "";
        if (not re_match($msg, " (exe|subj|key)=.* exe=")
            and ((re_match($msg, "^ ?type=SYSCALL msg=audit[(][^)]*[)] ?: arch=[^ ]+ syscall=[^ ]+ success=(yes|no exit=(ENOENT|ENOTDIR|ENOTEMPTY)[(])")
                    and re_match($msg, " exe=\"?/usr/bin/dpkg\"? subj=unconfined key=\"?etc-change\"? ?\$"))
                or re_match($msg, " exe=\"?(/usr/lib/openssh/sshd-session|/usr/sbin/sshd)\"? subj=unconfined key=[(]null[)] ?\$")
                or (re_match($msg, " exe=\"?/[^ ]*/(xtables-nft-multi|xtables-legacy-multi|nft|dockerd)\"? subj=(rootlesskit|runc) key=[(]null[)] ?\$")
                    and re_match($msg, " auid=[^ ]+ uid=[^ ]+ .* euid=[^ ]+ suid=[^ ]+ fsuid=[^ ]+ ")
                    and not re_match($msg, " (uid|euid|suid|fsuid)=(root|0|unset) ")))) then {
            set $/nas_audit_skip = $.nas_event;
            stop
        } else if (re_match($msg, " key=\"?[(]null[)]\"? ?\$")) then {
            set $/nas_audit_keep_null = $.nas_event;
        } else {
            set $/nas_audit_keep = $.nas_event;
        }
    }
    if ($.nas_event != "" and $/nas_audit_skip == $.nas_event and $/nas_audit_keep != $.nas_event
        and $/nas_audit_keep_null != $.nas_event) then {
        if (re_match($msg, "^ ?type=PROCTITLE ")) then {
            set $/nas_audit_skip = "";
        }
        stop
    }
}
CONF
    [ "$1" = no ] || cat <<'CONF'
module(load="imfile")
template(name="nas-package" type="string" string="<86>%TIMESTAMP:::date-rfc3339% %HOSTNAME% %syslogtag% %msg%")
input(type="imfile" File="/var/log/dpkg.log" Tag="dpkg:" ruleset="nas-package" freshStartTail="on")
input(type="imfile" File="/var/log/apt/history.log" Tag="apt:" ruleset="nas-package" freshStartTail="on")
CONF
    [ "$1" = no ] || cat <<CONF
ruleset(name="nas-package") {
    if (re_match(\$msg, "^([0-9-]+ [0-9:]+ (install|upgrade|remove|purge) |(Commandline|Requested-By): )")) then {
        action(type="omfwd" $destination protocol="tcp" template="nas-package"
               queue.type="LinkedList" queue.filename="nas-package" queue.maxDiskSpace="20m"
               queue.saveOnShutdown="on" action.resumeRetryCount="-1")
    }
}
CONF
    printf '%s\n' "$STOP_LINE"
}

install_filter() {
    local old='' content validate=yes
    mkdir -p /etc/rsyslog.d
    if ! command -v rsyslogd >/dev/null; then
        validate=no
        log "未安裝 rsyslogd，裝好後重跑 host-audit.sh here"
    fi
    if ! content="$(render_filter "$1")"; then
        [ "$validate" = no ] || die "讀不到 NAS syslog 目的地或連接埠"
        content="$(render_filter no)"
    fi
    if cmp -s "$FILTER" <<< "$content"; then
        return 0
    fi
    if [ "$validate" = yes ] && [ -f "$FILTER" ]; then
        old="$(mktemp)"
        cp -a "$FILTER" "$old"
    fi
    printf '%s\n' "$content" > "$FILTER"
    chmod 644 "$FILTER"
    [ "$validate" = yes ] || return 0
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
    local active="$1" content
    [ -f "$PLUGIN" ] || die "找不到 audisp-syslog 設定檔 $PLUGIN"
    [ -e /etc/audit/syslog.conf.bak-nas ] || cp -a "$PLUGIN" /etc/audit/syslog.conf.bak-nas
    local args='LOG_INFO LOG_AUTHPRIV'
    if [[ "$(auditctl -v 2>/dev/null)" =~ version[[:space:]]+([0-9]+) ]]; then
        if [ "${BASH_REMATCH[1]}" -ge 4 ]; then
            args+=' interpret'
        elif [ "${BASH_REMATCH[1]}" -eq 3 ]; then
            args='LOG_AUTHPRIV interpret'
        fi
    fi
    content="$(
        sed -E '/^[[:space:]]*(active|args)[[:space:]]*=/d' "$PLUGIN"
        printf 'active = %s\nargs = %s\n' "$active" "$args"
    )"
    plugin_changed=no
    if ! cmp -s "$PLUGIN" <<< "$content"; then
        printf '%s\n' "$content" > "$PLUGIN"
        plugin_changed=yes
    fi
}

restart_auditd() {
    systemctl restart auditd 2>/dev/null || service auditd restart || \
        auditctl --signal reload || die "無法重新載入 auditd 設定"
}

here() {
    local cmdline status rules plugin_changed reload=no
    cmdline="$(cat /proc/cmdline)"
    if [[ "$cmdline" =~ (^|[[:space:]])(audit=(0|off))([[:space:]]|$) ]]; then
        die "核心不支援稽核(${BASH_REMATCH[2]})"
    fi
    if ! command -v auditctl >/dev/null || { [ ! -x /usr/sbin/audisp-syslog ] && [ ! -x /sbin/audisp-syslog ]; }; then
        log "安裝 auditd"
        apt_q update
        apt_q install auditd
        if [ ! -x /usr/sbin/audisp-syslog ] && [ ! -x /sbin/audisp-syslog ]; then
            apt_q install audispd-plugins
        fi
    fi
    local attempt
    for attempt in 1 2; do
        status="$(auditctl -s 2>/dev/null)" || die "核心不支援稽核或無法讀取狀態(auditctl -s)"
        grep -Eq '^enabled[[:space:]]+[12]([[:space:]]|$)' <<< "$status" && break
        [ "$attempt" = 1 ] || die "核心不支援稽核或尚未啟用"
        systemctl enable --now auditd || true
    done
    find_plugin
    install_filter "$1"
    configure_plugin "$1"
    mkdir -p /etc/audit/rules.d
    rules="$(render_rules)"
    if ! cmp -s "$RULES" <<< "$rules"; then
        if [ -f "$RULES" ]; then reload=yes; fi
        printf '%s\n' "$rules" > "$RULES"
    fi
    mkdir -p "$(dirname "$DROPIN")"
    [ "$(cat "$DROPIN" 2>/dev/null)" = $'[Service]\nKillMode=mixed' ] || printf '[Service]\nKillMode=mixed\n' > "$DROPIN"
    systemctl daemon-reload
    systemctl enable --now auditd
    if [ "$plugin_changed" = yes ] || ! rules_loaded "$rules"; then restart_auditd; fi
    settle_rules
    if [ "$reload" = yes ] || ! rules_loaded "$rules"; then
        augenrules --load || die "載入稽核規則失敗"
    fi
    check_watches "$rules"
    install_history
    log "已設定主機稽核與 Bash 歷史紀錄(syslog 轉送 $1)"
}

refresh() {
    local rules
    if [ ! -f "$RULES" ]; then log "沒有稽核規則檔,不用更新"; return 0; fi
    rules="$(render_rules)"
    if cmp -s "$RULES" <<< "$rules" && rules_loaded "$rules"; then log "稽核規則沒有變動"; return 0; fi
    printf '%s\n' "$rules" > "$RULES"
    augenrules --load || die "載入稽核規則失敗"
    check_watches "$rules"
    log "已更新稽核規則"
}

check() {
    local content rules
    systemctl is-active --quiet auditd 2>/dev/null || die "auditd 沒有在執行"
    rules="$(render_rules)"
    cmp -s "$RULES" <<< "$rules" || die "$RULES 和目前應有的內容不同，請重跑 host-audit.sh here"
    check_watches "$rules"
    find_plugin
    grep -Eqs '^[[:space:]]*active[[:space:]]*=[[:space:]]*yes[[:space:]]*$' "$PLUGIN" || die "稽核轉送未啟用"
    pgrep -x audisp-syslog >/dev/null 2>&1 || die "audisp-syslog 沒有在執行"
    [ -f "$DROPIN" ] || die "缺少 $DROPIN"
    [ -f "$FILTER" ] || die "缺少 $FILTER"
    content="$(render_filter yes)" || die "讀不到 NAS syslog 目的地或連接埠"
    cmp -s "$FILTER" <<< "$content" || die "$FILTER 和目前版本不同，請重跑 host-audit.sh here"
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
    find_plugin
    if [ -f "$PLUGIN" ]; then
        configure_plugin no
        if systemctl is-active --quiet auditd; then restart_auditd; settle_rules; fi
    fi
    rm -f "$DROPIN"
    systemctl daemon-reload
    if [ -f "$FILTER" ]; then
        rm -f "$FILTER"
        if command -v rsyslogd >/dev/null; then systemctl restart rsyslog; fi
    fi
    if auditctl -l 2>/dev/null | grep -Eq -- '(-k[[:space:]]+|key=)(crit-|(sudoers|sshd|account|systemd|cron|etc)-change)'; then
        augenrules --load || die "重新載入稽核規則失敗"
    fi
    log "已移除主機稽核設定"
}

case "${1:-}" in
    -h|--help|help) usage 0 ;;
    here|check|refresh|remove) ;;
    *) usage ;;
esac
[ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
case "$1" in
    here)
        if [ "$#" -eq 1 ]; then here yes
        elif [ "$#" -eq 2 ] && [ "$2" = --no-forward ]; then here no
        else usage; fi ;;
    check|refresh|remove) [ "$#" -eq 1 ] || usage; "$1" ;;
esac
