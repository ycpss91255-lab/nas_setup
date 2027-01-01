#!/usr/bin/env bash

source "$(dirname -- "${BASH_SOURCE[0]}")/../multi-host/multi-host.sh"

batch_hosts_file() {
    local name
    unset MH_TARGET
    MH_HOSTS=()
    mh_hosts_file "$1" || exit 1
    [ ${#MH_HOSTS[@]} -gt 0 ] || die "主機清單是空的:$1"
    for name in "${MH_HOSTS[@]}"; do ARG_HOSTS+=("${MH_TARGET[$name]}"); done
}

batch_begin() {
    local i key
    local -A seen=()
    declare -gA BATCH_INDEX=()
    BATCH_CODE=(); BATCH_REASON=(); BATCH_DONE=(); BATCH_SIGNAL=""
    : "${MH_NAME:=$(basename "$SELF" .sh)}"
    printf '#!/bin/sh\nf="${PW_FILE:-$DEPLOY_PW_FILE}"\n[ ! -e "$f.asked" ] || { kill "$PPID"; exit 1; }\n: > "$f.asked"\nexec cat "$f"\n' > "$WORK/askpass"
    chmod 700 "$WORK/askpass"
    for i in "${!T_HOST[@]}"; do
        key="$(ssh -G ${T_USER[i]:+-o "User=${T_USER[i]}"} "${T_HOST[i]}" 2>/dev/null | awk '$1=="hostname" {h=$2} $1=="port" {p=$2} END {if (h) print h":"p}' || true)"
        key="${key:-${T_HOST[i]}}"
        key="${key,,}"
        [ -z "${seen[$key]:-}" ] || die "目標機器重複:${T_SHOW[i]},沒有修改任何東西"
        seen[$key]=1
        BATCH_INDEX[${T_HOST[i]}]=$i
    done
}

batch_drop() {
    local s
    trap '' INT TERM HUP
    for s in "${!T_RDIR[@]}"; do
        r_ssh "$s" "rm -rf '${T_RDIR[$s]}'" || warn "${T_SHOW[$s]}:無法刪除 ${T_RDIR[$s]},裡面可能有密碼,請手動刪除" || true
    done
}

batch_done() {
    BATCH_DONE[$1]=1
    [ -z "${INSTALL_ALL_RESULTS:-}" ] || printf '%s\n' "${T_HOST[$1]}" >> "$INSTALL_ALL_RESULTS"
}

batch_check_one() {
    local i="${BATCH_INDEX[$1]}" rc=0 v
    trap batch_drop EXIT
    precheck "$i" 2> "$WORK/check.$i" || rc=$?
    cat "$WORK/check.$i" >&2
    printf '%s\0' "$rc" "$REASON" > "$MH_OUT"
    for v in "${BATCH_VARS[@]}"; do
        v="${v}[$i]"
        printf '%s\0' "${!v:-}" >> "$MH_OUT"
    done
    [ "$rc" -eq 1 ] || return 0
    case "$REASON" in
        "SSH 密碼登入失敗")
            if [ -e "$WORK/pw.$i.asked" ] || grep -qE 'Permission denied|Too many authentication failures' "$WORK/check.$i"; then return 77; fi
            return 69 ;;
        *"無法使用 sudo("*) return 77 ;;
    esac
}

