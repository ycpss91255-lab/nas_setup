#!/usr/bin/env bash
set +o xtrace +o allexport
set -euo pipefail

usage() {
    cat <<'TXT'
輪換多台主機上管理帳號的 sudo 密碼(先換一台,通過後再同時換其他台)。

用法:
  bash onboard/lab-admin-passwd.sh [--user NAME] [--dry-run] HOST...
  bash onboard/lab-admin-passwd.sh [--user NAME] [--dry-run] --hosts-file FILE

  HOST              ssh 設定裡的主機名稱(~/.ssh/config 的 HostName、ProxyJump 等照用,用 ssh-agent 或設定檔的 key 登入)
  --hosts-file FILE 一行一台;空行與 # 開頭的行略過
  --jobs N          同時處理的主機數上限,1 到 50,預設 5;換密碼時最多同時做一半的主機
  --user NAME       要改密碼的本機帳號,也是 ssh 登入的帳號(預設 lab-admin)
  --dry-run         只檢查每台能用 key 登入、目前的密碼能 sudo、是本機帳號、不是 NOPASSWD;不改密碼,不問新密碼
  -h, --help        顯示這個說明

密碼只從終端機(/dev/tty)讀,不顯示:目前的密碼問一次,新密碼問兩次。
密碼只經過 ssh 的 stdin,不會出現在命令列參數、環境變數、遠端指令字串或檔案。

每台主機的流程:
  1. 開一條 ssh 連線,確認 sudo 真的在要密碼後才送出目前的密碼,起一個 root shell 保留著(先記下目前的密碼 hash)
  2. 在這個 root shell 裡用 chpasswd 從 stdin 設定新密碼
  3. 另外開新的 ssh 連線,確認新密碼可以 sudo;通過後再確認目前的密碼被拒絕(各試一次)
  4. 兩項都通過才關掉保留的連線;任何一項沒過就把舊的 hash 寫回去。
     保留的連線中斷或 180 秒內沒有收到確認時,遠端也會自己寫回舊的 hash
  先做一台,通過後再同時做其他台。有一台失敗就不再開始下一台,已經開始的會做完;一開始就連不上的略過,繼續做其他台。
  最後列出已完成、失敗、未處理的主機,以及只重跑失敗與未處理主機的指令。

注意:
  - 不會用 sudo -n 探測(會觸發告警信)。
  - 帳號不需要密碼就能 sudo(NOPASSWD)時不改,直接停下。
  - 確認「目前的密碼已經不能 sudo」那一次會在主機留下一筆 sudo 密碼錯誤紀錄;有 pam_faillock 時算一次失敗。
  - 遠端登入 shell 要是 bash;主機開了 sudo 的 log_input 時不要用(新密碼會被記錄)。

結束碼:0 全部完成;1 有主機失敗或參數錯誤;130 被中斷。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

USER_NAME="lab-admin"; DRY=0; HOSTS_FILE=""; JOBS=5; WORKER=0; TIMEOUT=30; VERIFY_TIMEOUT=60
HOSTS=(); DONE=(); FAILED=""; CUR=-1; STAGE=""
declare +x OLD_PW="" NEW_PW=""
SIN=""; SOUT=""; SPID=""
SSH_BASE=(ssh -T -o BatchMode=yes -o ConnectTimeout=10 -o ControlMaster=no -o ControlPath=none -o ServerAliveInterval=15 -o ServerAliveCountMax=4)

ROOT_SH='trap "" PIPE HUP INT TERM
u="$SUDO_USER"
[ -n "$u" ] && [ "$u" != root ] || { echo "LAP NOUSER"; exit 90; }
if [ "$(grep -c "^${u}:" /etc/passwd)" != 1 ] || [ "$(grep -c "^${u}:" /etc/shadow)" != 1 ]; then echo "LAP NOTLOCAL"; exit 96; fi
cur() { grep "^${u}:" /etc/shadow | cut -d: -f2; }
old="$(cur)"
case "$old" in ""|"!"*|"*"*) echo "LAP NOHASH"; exit 91 ;; esac
if sudo -l -U "$u" 2>/dev/null | grep -Eq "NOPASSWD: *ALL *$"; then echo "LAP NOPASSWD"; exit 92; fi
echo "LAP READY"
[ "${1:-}" = change ] || exit 0
IFS= read -r -t 60 n || exit 0
[ -n "$n" ] || exit 0
restore() { printf "%s:%s\n" "$u" "$old" | chpasswd -e && [ "$(cur)" = "$old" ]; }
armed=1
onexit() { if [ "$armed" = 1 ]; then armed=0; restore; fi; }
trap onexit EXIT
if ! printf "%s:%s\n" "$u" "$n" | chpasswd; then n=""; echo "LAP CHFAIL"; exit 93; fi
n=""
echo "LAP CHANGED"
IFS= read -r -t 180 c || c=""
if [ "$c" = commit ]; then armed=0; echo "LAP COMMITTED"; exit 0; fi
armed=0
if restore; then echo "LAP RESTORED"; else echo "LAP RESTOREFAIL"; fi
exit 94'
ASK_PROMPT="LAP ASK"
remote_session() { printf 'exec 2>&1; LC_ALL=C sudo -k -S -p "%s\n" bash -c %q lap %s' "$ASK_PROMPT" "$ROOT_SH" "$1"; }
REMOTE_VERIFY='IFS= read -r p; e="$(printf "%s\n" "$p" | LC_ALL=C sudo -k -S -p "" true 2>&1 >/dev/null)"; r=$?; p=""
case "$e" in *"incorrect"*|*"try again"*|*"Authentication failed"*) b=1 ;; *) b=0 ;; esac
echo "SUDO_RC=$r BADPW=$b"'

