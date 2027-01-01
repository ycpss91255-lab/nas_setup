#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
依 CSV(Notion 匯出)比對、修正每台主機的登入與 sudo 權限。

用法(在管理用電腦上):
  bash onboard/access-sync.sh desired --csv FILE --roles FILE
  bash onboard/access-sync.sh check   --csv FILE --roles FILE [--hosts LIST] [連線選項]
  bash onboard/access-sync.sh apply   --csv FILE --roles FILE --hosts LIST [--dry-run] [連線選項]
  bash onboard/access-sync.sh import  --csv 匯出檔 --roles FILE --into hosts.csv [--allow-removed LIST]

  --csv FILE           主機權限表(Notion 匯出的 CSV,格式見 README)
  --roles FILE         角色對照檔:角色=LDAP 群組(格式見 access-roles.conf.example)
  --hosts LIST         只處理這些主機(逗號分隔,要在 CSV 裡);apply 一定要給
  --hosts-file FILE    主機清單,每行「主機 [SSH 目標]」,可和 --hosts 一起用
  --jobs N             同時處理的主機數上限,1 到 50,預設 5
  --dry-run            (apply)只列出會改的內容
  --login USER         登入帳號,預設由 ssh 設定決定
  --identity KEY       ssh 私鑰
  --sudo-pw-file FILE  登入帳號的 sudo 密碼檔(600);沒給就用 sudo -n
  --ssh-opt OPT        多給 ssh 的 -o 選項,可重複
  --rollback-after SEC (apply)修改後這麼多秒內沒有確認就自動還原,預設 300,0 = 不排定
  --into FILE          (import)要覆蓋的主機權限表(通常是私有 repo 的 access/hosts.csv)
  --allow-removed LIST (import)確定要從表裡拿掉的主機(逗號分隔)
  -h, --help           顯示這份說明

desired 印出 CSV 換算後每台的「登入群組、sudo 群組、保留本機帳號」,不連線。
check 只讀;apply 只修正 sssd 的 simple_allow_groups 與 sudoers.d/90-ldap-groups,
其他偏差(sshd、其他 sudoers、本機帳號)只列出,要手動處理。
兩台以上同時處理。apply 先做一台,通過後再同時做其他台(最多一半);有一台修改失敗就不再開始下一台。
import 檢查 Notion 匯出檔(不能有密碼類欄位、原本納管的主機不能少)後覆蓋 --into,不連線。

結束碼:
  check:0 = 沒有偏差,2 = 有偏差,3 = 有主機連不上或收集失敗
  apply:0 = 完成且沒有偏差,2 = 還有要手動處理的偏差,3 = 有主機連不上,1 = 修改失敗(已還原)
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
DIR="$(dirname "$SELF")"
HOST_SCRIPT="$DIR/access-sync-host.sh"
MARK="ACCESS-SYNC-SCRIPT"
MODE=""; CSV=""; ROLES=""; HOSTS=""; INTO=""; REMOVED=""; DRY=0; LOGIN=""; IDENT=""; PWFILE=""; EXTRA=(); WAIT=300; ADMIN=""
HOSTS_FILE=""; JOBS=5; ARGS=("$@")
WORK=""
declare -A TARGET=()
declare -A WANT_ALLOW=() WANT_SUDO=() WANT_KEEP=() KNOWN_MATCH=()
ORDER=()

cleanup() {
    [ -n "$WORK" ] || return 0
    local s
    for s in "$WORK"/cm-*; do [ -S "$s" ] && ssh -o ControlPath="$s" -O exit x >/dev/null 2>&1 || true; done
    rm -rf "$WORK"
}
trap cleanup EXIT

