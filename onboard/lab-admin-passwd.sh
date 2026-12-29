#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
輪換多台主機上管理帳號的 sudo 密碼(一次一台,失敗就停)。

用法:
  bash onboard/lab-admin-passwd.sh [--user NAME] [--dry-run] HOST...
  bash onboard/lab-admin-passwd.sh [--user NAME] [--dry-run] --hosts-file FILE

  HOST              ssh 設定裡的主機名稱(~/.ssh/config 的 HostName、ProxyJump 等照用,用 ssh-agent 或設定檔的 key 登入)
  --hosts-file FILE 一行一台;空行與 # 開頭的行略過
  --user NAME       要改密碼的帳號,也是 ssh 登入的帳號(預設 lab-admin)
  --dry-run         只檢查每台能用 key 登入、目前的密碼能 sudo、不是 NOPASSWD;不改密碼,不問新密碼
  -h, --help        顯示這個說明

密碼從終端機(/dev/tty)讀,不顯示:目前的密碼問一次,新密碼問兩次。
密碼只經過 ssh 的 stdin,不會出現在命令列參數、環境變數、遠端指令字串或檔案。

每台主機的流程:
  1. 開一條 ssh 連線,用目前的密碼 sudo -S 起一個 root shell 並保留著(先記下目前的密碼 hash)
  2. 在這個 root shell 裡用 chpasswd 從 stdin 設定新密碼
  3. 另外開新的 ssh 連線,確認新密碼可以 sudo、目前的密碼不行(各試一次)
  4. 兩項都通過才關掉保留的連線;任何一項沒過、或連線中斷,保留的 root shell 會把舊的 hash 寫回去
  第一台失敗就停下,列出已完成、失敗、未處理的主機;未處理的主機修好後只要對它們重跑。

注意:
  - 不會用 sudo -n 探測(會觸發告警信)。
  - 帳號是 NOPASSWD: ALL 時不改(無法確認舊密碼失效),直接停下。
  - 驗證「目前的密碼已經不能 sudo」那一次會在主機留下一筆 sudo 密碼錯誤紀錄。

結束碼:0 全部完成;1 有主機失敗或參數錯誤。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

USER_NAME="lab-admin"; DRY=0; HOSTS_FILE=""; TIMEOUT=30
HOSTS=(); DONE=(); FAILED=""
OLD_PW=""; NEW_PW=""
SSH_BASE=(ssh -T -o BatchMode=yes -o ConnectTimeout=10 -o ControlMaster=no -o ControlPath=none -o ServerAliveInterval=15 -o ServerAliveCountMax=4)

ROOT_SH='u="$SUDO_USER"
[ -n "$u" ] && [ "$u" != root ] || { echo "LAP NOUSER"; exit 90; }
old="$(getent shadow "$u" | cut -d: -f2)"
case "$old" in ""|"!"*|"*"*) echo "LAP NOHASH"; exit 91 ;; esac
if sudo -l -U "$u" 2>/dev/null | grep -Eq "NOPASSWD: *ALL *$"; then echo "LAP NOPASSWD"; exit 92; fi
echo "LAP READY"
IFS= read -r n || exit 0
[ -n "$n" ] || exit 0
printf "%s:%s\n" "$u" "$n" | chpasswd || { n=""; echo "LAP CHFAIL"; exit 93; }
n=""
echo "LAP CHANGED"
IFS= read -r c || c=""
if [ "$c" = commit ]; then echo "LAP COMMITTED"; exit 0; fi
if printf "%s:%s\n" "$u" "$old" | chpasswd -e; then echo "LAP RESTORED"; else echo "LAP RESTOREFAIL"; fi
exit 94'
REMOTE_SESSION="exec 2>&1; sudo -k -S -p \"\" bash -c '${ROOT_SH}'"
REMOTE_VERIFY='IFS= read -r p; printf "%s\n" "$p" | sudo -k -S -p "" true >/dev/null 2>&1; r=$?; p=""; echo "SUDO_RC=$r"'

parse() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --user)       USER_NAME="${2:?缺少 --user 的值}"; shift 2 ;;
            --hosts-file) HOSTS_FILE="${2:?缺少 --hosts-file 的值}"; shift 2 ;;
            --dry-run)    DRY=1; shift ;;
            -h|--help)    usage 0 ;;
            -*)           die "不認得的參數:$1(請看 --help)" ;;
            *)            HOSTS+=("$1"); shift ;;
        esac
    done
    [[ "$USER_NAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "--user 不合規則:${USER_NAME:-<空白>}"
    if [ -n "$HOSTS_FILE" ]; then
        [ -r "$HOSTS_FILE" ] || die "讀不到 $HOSTS_FILE"
        local line
        while IFS= read -r line || [ -n "$line" ]; do
            line="${line%%#*}"
            line="${line//[[:space:]]/}"
            [ -n "$line" ] && HOSTS+=("$line")
        done < "$HOSTS_FILE"
    fi
    [ "${#HOSTS[@]}" -gt 0 ] || die "沒有指定主機(給 HOST... 或 --hosts-file)"
    local h
    for h in "${HOSTS[@]}"; do
        [[ "$h" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "主機名稱不合規則:$h"
    done
}

read_passwords() {
    local tty="${LAB_ADMIN_PASSWD_TTY:-/dev/tty}" fd again=""
    exec {fd}<"$tty" || die "需要在終端機上執行(讀不到 $tty)"
    IFS= read -rs -u "$fd" -p "${USER_NAME} 目前的密碼:" OLD_PW || :
    [ -t "$fd" ] && echo >&2
    if [ "$DRY" -eq 0 ]; then
        IFS= read -rs -u "$fd" -p "${USER_NAME} 的新密碼:" NEW_PW || :
        [ -t "$fd" ] && echo >&2
        IFS= read -rs -u "$fd" -p "再輸入一次新密碼:" again || :
        [ -t "$fd" ] && echo >&2
    fi
    exec {fd}<&-
    [ -n "$OLD_PW" ] || die "目前的密碼是空的"
    [ "$DRY" -eq 1 ] && return 0
    [ -n "$NEW_PW" ] || die "新密碼是空的"
    [ "$NEW_PW" = "$again" ] || die "兩次輸入的新密碼不一樣"
    [ "$NEW_PW" != "$OLD_PW" ] || die "新密碼和目前的密碼一樣"
}

LAP=""
expect_lap() {
    local line
    LAP="EOF"
    while IFS= read -r -t "$TIMEOUT" -u "${SESS[0]}" line; do
        case "$line" in
            "LAP "*) LAP="${line#LAP }"; return 0 ;;
            *"try again"*|*"incorrect password"*) LAP="BADPW"; return 0 ;;
            *) [ -n "$line" ] && printf '    遠端:%s\n' "$line" >&2 ;;
        esac
    done
    return 0
}

