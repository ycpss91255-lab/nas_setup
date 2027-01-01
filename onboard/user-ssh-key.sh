#!/usr/bin/env bash
set -euo pipefail
umask 077

usage() {
    cat <<'TXT'
用法
  bash user-ssh-key.sh
  bash user-ssh-key.sh setup [--user NAME] [--guide FILE] [--key PATH | --new PATH] [--yes]
  bash user-ssh-key.sh remove [--user NAME] [--guide FILE] --key PATH [--yes]

  setup         安裝公鑰並更新本機 SSH 設定，不帶參數時預設執行 setup
  remove        移除說明中各主機的遠端公鑰與本機連線設定，保留本機金鑰
  --user NAME   SSH 登入帳號，省略時會詢問
  --guide FILE  連線說明路徑，預設讀取腳本同目錄的 README.md
  --key PATH    既有私鑰路徑，只傳送 PATH.pub
  --new PATH    建立新的 ed25519 金鑰
  --yes         略過確認，須指定 --user 和金鑰路徑

setup 未指定金鑰時可從清單選擇或建立新的金鑰。有主機失敗時結束碼為 3。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }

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
                [ -z "$MODE" ] || die "只能指定一把金鑰"
                MODE="$1"; KEY="${2:?}"; shift 2 ;;
            --yes) YES=1; shift ;;
            -h|--help) usage 0 ;;
            *) die "不認得的參數:$1" ;;
        esac
    done
    GUIDE="${GUIDE:-$(dirname "$0")/README.md}"
    [ -f "$GUIDE" ] || die "找不到連線說明 ${GUIDE}，請從 NAS 下載整個資料夾"
    if [ -z "$NAME" ]; then
        [ "$YES" = 0 ] || die "--yes 需要 --user"
        read -r -p "SSH 登入帳號: " NAME
    fi
    [[ "$NAME" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ ]] || die "請指定有效的 --user"
    [ "$ACTION" != remove ] || [ "$MODE" = --key ] || die "remove 需要 --key"
    [ "$YES" = 0 ] || [ -n "$MODE" ] || die "--yes 需要 --key 或 --new"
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

choose_key() {
    local file choice
    local -a options=()
    for file in "$HOME"/.ssh/*.pub; do
        [ -f "$file" ] && [ -f "${file%.pub}" ] && options+=("${file%.pub}")
    done
    options+=("建立新的")
    PS3="請選擇金鑰編號: "
    select choice in "${options[@]}"; do
        [ -n "$choice" ] || continue
        if [ "$choice" = "建立新的" ]; then
            MODE=--new
            read -r -p "新私鑰路徑 [$HOME/.ssh/id_ed25519]: " KEY
            KEY="${KEY:-$HOME/.ssh/id_ed25519}"
        else
            MODE=--key
            KEY="$choice"
        fi
        return 0
    done
    die "未選擇金鑰"
}

prepare_key() {
    local answer
    [ -n "$MODE" ] || choose_key
    [[ "$KEY" != \~/* ]] || KEY="$HOME/${KEY#\~/}"
    [[ "$KEY" = /* ]] || KEY="$PWD/$KEY"
    case "$KEY" in
        *[[:cntrl:]]*|*\'*|*\"*|*\\*|*%*) die "金鑰路徑含不支援的字元" ;;
    esac
    if [ "$MODE" = --new ]; then
        [ ! -e "$KEY" ] && [ ! -L "$KEY" ] && [ ! -e "$KEY.pub" ] && [ ! -L "$KEY.pub" ] || die "金鑰已存在:$KEY"
    else
        [ -f "$KEY.pub" ] || die "找不到公鑰:$KEY.pub"
    fi
    if [ "$YES" = 0 ]; then
        printf '%s\n' "$HOSTS"
        read -r -p "確定對以上主機執行 $ACTION ($NAME, $KEY.pub)？[y/N] " answer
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
    ' < "$KEY.pub")" || die "公鑰格式錯誤:$KEY.pub"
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
            NR == FNR { replace[tolower($2)] = 1; next }
            $1 == "Host" { keep = !(tolower($3) in replace) }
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

update_host() {
    local dest="$NAME@$1" remote="$REMOVE"
    if [ "$ACTION" = setup ]; then
        if ssh -F /dev/null -o BatchMode=yes -o IdentitiesOnly=yes -o "IdentityFile=$IDENTITY" \
            -o PreferredAuthentications=publickey "$dest" true < /dev/null; then
            echo "已設定 $1"
            return 0
        fi
        remote="$INSTALL"
    fi
    ssh -F /dev/null -o PreferredAuthentications=password -o KbdInteractiveAuthentication=no \
        -o PubkeyAuthentication=no -o NumberOfPasswordPrompts=1 "$dest" "$remote" <<< "$PUBLIC_KEY"
}

parse "$@"
HOSTS="$(read_hosts)"
[ -n "$HOSTS" ] || die "在完整名稱欄找不到主機"
prepare_key
status=0
while read -r _ host; do
    if ! update_host "$host"; then
        echo "失敗 $host" >&2
        status=3
    fi
done <<< "$HOSTS"
write_config
exit "$status"
