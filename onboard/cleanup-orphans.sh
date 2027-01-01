#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
找出並清掉指向不存在帳號、群組的設定(帳號刪掉後留下的孤兒)。

用法(在目標機器上,用 root 執行):
  sudo bash cleanup-orphans.sh check            有發現時結束碼非零
  sudo bash cleanup-orphans.sh here [--dry-run]

檢查的項目:
  /etc/sudoers、/etc/sudoers.d/*  規則行的第一個欄位是不存在的帳號或 %群組
                                  (例如 admin 群組不存在時的 %admin)
  /etc/subuid、/etc/subgid        不存在帳號的行

here 會:
  改檔前把原檔備份到 /root/backup-<日期>/;sudoers.d 檔只剩註解時整檔移到備份目錄;
  改完跑 visudo -c,失敗就全部還原。
  檔名含 . 或結尾是 ~ 的 sudoers.d 檔 sudo 不會載入,只列出來,不動。
  多個名稱的清單只拿掉不存在的名稱;無法解析、含 ! 的行不動;symlink 的檔不動,另外列出。
  這台用 sss 查帳號時,sssd 網域要確認在線才刪,不能確認就只列出不刪(結束碼非零)。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

DRY=0
STAMP="$(date +%Y%m%d)"
BACKUP="/root/backup-$STAMP"
SUDOERS=/etc/sudoers
SUDOERS_D=/etc/sudoers.d
ACCESS_STATE=/var/lib/onboard-access
WORK=""
FOUND=0
LIST_ONLY=0
CHANGED=()

cleanup() { [ -z "$WORK" ] || rm -rf "$WORK"; }
trap cleanup EXIT

exists_token() {
    local t="$1"
    case "$t" in
        %:*|%#*|\#*|+*|ALL) return 0 ;;
        %*) getent group "${t#%}" >/dev/null ;;
        *)
            if [[ "$t" =~ ^[A-Z][A-Z0-9_]*$ ]]; then return 0; fi
            getent passwd "$t" >/dev/null
            ;;
    esac
}

parse_item() {
    local b="$1" c n=${#1} out="" q=0
    P_I="$2"
    if [ "${b:P_I:1}" = '"' ]; then q=1; P_I=$((P_I + 1)); fi
    while [ "$P_I" -lt "$n" ]; do
        c="${b:P_I:1}"
        if [ "$c" = "\\" ]; then
            P_I=$((P_I + 1))
            [ "$P_I" -lt "$n" ] || return 1
            out+="${b:P_I:1}"
        elif [ "$q" -eq 1 ] && [ "$c" = '"' ]; then
            P_I=$((P_I + 1))
            P_VAL="$out"
            [ -n "$out" ]
            return
        elif [ "$q" -eq 0 ] && { [[ "$c" == [[:space:]] ]] || [ "$c" = , ]; }; then
            break
        else
            out+="$c"
        fi
        P_I=$((P_I + 1))
    done
    [ "$q" -eq 0 ] && [ -n "$out" ] || return 1
    P_VAL="$out"
}

parse_list() {
    local b="$1" i=0 j start n=${#1}
    L_RAW=(); L_VAL=(); L_REST=""
    while :; do
        start=$i
        parse_item "$b" "$i" || return 1
        i=$P_I
        L_RAW+=("${b:start:i-start}")
        L_VAL+=("$P_VAL")
        j=$i
        while [ "$j" -lt "$n" ] && [[ "${b:j:1}" == [[:space:]] ]]; do j=$((j + 1)); done
        if [ "${b:j:1}" = , ]; then
            j=$((j + 1))
            while [ "$j" -lt "$n" ] && [[ "${b:j:1}" == [[:space:]] ]]; do j=$((j + 1)); done
            i=$j
            continue
        fi
        L_REST="${b:i}"
        [[ "$L_REST" == [[:space:]]* ]] && [ -n "${L_REST//[[:space:]]/}" ]
        return
    done
}

rule_line() {
    local line="$1" body pre k kept=() gone=() v
    body="${line#"${line%%[![:space:]]*}"}"
    pre="${line%"$body"}"
    R_ACT=keep; R_NEW=""; R_GONE=""
    parse_list "$body" || return 0
    for v in "${L_VAL[@]}"; do [[ "$v" != !* ]] || return 0; done
    for k in "${!L_VAL[@]}"; do
        if exists_token "${L_VAL[k]}"; then kept+=("${L_RAW[k]}"); else gone+=("${L_VAL[k]}"); fi
    done
    [ "${#gone[@]}" -gt 0 ] || return 0
    R_GONE="$(IFS=,; echo "${gone[*]}")"
    if [ "${#kept[@]}" -eq 0 ]; then R_ACT=drop; return 0; fi
    R_ACT=edit
    local joined="${kept[0]}" x
    for x in "${kept[@]:1}"; do joined+=", $x"; done
    R_NEW="$pre$joined$L_REST"
}

continues() {
    local l="$1" c i=0 n=${#1} q=0 prev=" "
    while [ "$i" -lt "$n" ]; do
        c="${l:i:1}"
        if [ "$c" = "\\" ]; then
            i=$((i + 2)); prev=x; continue
        fi
        if [ "$c" = '"' ]; then
            q=$((1 - q))
        elif [ "$q" -eq 0 ] && [ "$c" = "#" ] && [[ "$prev" == [[:space:]] ]] && [[ "${l:i+1:1}" != [0-9] ]]; then
            return 1
        fi
        prev="$c"
        i=$((i + 1))
    done
    [[ "$l" == *\\ ]]
}

filter_sudoers() {
    local in="$1" keep="$2" drop="$3" line body cont=0 dropping=0
    : > "$keep"; : > "$drop"
    while IFS= read -r line || [ -n "$line" ]; do
        if [ "$cont" -eq 1 ]; then
            if [ "$dropping" -eq 1 ]; then printf '%s\n' "$line" >> "$drop"; else printf '%s\n' "$line" >> "$keep"; fi
            continues "$line" || cont=0
            continue
        fi
        dropping=0
        body="${line#"${line%%[![:space:]]*}"}"
        case "$body" in
            ''|\#*|@*|Defaults*|User_Alias*|Runas_Alias*|Host_Alias*|Cmnd_Alias*|Cmd_Alias*) ;;
            *)
                rule_line "$line"
                case "$R_ACT" in
                    drop) dropping=1 ;;
                    edit)
                        printf '%s(拿掉 %s)\n' "$line" "$R_GONE" >> "$drop"
                        line="$R_NEW"
                        ;;
                esac
                ;;
        esac
        if continues "$line"; then cont=1; fi
        if [ "$dropping" -eq 1 ]; then printf '%s\n' "$line" >> "$drop"; else printf '%s\n' "$line" >> "$keep"; fi
    done < "$in"
}

has_rules() { grep -Eq '^[[:space:]]*([^#[:space:]]|#[0-9]|#include(dir)?[[:space:]])' "$1"; }

filter_sub() {
    local in="$1" keep="$2" drop="$3" line name
    : > "$keep"; : > "$drop"
    while IFS= read -r line || [ -n "$line" ]; do
        name="${line%%:*}"
        if [ -n "$line" ] && [[ "$line" != \#* ]] && ! getent passwd "$name" >/dev/null; then
            printf '%s\n' "$line" >> "$drop"
        else
            printf '%s\n' "$line" >> "$keep"
        fi
    done < "$in"
}

sudoers_files() {
    [ -L "$SUDOERS" ] || printf '%s\n' "$SUDOERS"
    local f n
    for f in "$SUDOERS_D"/*; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        n="${f##*/}"
        case "$n" in *.*|*~) continue ;; esac
        printf '%s\n' "$f"
    done
}

