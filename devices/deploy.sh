#!/bin/bash
set -euo pipefail
umask 077

fail() {
    printf '%s\n' "$1" >&2
    exit 1
}

limited() {
    timeout -k 5s 60s "$@"
}

script=${BASH_SOURCE[0]}
[[ $script == */* ]] || script=./$script
dir=$(cd -- "${script%/*}" && pwd)
conf=$dir/devices.conf
action=${1:-}
case $action in
    add|remove|deploy|sync|check) shift ;;
    *) fail '請指定 add、remove、deploy、sync 或 check' ;;
esac
host='' name='' vendor='' product='' serial='' port='' login='' password_file='' kill=''
while (($#)); do
    case $1 in
        --kill)
            [[ $action == remove || $action == sync ]] || fail '此操作不接受 --kill'
            kill=' --kill'
            shift
            continue ;;
        --host|--conf|--login|--password-file) ;;
        --name) [[ $action == add || $action == remove ]] || fail '不接受設備名稱' ;;
        --vendor|--product|--serial|--port) [[ $action == add ]] || fail '不接受設備欄位' ;;
        *) fail "未知參數 $1" ;;
    esac
    (($# >= 2)) && [[ -n $2 && $2 != *$'\n'* ]] || fail "參數錯誤 $1"
    key=${1#--}
    printf -v "${key//-/_}" '%s' "$2"
    shift 2
done
[[ $host || $action == check ]] || fail '請指定 --host'
[[ ! $login || $login =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ ]] || fail '登入名稱錯誤'
if [[ $action == add || $action == remove ]]; then
    [[ $name && $name$vendor$product$serial$port != *,* ]] || fail '設備欄位錯誤'
fi

table='' hosts_list='' group='' hours=72 stale=revoke revoke=block
while IFS= read -r line || [[ $line ]]; do
    case $line in
        TABLE=*) table=${line#*=} ;;
        HOSTS_LIST=*) hosts_list=${line#*=} ;;
        GROUP=*) group=${line#*=} ;;
        MAX_STALE_HOURS=*) hours=${line#*=} ;;
        ON_STALE=*) stale=${line#*=} ;;
        ON_REVOKE=*) revoke=${line#*=} ;;
        '') ;;
        *) fail '設定檔格式錯誤' ;;
    esac
done < "$conf"
[[ $group =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}$ ]] || fail '設定錯誤：GROUP'
[[ -f $table && -f $hosts_list ]] || fail '找不到對應表或主機清單'
if [[ $action == add || $action == remove || $action == deploy ]]; then
    exec {table_lock}>> "$table.lock"
    limited flock -x "$table_lock"
fi
declare -A targets=()
while read -r key target extra || [[ $key ]]; do
    [[ $key ]] || continue
    [[ $key =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ && ! $extra &&
       $target =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.@-]*$ ]] || fail '主機清單格式錯誤'
    [[ ! ${targets[$key]:-} ]] || fail "主機清單重複：$key"
    targets[$key]=$target
done < "$hosts_list"
(( ${#targets[@]} )) || fail '主機清單是空的'
if [[ $host ]]; then
    [[ $host =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ && ${targets[$host]:-} ]] || fail '未知主機'
    selected=("$host")
else
    selected=("${!targets[@]}")
fi

work=$(limited mktemp -d -- "$table.tmp.XXXXXXXX")
remote=''
cleanup_remote() {
    if [[ $remote ]]; then
        limited ssh "$target" "timeout 20 rm -rf -- '$remote'" </dev/null ||
            printf '遠端暫存目錄未清除：%s\n' "$remote" >&2
        remote=''
    fi
}
trap 'cleanup_remote || true; limited rm -rf -- "$work"' EXIT
printf 'GROUP=%s\nMAX_STALE_HOURS=%s\nON_STALE=%s\nON_REVOKE=%s\n' "$group" "$hours" "$stale" "$revoke" > "$work/config"
removed=0
{
    IFS= read -r header || [[ $header ]]
    printf '%s\n' "${header%$'\r'}"
    while IFS= read -r line || [[ $line ]]; do
        line=${line%$'\r'}
        if [[ $action == remove && $line == "$host,$name,"* ]]; then
            removed=$((removed + 1))
        else
            printf '%s\n' "$line"
        fi
    done
    if [[ $action == add ]]; then
        printf '%s,%s,%s,%s,%s,%s\n' "$host" "$name" "$vendor" "$product" "$serial" "$port"
    fi
} < "$table" > "$work/table"
[[ $action != remove || $removed == 1 ]] || fail '找不到唯一的設備'
if [[ $action == remove ]]; then
    limited cp -- "$table" "$work/original"
    limited "$dir/lab-device" validate --table "$work/original" --config "$work/config"
fi
limited "$dir/lab-device" validate --table "$work/table" --config "$work/config"
if [[ $action == add || $action == remove ]]; then
    limited chmod --reference="$table" -- "$work/table"
fi
{
    IFS= read -r header
    printf '%s\n' "$header"
    while IFS= read -r line; do
        key=${line%%,*}
        [[ ${targets[$key]:-} ]] || fail "未知主機 $key"
        if [[ $host == "$key" ]]; then
            printf '%s\n' "$line"
        fi
    done
} < "$work/table" > "$work/devices.csv"

unset secret
if [[ $password_file ]]; then
    [[ -f $password_file ]] || fail '密碼檔錯誤'
    mode=$(limited stat -Lc %a -- "$password_file")
    [[ $mode == 600 || $mode == 400 ]] || fail '密碼檔權限必須是 600 或 400'
    IFS= read -r secret < "$password_file" || [[ $secret ]]
else
    IFS= read -rs -p '請輸入 sudo 密碼：' secret < /dev/tty
    printf '\n' >&2
fi

privileged() {
    printf '%s\n' "$secret" | timeout -k 5s 740s ssh "$target" "sudo -S -p '' timeout -k 120s 600s $1"
}

binary=/usr/local/bin/lab-device
deploy() {
    local tmp
    tmp=$(limited ssh "$target" 'timeout 20 mktemp -d /tmp/lab-device.XXXXXXXX' </dev/null)
    [[ ${tmp##*/} =~ ^lab-device\.[[:alnum:]]{8}$ ]] || fail '遠端暫存目錄錯誤'
    remote=/tmp/${tmp##*/}
    limited scp "$dir/lab-device" "$work/devices.csv" "$work/config" "$target:$remote/"
    privileged "install -o root -g root -m 0755 $remote/lab-device $binary"
    privileged "$binary install --table $remote/devices.csv --config $remote/config$kill"
}

failed=()
for key in "${selected[@]}"; do
    target=${targets[$key]}
    if [[ $login ]]; then
        target=$login@${target#*@}
    fi
    case $action in
        check) printf '%s\n' "$key"; privileged "$binary check" || failed+=("$key") ;;
        sync) privileged "$binary sync$kill" ;;
        *)
            trap 'printf "派送失敗，請確認主機狀態並重跑 deploy。\n" >&2' ERR
            set -E
            deploy
            cleanup_remote
            if [[ $action != deploy ]]; then
                limited mv -- "$work/table" "$table"
            fi
            trap - ERR ;;
    esac
done
if [[ $action == check ]]; then
    printf '共檢查 %d 台，失敗主機：%s\n' "${#selected[@]}" "${failed[*]:-無}"
    exit "$(( ${#failed[@]} > 0 ))"
fi
