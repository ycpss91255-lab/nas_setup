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
    local mh_password=$1 mh_sudo=1 h rc
    local -a mh_ssh hosts
    shift
    while [[ $1 != -- ]]; do mh_ssh+=("$1"); shift; done
    shift
    hosts=("$@")
    for h in "${hosts[@]}"; do
        rc=0
        mh_run -- mh_check "$h" || rc=$?
        if [[ ${MH_STATE[$h]} == ok ]]; then
            if grep -q MH-ASKED "$(mh_out "$h")"; then return 0; fi
        elif [[ ${MH_STATE[$h]} != unreachable ]]; then
            for h in "${hosts[@]}"; do
                [[ ${MH_STATE[$h]+x} ]] || MH_STATE[$h]=skipped MH_RC[$h]=0 MH_SEC[$h]=0
            done
            MH_ORDER=("${hosts[@]}")
            return "$rc"
        fi
    done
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
