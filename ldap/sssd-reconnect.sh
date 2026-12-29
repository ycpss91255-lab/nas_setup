#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
多台主機的 sssd 檢查與重連。NAS 的 LDAP 停過再恢復後,用這支讓各主機的 sssd 回到 Online。
在管理用電腦上執行,逐台用 ssh 登入,以 sudo 執行:
  1. sssd 沒在執行、沒有 sssctl:只列出,不動作。
  2. sssctl domain-status 查每個網域;有網域是 Offline 才執行 sss_cache -E 與 systemctl restart sssd,
     再等它回到 Online(最多 --wait 秒)。Online 的主機不動。
  3. 用 getent -s sss passwd <--user> 確認查得到 LDAP 帳號(只查 sssd,本機帳號不算)。
最後每台印一列結果。

用法:
  bash sssd-reconnect.sh --user 帳號 [選項] 主機 [主機...]
  bash sssd-reconnect.sh --user 帳號 --inventory hosts.txt [選項]

  --user NAME          用來驗證的 LDAP 帳號(必要)
  --hosts LIST         主機,逗號分隔(可以和後面的主機參數、--inventory 一起用)
  --inventory FILE     主機清單檔:一行一台,# 開頭是註解,空行略過
  --login USER         ssh 登入的帳號(沒給就照 ssh 設定)
  --identity FILE      ssh 私鑰
  --ssh-opt OPT        傳給 ssh 的 -o 選項,可以重複
  --wait SEC           重啟後等 Online 的秒數,預設 30
  --password-stdin     sudo 密碼從標準輸入第一行讀(給沒有終端機的情況用)
  --dry-run            照樣連線、查狀態和帳號,但不清快取、不重啟;Offline 的主機標「會重連」
  -h, --help           顯示這個說明

sudo 密碼:沒有 --password-stdin 時,開始前在終端機問一次(不顯示),所有主機共用;
密碼只經由 ssh 的標準輸入交給 sudo,不會出現在命令列或畫面上。主機登入用 ssh 金鑰(BatchMode)。

結果欄位:
  之前 / 之後   Online、Offline,或 sssd 沒在執行、沒有 sssctl、沒有網域
  動作         不用、已重連、會重連(--dry-run)、重啟失敗
  帳號         查得到、查不到
  結果         OK = Online 而且查得到帳號

結束碼:0 = 全部 OK,2 = 有主機不是 OK(含 --dry-run 發現 Offline),3 = 有主機連不上或 sudo 失敗,1 = 參數錯誤。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }

USER_CHECK=""; INVENTORY=""; LOGIN=""; IDENT=""; WAIT=30; PW_STDIN=0; DRY=0
SSH_OPTS=()
HOSTS=()

parse() {
    local h
    while [ $# -gt 0 ]; do
        case "$1" in
            --user)           USER_CHECK="${2:?}"; shift 2 ;;
            --hosts)          IFS=',' read -ra _hs <<< "${2:?}"; for h in "${_hs[@]}"; do [ -z "$h" ] || HOSTS+=("$h"); done; shift 2 ;;
            --inventory)      INVENTORY="${2:?}"; shift 2 ;;
            --login)          LOGIN="${2:?}"; shift 2 ;;
            --identity)       IDENT="${2:?}"; shift 2 ;;
            --ssh-opt)        SSH_OPTS+=(-o "${2:?}"); shift 2 ;;
            --wait)           WAIT="${2:?}"; shift 2 ;;
            --password-stdin) PW_STDIN=1; shift ;;
            --dry-run)        DRY=1; shift ;;
            -h|--help)        usage 0 ;;
            -*)               die "不認得的參數:$1(請看 --help)" ;;
            *)                HOSTS+=("$1"); shift ;;
        esac
    done
}

load_inventory() {
    [ -n "$INVENTORY" ] || return 0
    [ -r "$INVENTORY" ] || die "讀不到主機清單:$INVENTORY"
    local line lines=()
    mapfile -t lines < "$INVENTORY"
    for line in "${lines[@]}"; do
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
        [ -n "$line" ] && HOSTS+=("$line")
    done
}