parse() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --user)       USER_NAME="${2:?缺少 --user 的值}"; shift 2 ;;
            --hosts-file) HOSTS_FILE="${2:?缺少 --hosts-file 的值}"; shift 2 ;;
            --jobs)       JOBS="${2:?缺少 --jobs 的值}"; shift 2 ;;
            --dry-run)    DRY=1; shift ;;
            -h|--help)    usage 0 ;;
            -*)           die "不認得的參數:$1(請看 --help)" ;;
            *)            HOSTS+=("$1"); shift ;;
        esac
    done
    [[ "$JOBS" =~ ^([1-9]|[1-4][0-9]|50)$ ]] || die "--jobs 要給 1 到 50 的整數"
    [[ "$USER_NAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "--user 不合規則:${USER_NAME:-<空白>}"
    if [ -n "$HOSTS_FILE" ]; then
        [ -r "$HOSTS_FILE" ] || die "讀不到 $HOSTS_FILE"
        local line
        while IFS= read -r line || [ -n "$line" ]; do
            line="${line%%#*}"
            line="${line#"${line%%[![:space:]]*}"}"
            line="${line%"${line##*[![:space:]]}"}"
            [ -n "$line" ] || continue
            [[ "$line" != *[[:space:]]* ]] || die "$HOSTS_FILE 一行只能有一台主機:$line"
            HOSTS+=("$line")
        done < "$HOSTS_FILE"
    fi
    [ "${#HOSTS[@]}" -gt 0 ] || die "沒有指定主機(給 HOST... 或 --hosts-file)"
    local h
    local -A seen=()
    for h in "${HOSTS[@]}"; do
        [[ "$h" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "主機名稱不合規則:$h"
        [ -z "${seen[$h]:-}" ] || die "主機重複:$h"
        seen["$h"]=1
    done
}

ask() {
    local fd="$1" prompt="$2" __v=""
    IFS= read -rs -u "$fd" -p "$prompt" __v || { echo >&2; die "沒有讀到輸入"; }
    echo >&2
    printf -v "$3" '%s' "$__v"
    __v=""
}

read_passwords() {
    local fd
    local +x again=""
    [ -r /dev/tty ] && [ -w /dev/tty ] || die "需要在終端機上執行(讀不到 /dev/tty)"
    exec {fd}</dev/tty
    [ -t "$fd" ] || die "/dev/tty 不是終端機"
    ask "$fd" "${USER_NAME} 目前的密碼:" OLD_PW
    if [ "$DRY" -eq 0 ]; then
        ask "$fd" "${USER_NAME} 的新密碼:" NEW_PW
        ask "$fd" "再輸入一次新密碼:" again
    fi
    exec {fd}<&-
    [ -n "$OLD_PW" ] || die "目前的密碼是空的"
    [ "$DRY" -eq 1 ] && return 0
    [ -n "$NEW_PW" ] || die "新密碼是空的"
    [ "$NEW_PW" = "$again" ] || { again=""; die "兩次輸入的新密碼不一樣"; }
    again=""
    [ "$NEW_PW" != "$OLD_PW" ] || die "新密碼和目前的密碼一樣"
}

LAP=""
expect_lap() {
    local line left rc end=$((SECONDS + ${1:-$TIMEOUT}))
    LAP="EOF"
    [ -n "$SOUT" ] || return 0
    while :; do
        left=$((end - SECONDS))
        [ "$left" -gt 0 ] || { LAP="TIMEOUT"; return 0; }
        rc=0; IFS= read -r -t "$left" -u "$SOUT" line || rc=$?
        if [ "$rc" -ne 0 ]; then
            if [ "$rc" -gt 128 ]; then LAP="TIMEOUT"; else LAP="EOF"; fi
            return 0
        fi
        line="${line%$'\r'}"
        case "$line" in
            *"LAP "*) LAP="${line##*LAP }"; LAP="${LAP%%[!A-Z]*}"; return 0 ;;
            ""|"] Password: "|"] Password:") ;;
            *) printf '    遠端:%s\n' "${line:0:200}" >&2 ;;
        esac
    done
}

send() {
    [ -n "$SIN" ] || return 1
    { printf '%s\n' "$1" >&"$SIN"; } 2>/dev/null
}

open_session() {
    local mode="$1"
    coproc SESS { trap '' INT TERM; exec "${SSH_BASE[@]}" -l "$USER_NAME" "$2" "$(remote_session "$mode")" 2>&1; }
    SPID="$SESS_PID"
    exec {SOUT}<&"${SESS[0]}" {SIN}>&"${SESS[1]}"
}

close_session() {
    local i
    if [ -n "$SIN" ]; then exec {SIN}>&-; SIN=""; fi
    if [ -n "$SPID" ]; then
        for i in $(seq 1 50); do kill -0 "$SPID" 2>/dev/null || break; sleep 0.2; done
        kill -KILL "$SPID" 2>/dev/null || true
        wait "$SPID" 2>/dev/null || true
        SPID=""
    fi
    if [ -n "$SOUT" ]; then exec {SOUT}<&-; SOUT=""; fi
}

sudo_try() {
    local out
    out="$(printf '%s\n' "$2" | timeout --foreground "$VERIFY_TIMEOUT" "${SSH_BASE[@]}" -l "$USER_NAME" "$1" "$REMOTE_VERIFY" 2>/dev/null)" || true
    case "$out" in
        *"SUDO_RC=0 BADPW=0"*) echo ok ;;
        *"SUDO_RC=1 BADPW=1"*) echo rejected ;;
        *)                     echo unknown ;;
    esac
}

