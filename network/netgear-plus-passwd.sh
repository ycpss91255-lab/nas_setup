#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

usage() {
    cat <<'TXT'
改 Netgear Plus 交換器(GS30x 系列,例如 GS308EPP)網頁管理介面的密碼,
或用密碼登入看各埠的連線狀態。交換器只有密碼，沒有帳號。

用法(在自己的電腦上執行，要連得到交換器):
  bash netgear-plus-passwd.sh change --host HOST [--old-pw-file FILE] [--new-pw-file FILE]
  bash netgear-plus-passwd.sh check  --host HOST [--pw-file FILE]

  change          用舊密碼登入、改成新密碼，再用新密碼登入確認、列出各埠，最後登出
  check           用密碼登入、列出各埠連線速度、登出(什麼都不改)
  --host HOST     交換器的 IP 或主機名稱
  --old-pw-file   舊密碼檔(權限 600 或 400);沒給就在終端機輸入
  --new-pw-file   新密碼檔(權限 600 或 400);沒給就在終端機輸入兩次
  --pw-file       check 用的密碼檔(權限 600 或 400);沒給就在終端機輸入
  -h, --help      顯示這段說明

新密碼規則(交換器網頁的規則):
  8 到 20 個字元，至少各一個大寫字母、小寫字母、數字;
  只能用英數字和 ! @ # $ % ^ & * ( ) 這些符號(不能用 - 或空白)。

每次執行最多登入兩次(舊密碼一次、新密碼一次),失敗不重試，避免交換器鎖住登入。
改密碼不會中斷交換功能。管理介面是 HTTP,密碼會以可還原的編碼送出，只在實驗室網段內使用。

結束碼:0 成功、1 連線或交換器回應錯誤、2 參數或密碼不合規則、3 密碼登入失敗。

忘記密碼：用迴紋針按住交換器的 RESET 鈕超過 10 秒再放開，交換器恢復原廠設定並重開機,
密碼回到原廠預設。重開機約 1 分鐘，期間所有埠(含 PoE 供電)都會斷線。
TXT
    exit "${1:-2}"
}

die() { echo "錯誤:$1" >&2; exit "${2:-1}"; }
log() { echo "==> $*"; }

CMD=""; HOST=""; OLD_FILE=""; NEW_FILE=""; PW_FILE=""
TTY="${NETGEAR_TTY:-/dev/tty}"
WORK=""; BASE=""; LOGGED_IN=0; LOGIN_ERR=""; TTY_OPEN=0

http() {
    local path="$1"; shift
    curl -sS -m 15 -b "$WORK/jar" -c "$WORK/jar" "$@" "$BASE$path"
}

post() { printf '%s' "$2" | http "$1" --data-binary @-; }

logout() {
    LOGGED_IN=0
    post /logout.cgi "" >/dev/null 2>&1 || true
}

cleanup() {
    if [ "$LOGGED_IN" -eq 1 ]; then logout; fi
    if [ -n "$WORK" ]; then rm -rf "$WORK"; fi
}

parse() {
    [ $# -gt 0 ] || usage 2
    case "$1" in
        change|check) CMD="$1"; shift ;;
        -h|--help)    usage 0 ;;
        *)            die "不認得的子指令:$1(請看 --help)" 2 ;;
    esac
    while [ $# -gt 0 ]; do
        case "$1" in
            --host)        [ $# -ge 2 ] || die "--host 要給值" 2; HOST="$2"; shift 2 ;;
            --old-pw-file) [ $# -ge 2 ] || die "--old-pw-file 要給值" 2; OLD_FILE="$2"; shift 2 ;;
            --new-pw-file) [ $# -ge 2 ] || die "--new-pw-file 要給值" 2; NEW_FILE="$2"; shift 2 ;;
            --pw-file)     [ $# -ge 2 ] || die "--pw-file 要給值" 2; PW_FILE="$2"; shift 2 ;;
            -h|--help)     usage 0 ;;
            *)             die "不認得的參數:$1(請看 --help)" 2 ;;
        esac
    done
    [ -n "$HOST" ] || die "要給 --host" 2
    [[ "$HOST" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || die "--host 不合規則:$HOST" 2
    BASE="http://$HOST"
}

read_file() {
    local f="$1" v
    [ -f "$f" ] && [ -r "$f" ] || die "讀不到密碼檔:$f" 2
    case "$(stat -c %a "$f")" in 600|400) ;; *) die "密碼檔的權限要是 600(chmod 600 $f)" 2 ;; esac
    v="$(cat -- "$f")"
    printf '%s' "${v%$'\r'}"
}

open_tty() {
    [ "$TTY_OPEN" -eq 0 ] || return 0
    { exec 3<"$TTY"; } 2>/dev/null || die "沒有終端機可以輸入密碼，請改用密碼檔" 2
    TTY_OPEN=1
}

ask() {
    local v
    printf '%s' "$1" >&2
    IFS= read -rs v <&3 || die "讀不到輸入" 2
    echo >&2
    printf '%s' "$v"
}

valid_old() { [[ "$1" =~ ^[[:print:]]{1,20}$ ]]; }

valid_new() {
    local re='^[0-9A-Za-z!@#$%^&*()]{8,20}$'
    [[ "$1" =~ $re ]] && [[ "$1" =~ [0-9] ]] && [[ "$1" =~ [a-z] ]] && [[ "$1" =~ [A-Z] ]]
}