check_args() {
    local h
    declare -A seen=()
    [ ${#HOSTS[@]} -gt 0 ] || die "要給主機(參數、--hosts 或 --inventory)"
    [ -n "$USER_CHECK" ] || die "要給 --user(用來驗證的 LDAP 帳號)"
    [[ "$USER_CHECK" =~ ^[A-Za-z0-9._][A-Za-z0-9._-]{0,63}$ ]] || die "--user 不合規則:$USER_CHECK"
    [ -z "$LOGIN" ] || [[ "$LOGIN" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "--login 不合規則:$LOGIN"
    [[ "$WAIT" =~ ^[0-9]{1,4}$ ]] || die "--wait 要是秒數:$WAIT"
    for h in "${HOSTS[@]}"; do
        [[ "$h" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "主機名稱不合規則:$h"
        [ -z "${seen[$h]:-}" ] || die "主機重複:$h"
        seen["$h"]=1
    done
}

read_password() {
    if [ "$PW_STDIN" -eq 1 ]; then
        IFS= read -r PW || [ -n "${PW:-}" ] || die "標準輸入沒有密碼"
    elif [ -t 0 ]; then
        IFS= read -rs -p "sudo 密碼(所有主機共用):" PW; echo >&2
    else
        die "沒有終端機可以問密碼;要從標準輸入給請加 --password-stdin"
    fi
}

remote() {
    export LC_ALL=C
    exec </dev/null
    local d doms=() before after action=none i
    echo "SR:begin=1"
    command -v sssctl >/dev/null 2>&1 || { echo "SR:before=no-sssctl"; echo "SR:end=1"; return 0; }
    if [ "$(systemctl is-active sssd 2>/dev/null || true)" != active ]; then
        echo "SR:before=not-running"; echo "SR:end=1"; return 0
    fi
    status_all() {
        local s r=Online n=0
        for d in "${doms[@]}"; do
            n=$((n+1))
            s="$(sssctl domain-status -o "$d" 2>/dev/null | sed -n 's/^Online status:[[:space:]]*//p' | head -1)"
            case "$s" in
                Online) ;;
                Offline) r=Offline ;;
                *) [ "$r" = Offline ] || r=unknown ;;
            esac
        done
        [ "$n" -gt 0 ] || r=no-domain
        echo "$r"
    }
    mapfile -t doms < <(sssctl domain-list 2>/dev/null | sed 's/[[:space:]]*$//' | grep -v -x -e '' -e implicit_files || true)
    before="$(status_all)"
    echo "SR:before=$before"
    after="$before"
    if [ "$before" = Offline ]; then
        if [ "$DRY" -eq 1 ]; then
            action=would
        else
            sss_cache -E >/dev/null 2>&1 || true
            if systemctl restart sssd >/dev/null 2>&1; then
                action=reconnected
                for ((i = 0; i <= WAIT; i++)); do
                    getent -s sss passwd "$USER_CHECK" >/dev/null 2>&1 || true
                    after="$(status_all)"
                    [ "$after" = Online ] && break
                    [ "$i" -lt "$WAIT" ] && sleep 1
                done
            else
                action=restart-failed
                after="$(status_all)"
            fi
        fi
    fi
    echo "SR:action=$action"
    echo "SR:after=$after"
    if getent -s sss passwd "$USER_CHECK" >/dev/null 2>&1; then echo "SR:user=ok"; else echo "SR:user=missing"; fi
    echo "SR:end=1"
}

payload() {
    declare -p DRY WAIT USER_CHECK
    declare -f remote
    echo remote
}

label() {
    case "$1" in
        Online|Offline) printf '%s' "$1" ;;
        not-running) printf 'sssd 沒在執行' ;;
        no-sssctl) printf '沒有 sssctl' ;;
        no-domain) printf '沒有網域' ;;
        unknown) printf '查不到狀態' ;;
        none) printf '不用' ;;
        reconnected) printf '已重連' ;;
        would) printf '會重連' ;;
        restart-failed) printf '重啟失敗' ;;
        ok) printf '查得到' ;;
        missing) printf '查不到' ;;
        *) printf '%s' "${1:--}" ;;
    esac
}

main() {
    local h t raw rc b64 remote_cmd line result BAD=0 DOWN=0
    local -A R=()
    SSH=(-o BatchMode=yes -o ConnectTimeout=10 "${SSH_OPTS[@]}")
    [ -z "$IDENT" ] || SSH+=(-i "$IDENT" -o IdentitiesOnly=yes)
    ERR="$(mktemp)"
    trap 'rm -f "$ERR"' EXIT
    b64="$(payload | base64 -w0)"
    remote_cmd="sudo -S -k -p '' bash -c \"\$(printf %s $b64 | base64 -d)\""
    [ "$DRY" -eq 0 ] || echo "(dry-run)只檢查,不清快取、不重啟" >&2
    echo "| 主機 | 之前 | 動作 | 之後 | 帳號 $USER_CHECK | 結果 |"
    echo "|---|---|---|---|---|---|"
    for h in "${HOSTS[@]}"; do
        t="${LOGIN:+$LOGIN@}$h"; rc=0
        echo "==> $h" >&2
        raw="$(printf '%s\n' "$PW" | ssh "${SSH[@]}" -- "$t" "$remote_cmd" 2>"$ERR")" || rc=$?
        R=()
        while IFS= read -r line; do
            [[ "$line" =~ ^SR:([a-z]+)=(.*)$ ]] && R["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
        done <<< "$raw"
        if [ -z "${R[begin]:-}" ]; then
            DOWN=1
            if [ "$rc" -eq 255 ]; then result="連不上"; else result="sudo 失敗"; fi
            [ ! -s "$ERR" ] || echo "    $(tail -n 1 "$ERR")" >&2
            echo "| $h | - | - | - | - | $result |"
            continue
        fi
        if [ -z "${R[end]:-}" ]; then
            BAD=1
            echo "| $h | $(label "${R[before]:-}") | $(label "${R[action]:-}") | - | - | 中途失敗 |"
            continue
        fi
        if [ -z "${R[after]:-}" ]; then
            BAD=1
            echo "| $h | $(label "${R[before]}") | 不用 | - | - | 失敗 |"
            continue
        fi
        if [ "${R[after]}" = Online ] && [ "${R[user]:-}" = ok ]; then
            result=OK
        elif [ "${R[action]}" = would ]; then
            result="需要重連"; BAD=1
        else
            result="失敗"; BAD=1
        fi
        echo "| $h | $(label "${R[before]}") | $(label "${R[action]}") | $(label "${R[after]}") | $(label "${R[user]:-}") | $result |"
    done
    [ "$DOWN" -eq 0 ] || return 3
    [ "$BAD" -eq 0 ] || return 2
    return 0
}

case "${1:-}" in
    "") usage ;;
esac
parse "$@"
load_inventory
check_args
read_password
rc=0; main || rc=$?
exit "$rc"
