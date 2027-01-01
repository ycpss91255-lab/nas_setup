#!/bin/bash

helper_request() {
    local D=$1 HW=$2 id=$3 body=$4 retry=$5 on_timeout=${6:-} r st msg rc chk
    PENDING="$D/requests/$id.req"
    printf '%s\n' "$body" \
        | rssh "umask 077 && cat > $D/requests/.$id.tmp && mv -f $D/requests/.$id.tmp $D/requests/$id.req" \
        || die "沒辦法把請求放進 NAS 的 $D/requests(DHCP 小幫手裝好了嗎?bash network/nas-dhcp-helper.sh status)"
    log "已把 DHCP 請求交給 NAS 的 DHCP 小幫手，等它處理(最多 $HW 秒)"
    wait_result "i=0; while [ \$i -lt $HW ]; do if [ -f $D/results/$id.res ]; then cat $D/results/$id.res; exit 0; fi; sleep 1; i=\$((i+1)); done; exit 1"
    if [ -z "$r" ]; then
        chk="$(rssh "if [ -f $D/results/$id.res ]; then echo RES; cat $D/results/$id.res; elif rm $D/requests/$id.req 2>/dev/null; then echo RETRACTED; elif [ -e $D/requests/$id.req ]; then echo STUCK; else echo TAKEN; fi" 2>/dev/null)" || chk=""
        case "$(head -n1 <<< "$chk")" in
            RES) r="$(tail -n +2 <<< "$chk")" ;;
            RETRACTED) PENDING=""; die "DHCP 小幫手 $HW 秒內沒有處理，已收回請求,DHCP 沒有改動(用 bash network/nas-dhcp-helper.sh status 檢查)" ;;
            TAKEN)
                PENDING=""
                [ "$retry" = yes ] || die "小幫手已取走請求，請確認 $D/results/$id.res 與 syslog"
                log "DHCP 小幫手已經拿走請求，再等它回報結果(最多 $HW 秒)"
                r="$(rssh "i=0; while :; do if [ -f $D/results/$id.res ]; then cat $D/results/$id.res; exit 0; fi; [ \$i -lt $HW ] || exit 1; sleep 1; i=\$((i+1)); done" 2>/dev/null)" || r=""
                ;;
            *) [ -n "$on_timeout" ] || die "沒辦法確認 DHCP 請求的狀態(連線中斷?),請求可能還在 NAS 的 $D/requests/$id.req 等小幫手處理;確認 NAS 上的結果後再重跑" ;;
        esac
        if [ -z "$r" ] && [ -n "$on_timeout" ]; then "$on_timeout" "$D/results/$id.res"; fi
        [ -n "$r" ] || die "DHCP 小幫手一直沒有回報結果,DHCP 可能已經改了;確認 NAS 上的 $D/results/$id.res 與 syslog 後再重跑"
    fi
    PENDING=""
    st="$(sed -n 's/^status=//p' <<< "$r" | head -n1)"
    msg="$(sed -n 's/^msg=//p' <<< "$r" | head -n1 | tr -d '\000-\037')"
    rc="$(sed -n 's/^rc=//p' <<< "$r" | head -n1 | tr -dc '0-9-')"
    [ "$st" = ok ] || die "NAS 的 DHCP 小幫手沒有完成:${msg:-沒有說明}(qs_util 結束碼 ${rc:--})"
    log "DHCP 小幫手:$msg"
}

if [ "${BASH_SOURCE[0]}" != "$0" ]; then
    wait_result() {
        r="$(rssh "$1" 2>/dev/null)" || r=""
    }
else
    set -eu
    rssh() { "${ssh_cmd[@]}" "$@"; }
    wait_result() {
        local fd
        exec {fd}< <(exec "${ssh_cmd[@]}" "$1" 2>/dev/null)
        poll=$!
        IFS= read -r -d '' r <&"$fd" || true
        exec {fd}<&-
        wait "$poll" || r=""
        poll=""
    }
    cleanup() {
        if [ -n "$poll" ]; then kill "$poll" 2>/dev/null || true; fi
        if [ -n "$PENDING" ]; then rssh "rm -f $PENDING" >/dev/null 2>&1 || true; fi
    }
    log() { echo "$1"; }
    die() { echo "$1" >&2; exit 1; }
    [ "$#" = 3 ] || die "請提供 NAS_SSH、HELPER_DIR 和租期秒數"
    [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9._@-]*$ ]] || die "NAS_SSH 格式錯誤"
    [[ "$2" =~ ^/[A-Za-z0-9._/-]+$ ]] || die "HELPER_DIR 格式錯誤"
    [[ "$3" =~ ^[1-9][0-9]{2,5}$ ]] && (( $3 >= 600 && $3 <= 604800 )) || die "租期須為 600 到 604800 秒"
    ssh_cmd=(ssh -o BatchMode=yes -o ConnectTimeout=10 "$1")
    PENDING=""
    poll=""
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    helper_request "$2" 120 "lease-$(date +%s)-$$-$RANDOM" "lease $3" no
fi
