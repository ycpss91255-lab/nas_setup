#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
把主機的系統語言設成英文(en_US.UTF-8),並把桌面環境建立的中文目錄改成英文名稱。

用法(在目標機器上,用 root 執行):
  sudo bash language.sh here     套用,可以重複執行
  sudo bash language.sh check    只檢查,不修改
  sudo bash language.sh remove   還原語言設定與目錄名稱

- 已登入的人下次登入才生效。不重開機、不重啟服務
- 中文語言檔、字型、輸入法、時區都不動
- 使用者登入中、目錄使用中、有設定寫死舊路徑或英文目錄已存在時,不改那位使用者的目錄,只列出原因
TXT
    exit "${1:-1}"
}

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }
warn() { echo "警告:$*" >&2; }

WANT="LANG=en_US.UTF-8"
STATE=/var/lib/onboard/language
JOURNAL="$STATE/dirs"
ENVIRONMENT=/etc/environment
LANG_NAMES=(LANG LANGUAGE LC_ALL LC_CTYPE LC_NUMERIC LC_TIME LC_COLLATE LC_MONETARY LC_MESSAGES LC_PAPER LC_NAME LC_ADDRESS LC_TELEPHONE LC_MEASUREMENT LC_IDENTIFICATION)

locale_files() {
    readlink -m /etc/default/locale
    [ ! -e /etc/locale.conf ] || readlink -m /etc/locale.conf
}

settings() { grep -vE '^[[:space:]]*(#|$)' "$1" 2>/dev/null || true; }
has_english() { LC_ALL=C locale -a 2>/dev/null | grep -ix 'en_US\.utf-\?8' >/dev/null; }
overrides() { grep -E '^[[:space:]]*(export[[:space:]]+)?(LANG|LANGUAGE|LC_[A-Z]+)=' "$ENVIRONMENT" 2>/dev/null || true; }

write_file() {
    local tmp
    tmp="$(mktemp "$(dirname "$1")/.language.XXXXXX")" || return 1
    if cat > "$tmp" && chmod 644 "$tmp" && mv -fT "$tmp" "$1"; then return 0; fi
    rm -f "${tmp:?}"
    warn "$1 沒有寫入"
    return 1
}

manager_ok() {
    local env
    [ -d /run/systemd/system ] || return 0
    env="$(systemctl show-environment 2>/dev/null)" || return 1
    grep -qxF "$WANT" <<< "$env" && ! grep -Eq '^(LANGUAGE|LC_[A-Z]+)=.' <<< "$env"
}

apply_manager() {
    local line name env rc=0 vars=()
    [ -d /run/systemd/system ] || return 0
    while IFS= read -r line; do
        [[ "$line" =~ ^(LANG|LANGUAGE|LC_[A-Z]+)=(.*)$ ]] || continue
        line="${BASH_REMATCH[2]#\"}"
        vars+=("${BASH_REMATCH[1]}=${line%\"}")
    done < <(settings "$1")
    systemctl unset-environment "${LANG_NAMES[@]}" || rc=1
    env="$(systemctl show-environment 2>/dev/null)" || rc=1
    while IFS= read -r name; do
        [[ " ${vars[*]}" == *" $name="* ]] || vars+=("$name=")
    done < <(sed -nE 's/^(LANG|LANGUAGE|LC_[A-Z]+)=.*/\1/p' <<< "$env")
    [ "${#vars[@]}" -eq 0 ] || systemctl set-environment "${vars[@]}" || rc=1
    [ "$rc" -eq 0 ] || warn "systemd 的語言環境變數沒有更新"
    return "$rc"
}

