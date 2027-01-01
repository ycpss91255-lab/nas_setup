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
        WIFI_CONFIG|SSH_HOSTS|SSH_TEMPLATE|SSH_MAP|SSH_PASSWORD_FILE)
            value=$(kit_conf_path "$value" "$base")
            readable "$value" ;;
        SSH_DEST) value=$(kit_conf_path "$value" "$base") ;;
        SSH_NAS|SSH_GID_HOST|SSH_ADMIN_GROUP) ;;
        *) die "不認得欄位:$key" ;;
    esac
    cfg[$key]=$value
done < "$config"
for key in WIFI_CONFIG SSH_HOSTS SSH_TEMPLATE SSH_MAP SSH_NAS SSH_DEST SSH_GID_HOST; do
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
bash "$here/ssh-guide.sh" build --template "${cfg[SSH_TEMPLATE]}" --map "${cfg[SSH_MAP]}" \
    --access "$work/access" --out "$work/ssh" --pdf-cmd "docker run --rm -i --network none $image"

step="Wi-Fi 建置"
build=(--config "$wifi")
if ((dry)); then build+=(--out "$work/wifi"); fi
bash "$client/build-kit.sh" "${build[@]}"

quote() { printf "'%s'" "${1//\'/\'\\\'\'}"; }

wifi_diff() {
    local i dest path sums=管理員用/SHA256SUMS
    local compare='set -eu
cd -P "$1"
while read -r hash file; do
    if [ -f "$file" ]; then
        actual=$(sha256sum < "$file")
        if [ "${actual%% *}" = "$hash" ]; then
            echo "未變更:$2/$file"
            continue
        fi
    fi
    echo "將更新:$2/$file"
done'
    for i in "${!KIT_PUBLISH[@]}"; do
        dest=${KIT_PUBLISH[i]%/}
        (
            cd "$work/wifi"
            cat "$sums"
            if [[ ${KIT_PUBLISH_MODE[i]} == PUBLISH ]]; then sha256sum "$sums"; fi
        ) | if kit_remote "$dest"; then
            path=${dest#*:}
            ssh -- "${dest%%:*}" "sh -c $(quote "$compare") _ $(quote "$path") $(quote "$dest")"
        else
            sh -c "$compare" _ "$dest" "$dest"
        fi || die "$dest"
    done
}

if ((dry)); then
    step="Wi-Fi 比對"
    wifi_diff
    step="SSH 比對"
    bash "$here/ssh-guide.sh" publish "${publish[@]}" --diff
    echo "預演完成，未寫入目的地"
else
    step="Wi-Fi 發佈"
    ln -s "$client/kit-conf.sh" "$work/kit-conf.sh"
    awk '
        $1 == "rm" && $2 == "\"./$f\"" { print "        :"; removed++; next }
        { print }
        END { if (removed != 1) exit 1 }
    ' "$client/publish-kit.sh" > "$work/publish-kit.sh" || die "無法停用舊檔清理"
    bash "$work/publish-kit.sh" --config "$wifi"
    step="SSH 發佈"
    bash "$here/ssh-guide.sh" publish "${publish[@]}"
    echo "Wi-Fi 和 SSH 使用說明已發佈，內容及 SSH 權限核對完成"
fi
