#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
讓 sshd 記錄被拒絕的 SSH 公鑰。

用法:
  sudo bash sshd-log.sh here    套用設定，可重複執行
  bash sshd-log.sh check        只檢查檔案與實際記錄等級
  sudo bash sshd-log.sh remove  移除設定
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

CONFIG=/etc/ssh/sshd_config
DROP=/etc/ssh/sshd_config.d/10-sshd-log.conf
FILTER=/etc/rsyslog.d/10-sshd-log.conf
SSHD="$(command -v sshd || echo /usr/sbin/sshd)"
RSYSLOGD="$(command -v rsyslogd || true)"

content() {
    if [ "$1" = "$DROP" ]; then
        echo 'LogLevel VERBOSE'
    else
        cat <<'RULE'
if ($programname == "sshd" or $programname == "sshd-session") and
   $syslogseverity >= 6 and
   re_match($msg, "^ ?(Connection from |Accepted key |Postponed publickey|User child is on pid |Starting session: |Close session: |Transferred: |srclimit_penalise: )") then stop
RULE
    fi
}

matches() { [ -f "$1" ] && content "$1" | cmp -s - "$1"; }

effective() {
    local settings source
    if ! settings="$("$SSHD" -T)"; then
        echo "sshd -T 檢查失敗，請用 root 執行檢查" >&2
        return 1
    fi
    grep -iqx 'loglevel verbose' <<< "$settings" && return 0
    source="$("$SSHD" -ddd -T 2>&1 | awk 'tolower($0) ~ / setting loglevel / && !found {print $2; found=1}')"
    echo "LogLevel 不是 VERBOSE，請檢查先設定 LogLevel 的位置 ${source:-$CONFIG}" >&2
    return 1
}

reload_ssh() {
    if systemctl is-active --quiet ssh.socket && ! systemctl is-active --quiet ssh && ! systemctl is-active --quiet sshd; then
        log "ssh.socket 等待連線，略過重新載入"
        return 0
    fi
    systemctl reload ssh 2>/dev/null || systemctl reload sshd
}

restore_file() {
    if [ -n "$2" ]; then mv -f "$2" "$1"; else rm -f "$1"; fi
    log "已還原 $1"
}

change() {
    local file="$1" prev="" tmp
    if [ "$ACTION" = remove ]; then
        [ -e "$file" ] || return 0
    elif matches "$file"; then
        log "$file 已經正確"
        if [ "$file" = "$DROP" ]; then
            effective || die "sshd 設定沒有生效"
            [ "$(stat -c %a "$file")" = 644 ] || chmod 644 "$file"
        fi
        return 0
    fi

    if [ -e "$file" ]; then
        prev="$(mktemp "$file.prev.XXXXXX")"
        cp -a "$file" "$prev"
    fi
    if [ "$ACTION" = remove ]; then
        log "移除 $file"
        rm -f "$file"
    else
        log "寫入 $file"
        mkdir -p "${file%/*}"
        tmp="$(mktemp "$file.XXXXXX")"
        if ! { content "$file" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$file"; }; then
            rm -f "$tmp" "${prev:-}"
            die "無法寫入 $file"
        fi
    fi

    if [ "$file" = "$DROP" ]; then
        if ! "$SSHD" -t; then
            restore_file "$file" "$prev"
            die "sshd -t 檢查失敗，沒有重新載入 sshd"
        fi
        if ! reload_ssh; then
            restore_file "$file" "$prev"
            die "無法重新載入 sshd"
        fi
        if [ "$ACTION" = here ] && ! effective; then
            restore_file "$file" "$prev"
            reload_ssh
            die "sshd 設定沒有生效"
        fi
    elif [ -n "$RSYSLOGD" ]; then
        if ! "$RSYSLOGD" -N1; then
            restore_file "$file" "$prev"
            die "rsyslogd -N1 檢查失敗，沒有重啟 rsyslog"
        fi
        if ! systemctl restart rsyslog; then
            restore_file "$file" "$prev"
            systemctl restart rsyslog || log "還原後仍無法啟動 rsyslog，請手動檢查"
            die "無法重啟 rsyslog"
        fi
    fi
    if [ -n "$prev" ]; then rm -f "$prev"; fi
}

[ "$#" -eq 1 ] || usage
ACTION="$1"
case "$ACTION" in
    --help) usage 0 ;;
    check)
        matches "$DROP" || die "$DROP 內容不正確"
        effective || exit 1
        [ -z "$RSYSLOGD" ] || matches "$FILTER" || die "$FILTER 內容不正確"
        log "sshd 記錄設定正確"
        ;;
    here)
        [ "$EUID" -eq 0 ] || die "請用 root 執行"
        grep -Eiq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$CONFIG" \
            || die "$CONFIG 沒有 Include /etc/ssh/sshd_config.d/*.conf"
        "$SSHD" -t || die "目前 sshd -t 檢查失敗，沒有修改設定"
        if [ -n "$RSYSLOGD" ]; then change "$FILTER"; else log "找不到 rsyslogd，略過訊息過濾"; fi
        change "$DROP"
        ;;
    remove)
        [ "$EUID" -eq 0 ] || die "請用 root 執行"
        change "$DROP"
        change "$FILTER"
        ;;
    *) usage ;;
esac
