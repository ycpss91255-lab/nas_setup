#!/usr/bin/env bash
set -euo pipefail
umask 077

UI_LANG=en
t() { if [ "$UI_LANG" = zh ]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }
say() { t "$1" "$2"; echo; }
detect_lang() {
    local lang=""
    [ "$(uname -s)" != Darwin ] || lang="$(defaults read -g AppleLanguages 2>/dev/null | awk 'NR==2 {gsub(/[",[:space:]]/, ""); print}')" || lang=""
    if [ -z "$lang" ]; then
        lang="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
        case "$lang" in
            ''|C|C.*|POSIX) ;;
            *) [ -z "${LANGUAGE:-}" ] || lang="${LANGUAGE%%:*}" ;;
        esac
    fi
    case "$lang" in [zZ][hH]*) UI_LANG=zh ;; esac
}
detect_lang
args=()
while [ "$#" -gt 0 ]; do
    if [ "$1" = --lang ]; then
        case "${2-}" in
            en|zh) UI_LANG="$2" ;;
            *) say "Error: --lang requires en or zh" "錯誤:--lang 要接 en 或 zh" >&2; exit 2 ;;
        esac
        shift 2
    else
        args+=("$1")
        shift
    fi
done
set -- ${args[@]+"${args[@]}"}

usage() {
    if [ "$UI_LANG" = zh ]; then
        cat <<'TXT'
用法
  bash user-ssh-key.sh
  bash user-ssh-key.sh setup [--user NAME] [--guide FILE] [--key PATH | --new PATH] [--yes] [--lang en|zh]
  bash user-ssh-key.sh remove [--user NAME] [--guide FILE] [--key PATH] [--yes] [--lang en|zh]

  setup         安裝公鑰並更新本機 SSH 設定，不帶參數時預設執行 setup
  remove        移除說明中各主機的遠端公鑰與本機連線設定，保留本機金鑰
  --user NAME   SSH 登入帳號，省略時沿用唯一的設定帳號，否則詢問
  --guide FILE  連線說明路徑，預設讀取腳本同目錄的 README.md
  --key PATH    既有私鑰路徑，只傳送 PATH.pub
  --new PATH    建立新的 ed25519 金鑰
  --lang en|zh  英文或繁體中文，預設跟系統語言相同，其他語言用英文
  --yes         略過確認，須指定 --user 和金鑰路徑

setup 自動沿用、選擇或建立金鑰。remove 未指定金鑰時只沿用本說明的唯一設定。有主機失敗時結束碼為 3。
TXT
    else
        cat <<'TXT'
Usage
  bash user-ssh-key.sh
  bash user-ssh-key.sh setup [--user NAME] [--guide FILE] [--key PATH | --new PATH] [--yes] [--lang en|zh]
  bash user-ssh-key.sh remove [--user NAME] [--guide FILE] [--key PATH] [--yes] [--lang en|zh]

  setup         Install the public key and update the local SSH config. This is the default
  remove        Remove the remote public key and local connection settings for each host in the guide. Local keys are kept
  --user NAME   SSH login account. If omitted, use the only configured account or ask
  --guide FILE  Path to the connection guide. Default: README.md next to this script
  --key PATH    Path to an existing private key. Only PATH.pub is sent
  --new PATH    Create a new ed25519 key
  --lang en|zh  English or Traditional Chinese (default: system language)
  --yes         Skip confirmation. Requires --user and a key path

setup reuses, selects or creates a key automatically. Without a key option, remove only uses the single key configured for this guide. The exit code is 3 if any host fails.
TXT
    fi
    exit "${1:-1}"
}

die() { t "Error: " "錯誤:" >&2; say "$1" "$2" >&2; exit 1; }

if [ "$#" -eq 0 ]; then set -- setup; fi
ACTION="$1"
NAME=""; GUIDE=""; MODE=""; KEY=""; YES=0
CONFIG="$HOME/.ssh/config"
LAB="$HOME/.ssh/config.d/lab-hosts.conf"