system_here() {
    local f name changed=0
    if ! has_english; then
        command -v locale-gen >/dev/null || die "沒有 en_US.UTF-8,也找不到 locale-gen(套件 locales)"
        log "產生 en_US.UTF-8"
        locale-gen en_US.UTF-8 || die "產生 en_US.UTF-8 失敗,語言設定沒有改"
        has_english || die "產生後仍然沒有 en_US.UTF-8,語言設定沒有改"
    fi
    install -d -m 700 "$STATE"
    while IFS= read -r f; do
        [ "$(settings "$f")" != "$WANT" ] || continue
        name="${f//\//_}"
        if [ ! -e "$STATE/$name" ] && [ ! -e "$STATE/$name.absent" ]; then
            if [ -e "$f" ]; then write_file "$STATE/$name" < "$f"; else : > "$STATE/$name.absent"; fi
        fi
        log "寫入 $f:$WANT"
        printf '%s\n' "$WANT" | write_file "$f"
        changed=1
    done < <(locale_files | sort -u)
    if [ -n "$(overrides)" ]; then
        log "停用 $ENVIRONMENT 裡的語言設定"
        sed -i --follow-symlinks -E 's/^([[:space:]]*(export[[:space:]]+)?(LANG|LANGUAGE|LC_[A-Z]+)=)/#language-off \1/' "$ENVIRONMENT"
    fi
    if [ "$changed" -eq 1 ] || ! manager_ok; then apply_manager "$(readlink -m /etc/default/locale)" || true; fi
}

system_remove() {
    local f name done=()
    while IFS= read -r f; do
        name="${f//\//_}"
        if [ -e "$STATE/$name" ]; then
            log "還原 $f"
            write_file "$f" < "$STATE/$name" || return 1
        elif [ -e "$STATE/$name.absent" ]; then
            log "刪除 $f"
            rm -f "${f:?}" || return 1
        else
            continue
        fi
        done+=("${STATE:?}/${name:?}" "${STATE:?}/${name:?}.absent")
    done < <(locale_files | sort -u)
    ! grep -qs '^#language-off ' "$ENVIRONMENT" || sed -i --follow-symlinks -E 's/^#language-off ([[:space:]]*(export[[:space:]]+)?(LANG|LANGUAGE|LC_[A-Z]+)=)/\1/' "$ENVIRONMENT" || return 1
    [ "${#done[@]}" -gt 0 ] || return 0
    apply_manager "$(readlink -m /etc/default/locale)" || return 1
    rm -f "${done[@]:?}"
}

english_name() {
    case "$1:$2" in
        DESKTOP:桌面) echo Desktop ;;
        DOWNLOAD:下載|DOWNLOAD:下载) echo Downloads ;;
        TEMPLATES:模本|TEMPLATES:範本|TEMPLATES:模板) echo Templates ;;
        PUBLICSHARE:公共|PUBLICSHARE:公共的|PUBLICSHARE:公開|PUBLICSHARE:公用) echo Public ;;
        DOCUMENTS:文件|DOCUMENTS:文档) echo Documents ;;
        MUSIC:音樂|MUSIC:音乐) echo Music ;;
        PICTURES:圖片|PICTURES:图片) echo Pictures ;;
        VIDEOS:影片|VIDEOS:視訊|VIDEOS:视频) echo Videos ;;
    esac
}

as_owner() {
    local home="$1" uid; shift
    uid="$(stat -c %u "$home")"
    timeout 300 setpriv --reuid="$uid" --regid="$(getent passwd "$uid" | cut -d: -f4)" --clear-groups -- env -i HOME="$home" LC_ALL=C.UTF-8 PATH=/usr/sbin:/usr/bin:/sbin:/bin "$@" </dev/null
}

user_homes() {
    local h
    for h in /home/*; do
        [[ "$h" =~ ^/home/[A-Za-z0-9._-]+$ ]] && [ -d "$h" ] && [ ! -L "$h" ] && [ "$(stat -c %u "$h")" -ge 1000 ] || continue
        echo "$h"
    done
}

inode() { stat -c %i:%W -- "$1" 2>/dev/null || true; }

chinese_dirs() {
    local conf="$1/.config/user-dirs.dirs" text line to re='^XDG_([A-Z]+)_DIR="\$HOME/([^/"]+)/?"$'
    [ -f "$conf" ] || return 0
    text="$(as_owner "$1" head -c 65536 "$conf" 2>/dev/null | tr -d '\0')" || return 1
    while IFS= read -r line; do
        [[ "$line" =~ $re ]] || continue
        to="$(english_name "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}")"
        [ -z "$to" ] || printf '%s\t%s\t%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "$to"
    done <<< "$text"
}

logged_in() {
    local ids id info
    ids="$(loginctl list-sessions --no-legend 2>/dev/null)" || return 2
    while read -r id _; do
        [ -n "$id" ] || continue
        info="$(loginctl show-session "$id" -p Name -p Class -p State 2>/dev/null)" || return 2
        grep -qxF "Name=$1" <<< "$info" || continue
        grep -Eqx 'Class=(manager|manager-early|background|background-light)' <<< "$info" && continue
        grep -qx 'State=closing' <<< "$info" && continue
        return 0
    done <<< "$ids"
    return 1
}

used_paths() {
    {
        LC_ALL=C find /proc -mindepth 2 -maxdepth 3 -path '/proc/[0-9]*' -type l -printf '%l\n' 2>&1 || true
        LC_ALL=C find /proc -mindepth 2 -maxdepth 2 -path '/proc/[0-9]*/mountinfo' -exec cat {} + 2>&1 | awk '/Permission denied/{print; next} {print $4; print $5}' || true
    } | sort -u
}