ignored_files() {
    local f n
    for f in "$SUDOERS_D"/*; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        n="${f##*/}"
        case "$n" in *.*|*~) printf '%s\n' "$f" ;; esac
    done
}

replace_file() {
    local src="$1" dst="$2" tmp
    tmp="$(mktemp "$(dirname "$dst")/.cleanup-orphans.XXXXXX")" || return 1
    if cp "$src" "$tmp" && chown --reference="$dst" "$tmp" && chmod --reference="$dst" "$tmp" && mv -f "$tmp" "$dst"; then
        return 0
    fi
    rm -f "$tmp"
    return 1
}

backup_path() {
    local rel="${1#/etc/}" dst
    dst="$BACKUP/$rel"
    [ ! -e "$dst" ] || dst="$dst.$(date +%H%M%S)-$$"
    install -d -m 0700 "$(dirname "$dst")"
    printf '%s\n' "$dst"
}

uses_sss() { grep -Eq '^(passwd|group):.*[[:space:]]sss([[:space:]]|$)' /etc/nsswitch.conf 2>/dev/null; }

ldap_online() {
    systemctl is-active --quiet sssd || { echo "sssd 沒在跑"; return 1; }
    command -v sssctl >/dev/null 2>&1 || { echo "沒有 sssctl,無法確認 LDAP 是否在線"; return 1; }
    local doms d n=0
    doms="$(sssctl domain-list 2>/dev/null)" || { echo "sssctl domain-list 失敗"; return 1; }
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        n=$((n + 1))
        sssctl domain-status -o "$d" 2>/dev/null | grep -qi 'Online status: *Online' \
            || { echo "sssd 網域 $d 離線或狀態不明"; return 1; }
    done <<<"$doms"
    [ "$n" -gt 0 ] || { echo "sssctl 沒有列出任何網域"; return 1; }
}

guard_sss() {
    uses_sss || return 0
    local why
    if ! why="$(ldap_online)"; then
        echo "警告:這台用 sss 查帳號,但 $why:LDAP 帳號、群組可能被當成不存在,只列出不刪" >&2
        LIST_ONLY=1
    fi
}

