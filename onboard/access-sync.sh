#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
依 CSV(Notion 匯出)比對、修正每台主機的登入與 sudo 權限。

用法(在管理用電腦上):
  bash onboard/access-sync.sh desired --csv FILE --roles FILE
  bash onboard/access-sync.sh check   --csv FILE --roles FILE [--hosts LIST] [連線選項]
  bash onboard/access-sync.sh apply   --csv FILE --roles FILE --hosts LIST [--dry-run] [連線選項]

  --csv FILE           主機權限表(Notion 匯出的 CSV,格式見 README)
  --roles FILE         角色對照檔:角色=LDAP 群組(格式見 access-roles.conf.example)
  --hosts LIST         只處理這些主機(逗號分隔,要在 CSV 裡);apply 一定要給
  --dry-run            (apply)只列出會改的內容
  --login USER         登入帳號,預設由 ssh 設定決定
  --identity KEY       ssh 私鑰
  --sudo-pw-file FILE  登入帳號的 sudo 密碼檔(600);沒給就用 sudo -n
  --ssh-opt OPT        多給 ssh 的 -o 選項,可重複
  -h, --help           顯示這份說明

desired 印出 CSV 換算後每台的「登入群組、sudo 群組、保留本機帳號」,不連線。
check 只讀;apply 只修正 sssd 的 simple_allow_groups 與 sudoers.d/90-ldap-groups,
其他偏差(sshd、其他 sudoers、本機帳號)只列出,要手動處理。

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
MODE=""; CSV=""; ROLES=""; HOSTS=""; DRY=0; LOGIN=""; IDENT=""; PWFILE=""; EXTRA=()
WORK=""
declare -A WANT_ALLOW=() WANT_SUDO=() WANT_KEEP=()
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
    case "$1" in desired|check|apply) MODE="$1"; shift ;; -h|--help) usage 0 ;; *) die "不認得的模式:$1(desired、check、apply)" ;; esac
    while [ $# -gt 0 ]; do
        case "$1" in
            --csv)          CSV="${2:?}"; shift 2 ;;
            --roles)        ROLES="${2:?}"; shift 2 ;;
            --hosts)        HOSTS="${2:?}"; shift 2 ;;
            --dry-run)      DRY=1; shift ;;
            --login)        LOGIN="${2:?}"; shift 2 ;;
            --identity)     IDENT="${2:?}"; shift 2 ;;
            --sudo-pw-file) PWFILE="${2:?}"; shift 2 ;;
            --ssh-opt)      EXTRA+=(-o "${2:?}"); shift 2 ;;
            -h|--help)      usage 0 ;;
            *)              die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    [ -r "$CSV" ] || die "讀不到 --csv:${CSV:-<沒給>}"
    [ -r "$ROLES" ] || die "讀不到 --roles:${ROLES:-<沒給>}"
    [ -z "$LOGIN" ] || [[ "$LOGIN" =~ ^[A-Za-z0-9._-]+$ ]] || die "--login 不合規則:$LOGIN"
    if [ -n "$PWFILE" ]; then
        [ -r "$PWFILE" ] || die "讀不到 --sudo-pw-file:$PWFILE"
        case "$(stat -c %a "$PWFILE")" in 600|400) ;; *) die "--sudo-pw-file 的權限要是 600" ;; esac
    fi
    [ "$MODE" != apply ] || [ -n "$HOSTS" ] || die "apply 一定要用 --hosts 指定主機"
}