in_use() {
    [ -n "$USED" ] && ! grep -qE "^(find|cat): .*/proc/[0-9]+/(cwd|exe|root|fd(/[0-9]+)?|mountinfo)('|:).*Permission denied" <<< "$USED" || return 0
    awk -v a="$1/$2" -v b="${1#/home}/$2" '
        $0==a || $0==b || index($0, a "/")==1 || index($0, b "/")==1 {found=1}
        END {exit !found}' <<< "$USED"
}

home_references() {
    local name="$1" enc="$2" links=()
    links=(-type l '(' -lname "$name" -o -lname "$name/*" -o -lname "*/$name" -o -lname "*/$name/*" ')')
    grep -lsiIF -D skip -r \
        -e "$HOME/$name" -e "$HOME/$enc" -e "\$HOME/$name" -e "\${HOME}/$name" -e '~'"/$name" -e "%h/$name" \
        "$HOME"/.config/{gtk-3.0/bookmarks,gtk-4.0/bookmarks,autostart,systemd,containers,environment.d} \
        "$HOME"/.local/share/{applications,user-places.xbel} \
        "$HOME"/.{gtk-bookmarks,bashrc,profile,bash_profile,bash_aliases,bash_login,zshrc,zprofile,xprofile} "$HOME/.ssh/config" || true
    find "$HOME/$name" -maxdepth 1 -type f -name '*.desktop' -exec grep -lF -- "$HOME/$name" {} + 2>/dev/null || true
    find "$HOME" -xdev -maxdepth 3 -type f -name '*compose*.y*ml' -exec grep -lF -e "$HOME/$name" -e "./$name" -e '~'"/$name" -e "HOME/$name" -e "HOME}/$name" {} + 2>/dev/null || true
    find "$HOME/.local/share/docker/containers" -maxdepth 2 -type f \( -name hostconfig.json -o -name config.v2.json \) -exec grep -lF -- "$HOME/$name" {} + 2>/dev/null || true
    find "$HOME" -xdev -maxdepth 3 "${links[@]}" 2>/dev/null || true
    find "$HOME/.config" -xdev -maxdepth 6 "${links[@]}" 2>/dev/null || true
}

references() {
    local home="$1" name="$2" enc
    enc="$(printf %s "$name" | od -An -v -tx1 | tr -d ' \n' | sed 's/../%&/g')"
    {
        as_owner "$home" bash -c "$(declare -f home_references); home_references \"\$@\"" _ "$name" "$enc" || echo "(家目錄沒有查完)"
        LC_ALL=C.UTF-8 grep -rlsIF -D skip -e "$home/$name" /etc/crontab /etc/cron.* /var/spool/cron /etc/systemd /usr/local/lib/systemd /etc/fstab /etc/profile.d || true
        LC_ALL=C.UTF-8 grep -lsF -e "$name" "/var/spool/cron/crontabs/$(stat -c %U "$home")" || true
        LC_ALL=C.UTF-8 find /etc /usr/local -xdev -type l \( -lname "$home/$name" -o -lname "$home/$name/*" \) 2>/dev/null || true
        find /var/lib/docker/containers -maxdepth 2 -type f \( -name hostconfig.json -o -name config.v2.json \) -exec grep -lF -- "$home/$name" {} + 2>/dev/null || true
    } | sort -u | tr '\n' ' ' | tr -d '\000-\037\177'
}

conf_line() { printf 'XDG_%s_DIR="$HOME/%s"' "$1" "$2"; }

