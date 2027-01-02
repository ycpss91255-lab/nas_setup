#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
設定管理帳號的密碼(sudo 與主控台登入用,SSH 不接受密碼)。
明碼只在記憶體裡:用 openssl passwd -6 從 stdin 產生 hash,再經 stdin 交給 chpasswd -e;
不會出現在檔案、命令列參數、環境變數或遠端指令字串。

用法:
  sudo bash admin-password.sh here   --user NAME [--hash-file FILE] [--dry-run]
  bash admin-password.sh      remote --host HOST --user NAME --key 私鑰 [--hash-file FILE] [--no-sudo-password] [連線選項] [--dry-run]
  sudo bash admin-password.sh check  --user NAME
  bash admin-password.sh      check  --host HOST --user NAME --key 私鑰 [連線選項]

  here     在目標機器上用 root 執行
  remote   在管理用電腦執行:用 key 登入 NAME,經 ssh 的 stdin 送出 sudo 密碼與 hash,
           遠端用 sudo -S -v 驗證後執行 sudo -n chpasswd -e
  check    確認 passwd -S 是 P(有可用的密碼)

  --host HOST          目標機器;多台用逗號分隔,或重複給
  --hosts-file FILE    主機清單,每行「名稱 [SSH 目標]」,可和 --host 一起用
  --jobs N             多台時同時處理的上限,1 到 50,預設 5
  --hash-file FILE     用檔案裡現成的 hash(openssl passwd -6 或 mkpasswd 產生),權限要是 600 或 400,
                       擁有者是執行者(用 sudo 時可以是執行 sudo 的人)
  --no-sudo-password   遠端 sudo 不需要密碼(NOPASSWD)時用,不會詢問目前的 sudo 密碼
  --port N             SSH 埠
  --ssh-option OPT     傳給 ssh 的 -o OPT(可以給多次)
  --dry-run            只顯示會做什麼,不修改

多台 remote 的新密碼和目前的 sudo 密碼各問一次,所有主機共用。先改一台,確認新密碼能 sudo 後才同時改其他台
(最多一半);有一台失敗就不再開始下一台。多台不能用 --hash-file,因為沒有明碼可以確認新密碼能 sudo。

密碼的來源:在終端機上會詢問兩次(remote 再問一次目前的 sudo 密碼);stdin 不是終端機時依序一行一個:
  here:新密碼(有 --hash-file 時不讀)
  remote:新密碼(有 --hash-file 時不讀),接著目前的 sudo 密碼(有 --no-sudo-password 時不讀)
remote 遠端是固定的指令:從 stdin 讀 sudo 密碼與 hash;遠端 sudo 不需要密碼(NOPASSWD)時不用 sudo 密碼。
TXT
    exit "${1:-1}"
}

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }

USER_NAME=""; HOST=""; KEY=""; PORT=""; HASH_FILE=""; NOPW=0; DRY=0; JOBS=5; MULTI=0
SSH_OPTS=(); HOST_ARGS=(); ARGS=("$@")
declare +x PW="" HASH="" SUDO_PW=""