reason_of() {
    case "$1" in
        BADPW)      echo "目前的密碼不能 sudo(只試了一次)" ;;
        NOAUTH)     echo "sudo 沒有要密碼(NOPASSWD 或 !authenticate),無法確認舊密碼失效,沒有改" ;;
        NOPASSWD)   echo "${USER_NAME} 是 NOPASSWD: ALL,無法確認舊密碼失效,沒有改" ;;
        NOHASH)     echo "${USER_NAME} 目前沒有可用的密碼 hash" ;;
        NOTLOCAL)   echo "${USER_NAME} 不是唯一的本機帳號(/etc/passwd、/etc/shadow),沒有改" ;;
        NOUSER)     echo "sudo 後拿不到登入帳號" ;;
        CHFAIL)     echo "chpasswd 失敗,已寫回原來的 hash" ;;
        EOF)        echo "連線失敗(用 key 登入不了,或遠端提早結束)" ;;
        TIMEOUT)    echo "等待遠端回應逾時" ;;
        *)          echo "遠端回應不對:$1" ;;
    esac
}

fail_unknown() {
    local h="$1" what="$2" r
    close_session
    sleep 3
    r="$(sudo_try "$h" "$NEW_PW")"
    case "$r" in
        ok)       FAILED="${h}(${what};用新連線檢查:新密碼可以 sudo。遠端若沒收到確認,最晚 180 秒內會寫回舊的 hash,請之後再確認)" ;;
        rejected) FAILED="${h}(${what};用新連線檢查:新密碼被拒絕,應該已經是原來的密碼)" ;;
        *)        FAILED="${h}(${what};用新連線也無法確認目前是哪個密碼,請手動檢查)" ;;
    esac
}