send() { printf '%s\n' "$1" >&"${SESS[1]}"; }

close_session() {
    local pid="${SESS_PID:-}"
    [ -n "${SESS[1]:-}" ] && eval "exec ${SESS[1]}>&-"
    if [ -n "$pid" ]; then wait "$pid" 2>/dev/null || true; fi
}

sudo_try() {
    local out
    out="$(printf '%s\n' "$2" | "${SSH_BASE[@]}" -l "$USER_NAME" "$1" "$REMOTE_VERIFY" 2>/dev/null)" || true
    case "$out" in
        *SUDO_RC=0*) echo ok ;;
        *SUDO_RC=*)  echo fail ;;
        *)           echo noconn ;;
    esac
}

reason_of() {
    case "$1" in
        BADPW)    echo "目前的密碼不能 sudo" ;;
        NOPASSWD) echo "${USER_NAME} 是 NOPASSWD: ALL,無法確認舊密碼失效,沒有改" ;;
        NOHASH)   echo "${USER_NAME} 目前沒有可用的密碼 hash" ;;
        NOUSER)   echo "sudo 後拿不到登入帳號" ;;
        CHFAIL)   echo "chpasswd 失敗,密碼沒有改" ;;
        EOF)      echo "連線失敗或逾時(用 key 登入不了,或目前的密碼不能 sudo)" ;;
        *)        echo "遠端回應不對:$1" ;;
    esac
}

one_host() {
    local h="$1" r_new r_old
    log "${h}:開保留的 session(目前的密碼 sudo)"
    coproc SESS { "${SSH_BASE[@]}" -l "$USER_NAME" "$h" "$REMOTE_SESSION" 2>&1; }
    send "$OLD_PW"
    expect_lap
    if [ "$LAP" != READY ]; then
        close_session; FAILED="${h}($(reason_of "$LAP"))"; return 1
    fi
    if [ "$DRY" -eq 1 ]; then
        close_session
        echo "  (dry-run) ${h}:key 登入、目前的密碼 sudo 都正常;不改密碼"
        return 0
    fi
    send "$NEW_PW"
    expect_lap
    if [ "$LAP" != CHANGED ]; then
        close_session; FAILED="${h}($(reason_of "$LAP"))"; return 1
    fi
    log "${h}:已設定新密碼,用新的連線驗證"
    r_new="$(sudo_try "$h" "$NEW_PW")"
    r_old="$(sudo_try "$h" "$OLD_PW")"
    if [ "$r_new" = ok ] && [ "$r_old" = fail ]; then
        send commit
        expect_lap
        close_session
        if [ "$LAP" = COMMITTED ]; then
            log "${h}:新密碼可以 sudo,目前的密碼已經不行;關閉保留的 session"
            return 0
        fi
        FAILED="${h}(確認後保留的 session 沒有回應 COMMITTED:${LAP};請手動確認密碼)"
        return 1
    fi
    send abort
    expect_lap
    close_session
    if [ "$LAP" = RESTORED ]; then
        FAILED="${h}(新連線驗證沒過:新密碼 ${r_new}、目前的密碼 ${r_old};已用保留的 session 還原舊密碼)"
    else
        FAILED="${h}(新連線驗證沒過:新密碼 ${r_new}、目前的密碼 ${r_old};還原舊密碼失敗:${LAP},請立刻手動處理)"
    fi
    return 1
}

summary() {
    local i="$1" rest=()
    rest=("${HOSTS[@]:$((i + 1))}")
    echo "已完成:${DONE[*]:-(無)}"
    echo "失敗:${FAILED}"
    echo "未處理:${rest[*]:-(無)}"
}

main() {
    parse "$@"
    read_passwords
    local i
    for i in "${!HOSTS[@]}"; do
        if one_host "${HOSTS[$i]}"; then
            DONE+=("${HOSTS[$i]}")
        else
            echo "錯誤:${FAILED}" >&2
            summary "$i"
            OLD_PW=""; NEW_PW=""
            exit 1
        fi
    done
    OLD_PW=""; NEW_PW=""
    if [ "$DRY" -eq 1 ]; then
        log "dry-run 完成,全部 ${#DONE[@]} 台都可以改:${DONE[*]}"
    else
        log "全部完成:${DONE[*]}"
    fi
}

main "$@"