parse() {
    [ $# -gt 0 ] || usage
    case "$1" in desired|check|apply|import) MODE="$1"; shift ;; -h|--help) usage 0 ;; *) die "不認得的模式:$1(desired、check、apply、import)" ;; esac
    while [ $# -gt 0 ]; do
        case "$1" in
            --csv)          CSV="${2:?}"; shift 2 ;;
            --roles)        ROLES="${2:?}"; shift 2 ;;
            --hosts)        HOSTS="${2:?}"; shift 2 ;;
            --hosts-file)   HOSTS_FILE="${2:?}"; shift 2 ;;
            --jobs)         JOBS="${2:?}"; shift 2 ;;
            --dry-run)      DRY=1; shift ;;
            --login)        LOGIN="${2:?}"; shift 2 ;;
            --identity)     IDENT="${2:?}"; shift 2 ;;
            --sudo-pw-file) PWFILE="${2:?}"; shift 2 ;;
            --ssh-opt)      EXTRA+=(-o "${2:?}"); shift 2 ;;
            --rollback-after) WAIT="${2:?}"; shift 2 ;;
            --into)         INTO="${2:?}"; shift 2 ;;
            --allow-removed) REMOVED="${2:?}"; shift 2 ;;
            -h|--help)      usage 0 ;;
            *)              die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    [ -r "$CSV" ] || die "讀不到 --csv:${CSV:-<沒給>}"
    [ -r "$ROLES" ] || die "讀不到 --roles:${ROLES:-<沒給>}"
    [ -z "$LOGIN" ] || [[ "$LOGIN" =~ ^[A-Za-z0-9._-]+$ ]] || die "--login 不合規則:$LOGIN"
    if [ -n "$PWFILE" ]; then
        [ -f "$PWFILE" ] && [ -r "$PWFILE" ] || die "讀不到 --sudo-pw-file:$PWFILE"
        [ -n "$(head -n1 "$PWFILE")" ] || die "--sudo-pw-file 第一行是空的"
        case "$(stat -c %a "$PWFILE")" in 600|400) ;; *) die "--sudo-pw-file 的權限要是 600" ;; esac
    fi
    [ "$MODE" != apply ] || [ -n "$HOSTS$HOSTS_FILE" ] || die "apply 一定要用 --hosts 或 --hosts-file 指定主機"
    [ "$MODE" != import ] || [ -n "$INTO" ] || die "import 一定要用 --into 指定要覆蓋的表"
    [ "$MODE" = import ] || [ -z "$INTO$REMOVED" ] || die "--into、--allow-removed 只用在 import"
    [[ "$JOBS" =~ ^([1-9]|[1-4][0-9]|50)$ ]] || die "--jobs 要給 1 到 50 的整數"
    [[ "$WAIT" =~ ^[0-9]+$ ]] || die "--rollback-after 要是秒數"
    local o
    for o in "${EXTRA[@]}"; do
        [[ "${o,,}" != control* && "${o,,}" != requesttty* && "${o,,}" != batchmode* ]] || die "--ssh-opt 不能改 ${o%%=*}(工具自己控制)"
    done
}

load_multi() {
    ! declare -F mh_run >/dev/null || return 0
    export MH_NAME=access-sync
    . "$DIR/multi.sh"
}

