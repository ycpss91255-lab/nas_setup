#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
更換管理帳號的 SSH key(在管理用電腦執行)。
先加入新 key,用新 key 實際登入成功之後才移除舊 key;新 key 登入不了時不刪任何 key。

用法:
  bash admin-key.sh rotate --host HOST --user NAME --old-key 私鑰 --new-key 私鑰 [--new-pub 公鑰] [連線選項] [--dry-run]
  bash admin-key.sh check  --host HOST --user NAME --key 私鑰 [--expect 公鑰]... [連線選項]

  --host HOST        目標機器(IP 或 ssh 的主機名稱);多台用逗號分隔,或重複給
  --hosts-file FILE  主機清單,每行「名稱 [SSH 目標]」,可和 --host 一起用
  --jobs N           多台時同時處理的上限,1 到 50,預設 5
  --user NAME        管理帳號名稱
  --old-key 私鑰     現在能登入的 key(旁邊要有同名的 .pub)
  --new-key 私鑰     要換上的 key
  --new-pub 公鑰     新 key 的公鑰,預設是 <新私鑰>.pub
  --key 私鑰         check 用來登入的 key(旁邊要有同名的 .pub)
  --expect 公鑰      check:authorized_keys 必須剛好是這些 key(可以給多次)
  --dry-run          只登入確認、列出現在的 key 與會做的事,不修改

連線選項:
  --port N           SSH 埠
  --ssh-option OPT   傳給 ssh 的 -o OPT(可以給多次)

登入一律用 BatchMode=yes、IdentitiesOnly=yes,不共用 ControlMaster 連線;~/.ssh/config 的主機設定
(HostName、Port、ProxyJump 等)照用。每次連線都從 ssh -v 確認最後認證成功的是指定那把 key 的指紋,
用到設定檔裡其他 key 時視為失敗。
多台 rotate 先換一台,確認新 key 能登入後才同時換其他台(最多一半);有一台失敗就不再開始下一台。
有密碼保護的 key 要先 ssh-add 到 ssh-agent。
TXT
    exit "${1:-1}"
}

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }

HOST=""; USER_NAME=""; OLD_KEY=""; NEW_KEY=""; NEW_PUB=""; KEY=""; PORT=""; DRY=0; JOBS=5; MULTI=0; LOST=0
SSH_OPTS=(); EXPECT=(); HOST_ARGS=(); ARGS=("$@")