parse() {
    case "$ACTION" in
        setup|remove) shift ;;
        -h|--help) usage 0 ;;
        *) usage ;;
    esac
    while [ $# -gt 0 ]; do
        case "$1" in
            --user) NAME="${2:?}"; shift 2 ;;
            --guide) GUIDE="${2:?}"; shift 2 ;;
            --key|--new)
                [ -z "$MODE" ] || die "Specify only one key" "只能指定一把金鑰"
                MODE="$1"; KEY="${2:?}"; shift 2 ;;
            --yes) YES=1; shift ;;
            -h|--help) usage 0 ;;
            *) die "Unknown option: $1" "不認得的參數:$1" ;;
        esac
    done
    GUIDE="${GUIDE:-$(dirname "$0")/README.md}"
    [ -f "$GUIDE" ] || die "Connection guide not found: $GUIDE. Download the whole folder from the NAS" "找不到連線說明 ${GUIDE}，請從 NAS 下載整個資料夾"
    [ "$YES" = 0 ] || [ -n "$NAME" ] || die "--yes requires --user" "--yes 需要 --user"
    [ "$ACTION" != remove ] || [ "$MODE" != --new ] || die "remove requires --key" "remove 需要 --key"
    [ "$YES" = 0 ] || [ -n "$MODE" ] || die "--yes requires --key or --new" "--yes 需要 --key 或 --new"
}

