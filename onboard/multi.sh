#!/usr/bin/env bash

source "$(dirname -- "${BASH_SOURCE[0]}")/../multi-host/multi-host.sh"
declare -gA SPEC MH_TARGET

add_hosts() {
    local item
    for item in "$@"; do
        case $item in
            file:*) mh_hosts_file "${item#file:}" || return 2 ;;
            *) mh_hosts_list "${item#list:}" || return 2 ;;
        esac
    done
    [[ ${MH_HOSTS[*]:-} ]] || { mh_error '沒有指定主機'; return 2; }
}

check_sudo_password() {
    local +x mh_password=$1
    local mh_sudo=1 h r rc asked
    : "${mh_password+x}" "$mh_sudo"
    local -a mh_ssh hosts
    local -A lost=()
    shift
    while [[ $1 != -- ]]; do mh_ssh+=("$1"); shift; done
    shift
    hosts=("$@")
    for h in "${hosts[@]}"; do
        rc=0 asked=''
        mh_run -- mh_check "$h" || rc=$?
        if grep -q MH-ASKED "$(mh_out "$h")"; then asked=1; fi
        if [[ ${MH_STATE[$h]} == ok ]]; then
            if [[ $asked ]]; then return 0; fi
        elif [[ ${MH_STATE[$h]} == unreachable && ! $asked ]]; then
            lost[$h]=${MH_SEC[$h]}
        else
            if [[ ${MH_STATE[$h]} == unreachable ]]; then MH_STATE[$h]=auth; fi
            for r in "${hosts[@]}"; do
                if [[ ${lost[$r]+x} ]]; then
                    MH_STATE[$r]=unreachable MH_RC[$r]=69 MH_SEC[$r]=${lost[$r]}
                elif [[ ! ${MH_STATE[$r]+x} ]]; then
                    MH_STATE[$r]=skipped MH_RC[$r]=0 MH_SEC[$r]=0
                fi
            done
            MH_ORDER=("${hosts[@]}")
            : "${#MH_ORDER[@]}" "${#MH_RC[@]}"
            return "$rc"
        fi
    done
}

change_first() {
    local pattern=$1 jobs=$2 func=$3 h rc=0 stop=''
    local -a change=() other=() same=()
    shift 3
    printf '先檢查哪些主機要修改\n' >&2
    mh_run --jobs "$jobs" --ok-codes 0,2 -- "$func" "$@" || rc=$?
    if (( rc > 1 )); then stop=1; fi
    for h in "$@"; do
        case ${MH_STATE[$h]} in
            auth) stop=1 ;;
            ok) if grep -qF -- "$pattern" "$(mh_out "$h")"; then change+=("$h"); else same+=("$h"); fi ;;
            *) other+=("$h") ;;
        esac
    done
    CHANGE_FIRST=("${change[@]}" "${other[@]}" "${same[@]}")
    : "${#CHANGE_FIRST[@]}"
    export CHANGING=" ${change[*]} ${other[*]} "
    if [[ ! $stop ]]; then return 0; fi
    for h in "$@"; do
        case ${MH_STATE[$h]} in ok|stopped) MH_STATE[$h]=skipped ;; esac
    done
    return "$rc"
}

show_hosts() {
    local h
    for h in "${MH_ORDER[@]}"; do
        [[ ${MH_STATE[$h]} != skipped && -s $(mh_out "$h") ]] || continue
        printf '== %s\n' "$h"
        cat -- "$(mh_out "$h")"
    done
}

retry_hosts() {
    local h flag=$1 list=$MH_LOG_DIR/retry-hosts
    local -a failed command=(bash "$0")
    shift
    mapfile -t failed < <(mh_failed)
    (( ${#failed[@]} )) || return 0
    while (( $# )); do
        case $1 in
            --host|--hosts|--hosts-file) shift ;;
            *) command+=("$1") ;;
        esac
        shift
    done
    for h in "${failed[@]}"; do
        if [[ ${SPEC[$h]:-} ]]; then
            printf '%s\n' "${SPEC[$h]}"
        elif [[ ${MH_TARGET[$h]:-$h} == "$h" ]]; then
            printf '%s\n' "$h"
        else
            printf '%s %s\n' "$h" "${MH_TARGET[$h]}"
        fi
    done > "$list"
    printf '只重跑這些主機\n'
    printf '%q ' "${command[@]}" "$flag" "$list"
    printf '\n'
}
