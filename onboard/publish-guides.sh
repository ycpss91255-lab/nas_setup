#!/usr/bin/env bash
set -euo pipefail
unset CDPATH

here=$(cd "$(dirname "$0")" && pwd)
client=$here/../radius/client
. "$client/kit-conf.sh"

step=檢查設定
die() { echo "錯誤:${step}失敗，$*" >&2; exit 1; }
trap 'echo "錯誤:${step}失敗" >&2' ERR

config=""
dry=0
while (($#)); do
    case "$1" in
        --config) [[ -z $config && -n ${2:-} ]] || die "請指定一份設定檔"; config=$2; shift 2 ;;
        --dry-run) dry=1; shift ;;
        *) die "用法:bash onboard/publish-guides.sh --config FILE [--dry-run]" ;;
    esac
done

readable() { [[ -f $1 && -r $1 ]] || die "讀不到檔案:$1"; }

declare -A cfg=()
readable "$config"
base=$(cd -- "$(dirname -- "$config")" && pwd)
while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    [[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue
    [[ $line =~ ^([A-Z_]+)=(.*)$ ]] || die "設定格式不對:$line"
    key=${BASH_REMATCH[1]}
    value=${BASH_REMATCH[2]}
    [[ ! -v cfg[$key] ]] || die "欄位重複:$key"
    [[ $value =~ [^[:space:]] ]] || die "未填寫:$key"
    case "$key" in
        WIFI_CONFIG|SSH_HOSTS|SSH_TEMPLATE|SSH_MAP|SSH_KNOWN_HOSTS|SSH_PASSWORD_FILE)
            value=$(kit_conf_path "$value" "$base")
            readable "$value" ;;
        SSH_DEST) [[ $value == /* ]] || die "SSH_DEST 必須是絕對路徑" ;;
        SSH_NAS|SSH_GID_HOST|SSH_ADMIN_GROUP) ;;
        *) die "不認得欄位:$key" ;;
    esac
    cfg[$key]=$value
done < "$config"
for key in WIFI_CONFIG SSH_HOSTS SSH_TEMPLATE SSH_MAP SSH_KNOWN_HOSTS SSH_NAS SSH_DEST SSH_GID_HOST; do
    [[ -v cfg[$key] ]] || die "缺少欄位:$key"
done

wifi=${cfg[WIFI_CONFIG]}
CONF_CA="" CONF_OUT="" CONF_SSID="" CONF_GUIDE=""
kit_conf_load "$wifi"
[[ -n $CONF_SSID && $CONF_OUT == *[!/]* && ${#KIT_PUBLISH[@]} -gt 0 ]] || die "Wi-Fi 設定缺少 SSID、OUT 或目的地"
for dest in "${KIT_PUBLISH[@]}"; do
    if kit_remote "$dest"; then
        [[ ${dest#*:} == *[!/]* ]] || die "Wi-Fi 目的地不能是空值或 /"
    else
        [[ -d $dest && $(realpath "$dest") != / ]] || die "Wi-Fi 目的地不合法:$dest"
        [[ $(realpath -m "$CONF_OUT") != "$(realpath "$dest")" ]] || die "Wi-Fi 成品和目的地不能相同"
    fi
done
readable "$CONF_CA"
[[ $CONF_GUIDE != repo ]] || CONF_GUIDE=$client/../guide
[[ -d $CONF_GUIDE && -r $CONF_GUIDE ]] || die "讀不到 Wi-Fi 說明資料夾:$CONF_GUIDE"

readable "$here/user-ssh-key.sh"
readable "$here/user-ssh-key.ps1"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
collect=(--hosts "${cfg[SSH_HOSTS]}")
if [[ -v cfg[SSH_PASSWORD_FILE] ]]; then collect+=(--password-file "${cfg[SSH_PASSWORD_FILE]}"); fi
publish=(--out "$work/ssh" --map "${cfg[SSH_MAP]}" --nas "${cfg[SSH_NAS]}" --dest "${cfg[SSH_DEST]}"
         --gid-host "${cfg[SSH_GID_HOST]}" --admin-group "${cfg[SSH_ADMIN_GROUP]:-administrators}")
bash "$here/ssh-guide.sh" publish "${publish[@]}" --dry-run >/dev/null

step="SSH 收集"
bash "$here/ssh-guide.sh" collect "${collect[@]}" > "$work/access"

step="SSH 建置"
image=nas-setup-kit-pdf
docker build -q -t "$image" "$client/pdf" >/dev/null
bash "$here/ssh-guide.sh" build --strict --template "${cfg[SSH_TEMPLATE]}" --map "${cfg[SSH_MAP]}" \
    --known-hosts "${cfg[SSH_KNOWN_HOSTS]}" --access "$work/access" --out "$work/ssh" --pdf-cmd "docker run --rm -i --network none $image"

step="Wi-Fi 建置"
build=(--config "$wifi")
if ((dry)); then build+=(--out "$work/wifi"); fi
bash "$client/build-kit.sh" "${build[@]}"

quote() { printf "'%s'" "${1//\'/\'\\\'\'}"; }

wifi_diff() {
    local i dest path hash file unsigned sums=管理員用/SHA256SUMS
    local compare='set -eu
cd -P "$1"
sig="^# SIG [#] Begin signature block"
status=0
while read -r unsigned hash file; do
    action=將更新
    if [ -f "$file" ]; then
        actual=$(sha256sum < "$file")
        if [ "${actual%% *}" = "$hash" ]; then
            action=未變更
        elif [ "$unsigned" = 1 ] && grep -q "$sig" "$file"; then
            actual=$(sed "/$sig/,\$d" "$file" | sed "\$d" | sha256sum)
            if [ "${actual%% *}" = "$hash" ]; then
                action=未變更
            else
                action=需重新簽章
                status=42
            fi
        else
            [ "$?" -eq 1 ] || exit 1
        fi
    fi
    echo "$action:$2/$file"
done
exit "$status"'
    for i in "${!KIT_PUBLISH[@]}"; do
        dest=${KIT_PUBLISH[i]%/}
        (
            cd "$1" || exit 1
            while read -r hash file; do
                unsigned=0
                if [[ $file == *.ps1 ]]; then
                    grep -q '^# SIG [#] Begin signature block' "$file" || { [[ $? == 1 ]] || exit 1; unsigned=1; }
                fi
                printf '%s %s %s\n' "$unsigned" "$hash" "$file"
            done < "$sums"
            if [[ ${KIT_PUBLISH_MODE[i]} == PUBLISH ]]; then printf '0 '; sha256sum "$sums"; fi
        ) | if kit_remote "$dest"; then
            path=${dest#*:}
            ssh -- "${dest%%:*}" "sh -c $(quote "$compare") _ $(quote "$path") $(quote "$dest")"
        else
            sh -c "$compare" _ "$dest" "$dest"
        fi || { [[ $? == 42 ]] || die "$dest"; resign=1; }
    done
}

resign=0
if ((dry)); then
    step="Wi-Fi 比對"
    wifi_diff "$work/wifi"
    step="SSH 比對"
    bash "$here/ssh-guide.sh" publish "${publish[@]}" --diff
    echo "預演完成，未寫入目的地"
    echo "預演不列出 Wi-Fi 發佈時會清掉的舊版檔案。"
else
    step="SSH 檢查"
    bash "$here/ssh-guide.sh" publish "${publish[@]}" --diff >/dev/null
    step="Wi-Fi 檢查"
    wifi_diff "$CONF_OUT" > "$work/wifi.diff"
    if ((resign)); then grep '^需重新簽章:' "$work/wifi.diff" >&2; fi
fi

if ((resign)); then
    if ((dry)); then echo "預演未更新成品，請先正式執行一次產生成品。" >&2; fi
    echo "有腳本要先重新簽章。請將 $CONF_OUT 裡的腳本簽章後放到目的地的相同位置，再執行一次。" >&2
    exit 1
fi

if ((!dry)); then
    step="Wi-Fi 發佈"
    bash "$client/publish-kit.sh" --config "$wifi"
    step="SSH 發佈"
    bash "$here/ssh-guide.sh" publish "${publish[@]}"
    echo "Wi-Fi 和 SSH 使用說明已發佈，內容及 SSH 權限核對完成"
fi