one_host() {
    local h="$1" mode=change r_new r_old="skip"
    [ "$DRY" -eq 1 ] && mode=dry
    STAGE="open"
    log "${h}:開保留的 session"
    open_session "$mode" "$h"
    expect_lap
    if [ "$LAP" = READY ]; then LAP=NOAUTH; fi
    if [ "$LAP" != ASK ]; then close_session; FAILED="${h}($(reason_of "$LAP"))"; return 1; fi
    STAGE="auth"
    send "$OLD_PW" || { close_session; FAILED="${h}($(reason_of EOF))"; return 1; }
    expect_lap
    if [ "$LAP" = ASK ]; then LAP=BADPW; fi
    if [ "$LAP" != READY ]; then close_session; FAILED="${h}($(reason_of "$LAP"))"; return 1; fi
    if [ "$DRY" -eq 1 ]; then
        close_session
        echo "  (dry-run) ${h}:key 登入、目前的密碼 sudo、本機帳號都正常;不改密碼"
        return 0
    fi
    STAGE="change"
    if ! send "$NEW_PW"; then fail_unknown "$h" "送出新密碼時保留的 session 中斷"; return 1; fi
    expect_lap
    case "$LAP" in
        CHANGED) ;;
        CHFAIL)  close_session; FAILED="${h}($(reason_of CHFAIL))"; return 1 ;;
        *)       fail_unknown "$h" "設定新密碼後沒有回應($(reason_of "$LAP"))"; return 1 ;;
    esac
    log "${h}:已設定新密碼,用新的連線驗證"
    r_new="$(sudo_try "$h" "$NEW_PW")"
    [ "$r_new" = ok ] && r_old="$(sudo_try "$h" "$OLD_PW")"
    if [ "$r_new" = ok ] && [ "$r_old" = rejected ]; then
        if ! send commit; then fail_unknown "$h" "驗證通過,但送出確認時保留的 session 已經中斷"; return 1; fi
        expect_lap
        if [ "$LAP" = COMMITTED ]; then
            close_session
            STAGE=""
            log "${h}:新密碼可以 sudo,目前的密碼已經被拒絕;關閉保留的 session"
            return 0
        fi
        fail_unknown "$h" "驗證通過,但保留的 session 沒有回應確認($(reason_of "$LAP"))"
        return 1
    fi
    if ! send abort; then fail_unknown "$h" "新連線驗證沒過(新密碼 ${r_new}、目前的密碼 ${r_old}),保留的 session 已經中斷"; return 1; fi
    expect_lap
    close_session
    STAGE=""
    if [ "$LAP" = RESTORED ]; then
        FAILED="${h}(新連線驗證沒過:新密碼 ${r_new}、目前的密碼 ${r_old};已用保留的 session 還原舊密碼)"
    else
        FAILED="${h}(新連線驗證沒過:新密碼 ${r_new}、目前的密碼 ${r_old};還原舊密碼失敗:${LAP},請立刻手動處理)"
    fi
    return 1
}

summary() {
    local i="$1" rest=()
    [ "$i" -ge 0 ] && rest=("${HOSTS[@]:$((i + 1))}")
    echo "已完成:${DONE[*]:-(無)}"
    echo "失敗:${FAILED:-(無)}"
    echo "未處理:${rest[*]:-(無)}"
}