load_desired() {
    local out h a s k
    out="$(python3 -I "$DIR/access-csv.py" "$CSV" "$ROLES")" || exit 1
    while IFS=$'\x1f' read -r h a s k; do
        [ -n "$h" ] || continue
        if [ "$h" = "#ADMIN_USER" ]; then ADMIN="$a"; continue; fi
        if [ "$h" = "#SSHD_MATCH" ]; then KNOWN_MATCH[${a,,}]+="${s}"$'\n'; continue; fi
        WANT_ALLOW[$h]="$a"; WANT_SUDO[$h]="$s"; WANT_KEEP[$h]="$k"; ORDER+=("$h")
    done <<< "$out"
    if [ -n "$HOSTS$HOSTS_FILE" ]; then
        local sel=() x
        IFS=',' read -ra _hs <<< "$HOSTS"
        if [ -n "$HOSTS_FILE" ]; then
            load_multi
            mh_hosts_file "$HOSTS_FILE" || exit 1
            for x in "${MH_HOSTS[@]}"; do TARGET[$x]="${MH_TARGET[$x]}"; done
            _hs+=("${MH_HOSTS[@]}")
        fi
        for x in "${_hs[@]}"; do
            [ -n "$x" ] || continue
            [ -n "${WANT_ALLOW[$x]+x}" ] || die "--hosts 的 ${x} 不在 CSV 裡(或「納管」是 No)"
            [[ " ${sel[*]} " == *" $x "* ]] || sel+=("$x")
        done
        ORDER=("${sel[@]}")
    fi
    [ ${#ORDER[@]} -gt 0 ] || die "CSV 裡沒有要處理的主機"
}

minus() { comm -23 <(tr ',' '\n' <<< "$1" | grep -v '^$' | sort -u) <(tr ',' '\n' <<< "$2" | grep -v '^$' | sort -u) | paste -sd, - || true; }
inlist() { [ -n "$1" ] && [[ ",$2," == *",$1,"* ]]; }

sudo_prefix() {
    if [ "${LOGIN:-}" = root ]; then printf ''
    elif [ -n "$PWFILE" ]; then printf 'sudo -S -k -p "" '
    else printf 'sudo -n '; fi
}

ssh_opts() {
    local o=(-T -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes)
    [ -z "$IDENT" ] || o+=(-i "$IDENT" -o IdentitiesOnly=yes)
    [ -z "$LOGIN" ] || o+=(-l "$LOGIN")
    printf '%s\n' "${o[@]}" "${EXTRA[@]}"
}

remote() {
    local host="$1" ctl="$2"; shift 2
    local cmd o
    if [ -n "$ctl" ]; then o=(-o ControlMaster=auto -o "ControlPath=$ctl" -o ControlPersist=600); else o=(-o ControlMaster=no -o ControlPath=none); fi
    mapfile -t -O "${#o[@]}" o < <(ssh_opts)
    cmd="$(sudo_prefix)bash -c 'IFS= read -r m; [ \"\$m\" = ${MARK} ] || { echo 錯誤:sudo 沒有讀走密碼,不執行 >&2; exit 97; }; s=\"\$(cat)\"; eval \"\$s\"' access-sync-host $(printf '%q ' "$@")"
    [ "$1" != collect ] || cmd+=' "${SSH_CONNECTION%% *}"'
    { if [ -n "$PWFILE" ] && [ "${LOGIN:-}" != root ]; then printf '%s\n' "$(head -n1 "$PWFILE")"; fi
      echo "$MARK"; cat "$HOST_SCRIPT"; } | ssh "${o[@]}" "${TARGET[$host]:-$host}" "$cmd"
}

verify_login() {
    local host="$1" o=(-o ControlMaster=no -o ControlPath=none)
    mapfile -t -O 4 o < <(ssh_opts)
    if [ -n "$PWFILE" ] && [ "${LOGIN:-}" != root ]; then printf '%s\n' "$(head -n1 "$PWFILE")" | ssh "${o[@]}" "${TARGET[$host]:-$host}" "$(sudo_prefix)true" >/dev/null 2>&1
    else ssh "${o[@]}" "${TARGET[$host]:-$host}" "$(sudo_prefix)true" < /dev/null >/dev/null 2>&1; fi
}

declare -A L=()
LIST_RULE=(); LIST_NOPW=(); LIST_LSUDO=(); LIST_MEMBER=(); LIST_LOCAL=(); LIST_SNIP=(); LIST_INC=(); LIST_MATCH=()

parse_live() {
    L=(); LIST_RULE=(); LIST_NOPW=(); LIST_LSUDO=(); LIST_MEMBER=(); LIST_LOCAL=(); LIST_SNIP=(); LIST_INC=(); LIST_MATCH=()
    local line k v begin=0 end=0
    while IFS= read -r line; do
        line="${line%$'\r'}"
        case "$line" in
            ACCESS:begin) [ "$begin" -eq 0 ] || return 1; begin=1; continue ;;
            ACCESS:end)   [ "$begin" -eq 1 ] && [ "$end" -eq 0 ] || return 1; end=1; continue ;;
        esac
        [ "$begin" -eq 1 ] && [ "$end" -eq 0 ] && [[ "$line" == *=* ]] || continue
        k="${line%%=*}"; v="${line#*=}"
        case "$k" in
            sshd_allowgroups|sshd_allowusers|sshd_denygroups|sshd_denyusers) L[$k]="${L[$k]:+${L[$k]},}$v" ;;
            snippet)     LIST_SNIP+=("$v") ;;
            sudo_include) LIST_INC+=("$v") ;;
            sudo_rule)   LIST_RULE+=("$v") ;;
            nopasswd)    LIST_NOPW+=("$v") ;;
            ldap_sudo)   LIST_LSUDO+=("$v") ;;
            priv_member) LIST_MEMBER+=("$v") ;;
            sss_priv_group) L[sss_priv]="${L[sss_priv]:+${L[sss_priv]},}$v" ;;
            sshd_match)  LIST_MATCH+=("$v") ;;
            local)       LIST_LOCAL+=("$v") ;;
            loginable)   L[loginable]="${L[loginable]:+${L[loginable]},}$v" ;;
            *)           L[$k]="$v" ;;
        esac
    done <<< "$1"
    [ "$begin" -eq 1 ] && [ "$end" -eq 1 ]
}