pick_hosts() {
    [ ${#HOST_ARGS[@]} -gt 0 ] || return 0
    if [ ${#HOST_ARGS[@]} -eq 1 ] && [[ "${HOST_ARGS[0]}" != *,* && "${HOST_ARGS[0]}" != file:* ]]; then
        HOST="${HOST_ARGS[0]}"
        return 0
    fi
    export MH_NAME=admin-password
    . "$(dirname -- "${BASH_SOURCE[0]}")/multi.sh"
    add_hosts "${HOST_ARGS[@]}" || exit 1
    HOST="${MH_TARGET[${MH_HOSTS[0]}]#*@}"
    [ ${#MH_HOSTS[@]} -eq 1 ] || MULTI=1
}

parse() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --user)             USER_NAME="${2:?}"; shift 2 ;;
            --host)             HOST_ARGS+=("${2:?}"); shift 2 ;;
            --hosts-file)       HOST_ARGS+=("file:${2:?}"); shift 2 ;;
            --jobs)             JOBS="${2:?}"; shift 2 ;;
            --key)              KEY="${2:?}"; shift 2 ;;
            --port)             PORT="${2:?}"; shift 2 ;;
            --ssh-option)       SSH_OPTS+=(-o "${2:?}"); shift 2 ;;
            --hash-file)        HASH_FILE="${2:?}"; shift 2 ;;
            --no-sudo-password) NOPW=1; shift ;;
            --dry-run)          DRY=1; shift ;;
            -h|--help)          usage 0 ;;
            *)                  die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    [[ "$USER_NAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "--user 不合規則:${USER_NAME:-<空白>}"
    [ -z "$PORT" ] || [[ "$PORT" =~ ^[0-9]+$ ]] || die "--port 要是數字"
    [[ "$JOBS" =~ ^([1-9]|[1-4][0-9]|50)$ ]] || die "--jobs 要給 1 到 50 的整數"
    [ "$cmd" = here ] || pick_hosts
}

valid_hash() {
    local c='[./A-Za-z0-9]'
    [[ "$1" =~ ^\$6\$(rounds=[0-9]+\$)?${c}{1,16}\$${c}{86}$ ]] \
        || [[ "$1" =~ ^\$5\$(rounds=[0-9]+\$)?${c}{1,16}\$${c}{43}$ ]] \
        || [[ "$1" =~ ^\$y\$${c}+\$${c}+\$${c}{43}$ ]]
}

read_line() {
    local prompt="$1" v
    if [ -t 0 ]; then
        IFS= read -rs -p "$prompt" v < /dev/tty; echo >&2
    else
        IFS= read -r v || true
    fi
    printf '%s' "$v"
}

get_hash() {
    if [ -n "$HASH_FILE" ]; then
        [ -f "$HASH_FILE" ] || die "讀不到 $HASH_FILE"
        case "$(stat -c %a "$HASH_FILE")" in 600|400) ;; *) die "$HASH_FILE 的權限要是 600 或 400" ;; esac
        local owner; owner="$(stat -c %u "$HASH_FILE")"
        [ "$owner" = "$(id -u)" ] || { [ "$(id -u)" -eq 0 ] && [ "$owner" = "${SUDO_UID:-}" ]; } \
            || die "$HASH_FILE 要是執行者自己的檔案(用 sudo 時可以是執行 sudo 的人的檔案)"
        IFS= read -r HASH < "$HASH_FILE" || true
        valid_hash "$HASH" || die "$HASH_FILE 的內容不是密碼 hash(要是 \$6\$...、\$y\$... 這種格式)"
        return 0
    fi
    PW="$(read_line "${USER_NAME} 的新密碼:")"
    [ -n "$PW" ] || die "密碼是空的"
    if [ -t 0 ]; then
        [ "$(read_line "再輸入一次:")" = "$PW" ] || die "兩次輸入的密碼不一樣"
    fi
    HASH="$(printf '%s\n' "$PW" | openssl passwd -6 -stdin)"
    valid_hash "$HASH" || die "openssl passwd 沒有產生 hash"
}

hash_matches() {
    local h="$1" salt
    [ -n "$PW" ] || return 0
    [[ "$h" == \$6\$* ]] || return 0
    salt="$(cut -d'$' -f3 <<< "$h")"
    [ "$(printf '%s\n' "$PW" | openssl passwd -6 -salt "$salt" -stdin)" = "$h" ]
}

R_SET='IFS= read -r p; IFS= read -r h; sudo -k
if sudo -n true 2>/dev/null; then printf "%s\n" "$h" | sudo -n chpasswd -e; r=$?
else printf "%s\n" "$p" | sudo -S -p "" -v 2>/dev/null || exit 3; printf "%s\n" "$h" | sudo -n chpasswd -e; r=$?; fi
sudo -k; exit $r'

R_TRY='IFS= read -r p; IFS= read -r h; sudo -k
e=$(printf "%s\n" "$p" | sudo -S -p MH-ASKED true 2>&1); r=$?; sudo -k
case $e in *MH-ASKED*) [ "$r" -eq 0 ] && echo sudo; exit ;; esac
s=$(printf "%s\n" "$p" | sudo -S -p "" getent shadow "${h%%:*}" | cut -d: -f2); sudo -k
[ "$s" = "${h#*:}" ] && echo hash'

status_of() { passwd -S "$1" 2>/dev/null | awk '{print $2}'; }

ssh_cmd() {
    [ -n "$HOST" ] || die "缺少 --host"
    [ -r "$KEY" ] || die "讀不到私鑰:${KEY:-<空白>}"
    SSH=(ssh -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=10 -i "$KEY")
    [ -z "$PORT" ] || SSH+=(-p "$PORT")
    [ "${#SSH_OPTS[@]}" -eq 0 ] || SSH+=("${SSH_OPTS[@]}")
    SSH+=("${USER_NAME}@${HOST}")
}

