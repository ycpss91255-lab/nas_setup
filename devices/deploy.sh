#!/bin/bash
set -euo pipefail
umask 077
foreground=()

fail() {
    printf '%s\n' "$1" >&2
    exit 1
}

limited() {
    timeout "${foreground[@]}" -k 5s 60s "$@"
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
host='' name='' vendor='' product='' serial='' port='' login='' password_file='' kill='' hosts_file='' jobs=5
keep=()
while (($#)); do
    case $1 in
        --kill)
            [[ $action == remove || $action == sync ]] || fail '此操作不接受 --kill'
            kill=' --kill'
            keep+=("$1")
            shift
            continue ;;
        --host|--hosts-file|--jobs|--conf|--login|--password-file) ;;
        --name) [[ $action == add || $action == remove ]] || fail '不接受設備名稱' ;;
        --vendor|--product|--serial|--port) [[ $action == add ]] || fail '不接受設備欄位' ;;
        *) fail "未知參數 $1" ;;
    esac
    (($# >= 2)) && [[ -n $2 && $2 != *$'\n'* ]] || fail "參數錯誤 $1"
    if [[ $1 == --host ]]; then
        host+=${host:+,}$2
    else
        key=${1#--}
        printf -v "${key//-/_}" '%s' "$2"
    fi
    [[ $1 == --host || $1 == --hosts-file ]] || keep+=("$1" "$2")
    shift 2
done
[[ $host || $hosts_file || $action == check ]] || fail '請指定 --host'
[[ $jobs =~ ^([1-9]|[1-4][0-9]|50)$ ]] || fail '--jobs 須為 1 到 50'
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
MH_NAME=lab-device
MH_HOSTS=()
if [[ $hosts_file ]]; then
    source "$dir/../multi-host/multi-host.sh"
    mh_hosts_file "$hosts_file" || exit 1
fi
if [[ $host || $hosts_file ]]; then
    selected=()
    IFS=, read -ra names <<< "$host"
    for key in "${names[@]}" "${MH_HOSTS[@]}"; do
        [[ $key =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ && ${targets[$key]:-} ]] || fail '未知主機'
        [[ " ${selected[*]} " == *" $key "* ]] || selected+=("$key")
    done
    (( ${#selected[@]} )) || fail '沒有指定主機'
else
    selected=("${!targets[@]}")
fi
multi=0
if (( ${#selected[@]} > 1 )); then
    multi=1
    source "$dir/../multi-host/multi-host.sh"
    if [[ $action != check ]]; then
        declare -A owners=()
        for key in "${selected[@]}"; do
            target=${targets[$key]#*@}
            [[ ! ${owners[$target]:-} ]] || fail "主機清單有不同名稱指向同一台：${owners[$target]}、$key"
            owners[$target]=$key
        done
    fi
fi
declined=()
if [[ $kill ]] && (( multi )); then
    { exec {tty}<>/dev/tty; } 2>/dev/null || fail '多台加 --kill 要在終端機逐台確認'
    names=("${selected[@]}")
    selected=()
    for key in "${names[@]}"; do
        printf '%s 會結束使用中的程式，確定嗎？[y/N] ' "$key" >&"$tty"
        read -r answer <&"$tty" || answer=''
        if [[ $answer == [yY] ]]; then selected+=("$key"); else declined+=("$key"); fi
    done
    exec {tty}>&-
    (( ${#selected[@]} )) || fail '沒有確認任何主機，沒有修改任何東西'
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
while IFS= read -r line || [[ $line ]]; do
    printf '%s\n' "${line%$'\r'}"
done < "$table" > "$work/source"
build_table() {
    local key line header=''
    rm -f -- "$work/table" || return 1
    local -A removed=()
    while IFS= read -r line; do
        if [[ ! $header ]]; then
            header=$line
            printf '%s\n' "$line" > "$work/table" || return 1
            continue
        fi
        key=${line%%,*}
        if [[ $action == remove && " $* " == *" $key "* && $line == "$key,$name,"* ]]; then
            removed[$key]=$((${removed[$key]:-0} + 1))
        else
            printf '%s\n' "$line" >> "$work/table" || return 1
        fi
    done < "$work/source"
    for key; do
        if [[ $action == add ]]; then
            printf '%s,%s,%s,%s,%s,%s\n' "$key" "$name" "$vendor" "$product" "$serial" "$port" >> "$work/table" || return 1
        fi
        [[ $action != remove || ${removed[$key]:-0} == 1 ]] || fail '找不到唯一的設備'
    done
}
build_table "${selected[@]}"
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
    for key in "${selected[@]}"; do
        mkdir -p -- "$work/hosts/$key"
        printf '%s\n' "$header" > "$work/hosts/$key/devices.csv"
    done
    while IFS= read -r line; do
        key=${line%%,*}
        [[ ${targets[$key]:-} ]] || fail "未知主機 $key"
        if [[ -d $work/hosts/$key ]]; then
            printf '%s\n' "$line" >> "$work/hosts/$key/devices.csv"
        fi
    done
} < "$work/table"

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
    printf '%s\n' "$secret" | timeout "${foreground[@]}" -k 5s 740s ssh "$target" "sudo -S -p '' timeout -k 120s 600s $1"
}

binary=/usr/local/bin/lab-device
deploy() {
    local tmp
    tmp=$(limited ssh "$target" 'timeout 20 mktemp -d /tmp/lab-device.XXXXXXXX' </dev/null)
    [[ ${tmp##*/} =~ ^lab-device\.[[:alnum:]]{8}$ ]] || fail '遠端暫存目錄錯誤'
    remote=/tmp/${tmp##*/}
    limited scp "$dir/lab-device" "$work/hosts/$key/devices.csv" "$work/config" "$target:$remote/"
    privileged "install -o root -g root -m 0755 $remote/lab-device $binary"
    privileged "$binary install --table $remote/devices.csv --config $remote/config$kill"
    : > "$work/hosts/$key/installed"
}

set_target() {
    key=$1
    target=${targets[$key]}
    if [[ $login ]]; then
        target=$login@${target#*@}
    fi
}

check_password() {
    local output status=0
    set_target "$1"
    foreground=(--foreground)
    output=$(printf '%s\n' "$secret" | limited ssh "$target" "sudo -S -k -p LAB-ASKED: true" 2>&1) || status=$?
    [[ ! ${output//LAB-ASKED:/} ]] || printf '%s\n' "${output//LAB-ASKED:/}"
    case $status in
        0) [[ $output != *LAB-ASKED:* ]] || : > "$work/asked" ;;
        *) [[ $output != *LAB-ASKED:* ]] || return 77
            [[ $status != @(124|137|255) ]] || return 69
            return 1 ;;
    esac
}

run_host() {
    set_target "$1"
    foreground=(--foreground)
    trap 'cleanup_remote || true' EXIT
    case $action in
        check|sync) privileged "$binary $action$kill" ;;
        *) deploy ;;
    esac
}

commit_table() {
    build_table "$@" &&
        limited "$dir/lab-device" validate --table "$work/table" --config "$work/config" &&
        limited chmod --reference="$table" -- "$work/table" &&
        limited mv -- "$work/table" "$table"
}

record() {
    local key
    for key; do
        state[$key]=${MH_STATE[$key]} seconds[$key]=${MH_SEC[$key]} code[$key]=${MH_RC[$key]}
    done
}

run_all() {
    local key retry status=0 stop=0
    local -a waiting=("${selected[@]}") batch ready=() done=() failed=() skipped=() options=(--jobs "$jobs")
    local -A state=() seconds=() code=()
    for key in "${selected[@]}"; do state[$key]=skipped seconds[$key]=0 code[$key]=0; done
    while (( ${#waiting[@]} && !stop )); do
        if [[ -e $work/asked ]]; then batch=("${waiting[@]}"); else batch=("${waiting[0]}"); fi
        waiting=("${waiting[@]:${#batch[@]}}")
        status=0
        mh_run --jobs "$jobs" -- check_password "${batch[@]}" || status=$?
        record "${batch[@]}"
        (( status < 2 )) || stop=1
        for key in "${batch[@]}"; do
            case ${state[$key]} in
                ok) ready+=("$key"); state[$key]=skipped ;;
                auth) stop=1 ;;
            esac
        done
    done
    if (( !stop && ${#ready[@]} )); then
        if [[ $kill || $action == sync || ( $revoke == kill && $action != check ) ]]; then options+=(--disruptive); fi
        status=0
        mh_run "${options[@]}" -- run_host "${ready[@]}" || status=$?
        record "${ready[@]}"
    fi
    for key in "${selected[@]}"; do
        [[ ! -e $work/hosts/$key/installed ]] || state[$key]=ok
        if [[ ${state[$key]} == ok ]]; then done+=("$key"); fi
    done
    if [[ $action == add || $action == remove ]] && (( ${#done[@]} )); then
        stop=0
        MH_SHARED_RC=1
        mh_shared commit_table "${done[@]}" || stop=$?
        if (( MH_SHARED_RC )); then
            printf '對應表沒有寫入，但這些主機已經派送：%s\n' "${done[*]}" >&2
            for key in "${done[@]}"; do state[$key]=fail code[$key]=$MH_SHARED_RC; done
        elif (( stop > 128 )); then
            status=$stop
        fi
    fi
    MH_ORDER=("${selected[@]}")
    for key in "${selected[@]}"; do
        MH_STATE[$key]=${state[$key]} MH_SEC[$key]=${seconds[$key]} MH_RC[$key]=${code[$key]}
        printf '%s\n' "$key"
        if [[ -f ${MH_LOG_DIR:-}/$key.log ]]; then cat -- "$MH_LOG_DIR/$key.log"; fi
        [[ ${state[$key]} == ok ]] || failed+=("$key")
        [[ ${state[$key]} != skipped ]] || skipped+=("$key")
    done
    [[ $action == check ]] || mh_summary
    if (( ${#declined[@]} )); then printf '沒有確認，未執行：%s\n' "${declined[*]}"; fi
    if (( ${#failed[@]} )); then
        [[ $action == check ]] || printf '請先確認失敗主機的狀態，再重跑。\n' >&2
        printf -v retry '%q ' bash "$script" "$action" "${keep[@]}"
        printf '只重跑這些主機\n%s--host %s\n' "$retry" "$(IFS=,; printf '%s' "${failed[*]}")"
    fi
    if [[ $action == check ]]; then
        (( ! ${#skipped[@]} )) || printf '沒有執行：%s\n' "${skipped[*]}"
        printf '共檢查 %d 台，失敗主機：%s\n' "${#selected[@]}" "${failed[*]:-無}"
    fi
    (( status < 128 )) || exit "$status"
    exit "$(( ${#failed[@]} > 0 ))"
}
if (( multi )); then run_all; fi

failed=()
for key in "${selected[@]}"; do
    set_target "$key"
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
