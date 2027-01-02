#!/usr/bin/env bash
set -euo pipefail

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
SRC="$(dirname "$SELF")/lab-journal.py"
BIN=/usr/local/bin/lab-journal
UNIT_DIR=/etc/systemd/system
SOCKET_NAME=lab-journal.socket
SOCKET="$UNIT_DIR/$SOCKET_NAME"
SERVICE_NAME=lab-journal.service
SERVICE="$UNIT_DIR/$SERVICE_NAME"
MARK="# managed by lab-journal.sh"
BIN_MARK='DEFAULT_SOCKET = "/run/lab-journal.sock"'

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }
warn() { echo "警告:$*" >&2; }

usage() {
    cat <<'TXT'
讓一般 LDAP 帳號用 lab-journal 指令看自己程式的系統紀錄，只看得到自己的。

用法
  sudo bash lab-journal.sh here      在這台安裝並啟用
  sudo bash lab-journal.sh check     檢查
  sudo bash lab-journal.sh remove    移除
  bash lab-journal.sh remote --host <管理帳號>@<節點>[,...] [--action here|check|remove]
                                     多台同時做，sudo 密碼只問一次(各台要相同)
TXT
    exit "${1:-1}"
}

socket_text() {
    cat <<TXT
$MARK
[Unit]
Description=Let users read their own journal entries

[Socket]
ListenStream=/run/lab-journal.sock
SocketMode=0666
Accept=no
RemoveOnStop=yes

[Install]
WantedBy=sockets.target
TXT
}

service_text() {
    cat <<TXT
$MARK
[Unit]
Description=Answer each user with their own journal entries

[Service]
ExecStart=$BIN serve
StandardInput=socket
StandardOutput=journal
StandardError=journal
DynamicUser=yes
SupplementaryGroups=systemd-journal
NoNewPrivileges=yes
PrivateNetwork=yes
ProtectHome=yes
Restart=on-failure
TXT
}

ours() {
    [ -e "$1" ] || [ -L "$1" ] || return 0
    [ -f "$1" ] && [ ! -L "$1" ] && grep -qF -- "$2" "$1"
}

need_ours() {
    ours "$BIN" "$BIN_MARK" || die "$BIN 已經存在而且不是這支腳本裝的，沒有修改"
    ours "$SOCKET" "$MARK" || die "$SOCKET 已經存在而且不是這支腳本裝的，沒有修改"
    ours "$SERVICE" "$MARK" || die "$SERVICE 已經存在而且不是這支腳本裝的，沒有修改"
}

here_main() {
    local changed=0
    [ -f "$SRC" ] || die "找不到 $SRC"
    [ -x /usr/bin/python3 ] || die "沒有 /usr/bin/python3"
    need_ours
    install -m0755 "$SRC" "$BIN"
    [ -f "$SOCKET" ] && [ "$(cat "$SOCKET")" = "$(socket_text)" ] || { socket_text > "$SOCKET"; changed=1; }
    [ -f "$SERVICE" ] && [ "$(cat "$SERVICE")" = "$(service_text)" ] || { service_text > "$SERVICE"; changed=1; }
    chmod 0644 "$SOCKET" "$SERVICE"
    [ "$changed" -eq 0 ] || systemctl daemon-reload
    systemctl enable "$SOCKET_NAME"
    systemctl stop "$SOCKET_NAME" "$SERVICE_NAME"
    systemctl start "$SOCKET_NAME"
    log "已安裝：一般 LDAP 帳號執行 lab-journal 看自己的紀錄"
}

check_main() {
    local fail=0
    ok() { echo "  OK   $*"; }
    ng() { echo "  NG   $*"; fail=1; }
    [ -f "$BIN" ] && [ "$(stat -c '%u %a' "$BIN")" = "0 755" ] && { [ ! -f "$SRC" ] || cmp -s "$SRC" "$BIN"; } \
        && ok "看紀錄指令 $BIN" || ng "$BIN 不存在、權限不對或不是目前版本"
    [ -f "$SOCKET" ] && [ "$(cat "$SOCKET")" = "$(socket_text)" ] && ok "$SOCKET" || ng "$SOCKET 不存在或內容不同"
    [ -f "$SERVICE" ] && [ "$(cat "$SERVICE")" = "$(service_text)" ] && ok "$SERVICE" || ng "$SERVICE 不存在或內容不同"
    systemctl is-enabled --quiet "$SOCKET_NAME" 2>/dev/null && systemctl is-active --quiet "$SOCKET_NAME" 2>/dev/null \
        && ok "$SOCKET_NAME 已啟用" || ng "$SOCKET_NAME 沒有啟用"
    return "$fail"
}

remove_main() {
    need_ours
    [ ! -e "$SOCKET" ] || systemctl disable --now "$SOCKET_NAME" || die "$SOCKET_NAME 停用失敗，沒有移除任何檔案"
    [ ! -e "$SERVICE" ] || systemctl stop "$SERVICE_NAME" || die "$SERVICE_NAME 停不下來，沒有移除任何檔案"
    rm -f "$SOCKET" "$SERVICE" "$BIN"
    systemctl daemon-reload
    log "已移除 lab-journal"
}

remote_one() {
    local h="$1" action="$2" pw="$3" dir rc=0
    dir="$(ssh -o ConnectTimeout=8 -- "$h" 'umask 077; mktemp -d /tmp/lab-journal.XXXXXX' </dev/null)" || return 1
    [[ "$dir" =~ ^/tmp/lab-journal\.[A-Za-z0-9]+$ ]] || return 1
    scp -q -o ConnectTimeout=8 -- "$SELF" "$SRC" "$h:$dir/" || rc=1
    [ "$rc" -ne 0 ] || printf '%s\n' "$pw" | ssh -- "$h" "sudo -S -p '' bash $dir/lab-journal.sh $action" || rc=$?
    ssh -- "$h" "rm -rf $dir" </dev/null || warn "$h:無法刪除 $dir"
    return "$rc"
}

remote_main() {
    local action=here hosts=() h pw="" i fail=0 pids=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --host)   IFS=',' read -ra _h <<< "${2:?}"; hosts+=("${_h[@]}"); shift 2 ;;
            --action) action="${2:?}"; shift 2 ;;
            *) usage ;;
        esac
    done
    case "$action" in here|check|remove) ;; *) die "--action 只能是 here、check、remove" ;; esac
    [ ${#hosts[@]} -gt 0 ] || die "要給 --host"
    for h in "${hosts[@]}"; do
        [[ "$h" =~ ^([A-Za-z0-9][A-Za-z0-9._-]*@)?[A-Za-z0-9][A-Za-z0-9._:-]*$ ]] || die "--host 不合規則:$h"
    done
    if [ -t 0 ]; then read -rsp "sudo 密碼:" pw; echo; else IFS= read -r pw || true; fi
    OUT="$(mktemp -d)"
    trap 'rm -rf "$OUT"' EXIT
    for i in "${!hosts[@]}"; do
        remote_one "${hosts[$i]}" "$action" "$pw" > "$OUT/$i" 2>&1 &
        pids[i]=$!
    done
    for i in "${!hosts[@]}"; do
        if wait "${pids[$i]}"; then echo "完成  ${hosts[$i]}"; else echo "失敗  ${hosts[$i]}"; fail=1; fi
        sed 's/^/    /' "$OUT/$i"
    done
    return "$fail"
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
    here|check|remove)
        [ $# -eq 0 ] || usage
        [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
        "${cmd}_main" ;;
    remote) remote_main "$@" ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