blockers() {
    local home="$1" key="$2" from="$3" to="$4" id="$5" refs conf="$1/.config/user-dirs.dirs" lines
    if [ -L "$home/.config" ] || [ -L "$conf" ] || [ ! -f "$conf" ]; then echo "user-dirs.dirs 不是一般檔案"; return; fi
    lines="$(as_owner "$home" grep "^XDG_${key}_DIR=" "$conf" | sed 's#/"$#"#' || true)"
    [ "$lines" = "$(conf_line "$key" "$from")" ] || [ "$lines" = "$(conf_line "$key" "$to")" ] || echo "user-dirs.dirs 的 $key 設定不是單純的一行"
    if [ ! -e "$home/$from" ] && [ ! -L "$home/$from" ] && [ -n "$id" ] && [ "$(inode "$home/$to")" = "$id" ]; then return; fi
    if [ -L "$home/$from" ] || [ ! -d "$home/$from" ]; then echo "$from 不是一般目錄或不存在"; return; fi
    if [ -e "$home/$to" ] || [ -L "$home/$to" ]; then echo "$to 已存在,請先自行整理"; fi
    if mountpoint -q "$home/$from"; then echo "$from 是掛載點"; fi
    ! in_use "$home" "$from" || echo "$from 使用中"
    refs="$(references "$home" "$from")"
    [ -z "$refs" ] || echo "$from 的路徑寫在 $refs"
}

user_state() {
    local user rc=0
    user="$(stat -c %U "$1")"
    [ "$user" != UNKNOWN ] || { echo "查不到帳號"; return; }
    logged_in "$user" || rc=$?
    case "$rc" in 0) echo "登入中" ;; 1) ;; *) echo "讀不到登入狀態" ;; esac
}

move_dir() {
    set -euo pipefail
    local key="$1" from="$2" to="$3" id="$4" conf=.config/user-dirs.dirs
    cd -- "$HOME"
    if [ -e "$from" ]; then
        [ "$(stat -c %i:%W -- "$from")" = "$id" ]
        [ ! -e "$to" ]
        [ ! -L "$to" ]
        mv -nT -- "$from" "$to"
    fi
    [ ! -e "$from" ]
    [ "$(stat -c %i:%W -- "$to")" = "$id" ]
    sed -i "s|^XDG_${key}_DIR=\"\$HOME/${from}/\{0,1\}\"\$|XDG_${key}_DIR=\"\$HOME/${to}\"|" "$conf"
    grep -qxF "XDG_${key}_DIR=\"\$HOME/${to}\"" "$conf"
}

run_move() {
    local home="$1"; shift
    if as_owner "$home" bash -c "$(declare -f move_dir); move_dir \"\$@\"" _ "$@"; then echo "  ${home#/home/}:$2 -> $3"; return 0; fi
    echo "  ${home#/home/} 的 $2 沒有改完,檔案沒有刪除,請查看 $home/$2 和 $home/$3"
    return 1
}

recorded() { awk -F'\t' -v h="$1" -v u="$2" -v k="$3" -v f="$4" '$1==h && $2==u && $4==k && $5==f{i=$3} END{print i}' "$JOURNAL" 2>/dev/null || true; }

relocate() {
    local home="$1" list="$2" uid why key from to id entry old
    uid="$(stat -c %u "$home")"
    USED="$(used_paths)"
    why="$(user_state "$home"
        while IFS=$'\t' read -r key from to; do
            blockers "$home" "$key" "$from" "$to" "$(recorded "$home" "$uid" "$key" "$from")"
        done <<< "$list")"
    if [ -n "$why" ]; then
        echo "  沒有改 ${home#/home/} 的目錄($(cut -f2 <<< "$list" | paste -sd ' ')):$(paste -sd ';' <<< "$why")"
        return 0
    fi
    while IFS=$'\t' read -r key from to; do
        id="$(inode "$home/$from")"
        [ -n "$id" ] || id="$(recorded "$home" "$uid" "$key" "$from")"
        entry="$(printf '%s\t%s\t%s\t%s\t%s\t%s' "$home" "$uid" "$id" "$key" "$from" "$to")"
        grep -qxFs -- "$entry" "$JOURNAL" || {
            old=""
            [ ! -e "$JOURNAL" ] || old="$(cat "$JOURNAL")" || return 1
            printf '%s%s\n' "${old:+$old$'\n'}" "$entry" | write_file "$JOURNAL" || return 1
        }
        run_move "$home" "$key" "$from" "$to" "$id" || return 1
    done <<< "$list"
}

