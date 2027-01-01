#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
多台主機的 sssd 檢查與重連。NAS 的 LDAP 停過再恢復後,用這支讓各主機的 sssd 回到 Online。
在管理用電腦上執行,用 ssh 登入每台,以 sudo 執行:
  1. sssd 沒在執行、沒有 sssctl:只列出,不動作。
  2. 先清掉 --user 這個帳號的快取並查一次(讓 sssd 實際連 LDAP),
     再用 sssctl domain-status 查每個網域。
  3. 有網域是 Offline 才執行 sss_cache -E 與 systemctl restart sssd,
     再等它回到 Online、而且查得到帳號(最多 --wait 秒)。Online 的主機不動(除非加 --all)。
  4. 用 getent -s sss passwd <--user> 確認查得到 LDAP 帳號(只查 sssd,本機帳號不算)。
最後每台印一列結果。

用法(在 repo 的 ldap/ 目錄):
  bash sssd-reconnect.sh --user 帳號 [選項] 主機 [主機...]
  bash sssd-reconnect.sh --user 帳號 --inventory hosts.txt [選項]

  --user NAME          用來驗證的 LDAP 帳號(必要,不能是純數字)
  --hosts LIST         主機,逗號分隔(可以和後面的主機參數、--inventory 一起用)
  --inventory FILE     主機清單檔:一行一台,# 後面是註解,空行略過
  --jobs N             多台時同時處理的上限,預設 5。要重啟的主機先做一台,成功才同時做其他台,最多同時做一半;
                       有一台重啟後沒恢復就不再開始還沒做的。--dry-run 沒有這兩個限制
  --login USER         ssh 登入的帳號(沒給就照 ssh 設定)
  --identity FILE      ssh 私鑰
  --ssh-opt OPT        傳給 ssh 的 -o 選項,可以重複
  --wait SEC           重啟後等 Online 的秒數,預設 30
  --all                Online 的主機也清快取並重啟(還原 LDAP 資料庫後用)
  --password-stdin     sudo 密碼從標準輸入第一行讀(給沒有終端機的情況用)
  --dry-run            照樣連線、查狀態和帳號,但不清任何快取、不重啟;要重連的主機標「會重連」。
                       因為不清快取,停擺期間沒人查詢過的主機可能還顯示 Online。
  -h, --help           顯示這個說明

sudo 密碼:執行前輸入登入帳號的 sudo 密碼(不顯示);只經由 ssh 的標準輸入交給 sudo -S,
不會出現在命令列或畫面上。密碼錯誤就停止,不再連其他主機。
多台時先一台一台確認密碼,有一台通過才開始處理;最後列出總數、例外和只重跑那幾台的指令。
ssh 固定用 BatchMode(只用金鑰,不問密碼)、不配終端機;連線逾時 10 秒。

結果欄位:
  之前 / 之後   Online、Offline、查不到狀態,或 sssd 沒在執行、沒有 sssctl、沒有網域
  動作         不用、已重連(回到 Online 而且查得到帳號)、已重啟(重啟了但沒恢復)、
               重啟失敗、會重連(--dry-run)
  帳號         查得到、查不到
  結果         OK(Online 而且查得到帳號)、需要重連(--dry-run)、失敗、中途失敗、
               連不上、密碼錯誤、sudo 或遠端執行失敗、未執行(前面密碼錯誤,或前面的主機沒有恢復)、已中斷

結束碼:0 = 全部 OK;3 = 有主機連不上、密碼錯誤或 sudo 失敗;2 = 其他不是 OK 的情況
(含 --dry-run 發現要重連);1 = 參數錯誤。同時有 3 和 2 時回 3。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }

[ "${BASH_VERSINFO[0]:-0}" -ge 4 ] || die "需要 bash 4 以上"

unset PW
PW=""
WORK=""; JOBS=5; KEEP=(); USER_CHECK=""; INVENTORY=""; LOGIN=""; IDENT=""; WAIT=30; PW_STDIN=0; DRY=0; ALL=0
SSH_OPTS=()
CHECK=0
HOSTS=()