scan() {
    local mode="$1" f k d b
    WORK="$(mktemp -d)"
    while IFS= read -r f; do
        k="$WORK/keep"; d="$WORK/drop"
        filter_sudoers "$f" "$k" "$d"
        [ -s "$d" ] || continue
        FOUND=1
        echo "$f 指向不存在的帳號或群組:"
        sed 's/^/    /' "$d"
        [ "$mode" = here ] || continue
        if [ "$DRY" -eq 1 ]; then
            if [ "$f" != "$SUDOERS" ] && ! has_rules "$k"; then echo "  (dry-run) 整檔移到 $BACKUP"; else echo "  (dry-run) 刪掉上面的行"; fi
            continue
        fi
        b="$(backup_path "$f")"
        cp -a "$f" "$b"
        CHANGED+=("$f" "$b")
        if [ "$f" != "$SUDOERS" ] && ! has_rules "$k"; then
            log "$f 只剩註解,移到 $b"
            rm -f "$f"
        else
            log "$f 刪掉孤兒行(原檔備份 $b)"
            replace_file "$k" "$f" || die "寫入 $f 失敗,原檔沒有改變"
        fi
    done < <(sudoers_files)

    if [ "$mode" = here ] && [ "$DRY" -eq 0 ] && [ "${#CHANGED[@]}" -gt 0 ]; then
        local vout
        if ! vout="$(visudo -c 2>&1)"; then
            printf '%s\n' "$vout" >&2
            local i
            for ((i = 0; i < ${#CHANGED[@]}; i += 2)); do
                if [ -e "${CHANGED[i]}" ]; then
                    replace_file "${CHANGED[i+1]}" "${CHANGED[i]}" || echo "錯誤:還原 ${CHANGED[i]} 失敗,備份在 ${CHANGED[i+1]}" >&2
                else
                    cp -a "${CHANGED[i+1]}" "${CHANGED[i]}" || echo "錯誤:還原 ${CHANGED[i]} 失敗,備份在 ${CHANGED[i+1]}" >&2
                fi
            done
            die "visudo -c 檢查失敗,已還原 sudoers 的修改"
        fi
        log "visudo -c 通過"
    fi

    for f in /etc/subuid /etc/subgid; do
        [ -f "$f" ] && [ ! -L "$f" ] || continue
        k="$WORK/keep"; d="$WORK/drop"
        filter_sub "$f" "$k" "$d"
        [ -s "$d" ] || continue
        FOUND=1
        echo "$f 有不存在帳號的行:"
        sed 's/^/    /' "$d"
        [ "$mode" = here ] || continue
        if [ "$DRY" -eq 1 ]; then echo "  (dry-run) 刪掉上面的行"; continue; fi
        b="$(backup_path "$f")"
        cp -a "$f" "$b"
        replace_file "$k" "$f" || die "寫入 $f 失敗,原檔沒有改變"
        log "$f 刪掉孤兒行(原檔備份 $b)"
    done

    local ign
    ign="$(for f in "$SUDOERS" "$SUDOERS_D"/* /etc/subuid /etc/subgid; do [ ! -L "$f" ] || printf '%s\n' "$f"; done)"
    if [ -n "$ign" ]; then
        echo "下列檔案是 symlink,沒有檢查也沒有動,請自己確認:"
        sed 's/^/    /' <<<"$ign"
    fi
    ign="$(ignored_files)"
    if [ -n "$ign" ]; then
        echo "下列 sudoers.d 檔名含 . 或結尾是 ~,sudo 不會載入(沒有動,要不要刪請自己判斷):"
        sed 's/^/    /' <<<"$ign"
    fi
}

check() {
    [ -r "$SUDOERS" ] || die "讀不到 $SUDOERS,要用 root 執行(sudo)"
    guard_sss
    scan check
    if [ "$LIST_ONLY" -eq 1 ]; then echo "無法確認 LDAP 在線,上面的結果可能不準"; return 1; fi
    if [ "$FOUND" -eq 1 ]; then echo "有孤兒設定,用 here 清掉"; return 1; fi
    echo "沒有孤兒設定"
}

here() {
    [ "$DRY" -eq 1 ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    [ -r "$SUDOERS" ] || die "讀不到 $SUDOERS,要用 root 執行(sudo)"
    if [ "$DRY" -eq 0 ]; then
        install -d -m0700 "$ACCESS_STATE"
        exec 9>"$ACCESS_STATE/lock"
        flock -n 9 || die "access-sync 正在修改這台主機,稍後再跑"
    fi
    guard_sss
    if [ "$LIST_ONLY" -eq 1 ]; then
        scan check
        die "無法確認 LDAP 在線,上面的項目都不刪。sssd 正常、網域在線後再跑"
    fi
    scan here
    if [ "$FOUND" -eq 0 ]; then echo "沒有孤兒設定"; fi
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY=1; shift ;;
        -h|--help) usage 0 ;;
        *) die "不認得的參數:$1(請看 --help)" ;;
    esac
done
case "$cmd" in
    here)  here ;;
    check) check ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
