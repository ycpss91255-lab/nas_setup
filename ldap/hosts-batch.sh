#!/usr/bin/env bash

export MH_NAME; MH_NAME="$(basename "$SELF" .sh)"
source "$(dirname "$SELF")/../multi-host/multi-host.sh"

batch_hosts() {
    local h
    mh_hosts_file "$1" || die "--hosts-file 不正確:$1"
    [ ${#MH_HOSTS[@]} -gt 0 ] || die "主機清單是空的:$1"
    for h in "${MH_HOSTS[@]}"; do ARG_HOSTS+=("${MH_TARGET[$h]}"); done
    MH_HOSTS=(); MH_TARGET=()
    log "目標機器共用一次輸入的密碼"
}

batch_names() {
    local i j port name
    local -A seen=()
    declare -gA BATCH_ID=()
    BATCH_NAME=(); BATCH_GROUP=()
    for i in "${!T_HOST[@]}"; do
        name="${T_SHOW[$i]}"
        port="$(ssh_resolve "${T_HOST[$i]}" port || true)"
        [ -z "$port" ] || [ "$port" = 22 ] || name+=":$port"
        mh_valid "$name" || die "位址不正確:$name"
        [ -z "${seen[${name#*@}]:-}" ] || die "目標機器重複:$name"
        seen[${name#*@}]=1
        BATCH_NAME+=("$name"); BATCH_ID[$name]="$i"; BATCH_GROUP[i]="$i"
        for ((j = 0; j < i; j++)); do
            if cmp -s "${WORK}/pw.$j" "${WORK}/pw.$i"; then BATCH_GROUP[i]="${BATCH_GROUP[$j]}"; break; fi
        done
    done
}

batch_precheck() {
    local i="${BATCH_ID[$1]}" rc=0 login=1
    REASON=""
    precheck "$i" 2> "${WORK}/err.$i" || rc=$?
    cat "${WORK}/err.$i" >&2
    if [ "$rc" -eq 1 ]; then
        case "$REASON" in
            "SSH 密碼登入失敗")
                login=0
                if [ -e "${WORK}/pw.$i.used" ] || grep -qE 'Permission denied|Too many authentication failures' "${WORK}/err.$i"; then rc=77; fi ;;
            *" 無法使用 sudo("*) login=0; rc=77 ;;
        esac
    fi
    printf '%s\n' "$rc" "$login" "${T_ROOT[$i]:-0}" "${T_INFO[$i]:-}" "$REASON" > "$MH_OUT"
    [ "$rc" -eq 2 ] || return "$rc"
}

batch_check() {
    local i g name rc login again
    local -a todo=("${!T_HOST[@]}") now later run result=() reason=()
    local -A proven=() wrong=() picked
    batch_names
    cat > "${WORK}/askpass" <<'SH'
#!/bin/sh
if [ -e "$PW_FILE.used" ]; then
    echo "Permission denied(密碼只試一次)" >&2
    kill "$PPID"
    exit 1
fi
: > "$PW_FILE.used"
exec cat "$PW_FILE"
SH
    while [ ${#todo[@]} -gt 0 ]; do
        now=(); later=(); run=(); picked=(); again=0; rc=0
        for i in "${todo[@]}"; do
            g="${BATCH_GROUP[$i]}"
            if [ -n "${wrong[$g]:-}" ]; then
                result[i]=1; reason[i]="和 ${wrong[$g]} 相同的密碼登入或 sudo 失敗,沒有嘗試"
            elif [ -n "${proven[$g]:-}" ] || [ -z "${picked[$g]:-}" ]; then
                picked[$g]=1; now+=("$i"); run+=("${BATCH_NAME[$i]}")
            else
                later+=("$i")
            fi
        done
        [ ${#now[@]} -gt 0 ] || break
        mh_run --jobs "$JOBS" -- batch_precheck "${run[@]}" || rc=$?
        [ "$rc" -lt 128 ] || { warn "已中斷,沒有修改任何東西"; exit "$rc"; }
        for i in "${now[@]}"; do
            name="${BATCH_NAME[$i]}"; g="${BATCH_GROUP[$i]}"
            if [ "${MH_STATE[$name]:-skipped}" = skipped ]; then later+=("$i"); continue; fi
            again=1
            { read -r rc && read -r login && read -r "T_ROOT[$i]" && IFS= read -r "T_INFO[$i]" && IFS= read -r "reason[$i]"; } \
                < "$(mh_out "$name")" || { rc=1; login=0; reason[i]="檢查沒有完成"; }
            result[i]="$rc"
            [ "$login" -eq 0 ] || proven[$g]=1
            [ "$rc" -ne 77 ] || wrong[$g]="$name"
        done
        [ "$again" -eq 1 ] || die "無法開始檢查,沒有修改任何東西"
        todo=("${later[@]}")
    done
    for i in "${!T_HOST[@]}"; do
        log "檢查 ${T_SHOW[$i]}"
        name="${BATCH_NAME[$i]}"
        [ ! -f "${MH_LOG_DIR:-}/$name.log" ] || cat "$MH_LOG_DIR/$name.log"
        case "${result[$i]}" in
            0) ok+=("$i") ;;
            2) fine+=("${T_SHOW[$i]}") ;;
            *) bad+=("${T_SHOW[$i]}:${reason[$i]}"); BATCH_BAD+=("$name") ;;
        esac
    done
    [ ${#ok[@]} -eq 0 ] || return 0
    if [ ${#bad[@]} -eq 0 ]; then batch_total; return 0; fi
    warn "沒有可以處理的機器,沒有修改任何東西"
    MH_ORDER=()
    batch_report || exit 1
}

batch_abort() { [ -z "${rdir:-}" ] || r_ssh "$BATCH_I" "rm -rf '$rdir'" || true; }

batch_work() {
    BATCH_I="${BATCH_ID[$1]}"
    trap batch_abort EXIT
    run_on "$BATCH_I" || return 1
}

batch_run() {
    local i rc=0
    local -a run=()
    for i in "${ok[@]}"; do run+=("${BATCH_NAME[$i]}"); done
    mh_run --jobs "$JOBS" --progress '^==> ' "$@" -- batch_work "${run[@]}" || rc=$?
    [ "$rc" -lt 128 ] || warn "已中斷。遠端正在做的那一步可能會做完,重跑前請先確認"
    i=0
    batch_report || i=1
    [ "$rc" -lt 128 ] || exit "$rc"
    return "$i"
}

batch_total() {
    echo "總共 ${#T_HOST[@]} 台,跳過 ${#bad[@]} 台$([ ${#fine[@]} -eq 0 ] || echo ",不用移除 ${#fine[@]} 台")"
}

batch_report() {
    local i name list=""
    local -a retry=()
    for name in "${BATCH_BAD[@]}"; do
        MH_ORDER+=("$name")
        # shellcheck disable=SC2034
        MH_STATE[$name]=fail MH_RC[$name]=1 MH_SEC[$name]=0
        [ -f "${MH_LOG_DIR:-}/$name.log" ] || MH_STATE[$name]=skipped
    done
    echo; log "結果"
    mh_summary
    for i in "${fine[@]}"; do echo "  不用移除  $i"; done
    for i in "${bad[@]}"; do echo "  跳過    $i"; done
    batch_total
    while read -r name; do
        i="${BATCH_ID[$name]}"
        list+="${list:+,}${T_USER[$i]:+${T_USER[$i]}@}${T_HOST[$i]}"
    done < <(mh_failed)
    if [ -n "$list" ]; then
        retry=(bash "$SELF")
        [ "$ASSUME_YES" -eq 0 ] || retry+=(--yes)
        echo "只重跑這些主機"
        printf '%q ' "${retry[@]}" --jobs "$JOBS"
        printf '%s--host %s\n' "$(batch_settings)" "$list"
    fi
    [ -z "$list" ]
}

BATCH_BAD=()
fine=()