need() { [ $# -ge 2 ] && [ -n "$2" ] && [[ "$2" != -* ]] || die "$1 要給值(請看 --help)"; }

parse() {
    local h _hs=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --hosts|--inventory) ;;
            --all|--password-stdin|--dry-run) KEEP+=("$1") ;;
            -*) KEEP+=("$1" "${2:-}") ;;
        esac
        case "$1" in
            --user)           need "$@"; USER_CHECK="$2"; shift 2 ;;
            --hosts)          need "$@"; IFS=',' read -ra _hs <<< "$2"; for h in "${_hs[@]}"; do [ -z "$h" ] || HOSTS+=("$h"); done; shift 2 ;;
            --inventory)      need "$@"; INVENTORY="$2"; shift 2 ;;
            --jobs)           need "$@"; [[ "${2:?}" =~ ^([1-9]|[1-4][0-9]|50)$ ]] || die "--jobs 要是 1 到 50:$2"; JOBS="$2"; shift 2 ;;
            --login)          need "$@"; LOGIN="$2"; shift 2 ;;
            --identity)       need "$@"; IDENT="$2"; shift 2 ;;
            --ssh-opt)        need "$@"; SSH_OPTS+=(-o "$2"); shift 2 ;;
            --wait)           need "$@"; WAIT="$2"; shift 2 ;;
            --all)            ALL=1; shift ;;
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
        [ -z "$line" ] || HOSTS+=("$line")
    done
    return 0
}