pick_hosts() {
    [ ${#HOST_ARGS[@]} -gt 0 ] || return 0
    if [ ${#HOST_ARGS[@]} -eq 1 ] && [[ "${HOST_ARGS[0]}" != *,* && "${HOST_ARGS[0]}" != file:* ]]; then
        HOST="${HOST_ARGS[0]}"
        return 0
    fi
    export MH_NAME=admin-key
    . "$(dirname -- "${BASH_SOURCE[0]}")/multi.sh"
    add_hosts "${HOST_ARGS[@]}" || exit 1
    HOST="${MH_TARGET[${MH_HOSTS[0]}]#*@}"
    [ ${#MH_HOSTS[@]} -eq 1 ] || MULTI=1
}

parse() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --host)       HOST_ARGS+=("${2:?}"); shift 2 ;;
            --hosts-file) HOST_ARGS+=("file:${2:?}"); shift 2 ;;
            --jobs)       JOBS="${2:?}"; shift 2 ;;
            --user)       USER_NAME="${2:?}"; shift 2 ;;
            --old-key)    OLD_KEY="${2:?}"; shift 2 ;;
            --new-key)    NEW_KEY="${2:?}"; shift 2 ;;
            --new-pub)    NEW_PUB="${2:?}"; shift 2 ;;
            --key)        KEY="${2:?}"; shift 2 ;;
            --expect)     EXPECT+=("${2:?}"); shift 2 ;;
            --port)       PORT="${2:?}"; shift 2 ;;
            --ssh-option) SSH_OPTS+=(-o "${2:?}"); shift 2 ;;
            --dry-run)    DRY=1; shift ;;
            -h|--help)    usage 0 ;;
            *)            die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    [[ "$JOBS" =~ ^([1-9]|[1-4][0-9]|50)$ ]] || die "--jobs 要給 1 到 50 的整數"
    pick_hosts
    [ -n "$HOST" ] || die "缺少 --host"
    [[ "$USER_NAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "--user 不合規則:${USER_NAME:-<空白>}"
    [ -z "$PORT" ] || [[ "$PORT" =~ ^[0-9]+$ ]] || die "--port 要是數字"
}

fp() { ssh-keygen -lf "$1" 2>/dev/null | awk 'NR==1{print $2}'; }
pub_line() { grep -E '^(ssh-|ecdsa-|sk-)' "$1" | head -1; }

need_key() {
    local priv="$1" pub="$2" what="$3"
    [ -r "$priv" ] || die "讀不到${what}私鑰:${priv:-<空白>}"
    [ -r "$pub" ] || die "讀不到${what}公鑰:${pub}"
    if [ -z "$(fp "$pub")" ] || ! pub_line "$pub" >/dev/null; then die "${pub} 不是 SSH 公鑰"; fi
}

ssh_base() {
    local key="$1"
    BASE=(ssh -o BatchMode=yes -o IdentitiesOnly=yes -o PreferredAuthentications=publickey
          -o RequestTTY=no -o ControlMaster=no -o ControlPath=none -o ConnectTimeout=10 -i "$key")
    [ -z "$PORT" ] || BASE+=(-p "$PORT")
    [ "${#SSH_OPTS[@]}" -eq 0 ] || BASE+=("${SSH_OPTS[@]}")
}

used_fp() { awk '/Server accepts key:/{for(i=1;i<=NF;i++) if($i ~ /^SHA256:/) k=$i} /Authenticated to/{u=k} END{print u}' "$1"; }

remote() {
    local key="$1" want="$2" script="$3" errf rc=0 used; shift 3
    ssh_base "$key"
    errf="$(mktemp)"
    printf '%s\n' "$script" | "${BASE[@]}" -v "${USER_NAME}@${HOST}" bash -s -- "$@" 2> "$errf" || rc=$?
    used="$(used_fp "$errf")"
    grep -v '^debug' "$errf" >&2 || true
    rm -f "$errf"
    [ "$used" = "$want" ] || die "登入用的 key(${used:-未知})不是指定的 ${want}"
    return "$rc"
}

login_ok() {
    local key="$1" want="$2" errf rc=0 used
    ssh_base "$key"
    errf="$(mktemp)"
    "${BASE[@]}" -n -v "${USER_NAME}@${HOST}" true >/dev/null 2> "$errf" || rc=$?
    used="$(used_fp "$errf")"
    LOST=0
    SSH_MSG="$(grep -v '^debug' "$errf" | tail -1)" || true
    if [ "$rc" -eq 255 ] && [[ "$SSH_MSG" != *'Permission denied'* ]]; then LOST=1; fi
    rm -f "$errf"
    [ "$rc" -eq 0 ] && [ "$used" = "$want" ]
}

R_ADD='set -e; umask 077
k="$(printf %s "$1" | base64 -d)"; body="$(printf "%s\n" "$k" | awk "{print \$2}")"
d="$HOME/.ssh"; f="$d/authorized_keys"
mkdir -p "$d"; chmod 700 "$d"; [ -e "$f" ] || : > "$f"
b="$f.bak-$2"; [ -e "$b" ] || cp -p "$f" "$b"
if awk -v b="$body" "{for(i=1;i<=NF;i++) if(\$i==b) f=1} END{exit !f}" "$f"; then echo "已有新 key"; else
if [ -s "$f" ] && [ -n "$(tail -c1 "$f")" ]; then printf "\n" >> "$f"; fi
printf "%s\n" "$k" >> "$f"; echo "加入新 key"; fi
chmod 600 "$f"'

R_DEL='set -e; umask 077
f="$HOME/.ssh/authorized_keys"
awk -v b="$2" "{for(i=1;i<=NF;i++) if(\$i==b) f=1} END{exit !f}" "$f" || { echo "authorized_keys 沒有要保留的 key,不移除" >&2; exit 3; }
t="$(mktemp "$f.tmp.XXXXXX")"; trap '"'"'rm -f "$t"'"'"' EXIT
awk -v b="$1" "{for(i=1;i<=NF;i++) if(\$i==b) next} {print}" "$f" > "$t"
chmod 600 "$t"; mv -f "$t" "$f"'

R_CAT='cat "$HOME/.ssh/authorized_keys"'

list_fps() {
    local key="$1" want="$2" tmp
    tmp="$(mktemp)"
    remote "$key" "$want" "$R_CAT" > "$tmp" || { rm -f "$tmp"; return 1; }
    ssh-keygen -lf "$tmp" 2>/dev/null || true
    rm -f "$tmp"
}

undo_add() {
    trap '' TERM
    exec >> "$MH_OUT" 2>&1
    if (remote "$OLD_KEY" "$1" "$R_DEL" "$2" "$3"); then echo "被中斷,已拿掉剛加入的新公鑰,舊 key 沒有動"
    else echo "被中斷,新公鑰可能還在 authorized_keys;舊 key 還能用,請手動檢查"; fi
    exit 143
}

rotate() {
    [ -n "$OLD_KEY" ] && [ -n "$NEW_KEY" ] || die "rotate 要有 --old-key 和 --new-key"
    NEW_PUB="${NEW_PUB:-$NEW_KEY.pub}"
    need_key "$OLD_KEY" "$OLD_KEY.pub" "舊"
    need_key "$NEW_KEY" "$NEW_PUB" "新"
    local ofp nfp obody nbody
    ofp="$(fp "$OLD_KEY.pub")"; nfp="$(fp "$NEW_PUB")"
    obody="$(pub_line "$OLD_KEY.pub" | awk '{print $2}')"; nbody="$(pub_line "$NEW_PUB" | awk '{print $2}')"
    [ "$ofp" != "$nfp" ] || die "新舊 key 是同一把"
    if ! login_ok "$OLD_KEY" "$ofp"; then
        if login_ok "$NEW_KEY" "$nfp"; then
            log "舊 key 已經登入不了、新 key 可以登入,看起來已經換好"
            if [[ "${CHANGING:-}" == *" ${NAME:-} "* ]]; then die "和剛才檢查的結果不同,可能有人同時在換,停下"; fi
            if [ "$DRY" -eq 0 ]; then remote "$NEW_KEY" "$nfp" "$R_DEL" "$obody" "$nbody" || die "確認移除舊 key 失敗"; fi
            list_fps "$NEW_KEY" "$nfp"
            return 0
        fi
        if [ "$MULTI$LOST" = 11 ]; then echo "錯誤:連不上 ${HOST},沒有修改:${SSH_MSG}" >&2; exit 69; fi
        die "舊 key(${ofp})登入不了 ${USER_NAME}@${HOST},沒有修改"
    fi
    local before
    log "目前的 authorized_keys:"; before="$(list_fps "$OLD_KEY" "$ofp")"; [ -z "$before" ] || sed 's/^/    /' <<< "$before"
    if [ "$DRY" -eq 1 ]; then
        echo "  (dry-run) 用舊 key 加入新 key ${nfp}"
        echo "  (dry-run) 用新 key 登入成功後移除舊 key ${ofp}"
        return 0
    fi
    if [[ -n "${CHANGING:-}" && "$CHANGING" != *" ${NAME:-} "* ]]; then die "和剛才檢查的結果不同,可能有人同時在換,沒有修改"; fi
    log "用舊 key 登入,加入新 key ${nfp}"
    local added
    if [ "$MULTI" -eq 1 ] && [[ "$before" != *"$nfp"* ]]; then
        trap '' PIPE
        printf -v undo 'undo_add %q %q %q' "$ofp" "$nbody" "$obody"
        trap 'eval "$undo"' TERM
    fi
    added="$(remote "$OLD_KEY" "$ofp" "$R_ADD" "$(pub_line "$NEW_PUB" | base64 -w0)" "$(date +%Y%m%d)")"
    printf '%s\n' "$added" | sed 's/^/    /'
    log "用新 key 登入確認"
    if ! login_ok "$NEW_KEY" "$nfp"; then
        if [ "$added" = "加入新 key" ]; then
            remote "$OLD_KEY" "$ofp" "$R_DEL" "$nbody" "$obody" \
                || die "新 key(${nfp})登入不了,拿掉剛加入的新公鑰也失敗;舊 key 還能用,請手動檢查 authorized_keys"
            die "新 key(${nfp})登入不了,已拿掉剛加入的新公鑰,舊 key 沒有動;請檢查新 key 的私鑰與公鑰是否成對"
        fi
        die "新 key(${nfp})登入不了,沒有移除任何 key(新公鑰原本就在 authorized_keys);舊 key 還能用,請檢查新 key"
    fi
    trap - TERM PIPE
    log "用新 key 登入,移除舊 key ${ofp}"
    remote "$NEW_KEY" "$nfp" "$R_DEL" "$obody" "$nbody" || die "移除舊 key 失敗"
    login_ok "$NEW_KEY" "$nfp" || die "移除舊 key 之後新 key 登入不了,請用 authorized_keys.bak-$(date +%Y%m%d) 還原"
    if login_ok "$OLD_KEY" "$ofp"; then die "移除之後舊 key 還能登入(可能在其他 AuthorizedKeysFile)"; fi
    [ "$MULTI$LOST" != 11 ] || die "新 key 可以登入,但連線中斷,無法確認舊 key 已失效;請用 check 確認"
    log "完成:新 key 可以登入、舊 key 已經登入不了"
    list_fps "$NEW_KEY" "$nfp" | sed 's/^/    /'
}

check() {
    [ -n "$KEY" ] || die "check 要有 --key"
    [ -r "$KEY" ] || die "讀不到私鑰:$KEY"
    local out have want e
    [ -r "$KEY.pub" ] || die "讀不到 $KEY.pub"
    out="$(list_fps "$KEY" "$(fp "$KEY.pub")")" || die "用 $KEY 登入不了 ${USER_NAME}@${HOST}"
    echo "$out"
    [ "${#EXPECT[@]}" -gt 0 ] || return 0
    for e in "${EXPECT[@]}"; do [ -n "$(fp "$e")" ] || die "$e 不是 SSH 公鑰"; done
    have="$(awk '{print $2}' <<< "$out" | sort -u)"
    want="$(for e in "${EXPECT[@]}"; do fp "$e"; done | sort -u)"
    if [ "$have" != "$want" ]; then
        echo "authorized_keys 和 --expect 不一樣"
        comm -23 <(echo "$have") <(echo "$want") | sed 's/^/  多出:/'
        comm -13 <(echo "$have") <(echo "$want") | sed 's/^/  缺少:/'
        return 1
    fi
    echo "authorized_keys 只有指定的 ${#EXPECT[@]} 把 key"
}

run_one() {
    NAME="$1"
    HOST="${MH_TARGET[$1]#*@}"
    export TMPDIR="$MH_LOG_DIR"
    "$cmd" 2>&1 | tee -- "$MH_OUT"
}

run_all() {
    local rc=0 opts=(--jobs "$JOBS")
    if [ "$MULTI" -eq 0 ]; then "$cmd"; return; fi
    CHANGE_FIRST=("${MH_HOSTS[@]}")
    if [ "$cmd" = rotate ] && [ "$DRY" -eq 0 ]; then
        opts+=(--disruptive)
        DRY=1
        change_first '(dry-run)' "$JOBS" run_one "${MH_HOSTS[@]}" || rc=$?
        DRY=0
    fi
    if [ "$rc" -eq 0 ]; then mh_run "${opts[@]}" -- run_one "${CHANGE_FIRST[@]}" || rc=$?; fi
    MH_ORDER=("${MH_HOSTS[@]}")
    : "${#MH_ORDER[@]}"
    [ "$rc" -ne 2 ] || exit 1
    show_hosts
    mh_summary
    retry_hosts --hosts-file "${ARGS[@]}"
    exit "$rc"
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
    rotate) parse "$@"; run_all ;;
    check)  parse "$@"; run_all ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