FIX=(); MANUAL=(); KNOWN=(); SET_ALLOW=0; SET_SUDO=0; LIVE_SUDO=""; COLLECT_RC=0

compare() {
    local h="$1" want_a="${WANT_ALLOW[$1]}" want_s="${WANT_SUDO[$1]}" keep="${WANT_KEEP[$1]}"
    local x g name live_a extra miss odd=0 ok_users
    FIX=(); MANUAL=(); KNOWN=(); SET_ALLOW=0; SET_SUDO=0
    ok_users="${ADMIN}${keep:+,$keep}"
    if [ "${L[sssd]:-}" != present ]; then
        MANUAL+=("沒有 sssd 設定(這台還沒做 onboard 的 ldap 步驟)")
    elif [ "${L[domains]:-0}" != 1 ]; then
        MANUAL+=("sssd 有 ${L[domains]:-0} 個 domain,工具只處理剛好一個 domain 的設定")
    elif [ "${L[provider]:-}" != simple ]; then
        MANUAL+=("sssd 的 access_provider 是 ${L[provider]:-<沒設定>},不是 simple")
    else
        live_a="${L[allow_groups]:-}"
        if [ -z "$live_a" ]; then
            FIX+=("sssd 沒有 simple_allow_groups(simple 規則清單空白等於所有人都能登入)"); SET_ALLOW=1
        else
            extra="$(minus "$live_a" "$want_a")"; miss="$(minus "$want_a" "$live_a")"
            [ -z "$extra" ] || { FIX+=("登入群組多出:${extra}"); SET_ALLOW=1; }
            [ -z "$miss" ] || { FIX+=("登入群組缺少:${miss}"); SET_ALLOW=1; }
        fi
        if [ "$SET_ALLOW" -eq 1 ] && { [ "${L[sssd_symlink]:-0}" = 1 ] || [ "${L[allow_lines]:-1}" -gt 1 ] || [ -n "${L[dup_keys]:-}" ] || [ ${#LIST_SNIP[@]} -gt 0 ]; }; then
            MANUAL+=("登入群組和 CSV 不同，但 sssd.conf 是符號連結、設定重複或 conf.d 有覆寫，不自動修改:${FIX[*]}")
            FIX=(); SET_ALLOW=0
        fi
    fi
    [ -z "${L[allow_users]:-}" ] || MANUAL+=("sssd simple_allow_users 有帳號:${L[allow_users]}")
    [ -z "${L[deny_groups]:-}" ] || MANUAL+=("sssd simple_deny_groups 有群組:${L[deny_groups]}")
    [ -z "${L[deny_users]:-}" ] || MANUAL+=("sssd simple_deny_users 有帳號:${L[deny_users]}")
    for x in "${LIST_SNIP[@]}"; do MANUAL+=("sssd conf.d 片段改了登入設定:${x/|/:}"); done
    for x in "${LIST_INC[@]}"; do MANUAL+=("sudoers 另外 include:${x/|/:}"); done
    LIVE_SUDO=""
    for x in "${LIST_LSUDO[@]}"; do
        if [[ "$x" =~ ^%([A-Za-z0-9._-]+)[[:space:]]+ALL=\(ALL:ALL\)[[:space:]]+ALL$ ]]; then
            LIVE_SUDO+="${LIVE_SUDO:+,}${BASH_REMATCH[1]}"
        else
            odd=1
        fi
    done
    extra="$(minus "$LIVE_SUDO" "$want_s")"; miss="$(minus "$want_s" "$LIVE_SUDO")"
    [ -z "$extra" ] || { FIX+=("sudo 群組多出:${extra}"); SET_SUDO=1; }
    [ -z "$miss" ] || { FIX+=("sudo 群組缺少:${miss}"); SET_SUDO=1; }
    [ "$odd" -eq 0 ] || { FIX+=("sudoers.d/90-ldap-groups 有 onboard 格式以外的規則"); SET_SUDO=1; }
    if [ -z "$want_s" ] && [ -n "${L[ldap_sudo_present]:-}" ] && [ "$SET_SUDO" -eq 0 ]; then FIX+=("CSV 沒有 sudo 角色,但還有 sudoers.d/90-ldap-groups"); SET_SUDO=1; fi
    [ "${L[sudoers_d]:-1}" = 1 ] || MANUAL+=("/etc/sudoers 沒有載入 /etc/sudoers.d(@includedir),90-ldap-groups 不會生效")
    for x in "${LIST_NOPW[@]}"; do
        [[ "$x" == */sudoers.d/90-ldap-groups\|* ]] || MANUAL+=("免密碼 sudo(NOPASSWD 或 !authenticate):${x/|/:}")
    done
    for x in "${LIST_RULE[@]}"; do MANUAL+=("其他 sudoers 規則:${x/|/:}"); done
    for x in "${LIST_MEMBER[@]}"; do
        inlist "${x#*|}" "$ok_users" || MANUAL+=("本機 ${x%%|*} 群組(等同 root)有 CSV 以外的帳號:${x#*|}")
    done
    [ -z "${L[sss_priv]:-}" ] || MANUAL+=("LDAP 有和本機特權群組同名的群組(成員可能因此有 sudo 或 docker):${L[sss_priv]}")
    [ -z "${L[dup_keys]:-}" ] || MANUAL+=("sssd 同一個設定寫了兩次以上(以最後一行為準):${L[dup_keys]}")
    [ "${L[allow_lines]:-1}" -le 1 ] || MANUAL+=("sssd 的 simple_allow_groups 寫了 ${L[allow_lines]} 次(重複)")
    local known="${KNOWN_MATCH[${h,,}]:-}" seen_m=$'\n'
    for x in "${LIST_MATCH[@]}"; do
        read -r _ g name _ <<< "$x"
        if [ "${g,,}" = user ] && [ "$name" = "$ADMIN" ]; then continue; fi
        if [[ $'\n'"$known" == *$'\n'"$x"$'\n'* ]]; then KNOWN+=("已知的 sshd Match 區塊(角色對照檔有宣告):${x}"); seen_m+="${x}"$'\n'; continue; fi
        MANUAL+=("sshd 有只套用在部分帳號的 Match 區塊(工具看不到它的效果):${x}")
    done
    while IFS= read -r x; do
        [ -n "$x" ] || continue
        [[ "$seen_m" == *$'\n'"$x"$'\n'* ]] || MANUAL+=("角色對照檔宣告的 sshd Match 區塊在主機上找不到:${x}")
    done <<< "$known"
    local names="${L[loginable]:-}"
    for x in "${LIST_LOCAL[@]}"; do
        name="${x%%|*}"; g="${x#*|}"
        inlist "$name" "$ok_users" || MANUAL+=("可登入的本機帳號不在 CSV:${name}(uid ${g%%|*},shell ${g#*|})")
    done
    IFS=',' read -ra _k <<< "$keep"
    for x in "${_k[@]}"; do
        [ -z "$x" ] || inlist "$x" "$names" || MANUAL+=("CSV 標了保留的本機帳號不存在或不能登入:${x}")
    done
    [ "${L[sshd_ok]:-0}" = 1 ] || MANUAL+=("讀不到 sshd 的有效設定(sshd -T 失敗或沒有連線位址)")
    local ag="${L[sshd_allowgroups]:-}" au="${L[sshd_allowusers]:-}" dg="${L[sshd_denygroups]:-}" du="${L[sshd_denyusers]:-}"
    if [ -n "$ag" ]; then
        miss="$(minus "$want_a" "$ag")"; extra="$(minus "$ag" "$want_a")"
        [ -z "$miss" ] || MANUAL+=("sshd AllowGroups 擋掉 CSV 的群組:${miss}")
        [ -z "$extra" ] || MANUAL+=("sshd AllowGroups 多放了:${extra}")
    fi
    [ -z "$au" ] || MANUAL+=("sshd AllowUsers 有設定:${au}")
    IFS=',' read -ra _pg <<< "${ag},${dg}"
    for x in "${_pg[@]}"; do
        [[ "$x" != *[*?]* ]] || MANUAL+=("sshd AllowGroups/DenyGroups 有萬用字元，工具無法判斷:${x}")
    done
    if [ -n "$dg" ]; then
        miss="$(comm -12 <(tr ',' '\n' <<< "$dg" | sort -u) <(tr ',' '\n' <<< "$want_a" | sort -u) | paste -sd, - || true)"
        [ -z "$miss" ] || MANUAL+=("sshd DenyGroups 擋掉 CSV 的群組:${miss}")
    fi
    du="$(minus "$du" root)"
    [ -z "$du" ] || MANUAL+=("sshd DenyUsers 對一般帳號生效:${du}")
}

report() {
    local x
    for x in "${KNOWN[@]}"; do echo "  $x"; done
    if [ ${#FIX[@]} -eq 0 ] && [ ${#MANUAL[@]} -eq 0 ]; then echo "  沒有偏差"; return; fi
    for x in "${FIX[@]}"; do echo "  偏差(apply 會修正):$x"; done
    for x in "${MANUAL[@]}"; do echo "  偏差(要手動處理):$x"; done
}

collect_host() {
    local h="$1" ctl="${2:-}" out err="$WORK/err-$1"
    COLLECT_RC=0
    out="$(remote "$h" "$ctl" collect 2>"$err")" || COLLECT_RC=$?
    if [ "$COLLECT_RC" -ne 0 ]; then
        if [ "$COLLECT_RC" -eq 1 ] && [ -n "$PWFILE" ] && [[ "$out" != *ACCESS:* ]]; then COLLECT_RC=77; fi
        echo "  連不上或收集失敗:$(tail -1 "$err")"
        return 1
    fi
    parse_live "$out" || { echo "  收集結果不完整:$(tail -1 "$err")"; return 1; }
}

multi_rc() {
    if [ "$1" -eq 3 ]; then
        case "$COLLECT_RC" in 255) return 69 ;; 77) return 77 ;; esac
    fi
    return "$1"
}

check_one() {
    local rc=0
    collect_host "$1" || rc=3
    if [ "$rc" -eq 0 ]; then
        compare "$1"; report
        [ ${#FIX[@]} -eq 0 ] && [ ${#MANUAL[@]} -eq 0 ] || rc=2
    fi
    multi_rc "$rc"
}

apply_one() {
    local rc=0
    apply_host "$1" || rc=$?
    multi_rc "$rc"
}

run_one() { "${MODE}_one" "$1" 2>&1 | tee -- "$MH_OUT"; }

multi_main() {
    local h rc=0 worst=0 opts=(--jobs "$JOBS" --ok-codes "0,2")
    load_multi
    MH_TARGET=()
    for h in "${ORDER[@]}"; do MH_TARGET["$h"]="${TARGET[$h]:-$h}"; done
    if [ -n "$PWFILE" ] && [ "$LOGIN" != root ]; then
        local o
        mapfile -t o < <(ssh_opts)
        check_sudo_password "$(head -n1 "$PWFILE")" ssh -o ControlMaster=no -o ControlPath=none "${o[@]}" -- "${ORDER[@]}" || rc=$?
    fi
    CHANGE_FIRST=("${ORDER[@]}")
    if [ "$rc" -eq 0 ] && [ "$MODE" = apply ] && [ "$DRY" -eq 0 ]; then
        opts+=(--disruptive)
        DRY=1
        change_first '(dry-run)沒有修改' "$JOBS" run_one "${ORDER[@]}" || rc=$?
        DRY=0
    fi
    if [ "$rc" -eq 0 ]; then mh_run "${opts[@]}" -- run_one "${CHANGE_FIRST[@]}" || rc=$?; fi
    # shellcheck disable=SC2034
    MH_ORDER=("${ORDER[@]}")
    for h in "${ORDER[@]}"; do
        [ -n "${MH_STATE[$h]:-}" ] || continue
        echo "== ${h}"
        case "${MH_STATE[$h]}" in
            skipped)     echo "  沒有處理" ;;
            unreachable) [ -s "$(mh_out "$h")" ] && cat -- "$(mh_out "$h")" || echo "  連不上" ;;
            auth)        echo "  sudo 密碼錯誤或沒有 sudo 權限,其他還沒開始的主機都沒有處理" ;;
            stopped)
                cat -- "$(mh_out "$h")"
                if [ "$MODE" = apply ] && [ "$DRY" -eq 0 ]; then
                    if [ "$WAIT" -gt 0 ]; then echo "  被中斷:已經修改但還沒確認的內容會在 ${WAIT} 秒內自動還原,請之後用 check 確認"
                    else echo "  被中斷:沒有排定自動還原,請用 check 確認目前的內容"; fi
                fi ;;
            *)           cat -- "$(mh_out "$h")" ;;
        esac
        case "${MH_STATE[$h]}:${MH_RC[$h]}" in
            ok:0) ;;
            ok:2) [ "$worst" -ne 0 ] || worst=2 ;;
            fail:1) worst=1 ;;
            *) [ "$worst" -eq 1 ] || worst=3 ;;
        esac
    done
    mh_summary >&2
    retry_hosts --hosts-file "${ARGS[@]}" >&2
    [ "$rc" -lt 128 ] || exit "$rc"
    if [ "$worst" -eq 0 ] && [ "$rc" -ne 0 ]; then worst=1; fi
    exit "$worst"
}