on_int() {
    trap '' INT TERM
    echo >&2
    if [ "$LAP" = COMMITTED ]; then
        FAILED="${HOSTS[$CUR]}(被中斷;新密碼已經確認,這台已經換好)"
    elif [ "$STAGE" = change ] && [ -n "$SIN" ]; then
        send abort || true
        expect_lap 10
        if [ "$LAP" = RESTORED ]; then
            FAILED="${HOSTS[$CUR]}(被中斷;已用保留的 session 還原舊密碼)"
        elif [ "$LAP" = COMMITTED ]; then
            FAILED="${HOSTS[$CUR]}(被中斷;新密碼已經確認,這台已經換好)"
        else
            FAILED="${HOSTS[$CUR]}(被中斷;保留的 session 沒有回應還原:${LAP},遠端最晚 180 秒內會自己寫回舊的 hash,請之後確認)"
        fi
    elif [ "$CUR" -ge 0 ]; then
        FAILED="${HOSTS[$CUR]}(被中斷,這台沒有改)"
    fi
    close_session
    OLD_PW=""; NEW_PW=""
    if [ "$WORKER" -eq 1 ]; then
        printf '%s\n' "$FAILED" > "$MH_OUT"
        [ "$LAP" != COMMITTED ] || exit 0
        exit 143
    fi
    echo "錯誤:被中斷" >&2
    summary "$CUR"
    exit 130
}

worker() {
    local rc=0
    WORKER=1; HOSTS=("$1"); CUR=0
    trap on_int TERM
    one_host "$1" || rc=1
    trap '' TERM
    [ "$rc" -ne 0 ] || return 0
    printf '%s\n' "$FAILED" > "$MH_OUT"
    echo "錯誤:${FAILED}" >&2
    if [ "$STAGE" = open ]; then
        case "$LAP" in EOF) return 69 ;; esac
    elif [ "$STAGE" = auth ]; then
        case "$LAP" in EOF|TIMEOUT|BADPW) return 77 ;; esac
    fi
    return 1
}

many_hosts() {
    local h rc=0 reason opts=(--jobs "$JOBS" --first-alone) rest=() again=(--user "$USER_NAME" --jobs "$JOBS")
    export MH_NAME=lab-admin-passwd
    . "$(dirname -- "${BASH_SOURCE[0]}")/multi.sh"
    if [ "$DRY" -eq 1 ]; then again+=(--dry-run); else opts+=(--disruptive); fi
    mh_run "${opts[@]}" -- worker "${HOSTS[@]}" || rc=$?
    OLD_PW=""; NEW_PW=""
    for h in "${HOSTS[@]}"; do
        if [ "${MH_STATE[$h]:-}:${MH_RC[$h]:-}" = stopped:0 ]; then MH_STATE["$h"]=ok; fi
        case "${MH_STATE[$h]:-skipped}" in
            ok) DONE+=("$h") ;;
            skipped) rest+=("$h") ;;
            *)  reason="$(cat -- "$(mh_out "$h")")"
                FAILED+="${FAILED:+ }${reason:-${h}(狀態不明,遠端最晚 180 秒內會自己寫回舊的 hash,請之後確認)}" ;;
        esac
    done
    [ "$rc" -lt 128 ] || echo "錯誤:被中斷" >&2
    if [ "$rc" -eq 0 ]; then return 0; fi
    echo "已完成:${DONE[*]:-(無)}"
    echo "失敗:${FAILED:-(無)}"
    echo "未處理:${rest[*]:-(無)}"
    mh_summary
    retry_hosts --hosts-file "${again[@]}"
    [ "$rc" -lt 128 ] || exit "$rc"
    exit 1
}

main() {
    parse "$@"
    trap '' PIPE
    trap on_int INT TERM
    read_passwords
    local i
    if [ "${#HOSTS[@]}" -gt 1 ]; then many_hosts; HOSTS=(); fi
    for i in "${!HOSTS[@]}"; do
        CUR="$i"
        if one_host "${HOSTS[$i]}"; then
            DONE+=("${HOSTS[$i]}")
        else
            STAGE=""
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