batch_check() {
    local i j g h key rc
    local -a pending=("${!T_HOST[@]}") group=() names waiting data
    local -A denied=() proven=() tried
    batch_begin
    for i in "${pending[@]}"; do
        group[i]=$i
        for ((j=0; j<i; j++)); do
            if cmp -s "$WORK/pw.$j" "$WORK/pw.$i"; then group[i]=${group[j]}; break; fi
        done
    done
    while [ ${#pending[@]} -gt 0 ]; do
        names=(); waiting=(); tried=()
        for i in "${pending[@]}"; do
            g="${group[i]}"; key="$g:${T_SHOW[i]%@*}"
            if [ -n "${denied[$g]:-}" ]; then
                BATCH_CODE[i]=1
                BATCH_REASON[i]="和 ${denied[$g]} 用同一組密碼,那台沒有通過,這台沒有試"
            elif [ -n "${proven[$key]:-}" ]; then
                names+=("${T_HOST[i]}")
            elif [ -z "${tried[$g]:-}" ]; then
                tried[$g]=1; names+=("${T_HOST[i]}")
            else
                waiting+=("$i")
            fi
        done
        [ ${#names[@]} -gt 0 ] || break
        rc=0; mh_run --jobs "$JOBS" -- batch_check_one "${names[@]}" || rc=$?
        if [ "$rc" -gt 1 ]; then
            echo "檢查沒有做完,沒有修改任何東西" >&2
            batch_report
            return "$rc"
        fi
        for h in "${names[@]}"; do
            i="${BATCH_INDEX[$h]}"; g="${group[i]}"
            BATCH_CODE[i]=1
            case "${MH_STATE[$h]}" in
                skipped) waiting+=("$i") ;;
                auth)
                    denied[$g]="${T_SHOW[i]}"
                    mapfile -d '' -t data < "$(mh_out "$h")"
                    BATCH_REASON[i]="${data[1]:-SSH 密碼登入失敗}"
                    [[ "${BATCH_REASON[i]}" == *密碼錯誤* ]] || BATCH_REASON[i]+="(密碼錯誤)" ;;
                unreachable) BATCH_REASON[i]="SSH 密碼登入失敗" ;;
                ok)
                    [ ! -e "$WORK/pw.$i.asked" ] || proven["$g:${T_SHOW[i]%@*}"]=1
                    mapfile -d '' -t data < "$(mh_out "$h")"
                    BATCH_CODE[i]="${data[0]}"; BATCH_REASON[i]="${data[1]}"
                    for j in "${!BATCH_VARS[@]}"; do printf -v "${BATCH_VARS[j]}[$i]" '%s' "${data[j+2]}"; done
                    [ "${data[0]}" != 2 ] || batch_done "$i"
                    sed "s/^/  $h/" "$WORK/check.$i" >&2 || true ;;
                *) BATCH_REASON[i]="檢查失敗,看 $MH_LOG_DIR/$h.log" ;;
            esac
        done
        if [ ${#waiting[@]} -ge ${#pending[@]} ]; then
            echo "無法開始檢查,沒有修改任何東西" >&2
            batch_report
            return 1
        fi
        pending=("${waiting[@]}")
    done
}

batch_result() {
    REASON="${BATCH_REASON[$1]}"
    return "${BATCH_CODE[$1]}"
}

batch_run_one() {
    trap batch_drop EXIT
    rm -f "$WORK/pw.${BATCH_INDEX[$1]}.asked"
    "$BATCH_FUNC" "${BATCH_INDEX[$1]}" || return 1
}

batch_run() {
    local i h rc=0 names=() mode=(--disruptive) note="先做一台,成功後其他台同時做"
    if [ "$1" = --parallel ]; then mode=(); note="同時做"; shift; fi
    BATCH_FUNC="$1"; shift
    for i in "$@"; do names+=("${T_HOST[i]}"); done
    echo; log "$note,每台的輸出在 $MH_LOG_DIR"
    mh_run "${mode[@]}" --jobs "$JOBS" --progress '^==> ' -- batch_run_one "${names[@]}" || rc=$?
    # shellcheck disable=SC2034
    [ "$rc" -le 1 ] || BATCH_SIGNAL="$rc"
    for i in "$@"; do
        h="${T_HOST[i]}"
        case "${MH_STATE[$h]}" in
            ok)      results+=("完成    ${T_SHOW[i]}"); batch_done "$i" ;;
            skipped) results+=("未執行  ${T_SHOW[i]}") ;;
            stopped) results+=("已中斷  ${T_SHOW[i]}  $MH_LOG_DIR/$h.log") ;;
            *)       results+=("失敗    ${T_SHOW[i]}  $MH_LOG_DIR/$h.log") ;;
        esac
    done
}

batch_report() {
    local i list="" keep=()
    for i in "${!T_HOST[@]}"; do
        [ -z "${BATCH_DONE[i]:-}" ] || continue
        list+="${list:+,}${T_USER[i]:+${T_USER[i]}@}${T_HOST[i]}"
    done
    echo "總共 ${#T_HOST[@]} 台,完成或不用處理 ${#BATCH_DONE[@]} 台,例外 $(( ${#T_HOST[@]} - ${#BATCH_DONE[@]} )) 台"
    [ -n "$list" ] && [ -z "${INSTALL_ALL_SECRETS:-}" ] || return 0
    if declare -F batch_settings >/dev/null; then
        [ "$ASSUME_YES" -eq 0 ] || keep+=(--yes)
        echo "只重跑這些主機:"
        printf '%q ' bash "$SELF" "${keep[@]}" --jobs "$JOBS"
        printf '%s--host %s\n' "$(batch_settings)" "$list"
        return 0
    fi
    set -- "${ORIG_ARGS[@]}"
    while [ $# -gt 0 ]; do
        case "$1" in
            --host|--hosts-file) shift; [ $# -eq 0 ] || shift ;;
            *) keep+=("$1"); shift ;;
        esac
    done
    echo "只重跑這些主機:"
    printf '%q ' bash "$SELF" "${keep[@]}" --host
    printf '%s\n' "$list"
}