check_main() {
    local h unreach=0 drift=0
    for h in "${ORDER[@]}"; do
        echo "== ${h}"
        collect_host "$h" || { unreach=1; continue; }
        compare "$h"; report
        [ ${#FIX[@]} -eq 0 ] && [ ${#MANUAL[@]} -eq 0 ] || drift=1
    done
    [ "$unreach" -eq 0 ] || exit 3
    [ "$drift" -eq 0 ] || exit 2
    exit 0
}

apply_host() {
    local h="$1" ctl="$WORK/cm-%C" stamp out bdir x unit=""
    collect_host "$h" "$ctl" || return 3
    compare "$h"; report
    if [ "$SET_ALLOW" -eq 0 ] && [ "$SET_SUDO" -eq 0 ]; then
        echo "  sssd 與 sudoers 不用改"
        if [[ "${CHANGING:-}" == *" $h "* ]]; then echo "  和剛才檢查的結果不同,可能有人同時在改,停下"; return 1; fi
        [ ${#MANUAL[@]} -eq 0 ] || return 2
        return 0
    fi
    if [ "$SET_ALLOW" -eq 1 ]; then echo "  /etc/sssd/sssd.conf:simple_allow_groups = ${WANT_ALLOW[$h]}(原本 ${L[allow_groups]:-})"; fi
    if [ "$SET_SUDO" -eq 1 ]; then
        if [ -z "${WANT_SUDO[$h]}" ]; then echo "  /etc/sudoers.d/90-ldap-groups:移除(CSV 沒有 sudo 角色)"
        else
            echo "  /etc/sudoers.d/90-ldap-groups:"
            IFS=',' read -ra _g <<< "${WANT_SUDO[$h]}"
            for x in "${_g[@]}"; do echo "    %${x} ALL=(ALL:ALL) ALL"; done
        fi
    fi
    if [ "$DRY" -eq 1 ]; then echo "  (dry-run)沒有修改"; [ ${#MANUAL[@]} -eq 0 ] || return 2; return 0; fi
    if [[ -n "${CHANGING:-}" && "$CHANGING" != *" $h "* ]]; then echo "  和剛才檢查的結果不同,可能有人同時在改,沒有修改"; return 1; fi
    stamp="$(date +%Y%m%d-%H%M%S)-$$"
    if ! out="$(remote "$h" "$ctl" apply "${WANT_ALLOW[$h]}" "${WANT_SUDO[$h]}" "$stamp" "$SET_ALLOW" "$SET_SUDO" "$WAIT" 2>&1)"; then
        grep -vE '^(backup|watchdog|unchanged|rolled_back|rollback_failed)=' <<< "$out" | sed 's/^/  /'
        if grep -qx 'rolled_back=1' <<< "$out"; then echo "  修改失敗,已還原"
        elif grep -qx 'unchanged=1' <<< "$out"; then echo "  修改失敗,主機沒有被修改"
        elif grep -qx 'rollback_failed=1' <<< "$out"; then echo "  修改失敗,還原也失敗:請用管理帳號登入,執行 /var/lib/onboard-access/${stamp}/restore.sh"
        elif grep -q '^backup=' <<< "$out"; then echo "  修改失敗,狀態不明:請登入確認;逾時自動還原(若有排定)會在 ${WAIT} 秒內執行"
        else echo "  修改失敗,主機沒有被修改"; fi
        return 1
    fi
    bdir="$(sed -n 's/^backup=//p' <<< "$out" | tail -1)"
    unit="$(sed -n 's/^watchdog=//p' <<< "$out" | tail -1)"
    grep -qx 'applied=1' <<< "$out" && [ -n "$bdir" ] || { echo "  修改結果不明(沒有收到完成訊息),請登入確認"; return 1; }
    grep -E '^警告' <<< "$out" | sed 's/^/  /' || true
    echo "  已修改,備份在 ${bdir}${unit:+;${WAIT} 秒內沒有確認就自動還原(${unit})}"
    local why=""
    verify_login "$h" || why="另開新連線登入或 sudo 失敗"
    if [ -z "$why" ]; then
        if collect_host "$h" "$ctl" >/dev/null; then
            compare "$h"
            if [ "$SET_ALLOW" -eq 1 ] || [ "$SET_SUDO" -eq 1 ]; then why="修改後還有偏差"; fi
        else
            why="修改後收集失敗"
        fi
    fi
    if [ -n "$why" ]; then
        echo "  驗證失敗:${why},用保留的連線還原 ${bdir}"
        if remote "$h" "$ctl" restore "$stamp" 2>&1 | grep -qx 'restored=1'; then echo "  已還原"
        elif [ -n "$unit" ]; then echo "  用保留的連線還原失敗,${WAIT} 秒內會由 ${unit} 自動還原"
        else echo "  還原失敗,請用管理帳號登入執行 ${bdir}/restore.sh"; fi
        return 1
    fi
    if [ -n "$unit" ] && ! remote "$h" "$ctl" commit "$stamp" 2>&1 | grep -qx 'committed=1'; then
        echo "  驗證通過,但取消逾時自動還原失敗:${WAIT} 秒後會還原,請登入執行 systemctl stop ${unit}.timer"
        return 1
    fi
    echo "  驗證通過:新連線可登入與 sudo,sssd 與 sudoers 和 CSV 一致"
    [ ${#MANUAL[@]} -eq 0 ] || { echo "  還有要手動處理的偏差(見上面)"; return 2; }
    return 0
}

apply_main() {
    local h rc worst=0
    for h in "${ORDER[@]}"; do
        echo "== ${h}"
        rc=0; apply_host "$h" || rc=$?
        case "$rc" in
            1) worst=1 ;;
            3) [ "$worst" -eq 1 ] || worst=3 ;;
            2) [ "$worst" -ne 0 ] || worst=2 ;;
        esac
    done
    exit "$worst"
}

import_main() {
    local dir tmp
    [ ! -e "$INTO" ] || [ -f "$INTO" ] || die "--into 不是一般檔案:$INTO"
    if [ -f "$INTO" ]; then
        python3 -I "$DIR/access-csv.py" "$CSV" "$ROLES" "$INTO" "$REMOVED" >/dev/null || exit 1
    else
        python3 -I "$DIR/access-csv.py" "$CSV" "$ROLES" >/dev/null || exit 1
    fi
    dir="$(dirname "$INTO")"
    [ -d "$dir" ] || die "--into 的資料夾不存在:$dir"
    tmp="$(mktemp "$dir/.access-import.XXXXXX")"
    if ! { cp -- "$CSV" "$tmp" && chmod 644 "$tmp" && mv -f -- "$tmp" "$INTO"; }; then
        rm -f -- "$tmp"; die "寫入 $INTO 失敗"
    fi
    log "已用 $CSV 覆蓋 $INTO;commit 前用 git diff 看一次"
    exit 0
}

parse "$@"
[ "$MODE" != import ] || import_main
load_desired
if [ "$MODE" = desired ]; then
    for h in "${ORDER[@]}"; do printf '%s\t%s\t%s\t%s\n' "$h" "${WANT_ALLOW[$h]}" "${WANT_SUDO[$h]}" "${WANT_KEEP[$h]}"; done
    exit 0
fi
command -v ssh >/dev/null 2>&1 || die "找不到 ssh"
WORK="$(mktemp -d)"; chmod 700 "$WORK"
[ ${#ORDER[@]} -eq 1 ] || multi_main
if [ "$MODE" = check ]; then check_main; else apply_main; fi