check_args() {
    local h
    declare -A seen=()
    [ ${#HOSTS[@]} -gt 0 ] || die "要給主機(參數、--hosts 或 --inventory)"
    [ -n "$USER_CHECK" ] || die "要給 --user(用來驗證的 LDAP 帳號)"
    [[ "$USER_CHECK" =~ ^[A-Za-z0-9._][A-Za-z0-9._-]{0,63}$ ]] || die "--user 不合規則:$USER_CHECK"
    [[ ! "$USER_CHECK" =~ ^[0-9]+$ ]] || die "--user 不能是純數字(getent 會當成 uid)"
    [ -z "$LOGIN" ] || [[ "$LOGIN" =~ ^[A-Za-z0-9._][A-Za-z0-9._-]{0,63}$ ]] || die "--login 不合規則:$LOGIN"
    [ -z "$IDENT" ] || [ -r "$IDENT" ] || die "讀不到私鑰:$IDENT"
    [[ "$WAIT" =~ ^[0-9]{1,4}$ ]] || die "--wait 要是秒數:$WAIT"
    WAIT=$((10#$WAIT))
    for h in "${HOSTS[@]}"; do
        [[ "$h" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "主機名稱不合規則:$h"
        [ -z "${seen[$h]:-}" ] || die "主機重複:$h"
        seen["$h"]=1
    done
    [ ${#HOSTS[@]} -gt 1 ] || return 0
    local key
    declare -A same=()
    for h in "${HOSTS[@]}"; do
        key="$(ssh -G "${SSH_OPTS[@]}" "${LOGIN:+$LOGIN@}$h" 2>/dev/null | awk '$1=="hostname" {n=$2} $1=="port" {p=$2} END {if (n) print n":"p}' || true)"
        key="${key:-$h}"
        [ -z "${same[${key,,}]:-}" ] || die "主機重複:${same[${key,,}]} 和 $h 是同一台"
        same["${key,,}"]="$h"
    done
}

read_password() {
    if [ "$PW_STDIN" -eq 1 ]; then
        if [ -t 0 ]; then IFS= read -rs PW || true; echo >&2; else IFS= read -r PW || true; fi
    elif [ -t 0 ]; then
        IFS= read -rs -p "${LOGIN:-登入帳號}${LOGIN:+ }的 sudo 密碼:" PW || true; echo >&2
    else
        die "沒有終端機可以問密碼;要從標準輸入給請加 --password-stdin"
    fi
    [ -n "$PW" ] || die "沒有輸入 sudo 密碼"
}

remote() {
    export LC_ALL=C
    exec </dev/null
    local d doms=() before after action=none u=missing i deadline
    echo "SR:begin=1"
    if [ "$(systemctl is-active sssd 2>/dev/null || true)" != active ]; then
        echo "SR:before=not-running"; echo "SR:end=1"; return 0
    fi
    command -v sssctl >/dev/null 2>&1 || { echo "SR:before=no-sssctl"; echo "SR:end=1"; return 0; }
    status_all() {
        local s r=Online n=0
        for d in "${doms[@]}"; do
            n=$((n+1))
            s="$(timeout 15 sssctl domain-status -o "$d" 2>/dev/null | sed -n 's/^Online status:[[:space:]]*//p' | head -1)"
            case "$s" in
                Online) ;;
                Offline) r=Offline ;;
                *) [ "$r" = Offline ] || r=unknown ;;
            esac
        done
        [ "$n" -gt 0 ] || r=no-domain
        echo "$r"
    }
    probe() { timeout 15 getent -s sss passwd "$USER_CHECK" >/dev/null 2>&1; }
    mapfile -t doms < <(timeout 15 sssctl domain-list 2>/dev/null | sed 's/[[:space:]]*$//' | grep -v -x -e '' -e implicit_files || true)
    if [ "$DRY" -eq 0 ]; then
        sss_cache -u "$USER_CHECK" >/dev/null 2>&1 || true
        probe || true
    fi
    before="$(status_all)"
    echo "SR:before=$before"
    after="$before"
    if [ "$before" = Offline ] || { [ "$ALL" -eq 1 ] && [ "$before" = Online ]; }; then
        if [ "$DRY" -eq 1 ] || [ "$CHECK" -eq 1 ]; then
            action=would
        else
            sss_cache -E >/dev/null 2>&1 || true
            if timeout 120 systemctl restart sssd >/dev/null 2>&1; then
                action=restarted
                deadline=$((SECONDS + WAIT))
                for ((i = 0; i <= WAIT; i++)); do
                    u=missing; probe && u=ok
                    after="$(status_all)"
                    if [ "$u" = ok ] && [ "$after" = Online ]; then action=reconnected; break; fi
                    [ "$i" -lt "$WAIT" ] && [ "$SECONDS" -lt "$deadline" ] || break
                    sleep 1
                done
            else
                action=restart-failed
            fi
        fi
    fi
    u=missing; probe && u=ok
    [ "$action" = would ] || after="$(status_all)"
    echo "SR:action=$action"
    echo "SR:after=$after"
    echo "SR:user=$u"
    echo "SR:end=1"
}

payload() {
    declare -p DRY CHECK ALL WAIT USER_CHECK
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
        restarted) printf '已重啟' ;;
        would) printf '會重連' ;;
        restart-failed) printf '重啟失敗' ;;
        ok) printf '查得到' ;;
        missing) printf '查不到' ;;
        *) printf '%s' "${1:--}" ;;
    esac
}

check_password() {
    local rc=0 asked=0 err="$WORK/$1.err"
    printf '%s\n' "$PW" | ssh "${SSH[@]}" -- "${LOGIN:+$LOGIN@}$1" "sudo -S -k -p SR-ASKED true" 2> "$err" || rc=$?
    ! grep -q SR-ASKED "$err" || { asked=1; touch "$WORK/asked"; }
    sed -i 's/SR-ASKED//g' "$err"
    cat "$err" >&2
    echo "$rc" > "$WORK/$1.rc"
    [ "$rc" -ne 0 ] || return 0
    [ "$rc" -ne 255 ] || return 69
    [ "$asked" -eq 0 ] || return 77
    return 1
}

