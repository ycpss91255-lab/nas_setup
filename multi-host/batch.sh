#!/usr/bin/env bash

source "$(dirname -- "${BASH_SOURCE[0]}")/multi-host.sh"
unset key
B_DENIED='Permission denied|Too many authentication failures'

batch_hosts_files() {
    local -n batch_list=$1
    local file name
    shift
    for file; do
        MH_HOSTS=()
        mh_hosts_file "$file" || exit 2
        for name in "${MH_HOSTS[@]}"; do batch_list+=("${MH_TARGET[$name]}"); done
    done
    [ ${#batch_list[@]} -gt 0 ] || { mh_error '主機清單是空的'; exit 2; }
}

batch_prepare() {
    local i name key
    local -A seen=()
    declare -gA B_INDEX=()
    B_NAMES=(); B_RC=(); B_REASON=(); B_STATUS=""
    for i in "${!T_HOST[@]}"; do
        name="${T_USER[$i]:+${T_USER[$i]}@}${T_HOST[$i]}"
        key="$(ssh -G "${T_HOST[$i]}" 2>/dev/null | awk '$1~/^(hostname|port|proxyjump|proxycommand)$/' || true)"
        key="${key:-${T_HOST[$i]}}"
        [ -z "${seen[$key]:-}" ] || die "$name 和 ${seen[$key]} 是同一台,沒有修改任何東西"
        mh_valid "$name" || exit 2
        seen[$key]="$name"
        B_NAMES+=("$name"); B_INDEX[$name]="$i"
    done
}

batch_save() {
    local v
    {
        printf 'B_REASON[%d]=%q\n' "$B_I" "$REASON"
        for v in T_ROOT T_SUDO T_KIND T_ARCH T_TODO T_RDIR T_OUT; do
            local -n batch_ref=$v
            [ -z "${batch_ref[$B_I]+x}" ] || printf '%s[%d]=%q\n' "$v" "$B_I" "${batch_ref[$B_I]}"
        done
    } > "$B_OUT"
}

batch_proven() { [ -e "$WORK/nokey.$1" ] && [ -S "$WORK/cm-$1" ]; }

batch_sudo() {
    rm -f "$WORK/unused.$1"
    r_ssh_in "$1" "sudo -S -p nas-ask $2" < "$WORK/pw.$1" 2> "$WORK/ask.$1" >/dev/null || return 1
    grep -q nas-ask "$WORK/ask.$1" || : > "$WORK/unused.$1"
}

batch_docker() {
    batch_sudo "$1" -v || { REASON="${T_SHOW[$1]%@*} 不能 sudo"; return 1; }
    if r_ssh_in "$1" "sudo -S -p nas-ask docker info" < "$WORK/pw.$1" 2> "$WORK/ask.$1" >/dev/null; then return 0; fi
    REASON="docker 服務沒有回應,或 sudo 不允許執行 docker"
    [ ! -e "$WORK/unused.$1" ] || ! grep -q nas-ask "$WORK/ask.$1" || REASON="${T_SHOW[$1]%@*} 不能 sudo"
    return 1
}

batch_rejected() {
    [ -s "$WORK/pw.$1" ] || return 1
    case "$REASON" in *"不能 sudo"*|*"無法使用 sudo"*|*"無法使用 docker"*)
        [ "$B_SSH" -ne 255 ] && ! batch_proven "$1"; return ;; esac
    [ ! -S "$WORK/cm-$1" ] && grep -Eq "$B_DENIED" "$WORK/err.$1"
}

batch_check_one() {
    local rc=0
    B_I="${B_INDEX[$1]}"; B_OUT="$MH_OUT"; REASON=""; B_SSH=0
    eval "batch_$(declare -f r_ssh_in)"
    r_ssh_in() { B_SSH=0; batch_r_ssh_in "$@" || B_SSH=$?; return "$B_SSH"; }
    exec 2> "$WORK/err.$B_I"
    trap batch_save EXIT
    precheck "$B_I" || rc=$?
    if [ "$rc" -eq 1 ] && batch_rejected "$B_I"; then rc=77; fi
    exit "$rc"
}

batch_no_key() {
    [ ! -e "$WORK/nokey.$1" ] || return 0
    grep -Eq "$B_DENIED" "$WORK/key.$1" || { cat "$WORK/key.$1" >&2; return 1; }
    mv "$WORK/key.$1" "$WORK/nokey.$1"
}

batch_round() {
    local name i rc=0
    mh_run --jobs "$JOBS" --ok-codes 0,2,3 -- batch_check_one "$@" || rc=$?
    for name; do
        i="${B_INDEX[$name]}"
        B_REASON[i]="沒有檢查"; B_RC[i]=4
        [ "${MH_STATE[$name]:-skipped}" != skipped ] || continue
        B_RC[i]="${MH_RC[$name]}"
        source "$(mh_out "$name")"
        case "${B_RC[$i]}" in 0|2|3) continue ;; esac
        [ -z "${B_REASON[$i]}" ] || echo "${B_REASON[$i]}" >> "$MH_LOG_DIR/$name.log"
        [ -s "$WORK/err.$i" ] || continue
        cat "$WORK/err.$i" >> "$MH_LOG_DIR/$name.log"
        [ -n "${B_REASON[$i]}" ] || B_REASON[i]="$(tail -n1 "$WORK/err.$i")"
    done
    [ "$rc" -ge 128 ] || return 0
    echo "已中斷,沒有修改任何東西" >&2
    for name; do
        i="${B_INDEX[$name]}"
        [ ! -e "$WORK/left.$i" ] || echo "  ${T_SHOW[$i]} 可能留下 /tmp/nas-* 暫存目錄,請登入確認" >&2
    done
    exit "$rc"
}