merge() {
    local a="$1" b="$2" out="" i n
    n=${#a}; [ ${#b} -gt "$n" ] && n=${#b}
    for ((i = 0; i < n; i++)); do out+="${a:i:1}${b:i:1}"; done
    printf '%s' "$out"
}

pw_hash() { merge "$1" "$2" | md5sum | cut -d' ' -f1; }

b64url() {
    local s
    s="$(printf '%s' "$1" | base64 -w0)"
    s="${s//+/%2B}"; s="${s//\//%2F}"; s="${s//=/%3D}"
    printf '%s' "$s"
}

page_hash() { tr '\n' ' ' | grep -o "id=['\"]hash['\"][^>]*value=['\"][0-9A-Za-z]*" | head -n1 | sed "s/.*value=['\"]//" || true; }

login() {
    local page rand resp
    LOGIN_ERR=""
    page="$(http /login.cgi)" || die "連不到交換器 $HOST"
    rand="$(printf '%s' "$page" | grep -o "id=['\"]rand['\"] value=['\"][0-9]*" | head -n1 | sed "s/.*value=['\"]//" || true)"
    [ -n "$rand" ] || die "登入頁沒有 rand,可能不是 Netgear Plus 交換器或韌體不同"
    resp="$(post /login.cgi "password=$(pw_hash "$1" "$rand")")" || die "連不到交換器 $HOST"
    http /dashboard.cgi > "$WORK/dash" || die "連不到交換器 $HOST"
    if [ -n "$(page_hash < "$WORK/dash")" ]; then
        LOGGED_IN=1
        return 0
    fi
    LOGIN_ERR="$(printf '%s' "$resp" | tr '\n' ' ' | grep -o "pwdErrStyle['\"]>[^<]*" | head -n1 | sed "s/^pwdErrStyle['\"]>//" || true)"
    [ -n "$LOGIN_ERR" ] || LOGIN_ERR="沒有拿到登入後的頁面"
    return 3
}

show_ports() {
    log "各埠連線速度:"
    tr '\n' ' ' < "$WORK/dash" \
        | grep -o 'class="port" value="[0-9]*"\|class="LinkedSpeed" value="[^"]*"' \
        | sed 's/.*value="\(.*\)"/\1/' | paste - - \
        | while IFS=$'\t' read -r p s; do echo "  埠 $p:$s"; done || true
}

do_check() {
    local pw
    if [ -n "$PW_FILE" ]; then pw="$(read_file "$PW_FILE")"; else open_tty; pw="$(ask "密碼:")"; fi
    valid_old "$pw" || die "密碼要是 1 到 20 個可見的英數字或符號" 2
    log "登入 $HOST"
    login "$pw" || die "登入失敗:$LOGIN_ERR" 3
    show_ports
    logout
    log "已登出"
}

do_change() {
    local old new again h resp
    if [ -z "$OLD_FILE" ] || [ -z "$NEW_FILE" ]; then open_tty; fi
    if [ -n "$OLD_FILE" ]; then old="$(read_file "$OLD_FILE")"; else old="$(ask "舊密碼:")"; fi
    if [ -n "$NEW_FILE" ]; then
        new="$(read_file "$NEW_FILE")"
    else
        new="$(ask "新密碼:")"
        again="$(ask "再輸入一次新密碼:")"
        [ "$new" = "$again" ] || die "兩次輸入的新密碼不一樣" 2
    fi
    valid_old "$old" || die "舊密碼要是 1 到 20 個可見的英數字或符號" 2
    valid_new "$new" || die "新密碼不合交換器的規則:8 到 20 個字元，至少各一個大寫、小寫、數字，符號只能用 !@#\$%^&*()(請看 --help)" 2
    [ "$old" != "$new" ] || die "新密碼和舊密碼一樣" 2

    log "用舊密碼登入 $HOST"
    login "$old" || die "舊密碼登入失敗:$LOGIN_ERR" 3

    http /changePassword.cgi > "$WORK/cp" || die "連不到交換器 $HOST"
    h="$(page_hash < "$WORK/cp")"
    [ -n "$h" ] || h="$(page_hash < "$WORK/dash")"
    [ -n "$h" ] || die "找不到頁面的 hash,沒有改密碼"

    log "改密碼"
    resp="$(post /change_password.cgi "hash=$h&oldPasswd=$(b64url "$old")&newPasswd=$(b64url "$new")")" \
        || die "送出改密碼後沒有收到回應，密碼狀態不明：先用 check 分別試新、舊密碼(各一次)"
    resp="$(printf '%s' "$resp" | tr -d '\r\n')"
    case "$resp" in
        SUCCESS) LOGGED_IN=0 ;;
        INCORRECT) die "交換器說舊密碼不對，沒有改" ;;
        "CHECK HASH FAILED") die "交換器說 hash 不對(登入可能已失效),沒有改" ;;
        *) die "交換器的回應不是 SUCCESS(${resp:0:80}),密碼狀態不明：先用 check 分別試新、舊密碼(各一次)" ;;
    esac
    logout
    log "交換器回應 SUCCESS"

    log "用新密碼登入確認"
    login "$new" || die "交換器回應 SUCCESS,但用新密碼登不進去($LOGIN_ERR)。不要一直重試；真的進不去就按 RESET 鈕恢復原廠設定(請看 --help)"
    log "新密碼登入成功"
    show_ports
    logout
    log "已登出"
}

main() {
    parse "$@"
    WORK="$(mktemp -d)"
    trap cleanup EXIT
    : > "$WORK/jar"
    chmod 600 "$WORK/jar"
    case "$CMD" in
        change) do_change ;;
        check)  do_check ;;
    esac
}

main "$@"