read_hosts() {
    awk -F'|' '
        !/\|/ { col = 0; next }
        {
            sub(/^[[:space:]]*\|/, "")
            for (i = 1; i <= NF; i++) {
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", $i)
                if ($i == "完整名稱") col = i
            }
        }
        col && $col ~ /^`[a-zA-Z0-9][a-zA-Z0-9.-]*\.[a-zA-Z0-9-]+`$/ {
            gsub(/^`|`$/, "", $1)
            gsub(/`/, "", $col)
            if ($1 ~ /^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$/ && !seen[tolower($col)]++) print $1, $col
        }
    ' < "$GUIDE"
}

lab_value() {
    [ -f "$LAB" ] || return 0
    awk -v field="$1" -v action="$ACTION" '
        NR == FNR { hosts[tolower($1)] = hosts[tolower($2)] = 1; next }
        $1 == "Host" {
            selected = 0
            for (i = 2; i <= NF; i++)
                if (tolower($i) in hosts) selected = found = 1
        }
        $1 == field {
            sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+/, "")
            sub(/[[:space:]]+$/, "")
            if (/^".*"$/) $0 = substr($0, 2, length($0)-2)
            if (!all[$0]++) { count++; value = $0 }
            if (selected && !part[$0]++) { n++; key = $0 }
        }
        END {
            if (field == "IdentityFile" && (found || action == "remove")) {
                if (n == 1) print key
            } else if (count == 1) print value
        }
    ' - "$LAB" <<< "$HOSTS"
}

choose_user() {
    local login
    if [ -z "$NAME" ]; then NAME="$(lab_value User)"; fi
    if [ -z "$NAME" ]; then
        login="$(id -un)"
        t "SSH login account [$login]: " "SSH 登入帳號 [$login]: " >&2
        read -r NAME
        NAME="${NAME:-$login}"
    fi
    [[ "$NAME" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ ]] || die "Specify a valid --user" "請指定有效的 --user"
}

choose_key() {
    local file choice create
    local -a options=()
    KEY="$(lab_value IdentityFile)"
    [[ "$KEY" != \~/* ]] || KEY="$HOME/${KEY#\~/}"
    if [ -n "$KEY" ] && [ -f "$KEY.pub" ]; then
        MODE=--key
        return
    fi
    [ "$ACTION" != remove ] || die "remove requires --key" "remove 需要 --key"
    for file in "$HOME"/.ssh/*.pub; do
        [ -f "$file" ] && [ -f "${file%.pub}" ] && options+=("${file%.pub}")
    done
    case ${#options[@]} in
        0) MODE=--new; KEY="$HOME/.ssh/id_ed25519"; return ;;
        1) MODE=--key; KEY="${options[0]}"; return ;;
    esac
    create="$(t "Create a new key" "建立新的")"
    options+=("$create")
    PS3="$(t "Choose a key number: " "請選擇金鑰編號: ")"
    select choice in "${options[@]}"; do
        [ -n "$choice" ] || continue
        if [ "$choice" = "$create" ]; then
            MODE=--new
            read -r -p "$(t "New private key path" "新私鑰路徑") [$HOME/.ssh/id_ed25519]: " KEY
            KEY="${KEY:-$HOME/.ssh/id_ed25519}"
        else
            MODE=--key
            KEY="$choice"
        fi
        return 0
    done
    die "No key selected" "未選擇金鑰"
}

prepare_key() {
    local answer
    [ -n "$MODE" ] || choose_key
    [[ "$KEY" != \~/* ]] || KEY="$HOME/${KEY#\~/}"
    [[ "$KEY" = /* ]] || KEY="$PWD/$KEY"
    case "$KEY" in
        *[[:cntrl:]]*|*\'*|*\"*|*\\*|*%*|*\$*) die "The key path contains unsupported characters" "金鑰路徑含不支援的字元" ;;
    esac
    if [ "$MODE" = --new ]; then
        [ ! -e "$KEY" ] && [ ! -L "$KEY" ] && [ ! -e "$KEY.pub" ] && [ ! -L "$KEY.pub" ] || die "Key already exists: $KEY" "金鑰已存在:$KEY"
    else
        [ -f "$KEY.pub" ] || die "Public key not found: $KEY.pub" "找不到公鑰:$KEY.pub"
    fi
    if [ "$YES" = 0 ]; then
        printf '%s\n' "$HOSTS"
        t "Run $ACTION on the hosts above ($NAME, $KEY.pub)? [y/N] " "確定對以上主機執行 $ACTION ($NAME, $KEY.pub)？[y/N] " >&2
        read -r answer
        case "$answer" in y|Y|yes) ;; *) exit 1 ;; esac
    fi
    if [ "$MODE" = --new ]; then
        mkdir -p "$HOME/.ssh"
        ssh-keygen -t ed25519 -f "$KEY"
    fi
    IDENTITY="\"$KEY\""
    PUBLIC_KEY="$(LC_ALL=C awk '
        NR > 1 { exit 1 }
        END {
            if (NR != 1 || /PRIVATE KEY/ || !/^(ssh-[a-z0-9-]+|ecdsa-sha2-[a-z0-9-]+|sk-[a-z0-9@.-]+) [A-Za-z0-9+\/=]+( .*)?$/) exit 1
            print
        }
    ' < "$KEY.pub")" || die "Invalid public key: $KEY.pub" "公鑰格式錯誤:$KEY.pub"
}

write_config() {
    local short host tmp include='Include config.d/*.conf'
    if [ "$ACTION" = setup ]; then
        mkdir -p "$HOME/.ssh/config.d"
        chmod 700 "$HOME/.ssh" "$HOME/.ssh/config.d"
    elif [ ! -f "$LAB" ]; then
        return 0
    fi
    tmp="$(mktemp "$LAB.XXXXXX")"
    if [ -f "$LAB" ]; then
        awk '
            NR == FNR { short[tolower($1)] = 1; replace[tolower($2)] = 1; next }
            $1 == "Host" { keep = !(tolower($2) in short || tolower($3) in replace) }
            keep
        ' - "$LAB" <<< "$HOSTS" > "$tmp"
    fi
    if [ "$ACTION" = setup ]; then
        while read -r short host; do
            printf 'Host %s %s\n    HostName %s\n    User %s\n    IdentityFile %s\n    IdentitiesOnly yes\n\n' \
                "$short" "$host" "$host" "$NAME" "$IDENTITY"
        done <<< "$HOSTS" >> "$tmp"
    elif [ ! -s "$tmp" ]; then
        rm -f "$tmp" "$LAB"
        return 0
    fi
    chmod 600 "$tmp"
    mv "$tmp" "$LAB"
    [ "$ACTION" = setup ] || return 0
    touch "$CONFIG"
    chmod 600 "$CONFIG"
    if [ "$(head -n 1 "$CONFIG")" != "$include" ]; then
        tmp="$(mktemp "$CONFIG.XXXXXX")"
        printf '%s\n' "$include" > "$tmp"
        awk -v line="$include" '$0 != line' "$CONFIG" >> "$tmp"
        mv "$tmp" "$CONFIG"
    fi
}

INSTALL="$(cat <<'REMOTE'
set -e
umask 077
mkdir -p ~/.ssh
file="$HOME/.ssh/authorized_keys"
touch "$file"
IFS= read -r k || [ -n "$k" ]
if LC_ALL=C grep -a -qxF -e "$k" "$file"; then
    exit 0
else
    [ "$?" -eq 1 ] || exit 1
fi
if [ -s "$file" ]; then
    last=$(tail -c 1 "$file")
    [ -z "$last" ] || printf '\n' >> "$file"
fi
printf '%s\n' "$k" >> "$file"
REMOTE
)"

REMOVE="$(cat <<'REMOTE'
set -e
umask 077
IFS= read -r k || [ -n "$k" ]
file="$HOME/.ssh/authorized_keys"
[ -f "$file" ] || exit 0
tmp=$(mktemp "$file.XXXXXX")
trap 'rm -f "$tmp"' EXIT
LC_ALL=C grep -a -vxF -e "$k" "$file" > "$tmp" || [ "$?" -eq 1 ]
chmod 600 "$tmp"
mv "$tmp" "$file"
REMOTE
)"

host_options() {
    SSH=(ssh -F /dev/null -o ConnectTimeout=10 -o StrictHostKeyChecking=yes)
    if [ -s "$WORK/$1.keys" ]; then
        SSH+=(-o "UserKnownHostsFile=\"$PUBLISHED\"" -o GlobalKnownHostsFile=/dev/null)
    fi
}

known() {
    ssh-keygen -F "$1" -f "$KNOWN" </dev/null >/dev/null 2>&1 ||
        ssh-keygen -F "$1" -f /etc/ssh/ssh_known_hosts </dev/null >/dev/null 2>&1
}

verify_host() {
    if [ -n "$PUBLISHED" ] && ssh-keygen -F "$1" -f "$PUBLISHED" </dev/null > "$WORK/$1.keys"; then
        return 0
    fi
    : > "$WORK/$1.keys"
    known "$1" && return 0
    say "$1: check the fingerprint with the administrator" "$1 請向管理員核對指紋" >&2
    { ssh -F /dev/null -o ConnectTimeout=10 -o StrictHostKeyChecking=ask -o PreferredAuthentications=none "$NAME@$1" true \
        </dev/null 2>&1 >&3 | tee "$WORK/error" >&2; } 3>&1 || :
    known "$1" && ! grep -qF 'Host key verification failed' "$WORK/error"
}

save_keys() {
    local line
    [ -s "$WORK/$1.keys" ] || return 0
    [ -e "$KNOWN" ] || touch "$KNOWN"
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in ''|'#'*) continue ;; esac
        if LC_ALL=C grep -a -qxF -e "$line" "$KNOWN"; then
            continue
        else
            [ "$?" -eq 1 ] || die "Cannot read $KNOWN" "讀不到 $KNOWN"
        fi
        if [ -s "$KNOWN" ] && [ -n "$(tail -c 1 "$KNOWN")" ]; then
            printf '\n' >> "$KNOWN"
        fi
        printf '%s\n' "$line" >> "$KNOWN"
    done < "$WORK/$1.keys"
}

probe() {
    "${SSH[@]}" -o BatchMode=yes -o IdentitiesOnly=yes -o "IdentityFile=$IDENTITY" \
        -o PreferredAuthentications=publickey "$NAME@$1" true </dev/null 2>"$WORK/error"
}

read_password() {
    local version
    set +x
    version="$(ssh -V </dev/null 2>&1)" || return 0
    [[ "$version" =~ OpenSSH_([0-9]+)\.([0-9]+) ]] || return 0
    (( BASH_REMATCH[1] > 8 || (BASH_REMATCH[1] == 8 && BASH_REMATCH[2] >= 4) )) || return 0
    t "Login password (used for all hosts, not shown): " "登入密碼（所有主機共用，不會顯示）: " >&2
    IFS= read -r -s password || password=""
    printf '\n' >&2
    [ -n "$password" ] || return 0
    cat > "$WORK/askpass" <<'SH'
#!/bin/sh
case "$1" in
    *assword*) printf '%s\n' "$LAB_SSH_PASSWORD" ;;
    *) exit 1 ;;
esac
SH
    chmod 700 "$WORK/askpass"
}

password_login() {
    SSH+=(-o PreferredAuthentications=password -o KbdInteractiveAuthentication=no
        -o PubkeyAuthentication=no -o NumberOfPasswordPrompts=1 "$NAME@$1" "$remote")
    if [ -n "$password" ]; then
        SSH_ASKPASS="$WORK/askpass" SSH_ASKPASS_REQUIRE=force LAB_SSH_PASSWORD="$password" "${SSH[@]}"
    else
        "${SSH[@]}"
    fi
}

failed() {
    if grep -qF 'Host key verification failed' "$WORK/error"; then
        say "Host key mismatch: $1. Contact the administrator" "主機金鑰不符 ${1}，請找管理員" >&2
    else
        say "Failed: $1" "失敗 $1" >&2
    fi
    status=3
}

parse "$@"
HOSTS="$(read_hosts)"
[ -n "$HOSTS" ] || die "No hosts found in the 完整名稱 (full name) column" "在完整名稱欄找不到主機"
[[ "$GUIDE" = /* ]] || GUIDE="$PWD/$GUIDE"
PUBLISHED="${GUIDE%/*}/known_hosts"
KNOWN="$HOME/.ssh/known_hosts"
if [ ! -f "$PUBLISHED" ] || [ -L "$PUBLISHED" ]; then
    PUBLISHED=""
fi
case "$PUBLISHED" in
    *[[:cntrl:]]*|*\'*|*\"*|*\\*|*%*|*\$*) die "The known_hosts path contains unsupported characters" "known_hosts 路徑含不支援的字元" ;;
esac
choose_user
prepare_key
mkdir -p "$HOME/.ssh"
WORK="$(mktemp -d "$HOME/.ssh/lab.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
chmod 700 "$WORK"
unset SSH_ASKPASS SSH_ASKPASS_REQUIRE LAB_SSH_PASSWORD password
password=""
status=0
authenticated=0
remote="$REMOVE"
if [ "$ACTION" = setup ]; then remote="$INSTALL"; fi
: > "$WORK/pending"
: > "$WORK/success"
while read -r _ host; do
    : > "$WORK/error"
    if ! verify_host "$host"; then
        say "Failed: $host. The host fingerprint was not confirmed" "失敗 ${host}，沒有確認主機指紋" >&2
        status=3
        continue
    fi
    host_options "$host"
    if [ "$ACTION" = setup ] && probe "$host"; then
        say "Configured $host" "已設定 $host"
        echo "$host" >> "$WORK/success"
    elif grep -qF 'Host key verification failed' "$WORK/error"; then
        failed "$host"
    else
        echo "$host" >> "$WORK/pending"
    fi
done <<< "$HOSTS"

if [ -s "$WORK/pending" ]; then read_password; fi
while read -r host; do
    host_options "$host"
    if { password_login "$host" <<< "$PUBLIC_KEY" 2>&1 >&3 | tee "$WORK/error" >&2; } 3>&1; then
        authenticated=1
        echo "$host" >> "$WORK/success"
    elif [ -n "$password" ] && [ "$authenticated" = 0 ] &&
            grep -qiF -e "$NAME@$host: Permission denied (" -e 'Too many authentication failures' "$WORK/error"; then
        die "Wrong password or the account has no access. Stopped without trying other hosts" "登入密碼錯誤或帳號沒有權限，已停止，沒有再試其他主機"
    else
        failed "$host"
    fi
done < "$WORK/pending"
unset password
if [ "$ACTION" = setup ]; then
    while read -r host; do
        save_keys "$host"
    done < "$WORK/success"
fi
write_config
if [ "$ACTION" = setup ] && [ "$status" = 0 ]; then
    say "Done. Connect with ssh <short name>" "完成，之後用 ssh <短名稱> 連線"
fi
exit "$status"