dirs_here() {
    local home list rc=0
    while IFS= read -r home; do
        list="$(chinese_dirs "$home")" || { echo "  讀不到 $home/.config/user-dirs.dirs,沒有檢查目錄"; continue; }
        [ -z "$list" ] || relocate "$home" "$list" || rc=1
    done < <(user_homes)
    return "$rc"
}

restore_dir() {
    local home="$1" uid="$2" id="$3" key="$4" from="$5" to="$6" why
    if ! user_homes | grep -xF -- "$home" >/dev/null || [ "$(stat -c %u "$home")" != "$uid" ] || [ "$(english_name "$key" "$from")" != "$to" ]; then
        echo "  沒有還原 $home 的 $to:帳號或紀錄不符"; return 1
    fi
    if [[ "$id" == *:0 || "$id" == *:- ]]; then echo "  沒有還原 $home/$to:檔案系統沒有建立時間,無法確認是同一個目錄,請手動改回"; return 1; fi
    if [ "$(inode "$home/$to")" != "$id" ] && [ "$(inode "$home/$from")" != "$id" ]; then
        echo "  沒有還原 $home/$to:已經不是當初改名的目錄"; return 1
    fi
    why="$(user_state "$home"; blockers "$home" "$key" "$to" "$from" "$id")"
    [ -z "$why" ] || { echo "  沒有還原 $home/$to:$(paste -sd ';' <<< "$why")"; return 1; }
    run_move "$home" "$key" "$to" "$from" "$id"
}

dirs_remove() {
    local entry home uid id key from to entries=() left=()
    [ -s "$JOURNAL" ] || return 0
    USED="$(used_paths)"
    mapfile -t entries < "$JOURNAL"
    for entry in "${entries[@]}"; do
        IFS=$'\t' read -r home uid id key from to <<< "$entry"
        restore_dir "$home" "$uid" "$id" "$key" "$from" "$to" || left+=("$entry")
    done
    if [ "${#left[@]}" -eq 0 ]; then rm -f "${JOURNAL:?}"; return 0; fi
    printf '%s\n' "${left[@]}" | write_file "$JOURNAL"
    return 1
}

check() {
    local f home list from bad=0 n=0 unread=""
    has_english || { echo "沒有產生 en_US.UTF-8"; bad=1; }
    while IFS= read -r f; do
        [ "$(settings "$f")" = "$WANT" ] || { echo "$f 不是只有 $WANT"; bad=1; }
    done < <(locale_files | sort -u)
    [ -z "$(overrides)" ] || { echo "$ENVIRONMENT 有語言設定,會蓋過系統語言"; bad=1; }
    manager_ok || { echo "systemd 的語言環境變數不是英文"; bad=1; }
    while IFS= read -r home; do
        list="$(chinese_dirs "$home")" || { echo "讀不到 $home/.config/user-dirs.dirs,沒有檢查目錄"; unread=",有使用者的目錄沒有檢查"; continue; }
        while IFS=$'\t' read -r _ from _; do
            if [ -n "$from" ] && [ -d "$home/$from" ]; then n=$((n+1)); break; fi
        done <<< "$list"
    done < <(user_homes)
    [ "$bad" -eq 0 ] || { echo "主機語言檢查有問題,執行 language.sh check 看細節"; return 1; }
    if [ "$n" -eq 0 ]; then echo "系統語言是 en_US.UTF-8,沒有中文系統目錄$unread"
    else echo "系統語言是 en_US.UTF-8,還有 $n 位使用者的中文系統目錄沒有改$unread"; fi
}

cmd="${1:-}"; [ $# -eq 0 ] || shift
case "$cmd" in -h|--help|help) usage 0 ;; here|check|remove) ;; *) usage ;; esac
[ $# -eq 0 ] || die "不認得的參數:$1(請看 --help)"
[ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
if [ "$cmd" != check ]; then
    ( umask 077; : >> /run/onboard-language.lock )
    exec 9>/run/onboard-language.lock
    flock -n 9 || die "另一個 language.sh 正在修改這台主機,稍後再跑"
fi
rc=0
case "$cmd" in
    here)
        system_here
        dirs_here || rc=1
        check || rc=1 ;;
    check) check || rc=1 ;;
    remove)
        dirs_remove || rc=1
        system_remove || rc=1
        rmdir "$STATE" 2>/dev/null || true ;;
esac
exit "$rc"