setting() { sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$ROLES" | sed 's/[[:space:]]*$//' | tail -1; }

load_desired() {
    local out h a s k
    out="$(python3 -I "$DIR/access-csv.py" "$CSV" "$ROLES")" || exit 1
    while IFS=$'\t' read -r h a s k; do
        [ -n "$h" ] || continue
        WANT_ALLOW[$h]="$a"; WANT_SUDO[$h]="$s"; WANT_KEEP[$h]="$k"; ORDER+=("$h")
    done <<< "$out"
    if [ -n "$HOSTS" ]; then
        local sel=() x
        IFS=',' read -ra _hs <<< "$HOSTS"
        for x in "${_hs[@]}"; do
            [ -n "$x" ] || continue
            [ -n "${WANT_ALLOW[$x]+x}" ] || die "--hosts 的 ${x} 不在 CSV 裡(或「納管」是 No)"
            sel+=("$x")
        done
        ORDER=("${sel[@]}")
    fi
    [ ${#ORDER[@]} -gt 0 ] || die "CSV 裡沒有要處理的主機"
}

sorted() { tr ',' '\n' <<< "$1" | grep -v '^$' | sort -u | paste -sd, - || true; }
minus() { comm -23 <(tr ',' '\n' <<< "$1" | grep -v '^$' | sort -u) <(tr ',' '\n' <<< "$2" | grep -v '^$' | sort -u) | paste -sd, - || true; }
inlist() { [[ ",$2," == *",$1,"* ]]; }

sudo_prefix() {
    if [ "${LOGIN:-}" = root ]; then printf ''
    elif [ -n "$PWFILE" ]; then printf 'sudo -S -p "" '
    else printf 'sudo -n '; fi
}

ssh_opts() {
    local o=(-o BatchMode=yes -o ConnectTimeout=10)
    [ -z "$IDENT" ] || o+=(-i "$IDENT" -o IdentitiesOnly=yes)
    [ -z "$LOGIN" ] || o+=(-l "$LOGIN")
    printf '%s\n' "${o[@]}" "${EXTRA[@]}"
}

remote() {
    local host="$1" ctl="$2"; shift 2
    local b64 cmd o
    mapfile -t o < <(ssh_opts)
    if [ "$ctl" = fresh ]; then o+=(-o ControlMaster=no -o ControlPath=none)
    elif [ -n "$ctl" ]; then o+=(-o ControlMaster=auto -o "ControlPath=$ctl" -o ControlPersist=600); fi
    b64="$(base64 -w0 "$HOST_SCRIPT")"
    cmd="$(sudo_prefix)bash -c \"\$(printf %s ${b64} | base64 -d)\" access-sync-host $(printf '%q ' "$@")"
    [ "$1" != collect ] || cmd+=' "${SSH_CONNECTION%% *}"'
    if [ -n "$PWFILE" ]; then ssh "${o[@]}" "$host" "$cmd" < "$PWFILE"
    else ssh "${o[@]}" "$host" "$cmd" < /dev/null; fi
}

verify_login() {
    local host="$1" o
    mapfile -t o < <(ssh_opts)
    o+=(-o ControlMaster=no -o ControlPath=none)
    if [ -n "$PWFILE" ]; then ssh "${o[@]}" "$host" "$(sudo_prefix)true" < "$PWFILE" >/dev/null 2>&1
    else ssh "${o[@]}" "$host" "$(sudo_prefix)true" < /dev/null >/dev/null 2>&1; fi
}

declare -A L=()
LIST_RULE=(); LIST_NOPW=(); LIST_LSUDO=(); LIST_MEMBER=(); LIST_LOCAL=()

parse_live() {
    L=(); LIST_RULE=(); LIST_NOPW=(); LIST_LSUDO=(); LIST_MEMBER=(); LIST_LOCAL=()
    local line k v begin=0 end=0
    while IFS= read -r line; do
        line="${line%$'\r'}"
        case "$line" in
            ACCESS:begin) begin=1; continue ;;
            ACCESS:end)   end=1; continue ;;
        esac
        [ "$begin" -eq 1 ] && [[ "$line" == *=* ]] || continue
        k="${line%%=*}"; v="${line#*=}"
        case "$k" in
            sudo_rule)   LIST_RULE+=("$v") ;;
            nopasswd)    LIST_NOPW+=("$v") ;;
            ldap_sudo)   LIST_LSUDO+=("$v") ;;
            sudo_member) LIST_MEMBER+=("$v") ;;
            local)       LIST_LOCAL+=("$v") ;;
            *)           L[$k]="$v" ;;
        esac
    done <<< "$1"
    [ "$begin" -eq 1 ] && [ "$end" -eq 1 ]
}

FIX=(); MANUAL=(); SET_ALLOW=0; SET_SUDO=0; LIVE_SUDO=""