reconnect_one() {
    local rc=0 asked=0 raw err="$WORK/$1.err"
    printf '%s\n' "$PW" | ssh "${SSH[@]}" -- "${LOGIN:+$LOGIN@}$1" "${remote_cmd/-p \'\'/-p SR-ASKED}" > "$MH_OUT" 2> "$err" || rc=$?
    echo "$rc" > "$WORK/$1.rc"
    ! grep -q SR-ASKED "$err" || asked=1
    sed -i 's/SR-ASKED//g' "$err"
    raw="$(< "$MH_OUT")"
    printf '%s\n' "$raw"
    cat "$err" >&2
    if [[ "$raw" != *SR:begin=* ]]; then
        [ "$rc" -ne 255 ] || return 69
        [ "$asked" -eq 0 ] || return 77
        return 1
    fi
    [[ "$rc" -ne 255 && "$raw" == *SR:end=1* ]] || return 1
    [[ "$raw" != *SR:action=restart-failed* ]] || return 1
    [[ "$raw" != *SR:action=re* ]] || [[ "$raw" == *SR:after=Online*SR:user=ok* ]]
}

probe_one() {
    local remote_cmd="$check_cmd"
    reconnect_one "$1"
}

run_batch() {
    local h r rc
    : "${MH_NAME:=sssd-reconnect}"
    source "$(dirname -- "${BASH_SOURCE[0]}")/../multi-host/multi-host.sh"
    for h in "${HOSTS[@]}"; do
        if [ ! -e "$WORK/asked" ]; then
            rc=0; mh_run -- check_password "$h" || rc=$?
            STATE[$h]="${MH_STATE[$h]}"
            [ "$rc" -le 1 ] || SIGNAL="$rc"
            if [ -n "$SIGNAL" ] || [ "${STATE[$h]}" = auth ]; then
                for r in "${READY[@]}"; do STATE[$r]=skipped; done
                return 0
            fi
            if [ "${STATE[$h]}" != ok ]; then rm -f "$WORK/asked"; continue; fi
        fi
        READY+=("$h")
    done
    [ ${#READY[@]} -gt 0 ] || return 0
    if [ "$DRY" -eq 1 ]; then
        rc=0; mh_run --jobs "$JOBS" -- reconnect_one "${READY[@]}" || rc=$?
        for h in "${READY[@]}"; do STATE[$h]="${MH_STATE[$h]}"; done
        [ "$rc" -le 1 ] || SIGNAL="$rc"
        return 0
    fi
    local check_cmd need=()
    check_cmd="sudo -S -k -p '' bash -c \"\$(printf %s $(CHECK=1; payload | base64 | tr -d '\n') | base64 -d)\""
    rc=0; mh_run --jobs "$JOBS" -- probe_one "${READY[@]}" || rc=$?
    [ "$rc" -le 1 ] || SIGNAL="$rc"
    for h in "${READY[@]}"; do
        STATE[$h]="${MH_STATE[$h]}"
        if [ "${STATE[$h]}" = ok ] && grep -qx 'SR:action=would' "$(mh_out "$h")"; then need+=("$h"); STATE[$h]=skipped; fi
    done
    [ -z "$SIGNAL" ] && [[ " ${STATE[*]} " != *" auth "* ]] && [ ${#need[@]} -gt 0 ] || return 0
    rc=0; mh_run --disruptive --jobs "$JOBS" -- reconnect_one "${need[@]}" || rc=$?
    for h in "${need[@]}"; do STATE[$h]="${MH_STATE[$h]}"; done
    [ "$rc" -le 1 ] || SIGNAL="$rc"
}

report_batch() {
    echo "總共 ${#HOSTS[@]} 台,OK $(( ${#HOSTS[@]} - ${#REDO[@]} )) 台,例外 ${#REDO[@]} 台"
    [ ${#REDO[@]} -gt 0 ] || return 0
    echo "例外:${REDO[*]}"
    echo "各台紀錄:$MH_LOG_DIR"
    echo "只重跑這些主機:"
    printf '%q ' bash "$(readlink -f "${BASH_SOURCE[0]}")" "${KEEP[@]}" --hosts
    (IFS=,; echo "${REDO[*]}")
}

main() {
    local h t raw rc b64 remote_cmd line result BAD=0 DOWN=0 MULTI=0 SIGNAL="" REDO=()
    local -A R=() STATE=()
    local READY=()
    SSH=(-T -o BatchMode=yes -o RequestTTY=no "${SSH_OPTS[@]}" -o ConnectTimeout=10 -o ServerAliveInterval=10 -o ServerAliveCountMax=3)
    [ -z "$IDENT" ] || SSH+=(-i "$IDENT" -o IdentitiesOnly=yes)
    ERR="$(mktemp)"
    trap 'rm -rf "$ERR" "$WORK"' EXIT
    b64="$(payload | base64 | tr -d '\n')"
    remote_cmd="sudo -S -k -p '' bash -c \"\$(printf %s $b64 | base64 -d)\""
    [ "$DRY" -eq 0 ] || echo "(dry-run)只檢查,不清快取、不重啟" >&2
    if [ ${#HOSTS[@]} -gt 1 ]; then
        MULTI=1
        WORK="$(mktemp -d)"
        run_batch
    fi
    echo "| 主機 | 之前 | 動作 | 之後 | 帳號 $USER_CHECK | 結果 |"
    echo "|---|---|---|---|---|---|"
    for h in "${HOSTS[@]}"; do
        rc=0
        if [ "$MULTI" -eq 1 ]; then
            REDO+=("$h")
            case "${STATE[$h]:-skipped}" in
                skipped)
                    result="未執行"
                    if [[ " ${STATE[*]} " == *" auth "* ]]; then result+="(前面密碼錯誤)"
                    elif [ -z "$SIGNAL" ]; then result+="(前面的主機沒有恢復)"; fi
                    BAD=1
                    echo "| $h | - | - | - | - | $result |"
                    continue ;;
                stopped)
                    BAD=1
                    echo "| $h | - | - | - | - | 已中斷 |"
                    continue ;;
            esac
            raw=""
            [[ " ${READY[*]} " != *" $h "* ]] || raw="$(< "$(mh_out "$h")")"
            rc="$(< "$WORK/$h.rc")"
            cp "$WORK/$h.err" "$ERR"
            [ ! -s "$ERR" ] || echo "==> $h" >&2
        else
            t="${LOGIN:+$LOGIN@}$h"
            echo "==> $h" >&2
            : > "$ERR"
            raw="$(printf '%s\n' "$PW" | ssh "${SSH[@]}" -- "$t" "$remote_cmd" 2>"$ERR")" || rc=$?
        fi
        R=()
        while IFS= read -r line; do
            [[ "$line" =~ ^SR:([a-z]+)=(.*)$ ]] && R["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
        done <<< "$raw"
        if [ "$rc" -eq 255 ] || [ -z "${R[begin]:-}" ]; then
            DOWN=1
            if [ "$rc" -eq 255 ]; then
                result="連不上"
            elif grep -qi 'incorrect password' "$ERR" || [ "${STATE[$h]:-}" = auth ]; then
                result="密碼錯誤"
            else
                result="sudo 或遠端執行失敗"
            fi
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
        if [ "${R[action]}" = would ]; then
            result="需要重連"; BAD=1
        elif [ "${R[action]}" != restart-failed ] && [ "${R[after]}" = Online ] && [ "${R[user]:-}" = ok ]; then
            result=OK
            [ "$MULTI" -eq 0 ] || unset 'REDO[-1]'
        else
            result="失敗"; BAD=1
        fi
        echo "| $h | $(label "${R[before]}") | $(label "${R[action]}") | $(label "${R[after]}") | $(label "${R[user]:-}") | $result |"
    done
    [ "$MULTI" -eq 0 ] || report_batch
    [ -z "$SIGNAL" ] || return "$SIGNAL"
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
