#!/usr/bin/env bash

mh_error() {
    printf '%s\n' "$*" >&2
    return 2
}

mh_valid() {
    local LC_ALL=C
    [[ $1 =~ ^[a-zA-Z0-9._@:][a-zA-Z0-9._@:-]*$ ]] || mh_error "名稱或目標不合法：$1"
}

mh_add() {
    declare -ga MH_HOSTS
    declare -gA MH_TARGET
    mh_valid "$1" && mh_valid "$2" || return 2
    [[ ! ${MH_TARGET[$1]+x} ]] || { mh_error "名稱重複：$1"; return 2; }
    MH_HOSTS+=("$1")
    MH_TARGET[$1]=$2
}

mh_hosts_file() {
    local line name target extra
    [[ -f $1 && -r $1 ]] || { mh_error "讀不到主機清單：$1"; return 2; }
    while IFS= read -r line || [[ $line ]]; do
        IFS=$' \t' read -r name target extra <<< "${line%%#*}"
        [[ $name ]] || continue
        [[ ! $extra ]] || { mh_error "主機清單欄位太多：$name"; return 2; }
        mh_add "$name" "${target:-$name}" || return 2
    done < "$1"
}

mh_hosts_list() {
    local item rest=$1,
    while [[ $rest ]]; do
        item=${rest%%,*}
        mh_add "$item" "$item" || return 2
        rest=${rest#*,}
    done
}

mh_signals() {
    trap 'mh_signal=${mh_signal:-130}' INT
    trap 'mh_signal=${mh_signal:-143}' TERM
    trap 'mh_signal=${mh_signal:-129}' HUP
}

mh_restore() {
    trap - INT TERM HUP
    eval "$1"
}

mh_ask_password() {
    local mh_saved mh_signal='' mh_value='' mh_part mh_code mh_tty mh_mode
    { exec {mh_tty}<>/dev/tty; } 2>/dev/null || { echo '沒有終端機，無法讀取密碼' >&2; return 1; }
    mh_saved=$(trap -p INT TERM HUP)
    mh_mode=$(stty -g <&"$mh_tty") || { exec {mh_tty}>&-; return 1; }
    mh_signals
    stty -echo <&"$mh_tty"
    while [[ ! $mh_signal && ! $mh_value ]]; do
        printf '%s' "$2" >&"$mh_tty"
        while [[ ! $mh_signal ]]; do
            mh_code=0
            IFS= read -r -t .2 -u "$mh_tty" mh_part || mh_code=$?
            mh_value+=$mh_part
            if (( mh_code == 0 )); then break; fi
            if (( mh_code <= 128 )); then mh_signal=${mh_signal:-1}; fi
        done
        printf '\n' >&"$mh_tty"
    done
    stty "$mh_mode" <&"$mh_tty"
    exec {mh_tty}>&-
    mh_restore "$mh_saved"
    [[ ! $mh_signal ]] || return "$mh_signal"
    printf -v "$1" %s "$mh_value"
}

mh_read_password_file() {
    local mh_value=
    if [[ -f $2 && ! -L $2 && $(stat -c %a -- "$2") =~ ^[46]00$ ]]; then
        IFS= read -r mh_value < "$2" || :
    fi
    [[ $mh_value ]] || { echo '密碼檔須為權限 600 或 400 的一般檔案，第一行不可空白' >&2; return 1; }
    printf -v "$1" %s "$mh_value"
}

mh_shared() {
    local mh_path=/tmp/nas_setup-shared-$UID.lock mh_lock mh_saved mh_signal=
    if [[ ! -e $mh_path && ! -L $mh_path ]]; then
        (umask 077; set -C; : > "$mh_path") 2>/dev/null || :
    fi
    if [[ -L $mh_path || ! -f $mh_path || ! -O $mh_path ]]; then
        echo '共用鎖不是自己的普通檔案' >&2
        return 1
    fi
    exec {mh_lock}< "$mh_path" || return 1
    if [[ ! -O /proc/$BASHPID/fd/$mh_lock || -L $mh_path || ! $mh_path -ef /proc/$BASHPID/fd/$mh_lock ]]; then
        exec {mh_lock}<&-
        echo '共用鎖已被替換' >&2
        return 1
    fi
    if ! flock -n "$mh_lock"; then
        echo '正在等待共用設定鎖' >&2
        if ! flock -w "${MH_LOCK_WAIT:-600}" "$mh_lock"; then
            exec {mh_lock}<&-
            return 75
        fi
    fi
    mh_saved=$(trap -p INT TERM HUP)
    mh_signals
    echo 正在寫共用設定，寫完才會停 >&2
    MH_SHARED_RC=0
    (exec {mh_lock}<&-; trap '' INT TERM HUP; "$@") || MH_SHARED_RC=$?
    exec {mh_lock}<&-
    mh_restore "$mh_saved"
    return "${mh_signal:-$MH_SHARED_RC}"
}

mh_out() {
    printf '%s/%s.out\n' "$MH_LOG_DIR" "$1"
}

mh_failed() {
    local h
    for h in "${MH_ORDER[@]}"; do
        if [[ ${MH_STATE[$h]} != ok ]]; then printf '%s\n' "$h"; fi
    done
}

mh_summary() {
    local h good=0 bad=0 skip=0 label
    local -A labels=([ok]=成功 [fail]=失敗 [auth]=密碼錯誤或沒有權限 [unreachable]=連不上 [input]=需要輸入 [stopped]=已中斷 [skipped]=未執行)
    for h in "${MH_ORDER[@]}"; do
        label=${labels[${MH_STATE[$h]}]}
        case ${MH_STATE[$h]} in
            ok) good=$((good+1)) ;;
            skipped) skip=$((skip+1)) ;;
            *) bad=$((bad+1)); label+="（${MH_RC[$h]}） $MH_LOG_DIR/$h.log" ;;
        esac
        printf '%s %s 秒 %s\n' "$h" "${MH_SEC[$h]}" "$label"
    done
    printf '成功 %d 台，失敗 %d 台，未執行 %d 台\n' "$good" "$bad" "$skip"
}