compare() {
    local h="$1" want_a="${WANT_ALLOW[$1]}" want_s="${WANT_SUDO[$1]}" keep="${WANT_KEEP[$1]}"
    local admin x g name live_a extra miss odd=0 ok_users
    admin="$(setting ADMIN_USER)"
    FIX=(); MANUAL=(); SET_ALLOW=0; SET_SUDO=0
    ok_users="${admin}${keep:+,$keep}"
    if [ "${L[sssd]:-}" != present ]; then
        MANUAL+=("沒有 sssd 設定(這台還沒做 onboard 的 ldap 步驟)")
    elif [ "${L[provider]:-}" != simple ]; then
        MANUAL+=("sssd 的 access_provider 是 ${L[provider]:-<沒設定>},不是 simple")
    else
        live_a="${L[allow_groups]:-}"
        if [ -z "$live_a" ]; then
            MANUAL+=("sssd 沒有 simple_allow_groups")
        else
            extra="$(minus "$live_a" "$want_a")"; miss="$(minus "$want_a" "$live_a")"
            [ -z "$extra" ] || { FIX+=("登入群組多出:${extra}"); SET_ALLOW=1; }
            [ -z "$miss" ] || { FIX+=("登入群組缺少:${miss}"); SET_ALLOW=1; }
        fi
    fi
    [ -z "${L[allow_users]:-}" ] || MANUAL+=("sssd simple_allow_users 有帳號:${L[allow_users]}")
    [ -z "${L[deny_groups]:-}" ] || MANUAL+=("sssd simple_deny_groups 有群組:${L[deny_groups]}")
    [ -z "${L[deny_users]:-}" ] || MANUAL+=("sssd simple_deny_users 有帳號:${L[deny_users]}")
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
    for x in "${LIST_NOPW[@]}"; do
        [[ "$x" == */sudoers.d/90-ldap-groups\|* ]] || MANUAL+=("NOPASSWD 規則:${x/|/:}")
    done
    for x in "${LIST_RULE[@]}"; do
        g="${x#*|}"; name="${g%%[[:space:]]*}"
        inlist "$name" "$ok_users" || MANUAL+=("其他 sudoers 規則:${x/|/:}")
    done
    for x in "${LIST_MEMBER[@]}"; do
        inlist "$x" "$ok_users" || MANUAL+=("本機 sudo 群組有 CSV 以外的帳號:${x}")
    done
    local names=""
    for x in "${LIST_LOCAL[@]}"; do
        name="${x%%|*}"; names+="${names:+,}${name}"; g="${x#*|}"
        inlist "$name" "$ok_users" || MANUAL+=("可登入的本機帳號不在 CSV:${name}(uid ${g%%|*},shell ${g#*|})")
    done
    IFS=',' read -ra _k <<< "$keep"
    for x in "${_k[@]}"; do
        [ -z "$x" ] || inlist "$x" "$names" || MANUAL+=("CSV 標了保留的本機帳號不存在或不能登入:${x}")
    done
    local ag="${L[sshd_allowgroups]:-}" au="${L[sshd_allowusers]:-}" dg="${L[sshd_denygroups]:-}" du="${L[sshd_denyusers]:-}"
    if [ -n "$ag" ]; then
        miss="$(minus "$want_a" "$ag")"; extra="$(minus "$ag" "$want_a")"
        [ -z "$miss" ] || MANUAL+=("sshd AllowGroups 擋掉 CSV 的群組:${miss}")
        [ -z "$extra" ] || MANUAL+=("sshd AllowGroups 多放了:${extra}")
    fi
    [ -z "$au" ] || MANUAL+=("sshd AllowUsers 有設定:${au}")
    if [ -n "$dg" ]; then
        miss="$(comm -12 <(tr ',' '\n' <<< "$dg" | sort -u) <(tr ',' '\n' <<< "$want_a" | sort -u) | paste -sd, - || true)"
        [ -z "$miss" ] || MANUAL+=("sshd DenyGroups 擋掉 CSV 的群組:${miss}")
    fi
    [ -z "$du" ] || MANUAL+=("sshd DenyUsers 對一般帳號生效:${du}")
}

report() {
    local x
    if [ ${#FIX[@]} -eq 0 ] && [ ${#MANUAL[@]} -eq 0 ]; then echo "  沒有偏差"; return; fi
    for x in "${FIX[@]}"; do echo "  偏差(apply 會修正):$x"; done
    for x in "${MANUAL[@]}"; do echo "  偏差(要手動處理):$x"; done
}

collect_host() {
    local h="$1" ctl="${2:-}" out
    out="$(remote "$h" "$ctl" collect 2>"$WORK/err")" || { echo "  連不上或收集失敗:$(tail -1 "$WORK/err")"; return 1; }
    parse_live "$out" || { echo "  收集結果不完整:$(tail -1 "$WORK/err")"; return 1; }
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
    local h="$1" ctl="$WORK/cm-$1" stamp out bdir x
    collect_host "$h" "$ctl" || return 3
    compare "$h"; report
    if [ "$SET_ALLOW" -eq 0 ] && [ "$SET_SUDO" -eq 0 ]; then
        echo "  sssd 與 sudoers 不用改"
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
    stamp="$(date +%Y%m%d-%H%M%S)"
    out="$(remote "$h" "$ctl" apply "${WANT_ALLOW[$h]}" "${WANT_SUDO[$h]}" "$stamp" "$SET_ALLOW" "$SET_SUDO" 2>&1)" || {
        echo "$out" | sed 's/^/  /'
        echo "  修改失敗(主機上已還原)"; return 1; }
    bdir="$(sed -n 's/^backup=//p' <<< "$out" | tail -1)"
    echo "  已修改,備份在 ${bdir}"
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
        if remote "$h" "$ctl" restore "$bdir" >/dev/null 2>&1; then echo "  已還原"
        else echo "  還原失敗,請用管理帳號登入手動把 ${bdir} 的檔案放回"; fi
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

parse "$@"
load_desired
if [ "$MODE" = desired ]; then
    for h in "${ORDER[@]}"; do printf '%s\t%s\t%s\t%s\n' "$h" "${WANT_ALLOW[$h]}" "${WANT_SUDO[$h]}" "${WANT_KEEP[$h]}"; done
    exit 0
fi
command -v ssh >/dev/null 2>&1 || die "找不到 ssh"
WORK="$(mktemp -d)"; chmod 700 "$WORK"
if [ "$MODE" = check ]; then check_main; else apply_main; fi