batch_check() {
    local name i key rejected now=() pending=() later=()
    local -A good=() wrong=() lead=()
    batch_prepare
    for name in "${B_NAMES[@]}"; do
        i="${B_INDEX[$name]}"
        if [ -s "$WORK/pw.$i" ]; then : > "$WORK/nokey.$i"; pending+=("$name"); else now+=("$name"); fi
    done
    [ ${#now[@]} -eq 0 ] || batch_round "${now[@]}"
    for name in "${now[@]}"; do
        i="${B_INDEX[$name]}"
        [ "${B_RC[$i]}" -eq 3 ] || continue
        if get_pw "$i"; then pending+=("$name"); continue; fi
        B_RC[i]=1; B_REASON[i]="沒有密碼"
        echo "${B_REASON[$i]}" >> "$MH_LOG_DIR/$name.log"
    done
    while [ ${#pending[@]} -gt 0 ]; do
        now=(); later=(); lead=()
        for name in "${pending[@]}"; do
            i="${B_INDEX[$name]}"; key="$(< "$WORK/pw.$i")"
            if [ -n "${wrong[x$key]:-}" ]; then
                B_RC[i]=1; B_REASON[i]="密碼和 ${wrong[x$key]} 一樣,那台沒通過,這台沒有再試"
                echo "${B_REASON[$i]}" >> "$MH_LOG_DIR/$name.log"
            elif [ -n "${good[x$key]:-}" ]; then now+=("$name")
            elif [ -n "${lead[x$key]:-}" ]; then later+=("$name")
            else lead[x$key]=1; now+=("$name"); fi
        done
        [ ${#now[@]} -eq 0 ] || batch_round "${now[@]}"
        rejected=0
        for name in "${now[@]}"; do
            i="${B_INDEX[$name]}"; key="$(< "$WORK/pw.$i")"
            case "${B_RC[$i]}" in
                77) wrong[x$key]="${T_SHOW[$i]}"; rejected=1 ;;
                4)  ;;
                *)  if batch_proven "$i" || { [ "${B_RC[$i]}" -ne 1 ] && [ ! -e "$WORK/unused.$i" ]; }; then good[x$key]=1; fi ;;
            esac
        done
        for name in "${now[@]}"; do
            [ "$rejected" -eq 0 ] || [ "${B_RC[${B_INDEX[$name]}]}" -ne 4 ] || later+=("$name")
        done
        pending=("${later[@]}")
    done
}

batch_result() { REASON="${B_REASON[$1]}"; return "${B_RC[$1]}"; }

batch_root() {
    local i="$1" cmd="$2"
    if [ "${T_ROOT[$i]:-0}" = 1 ] || [ "${T_SUDO[$i]:-}" = none ]; then r_ssh "$i" "$cmd"
    elif [ "${T_SUDO[$i]:-}" = nopw ]; then r_ssh "$i" "sudo -S -p '' $cmd"
    else r_ssh_in "$i" "sudo -S -p '' $cmd" < "$WORK/pw.$i"; fi
}

batch_script() {
    local i="$1" rdir rc=0
    rdir="$(r_ssh "$i" "umask 077; mktemp -d /tmp/$2.XXXXXX")" || return 1
    T_RDIR[i]="$rdir"
    r_scp "$i" "$rdir" "$SELF" || { r_ssh "$i" "rm -rf '$rdir'" || true; return 1; }
    batch_root "$i" "bash $(printf '%q' "$rdir/$(basename "$SELF")") here" || rc=$?
    r_ssh "$i" "rm -rf '$rdir'" || warn "${T_SHOW[$i]}:無法刪除 $rdir"
    return "$rc"
}

batch_stop() {
    local rdir="${T_RDIR[$B_I]:-}" left="$WORK/left.$B_I" match groups
    if [ "$B_DONE" -eq 1 ]; then rm -f "$left"; return 0; fi
    [[ "$rdir" =~ ^/tmp/[A-Za-z0-9.-]+$ ]] || return 0
    echo "$rdir" > "$left"
    match="[/]${rdir#/}"
    groups="$(batch_root "$B_I" "bash -c 'p=\$(pgrep -d, -f \"$match\") || { [ \$? -eq 1 ]; exit; }; g=\$(ps -o pgid= -p \$p) || exit 3; echo \$g'")" || return 0
    if [ -n "$groups" ]; then
        batch_root "$B_I" "pkill -TERM -f '$match'" || true
        batch_root "$B_I" "bash -c 'for n in {1..20}; do pgrep -g ${groups// /,} >/dev/null; r=\$?; [ \$r -ne 1 ] || exit 0; [ \$r -eq 0 ] || exit 3; sleep 1; done; exit 1'" || return 0
    fi
    r_ssh "$B_I" "rm -rf '$rdir'" || return 0
    rm -f "$left"
}

batch_run_one() {
    local rc=0
    B_I="${B_INDEX[$1]}"; B_DONE=0
    echo "名稱不明的 /tmp/nas-* 暫存目錄" > "$WORK/left.$B_I"
    trap batch_stop EXIT
    run_on "$B_I" || rc=$?
    B_DONE=1
    case "$rc" in 69|77) rc=1 ;; esac
    exit "$rc"
}

batch_run() {
    local i names=()
    for i; do names+=("${B_NAMES[$i]}"); done
    B_STATUS=0
    mh_run --jobs "$JOBS" --grace 60 -- batch_run_one "${names[@]}" || B_STATUS=$?
    for i; do
        case "${MH_STATE[${B_NAMES[$i]}]}" in
            ok)      results+=("完成    ${T_SHOW[$i]}") ;;
            stopped)
                if [ -e "$WORK/left.$i" ]; then
                    results+=("中斷    ${T_SHOW[$i]}(遠端可能還在執行,保留 $(< "$WORK/left.$i"),請登入確認)")
                    T_RDIR[i]=""
                else results+=("中斷    ${T_SHOW[$i]}"); fi ;;
            skipped) results+=("未執行  ${T_SHOW[$i]}") ;;
            *)       results+=("失敗    ${T_SHOW[$i]}") ;;
        esac
    done
}

batch_finish() {
    local i name list rc="${B_STATUS:-0}" order=()
    for i in "${!B_NAMES[@]}"; do
        name="${B_NAMES[$i]}"
        order+=("$name")
        if [ "${B_RC[$i]}" -eq 2 ]; then
            MH_STATE[$name]=ok; MH_RC[$name]=0; MH_SEC[$name]=0
        elif [ "${B_RC[$i]}" -ne 0 ]; then
            MH_STATE[$name]=skipped; MH_RC[$name]=1; MH_SEC[$name]=0
            [ -n "$B_STATUS" ] || MH_STATE[$name]=fail
            [ "$rc" -ne 0 ] || rc=1
        elif [ -z "$B_STATUS" ]; then
            MH_STATE[$name]=ok; MH_RC[$name]=0; MH_SEC[$name]="${MH_SEC[$name]:-0}"
        fi
    done
    MH_ORDER=("${order[@]}")
    echo; mh_summary
    list="$(mh_failed | paste -sd, -)"
    if [ -n "$list" ]; then
        echo "只重跑沒完成的機器:"
        printf '%q ' "$@" --host; printf '%s\n' "$list"
    fi
    return "$rc"
}