here() {
    [ "$DRY" -eq 1 ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    id "$USER_NAME" >/dev/null 2>&1 || die "沒有 ${USER_NAME} 這個帳號"
    get_hash
    if [ "$DRY" -eq 1 ]; then echo "  (dry-run) 用 chpasswd -e 設定 ${USER_NAME} 的密碼"; return 0; fi
    log "設定 ${USER_NAME} 的密碼"
    printf '%s:%s\n' "$USER_NAME" "$HASH" | chpasswd -e
    [ "$(status_of "$USER_NAME")" = P ] || die "設定後 passwd -S 不是 P"
    hash_matches "$(getent shadow "$USER_NAME" | cut -d: -f2)" || die "設定後的 hash 和輸入的密碼對不上"
    log "${USER_NAME} 的密碼已設定"
}

remote() {
    local where="${USER_NAME}@${HOST}"
    ssh_cmd
    if [ "$MULTI" -eq 1 ]; then
        [ -z "$HASH_FILE" ] || die "多台不能用 --hash-file:沒有明碼,無法確認新密碼能 sudo"
        where="${USER_NAME} 在 ${#MH_HOSTS[@]} 台主機"
    fi
    get_hash
    if [ "$NOPW" -eq 0 ]; then
        SUDO_PW="$(read_line "${where} 目前的 sudo 密碼:")"
        [ -n "$SUDO_PW" ] || die "目前的 sudo 密碼是空的"
    fi
    if [ "$MULTI" -eq 1 ]; then run_all set_remote; else set_remote; fi
}

set_remote() {
    local rc=0
    if [ "$DRY" -eq 1 ]; then
        "${SSH[@]}" -n true || die "用 $KEY 登入不了 ${USER_NAME}@${HOST}"
        echo "  (dry-run) 經 ssh stdin 送出 hash,遠端用 sudo -S chpasswd -e 設定 ${USER_NAME} 的密碼"
        return 0
    fi
    log "設定 ${USER_NAME}@${HOST} 的密碼"
    if [ "$NOPW" -eq 1 ]; then
        printf '%s:%s\n' "$USER_NAME" "$HASH" | "${SSH[@]}" 'sudo -n chpasswd -e' \
            || die "遠端 chpasswd 失敗,密碼沒有改"
    else
        { printf '%s\n' "$SUDO_PW"; printf '%s:%s\n' "$USER_NAME" "$HASH"; } \
            | "${SSH[@]}" "$R_SET" || rc=$?
        if [ "$MULTI" -eq 1 ] && [ "$rc" -eq 3 ]; then echo "錯誤:目前的 sudo 密碼錯誤或沒有 sudo 權限,密碼沒有改" >&2; exit 77; fi
        [ "$rc" -eq 0 ] || die "遠端 sudo 或 chpasswd 失敗(目前的 sudo 密碼可能錯誤),密碼沒有改"
    fi
    [ "$("${SSH[@]}" -n 'passwd -S' | awk '{print $2}')" = P ] || die "設定後 passwd -S 不是 P"
    if [ "$MULTI" -eq 1 ]; then
        case "$({ printf '%s\n' "$PW"; printf '%s:%s\n' "$USER_NAME" "$HASH"; } | "${SSH[@]}" "$R_TRY")" in
            sudo) log "新密碼可以 sudo" ;;
            hash) log "sudo 不需要密碼,主機上的 hash 和新密碼一致" ;;
            *)    die "設定後無法確認新密碼" ;;
        esac
    elif [ -n "$PW" ]; then
        printf '%s\n' "$PW" | "${SSH[@]}" 'sudo -k; sudo -S -p "" true; r=$?; sudo -k; exit $r' 2>/dev/null \
            || die "設定後用新密碼 sudo 失敗"
        log "新密碼可以 sudo"
    fi
    log "${USER_NAME}@${HOST} 的密碼已設定"
}

check() {
    local st
    if [ -n "$HOST" ]; then
        ssh_cmd
        st="$("${SSH[@]}" -n 'passwd -S' | awk '{print $2}')" || die "登入不了 ${USER_NAME}@${HOST}"
    else
        id "$USER_NAME" >/dev/null 2>&1 || { echo "沒有 ${USER_NAME} 這個帳號"; return 1; }
        st="$(status_of "$USER_NAME")"
    fi
    if [ "$st" = P ]; then echo "${USER_NAME}:有密碼(passwd -S 是 P)"; return 0; fi
    echo "${USER_NAME}:沒有可用的密碼(passwd -S 是 ${st:-<空白>})"
    return 1
}

run_one() {
    HOST="${MH_TARGET[$1]#*@}"
    ssh_cmd
    "${SSH[@]}" -n true || return 69
    "$ACTION" 2>&1 | tee -- "$MH_OUT"
}

run_all() {
    local rc=0 h o opts=(--jobs "$JOBS")
    ACTION="$1"
    if [ "$ACTION" = set_remote ] && [ "$DRY" -eq 0 ]; then
        opts+=(--disruptive)
        if [ "$NOPW" -eq 0 ]; then
            o=("${SSH[@]:0:${#SSH[@]}-1}" -l "$USER_NAME")
            check_sudo_password "$SUDO_PW" "${o[@]}" -- "${MH_HOSTS[@]}" || rc=$?
        fi
    fi
    if [ "$rc" -eq 0 ]; then mh_run "${opts[@]}" -- run_one "${MH_HOSTS[@]}" || rc=$?; fi
    PW=""; HASH=""; SUDO_PW=""
    [ "$rc" -ne 2 ] || exit 1
    show_hosts
    mh_summary
    for h in "${MH_ORDER[@]}"; do
        if [ "$ACTION:${MH_STATE[$h]}" = set_remote:stopped ]; then echo "${h} 在途中被中斷,可能已經是新密碼,請先確認再重跑"; fi
    done
    retry_hosts --hosts-file "${ARGS[@]}"
    exit "$rc"
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
    here)   parse "$@"; here ;;
    remote) parse "$@"; remote ;;
    check)  parse "$@"; if [ "$MULTI" -eq 1 ]; then ssh_cmd; run_all check; else check; fi ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