mh_logs() {
    local base
    if [[ ! ${MH_LOG_DIR:-} ]]; then
        base=${XDG_STATE_HOME:-${HOME:-/nonexistent}/.local/state}/nas_setup
        mkdir -p -- "$base" || return 1
        MH_LOG_DIR=$(mktemp -d "$base/${MH_NAME:-multi-host}-$(date +%Y%m%d-%H%M%S)-XXXXXXXX") || return 1
    fi
    (umask 077; mkdir -p -- "$MH_LOG_DIR") && chmod 700 -- "$MH_LOG_DIR"
}

mh_options() {
    local code
    local -a codes
    while (( $# )); do
        case $1 in
            --) break ;;
            --first-alone) mh_first=1 ;;
            --disruptive) mh_first=1; mh_disrupt=1 ;;
            --jobs|--grace|--ok-codes|--progress)
                (( $# >= 2 )) || { mh_error "$1 缺少參數"; return 2; }
                case $1 in
                    --jobs) mh_jobs=$2 ;;
                    --grace) mh_grace=$2 ;;
                    --ok-codes) mh_ok=$2 ;;
                    --progress) mh_pattern=$2 ;;
                esac
                shift ;;
            *) mh_error "不認得選項：$1"; return 2 ;;
        esac
        shift
    done
    [[ $mh_jobs =~ ^([1-9]|[1-4][0-9]|50)$ ]] || { mh_error '同時數量須為 1 到 50'; return 2; }
    [[ $mh_grace =~ ^(0|[1-9][0-9]*)$ ]] || { mh_error '寬限時間須為非負整數'; return 2; }
    [[ $mh_ok =~ ^[0-9]+(,[0-9]+)*$ ]] || { mh_error '成功碼清單格式錯誤'; return 2; }
    IFS=, read -ra codes <<< "$mh_ok"
    for code in "${codes[@]}"; do
        [[ $code =~ ^(0|[1-9][0-9]{0,2})$ && $code -le 255 ]] || { mh_error "結束碼不合法：$code"; return 2; }
    done
    local status=0
    grep -E -- "$mh_pattern" </dev/null 2>/dev/null || status=$?
    if (( status == 2 )); then mh_error '進度正規表示式錯誤'; return 2; fi
    mh_remaining=$#
}

mh_limit() {
    if (( mh_disrupt && mh_jobs > $1/2 )); then
        mh_jobs=$(( $1 > 1 ? $1/2 : 1 ))
    fi
}

mh_worker() {
    set +m
    local mh_pipe mh_child mh_code
    trap ':' TERM
    exec {mh_pipe}< <(
        trap - TTIN TTOU
        trap 'exit 143' TERM
        if [[ $mh_flags == *e* ]]; then set -e; else set +e; fi
        exec </dev/null >&2
        "$mh_func" "$1"
    )
    mh_child=$!
    while :; do
        mh_code=0
        wait "$mh_child" || mh_code=$?
        kill -0 "$mh_child" 2>/dev/null || break
    done
    exec {mh_pipe}<&-
    return "$mh_code"
}

mh_progress() {
    local LC_ALL=C.UTF-8 line
    line=$(tail -c "+${mh_offset[$1]}" -- "$MH_LOG_DIR/$1.log" | grep -aE -- "$mh_pattern" | tail -1) || return 0
    line=${line//[[:cntrl:]]/}
    line=${line:0:80}
    if [[ $line != "${mh_last[$1]-}" ]]; then
        printf '%s 進度 %s\n' "$1" "$line" >&2
        mh_last[$1]=$line
    fi
}

mh_start() {
    local mh_log=$MH_LOG_DIR/$1.log MH_OUT=$MH_LOG_DIR/$1.out
    [[ ! -L $mh_log && ! -L $MH_OUT ]] || return 1
    (umask 077; : >> "$mh_log" && : > "$MH_OUT") && chmod 600 -- "$mh_log" "$MH_OUT" || return 1
    if [[ $mh_pattern ]]; then
        mh_offset[$1]=$(( $(stat -c %s -- "$mh_log") + 1 ))
    fi
    printf '%s 開始\n' "$1" >&2
    mh_start_time[$1]=$SECONDS
    mh_worker "$1" </dev/null >> "$mh_log" 2>&1 &
    mh_pid[$1]=$!
}

mh_finish() {
    local mh_h=$1 mh_code=0 mh_state=fail mh_script='' mh_lost=''
    wait "${mh_pid[$1]}" 2>/dev/null || mh_code=$?
    unset 'mh_pid[$mh_h]'
    MH_SEC[$1]=$((SECONDS - mh_start_time[$1]))
    if [[ $mh_func == mh_remote && -s $MH_LOG_DIR/$1.out ]]; then
        mh_script=$(< "$MH_LOG_DIR/$1.out")
        if [[ $mh_script == lost ]]; then mh_script='' mh_lost=1; else mh_code=$mh_script; fi
    fi
    MH_RC[$1]=$mh_code
    if [[ $mh_signal ]]; then
        mh_state=stopped
    elif [[ ${mh_input[$1]-} ]]; then
        mh_state=input
    elif [[ ! $mh_script && $mh_code == 77 ]]; then
        mh_state=auth
    elif [[ ! $mh_script && $mh_code == 69 ]]; then
        mh_state=unreachable
    elif [[ $mh_func == mh_remote && ! $mh_script ]]; then
        mh_state=fail
    elif [[ ,$mh_ok, == *,"$mh_code",* ]]; then
        mh_state=ok
    fi
    MH_STATE[$1]=$mh_state
    mh_done=$((mh_done+1))
    if [[ $mh_state == ok ]]; then
        printf '%s 完成 %d 秒（%d/%d）\n' "$1" "${MH_SEC[$1]}" "$mh_done" "$mh_total" >&2
        mh_first=0
    else
        printf '%s 失敗（%d） %d 秒（%d/%d） %s/%s.log\n' "$1" "$mh_code" "${MH_SEC[$1]}" "$mh_done" "$mh_total" "$MH_LOG_DIR" "$1" >&2
        mh_result=1
        if [[ $mh_state == auth ]] || { [[ $mh_state != unreachable || $mh_lost ]] && (( mh_first || mh_disrupt )); }; then
            mh_stop=1
        fi
    fi
}

mh_schedule() {
    local mh_next=0 mh_done=0 mh_stop=0 mh_deadline='' mh_sig=TERM mh_due mh_tick=-1 mh_h mh_p mh_stat
    local -A mh_pid=() mh_start_time=() mh_input=() mh_offset=() mh_last=() mh_live=()
    while :; do
        while [[ ! $mh_signal ]] && (( !mh_stop && mh_next < mh_total && ${#mh_pid[@]} < (mh_first ? 1 : mh_jobs) )); do
            mh_h=${MH_ORDER[mh_next++]}
            if ! mh_start "$mh_h"; then
                echo "無法建立記錄檔：$MH_LOG_DIR/$mh_h.log" >&2
                mh_result=1
                mh_stop=1
            fi
        done
        (( ${#mh_pid[@]} )) || break
        if [[ $mh_signal && ! $mh_deadline ]]; then
            mh_deadline=$(( ${EPOCHREALTIME/[.,]/} + mh_grace * 1000000 ))
            for mh_p in "${mh_pid[@]}"; do kill -TERM -- "-$mh_p" 2>/dev/null || :; done
        fi
        mh_live=()
        while IFS=' ' read -r mh_p mh_stat; do
            [[ $mh_stat == Z* ]] && continue
            mh_live[$mh_p]+=${mh_stat:0:1}
        done < <(ps -eo pgid=,stat= && echo end)
        if [[ ! ${mh_live[end]+x} ]]; then
            sleep .2 & wait "$!" || :
            continue
        fi
        mh_due=0
        if [[ $mh_deadline ]] && (( ${EPOCHREALTIME/[.,]/} >= mh_deadline )); then mh_due=1; fi
        for mh_h in "${!mh_pid[@]}"; do
            mh_p=${mh_pid[$mh_h]}
            if [[ $mh_pattern && $mh_tick != "$SECONDS" ]]; then mh_progress "$mh_h"; fi
            if [[ ! ${mh_live[$mh_p]-} ]]; then
                mh_finish "$mh_h"
            elif [[ $mh_deadline ]]; then
                if (( mh_due )); then kill "-$mh_sig" -- "-$mh_p" 2>/dev/null || :; fi
            elif [[ ${mh_live[$mh_p]} == *T* ]]; then
                mh_input[$mh_h]=1
                kill -KILL -- "-$mh_p" 2>/dev/null || :
            fi
        done
        mh_tick=$SECONDS
        if (( mh_due )) && [[ $mh_sig == TERM ]]; then
            mh_sig=KILL
            mh_deadline=$(( ${EPOCHREALTIME/[.,]/} + mh_grace * 1000000 ))
        fi
        if (( ${#mh_pid[@]} )); then sleep .2 & wait "$!" || :; fi
    done
}

mh_run() {
    local mh_jobs=5 mh_grace=30 mh_first=0 mh_disrupt=0 mh_pattern='' mh_ok=0 mh_remaining
    local mh_flags=$- mh_func mh_total mh_saved mh_signal='' mh_monitor='' mh_result=0 mh_host
    mh_options "$@" || return 2
    shift "$(( $# - mh_remaining ))"
    if (( $# < 3 )) || ! declare -F -- "$2" >/dev/null; then
        mh_error '請指定 -- 函式 主機...'
        return 2
    fi
    mh_func=$2
    shift 2
    mh_total=$#
    mh_limit "$mh_total"
    declare -gA MH_STATE=() MH_RC=() MH_SEC=()
    MH_ORDER=("$@")
    for mh_host do
        mh_valid "$mh_host" || return 2
        [[ ! ${MH_STATE[$mh_host]+x} ]] || { mh_error "名稱重複：$mh_host"; return 2; }
        MH_STATE[$mh_host]=skipped MH_RC[$mh_host]=0 MH_SEC[$mh_host]=0
    done
    mh_logs || return 1
    mh_saved=$(trap -p INT TERM HUP)
    mh_signals
    [[ $- == *m* ]] && mh_monitor=1
    set -m
    mh_schedule
    if [[ ! $mh_monitor ]]; then set +m; fi
    mh_restore "$mh_saved"
    return "${mh_signal:-$mh_result}"
}

mh_each() {
    local item
    local -a args=()
    for item in "${mh_command[@]}"; do
        item=${item//\{host\}/$1}
        args+=("${item//\{target\}/${MH_TARGET[$1]}}")
    done
    "${args[@]}"
}

mh_check() {
    local rc=0
    if (( mh_sudo )); then
        printf '%s\n' "$mh_password" | "${mh_ssh[@]}" "${MH_TARGET[$1]}" "bash -c 'sudo -S -k -p MH-ASKED true'" 2> "$MH_OUT" || rc=$?
        sed 's/MH-ASKED//g' "$MH_OUT" >&2
    else
        "${mh_ssh[@]}" "${MH_TARGET[$1]}" "bash -c true" || rc=$?
    fi
    case $rc in
        0) return 0 ;;
        255) return 69 ;;
    esac
    if (( mh_sudo )); then return 77; fi
    return 1
}

mh_receive() {
    local dir pid deadline rc=0 interrupted=0 line
    printf 'READY\n'
    while IFS= read -r line; do
        if [[ $line == MH-BEGIN ]]; then break; fi
    done
    dir=$(mktemp -d) || return 1
    trap 'rm -rf -- "$dir"' EXIT
    trap 'interrupted=1' HUP TERM INT
    tar -b 1 --no-same-owner -xf - -C "$dir" || exit 1
    IFS= read -r line
    [[ $line == MH-END ]] || exit 1
    cd "$dir" || exit 1
    setsid bash -- "$@" </dev/null >&2 &
    pid=$!
    while kill -0 "$pid" 2>/dev/null && ! kill -0 -- "-$pid" 2>/dev/null; do sleep .02; done
    while kill -0 "$pid" 2>/dev/null && (( !interrupted )); do
        IFS= read -rt .1 || (( $? > 128 )) || break
    done
    if kill -0 -- "-$pid" 2>/dev/null; then
        kill -TERM -- "-$pid" 2>/dev/null || :
        deadline=$(( ${EPOCHREALTIME/[.,]/} + 30000000 ))
        while ps -eo pgid=,stat= | awk -v p="$pid" '$1==p && $2!~/^Z/{found=1} END{exit !found}'; do
            if (( ${EPOCHREALTIME/[.,]/} >= deadline )); then
                kill -KILL -- "-$pid" 2>/dev/null || :
                break
            fi
            sleep .1
        done
    fi
    wait "$pid" || rc=$?
    cd / || exit 1
    rm -rf -- "$dir"
    trap - EXIT
    printf 'RC %d\n' "$rc"
}

mh_remote() {
    local item body started=0 original prefix='' channel reader writer reply='' rc=0 code=''
    local -a args=("$mh_script")
    for item in "${mh_command[@]:1}"; do args+=("${item//\{host\}/$1}"); done
    body=$({
        declare -f mh_receive
        printf 'mh_receive'
        printf ' %q' "${args[@]}"
    } | base64 -w0)
    if (( mh_sudo )); then prefix="sudo -S -k -p '' "; fi
    coproc MH_CHANNEL {
        trap '' TERM
        exec "${mh_ssh[@]}" "${MH_TARGET[$1]}" "${prefix}bash -c 'eval \"\$(printf %s $body | base64 -d)\"'"
    }
    channel=$MH_CHANNEL_PID
    exec {reader}<&"${MH_CHANNEL[0]}" {writer}>&"${MH_CHANNEL[1]}"
    original=${MH_CHANNEL[1]}
    exec {original}>&-
    if (( mh_sudo )); then printf '%s\n' "$mh_password" >&"$writer"; fi
    while [[ $reply != READY ]] && IFS= read -rt 30 -u "$reader" reply; do :; done
    if [[ $reply == READY ]]; then
        started=1
        { printf 'MH-BEGIN\n'; cat -- "$mh_archive" && printf 'MH-END\n'; } >&"$writer" || :
        while IFS= read -r -u "$reader" reply; do
            if [[ $reply =~ ^RC\ ([0-9]+)$ ]]; then code=${BASH_REMATCH[1]}; fi
        done
    fi
    exec {writer}>&- {reader}<&-
    wait "$channel" || rc=$?
    if [[ $code ]]; then
        printf '%s\n' "$code" > "$MH_OUT"
        return "$code"
    fi
    if (( rc == 255 )); then
        if (( started )); then echo lost > "$MH_OUT"; fi
        echo '連線中斷，結果不明' >&2
        return 69
    fi
    if (( !started )); then echo '遠端沒有準備好，腳本沒有執行' >&2; fi
    return 1
}

mh_rounds() {
    local h rc=0 stop=0 failed=0 next=0 verified=$((!mh_sudo))
    local -a ready=() batch=()
    local -A state=() sec=() code=()
    declare -gA MH_STATE=() MH_RC=() MH_SEC=()
    MH_ORDER=("${mh_selected[@]}")
    for h in "${mh_selected[@]}"; do MH_STATE[$h]=skipped MH_RC[$h]=0 MH_SEC[$h]=0; done
    mh_logs && mh_archive=$(mktemp "$MH_LOG_DIR/files.XXXXXXXX") || return 1
    if ! tar -C "$mh_root" -b 1 -cf "$mh_archive" -- "${mh_files[@]}"; then
        echo '無法打包要傳送的檔案，沒有連線' >&2
        return 1
    fi
    for h in "${mh_selected[@]}"; do state[$h]=skipped sec[$h]=0 code[$h]=0; done
    while (( !stop && next < ${#mh_selected[@]} )); do
        if (( verified )); then batch=("${mh_selected[@]:next}"); else batch=("${mh_selected[next]}"); fi
        next=$((next + ${#batch[@]}))
        rc=0
        mh_run --jobs "$mh_jobs" -- mh_check "${batch[@]}" || rc=$?
        if (( rc > 1 )); then stop=1; fi
        for h in "${batch[@]}"; do
            state[$h]=${MH_STATE[$h]} sec[$h]=${MH_SEC[$h]} code[$h]=${MH_RC[$h]}
            if [[ ${state[$h]} == ok ]]; then
                ready+=("$h")
                if (( mh_sudo )) && grep -q MH-ASKED "$(mh_out "$h")"; then verified=1; fi
            else
                failed=1
                if [[ ${state[$h]} == auth ]]; then stop=1; fi
            fi
        done
    done
    if (( stop || !${#ready[@]} )); then
        for h in "${ready[@]}"; do state[$h]=skipped; done
    else
        rc=0
        mh_run "${mh_opts[@]}" -- mh_remote "${ready[@]}" || rc=$?
        for h in "${ready[@]}"; do
            state[$h]=${MH_STATE[$h]} sec[$h]=${MH_SEC[$h]} code[$h]=${MH_RC[$h]}
        done
    fi
    MH_ORDER=("${mh_selected[@]}")
    for h in "${mh_selected[@]}"; do
        MH_STATE[$h]=${state[$h]} MH_SEC[$h]=${sec[$h]} MH_RC[$h]=${code[$h]}
    done
    if (( rc )); then return "$rc"; fi
    return "$failed"
}

mh_retry() {
    local h list='' alias_used=0
    local -a retry=(bash "$0" "$mh_mode")
    while IFS= read -r h; do
        list+=${list:+,}$h
        if [[ ${MH_TARGET[$h]} != "$h" ]]; then alias_used=1; fi
    done < <(mh_failed)
    [[ $list ]] || return 0
    if (( alias_used )); then
        retry+=("${mh_sources[@]}" --only)
    else
        retry+=(--hosts)
    fi
    printf '只重跑這些主機\n'
    printf '%q ' "${retry[@]}"
    printf '%s ' "$list"
    printf '%q ' "${mh_keep[@]}" -- "${mh_command[@]}"
    printf '\n'
}

mh_usage() {
    cat <<'USAGE'
用法
  bash multi-host/multi-host.sh run [選項] [--] 腳本 [參數...]
  bash multi-host/multi-host.sh each [選項] -- 指令 [參數...]
共用選項
  --hosts 名稱,...  --hosts-file 檔案  --only 名稱,...
  --jobs 數量  --first-alone  --disruptive  --ok-codes 清單  --progress 正規表示式
  --yes  --dry-run  -h
遠端選項
  --root 根目錄  --with 路徑  --user 帳號  --sudo  --password-file 檔案
USAGE
}

mh_paths() {
    local path abs rel
    if ! mh_root=$(realpath -e -- "$mh_root") || [[ ! -d $mh_root ]]; then mh_error '根目錄不存在'; return 2; fi
    [[ -f ${mh_command[0]} ]] || { mh_error '找不到腳本'; return 2; }
    for path in "${mh_command[0]}" "${mh_with[@]}"; do
        abs=$(realpath -e -- "$path") || return 2
        rel=$(realpath --relative-to="$mh_root" -- "$abs") || return 2
        if [[ $rel == .. || $rel == ../* ]]; then mh_error "路徑超出根目錄：$path"; return 2; fi
        if [[ $mh_passfile && $(find "$abs" -samefile "$mh_passfile" -print -quit) ]]; then
            mh_error '傳送範圍包含密碼檔'
            return 2
        fi
        mh_files+=("$rel")
    done
    mh_script=${mh_files[0]}
}

mh_cli() {
    local mh_mode=${1:-} mh_root mh_script mh_passfile='' mh_password='' mh_sudo=0
    local mh_jobs=5 mh_first=0 mh_disrupt=0 mh_pattern='' mh_ok=0 mh_grace=30 mh_remaining
    local only='' only_left='' yes=0 dry=0 separator=0 h answer rc=0
    local -a mh_with=() mh_files=() mh_command=() mh_selected=() mh_keep=() mh_opts=() mh_sources=()
    local -a mh_ssh=(ssh -T -o BatchMode=yes -o ConnectTimeout=10 -o PreferredAuthentications=publickey -o PubkeyAuthentication=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=4)
    case $mh_mode in
        -h) mh_usage; return 0 ;;
        run|each) shift ;;
        *) mh_usage >&2; return 2 ;;
    esac
    declare -gA MH_TARGET
    mh_root=$(dirname -- "${BASH_SOURCE[0]}")/..
    while (( $# )); do
        case $1 in
            -h) mh_usage; return 0 ;;
            --) separator=1; shift; break ;;
            --yes) yes=1; mh_keep+=("$1") ;;
            --dry-run) dry=1 ;;
            --first-alone|--disruptive) mh_opts+=("$1"); mh_keep+=("$1") ;;
            --sudo)
                [[ $mh_mode == run ]] || { mh_error "$1 只能用於 run"; return 2; }
                mh_sudo=1; mh_keep+=("$1") ;;
            --hosts|--hosts-file|--only|--jobs|--ok-codes|--progress|--user|--with|--root|--password-file)
                (( $# >= 2 )) || { mh_error "$1 缺少參數"; return 2; }
                case $1 in
                    --hosts) mh_hosts_list "$2" || return 2; mh_sources+=("$1" "$2") ;;
                    --hosts-file) mh_hosts_file "$2" || return 2; mh_sources+=("$1" "$2") ;;
                    --only) only=$2 only_left=$2,; [[ $only ]] || { mh_error '篩選清單不可空白'; return 2; } ;;
                    --jobs|--ok-codes|--progress) mh_opts+=("$1" "$2"); mh_keep+=("$1" "$2") ;;
                    *)
                        [[ $mh_mode == run ]] || { mh_error "$1 只能用於 run"; return 2; }
                        mh_keep+=("$1" "$2")
                        case $1 in
                            --user) mh_ssh+=(-l "$2") ;;
                            --with) mh_with+=("$2") ;;
                            --root) mh_root=$2 ;;
                            --password-file) mh_passfile=$2 ;;
                        esac ;;
                esac
                shift ;;
            -*) mh_error "不認得選項：$1"; return 2 ;;
            *) break ;;
        esac
        shift
    done
    if [[ $mh_mode == each && $separator == 0 ]]; then mh_error 'each 的指令前須加 --'; return 2; fi
    (( $# )) || { mh_error '缺少腳本或指令'; return 2; }
    mh_command=("$@")
    mh_options "${mh_opts[@]}" || return 2
    while [[ $only_left ]]; do
        h=${only_left%%,*}
        only_left=${only_left#*,}
        [[ $h && ${MH_TARGET[$h]+x} ]] || { mh_error "清單裡沒有這台：$h"; return 2; }
    done
    for h in "${MH_HOSTS[@]}"; do
        if [[ ! $only || ,$only, == *,"$h",* ]]; then mh_selected+=("$h"); fi
    done
    (( ${#mh_selected[@]} )) || { mh_error '沒有要執行的主機'; return 2; }
    mh_limit "${#mh_selected[@]}"
    if [[ $mh_passfile && $mh_sudo == 0 ]]; then mh_error '--password-file 須搭配 --sudo'; return 2; fi
    if [[ $mh_mode == run ]]; then mh_paths || return 2; fi
    printf '主機 %s\n同時最多 %d 台\n' "${mh_selected[*]}" "$mh_jobs" >&2
    printf '執行 %s ' "$mh_mode" >&2
    if (( mh_sudo )); then printf 'sudo ' >&2; fi
    printf '%q ' "${mh_command[@]}" >&2
    printf '\n' >&2
    (( !dry )) || return 0
    if (( mh_sudo )); then
        if [[ $mh_passfile ]]; then
            mh_read_password_file mh_password "$mh_passfile" || return 2
        else
            mh_ask_password mh_password 'sudo 密碼：' || return $?
        fi
    fi
    if (( !yes )); then
        printf '確定執行嗎？[y/N] ' >&2
        if ! { read -r answer < /dev/tty; } 2>/dev/null; then
            echo '無法確認，請在終端機執行或加 --yes' >&2
            return 1
        fi
        [[ $answer == [yY] ]] || return 1
    fi
    if [[ $mh_mode == run ]]; then
        mh_rounds || rc=$?
    else
        mh_run "${mh_opts[@]}" -- mh_each "${mh_selected[@]}" || rc=$?
    fi
    mh_summary
    mh_retry
    return "$rc"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    set +ax
    mh_archive=
    trap '[[ ! $mh_archive ]] || rm -f -- "$mh_archive"' EXIT
    unset mh_password mh_value mh_part
    mh_cli "$@"
fi
