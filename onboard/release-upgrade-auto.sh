#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
用法:
  sudo bash release-upgrade-auto.sh plan --to VER
  sudo bash release-upgrade-auto.sh prepare --to VER [--ldap-user U]
  sudo bash release-upgrade-auto.sh launch
  bash release-upgrade-auto.sh status
  sudo bash release-upgrade-auto.sh abort
  sudo bash release-upgrade-auto.sh run (服務內部使用)
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

R=${RU_ROOT:-}
R=${R%/}
BASE=$R/var/lib/onboard/release-upgrade
A=$BASE-auto
BOOT=$R/proc/sys/kernel/random/boot_id
UNIT=onboard-release-upgrade-auto.service
FILE=$R/etc/systemd/system/$UNIT
SRC=$(cd "$(dirname "$0")/.." && pwd)
bin=$SRC/onboard
target=
ldap=
phase=
reason=
deadline=0
service_start=$EPOCHSECONDS
export LC_ALL=C.UTF-8
umask 022

get() { if [[ -f $A/$1 ]]; then cat "$A/$1"; fi; }
write() {
    local tmp
    tmp=$(mktemp "$A/.state.XXXXXXXX") || return 1
    if cat > "$tmp" && [[ -s $tmp ]] &&
        chmod 0644 "$tmp" && mv -fT "$tmp" "$A/$1"; then
        return 0
    fi
    rm -f "$tmp"
    return 1
}
put() { printf '%s\n' "$2" | write "$1"; }
version() { awk -F= '/^VERSION_ID=/{gsub(/["\047]/,"",$2);print $2;exit}' "$R/etc/os-release"; }
audit_clean() { local out; out=$(dpkg --audit) && [[ -z $out ]]; }
completed() { [[ -f $BASE/upgrade.rc && $(cat "$BASE/upgrade.rc") == 0 && $(version) == "$target" ]] && audit_clean; }
fast() { [[ -n $R && ${RU_TEST_FAST:-} == 1 ]]; }

bounded() {
    local left=$((deadline - SECONDS))
    if (( deadline )); then
        (( left > 0 )) || return 124
        timeout -k 30 "$left" "$@"
    else
        "$@"
    fi
}

ru() { bounded env -u SUDO_USER bash "$bin/release-upgrade.sh" "$@"; }

user_id() { (( ($1 >= 1000 && $1 <= 60000) || $1 > 65535 )); }

sample() {
    local dir pid cg name uid key val
    for dir in "$R"/proc/[0-9]*; do
        pid=${dir##*/}
        [[ -z ${ancestors[$pid]:-} ]] || continue
        cg=$(cat "$dir/cgroup" 2>/dev/null) || continue
        name=$(cat "$dir/comm" 2>/dev/null) || continue
        [[ -z $own || $cg != *"/$own/"* && $cg != *"/$own" ]] || continue
        if [[ $cg =~ /cron\.service(/|$) ]]; then
            uid=
            while read -r key val _; do
                if [[ $key == Uid: ]]; then uid=$val; break; fi
            done 2>/dev/null < "$dir/status" || continue
        elif [[ $cg =~ /user-([0-9]+)\.slice/ ]]; then
            uid=${BASH_REMATCH[1]}
            if [[ $cg =~ /session-[0-9]+\.scope(/|$) ]]; then
                case $name in sshd|sshd-session|sshd-auth) continue ;; esac
            elif [[ ! $cg =~ /(run-|tmux-spawn-|vte-spawn-)[^/]+\.(scope|service)(/|$) ]]; then
                continue
            fi
        else
            continue
        fi
        if [[ ! $uid =~ ^[0-9]+$ ]] || ! user_id "$uid"; then continue; fi
        jobs[$pid]="$uid $name"
    done
    return 0
}

jobs_clear() {
    local own="" cg pid=$$ key parent entry uid bad=0
    local -A ancestors=() jobs=() first=()
    if [[ -r $R/proc/self/cgroup ]]; then
        cg=$(cat "$R/proc/self/cgroup")
        if [[ $cg =~ /(session-[0-9]+\.scope) ]]; then own=${BASH_REMATCH[1]}; fi
    fi
    while [[ $pid =~ ^[1-9][0-9]*$ && ! ${ancestors[$pid]:-} ]]; do
        ancestors[$pid]=1
        [[ -r $R/proc/$pid/status ]] || break
        while read -r key parent _; do
            if [[ $key == PPid: ]]; then pid=$parent; break; fi
        done < "$R/proc/$pid/status"
    done
    sample
    for pid in "${!jobs[@]}"; do first[$pid]=1; done
    fast || sleep 3
    jobs=()
    sample
    for pid in "${!jobs[@]}"; do
        [[ ${first[$pid]:-} ]] || continue
        uid=${jobs[$pid]%% *}
        entry=$(getent passwd "$uid" || echo "$uid")
        echo "  NG   背景工作 ${entry%%:*} ${jobs[$pid]#* }"
        bad=1
    done
    if (( bad )); then reason="NG 背景工作仍在執行"; return 1; fi
    echo "  OK   沒有背景工作"
}

sources() {
    local f
    for f in "$R"/etc/apt/sources.list.d/*.{list,sources}; do
        [[ -f $f ]] || continue
        if [[ $1 == plan ]]; then
            awk '
                /^[[:space:]]*(deb(-src)?[[:space:]]|URIs:)/ {
                    for (i=2;i<=NF;i++) if ($i ~ /:\/\//) {
                        host=tolower($i)
                        sub(/^.*:\/\//,"",host)
                        sub(/[\/:].*/,"",host)
                        if (host !~ /(^|\.)ubuntu\.com$/ && host!="download.docker.com") third=1
                    }
                }
                END {exit !third}' "$f" || continue
        else
            grep -Eiq '^[[:space:]]*(Enabled:[[:space:]]*no|#[[:space:]]*deb(-src)?[[:space:]].*disabled on upgrade)' "$f" || continue
        fi
        echo "${f##*/}"
    done
    return 0
}

checks() {
    local mode=$1 out rc=0 line count=0 bad=0
    pending=0
    need=0
    out=$(ru check 2>&1) || rc=$?
    while IFS= read -r line; do
        if [[ ! $line =~ ^[[:space:]]*NG[[:space:]]+(.+)$ ]]; then echo "$line"; continue; fi
        (( ++count ))
        case ${BASH_REMATCH[1]} in
            沒有待更新套件) pending=1 ;;
            請先重開機) need=1 ;;
            *登入*|*容器*|*"dpkg --audit"*) bad=1; echo "$line"; continue ;;
            *) if [[ $mode != gate ]]; then bad=1; fi ;;
        esac
        if [[ $mode == gate ]]; then echo "略過 $line"; else echo "$line"; fi
    done <<< "$out"
    if [[ $mode == gate ]]; then
        [[ $out == *"沒有其他使用者互動登入"* && $out == *"沒有額外的 rootful 容器"* ]] || return 1
    fi
    (( !bad && (rc == 0 || (rc == 1 && count)) ))
}

plan_main() {
    local offer
    [[ $(uname -m) == x86_64 ]] || die "只支援 x86_64，不支援 Jetson 和樹莓派"
    if [[ $(version) == "$target" ]]; then
        if [[ $(get target) == "$target" && $(get result) =~ ^(running|stopped|done)$ ]]; then
            completed || die "套件只裝了一半,不要重開"
        fi
        audit_clean || die "套件只裝了一半,不要重開"
        echo "已是此版本"
        exit 4
    fi
    offer=$(do-release-upgrade -c 2>&1) || die "查詢可升級版本失敗 $offer"
    [[ $offer =~ ([0-9]{2}\.[0-9]{2}) ]] || die "找不到可升級版本 $offer"
    [[ ${BASH_REMATCH[1]} == "$target" ]] || die "可升級版本是 ${BASH_REMATCH[1]}，與目標 $target 不同"
    checks plan || die "檢查未通過"
    jobs_clear || die "仍有人在使用"
    log "升級到 $target，最多重開 2 次，每次約 1 分鐘（實測 26～33 秒）"
    log "全程約 30～90 分鐘，升級中 SSH 可能約 5 分鐘連不上，每次重開前會再檢查有沒有人在用"
    log "會被停用的第三方套件來源"
    sources plan
}

lock() {
    exec 8<"$A"
    flock -n 8 || die "已有流程執行中"
}

copy_repo() {
    local tmp d
    [[ $SRC != "$A/repo" ]] || return 0
    tmp=$(mktemp -d "$A/.repo.XXXXXXXX")
    for d in onboard ldap syslog monitor; do
        if [[ -d $SRC/$d ]]; then cp -R "$SRC/$d" "$tmp/"; fi
    done
    rm -rf "$A/repo"
    mv "$tmp" "$A/repo"
}

backup() {
    local out hash path
    out=$(ru backup "$@")
    echo "$out"
    read -r hash path <<< "${out##*$'\n'}"
    [[ $hash =~ ^[a-f0-9]{64}$ && $path == "$BASE"/backup-*.tar.gz && -s $path ]] || die "無法確認備份"
    put backup "$path"
    put sha256 "$hash"
}

prepare_main() {
    if [[ $(get result) =~ ^(running|stopped)$ && $(get phase) != prepare ]]; then
        [[ $(get target) == "$target" ]] || die "未完成的目標版本不同"
        log "接續上次的流程:$(get phase)"
        return
    fi
    plan_main
    install -d -m0755 "$A"
    lock
    if [[ $(get result) =~ ^(running|stopped)$ && $(get phase) != prepare ]]; then die "已有流程"; fi
    if query_upgrade; then die "升級仍在執行或無法確認狀態"; fi
    put phase prepare
    sync -f "$A"
    rm -f "$BASE"/{upgrade.rc,upgrade.boot-id,upgrade.log}
    rm -f "$A"/{allowed,finish.boot,started,audit.before,noise.before,boot-id,backtracks,run.log,report.txt,down1,down2,reboot1,reboot2}
    put target "$target"
    put original "$(version)"
    put ldap-user "$ldap"
    put begin "$EPOCHSECONDS"
    put reason ""
    put result running
    put phase-start "$EPOCHSECONDS"
    copy_repo
    if [[ -e $R/etc/rsyslog.d/40-nas-audit-filter.conf ]]; then put audit.before 1; fi
    ru wait-apt
    if [[ $(systemctl is-enabled systemd-networkd.service || :) == masked ]]; then put noise.before 1; fi
    backup --force
    put times "prepare $(get begin) $EPOCHSECONDS"
    put phase-start "$EPOCHSECONDS"
    put phase update
    sync -f "$A"
}

active() { systemctl is-active --quiet "$UNIT"; }
launch_main() {
    if active; then log "流程已在執行"; return; fi
    lock
    [[ $(get result) =~ ^(running|stopped)$ && $(get phase) != prepare ]] || die "請先準備升級"
    local remaining
    phase=$(get phase)
    case $phase in
        update|reboot1) remaining=2 ;;
        rebooted1|upgrade|finish|reboot2) remaining=1 ;;
        *) remaining=0 ;;
    esac
    if [[ $phase == rebooted[12] && -s $A/boot-id && $(cat "$BOOT") == "$(get boot-id)" ]]; then (( ++remaining )); fi
    put allowed "$remaining"
    copy_repo
    mkdir -p "${FILE%/*}"
    cat > "$FILE.tmp" <<EOF
[Unit]
After=network-online.target docker.service sssd.service
Wants=network-online.target

[Service]
Type=exec
ExecStart=/bin/bash $A/repo/onboard/release-upgrade-auto.sh run
Restart=no
KillMode=process

[Install]
WantedBy=multi-user.target
EOF
    mv "$FILE.tmp" "$FILE"
    systemctl daemon-reload
    systemctl enable "$UNIT"
    put reason ""
    put result running
    flock -u 8
    systemctl start "$UNIT"
}

remove_unit() {
    if [[ -e $FILE ]]; then
        systemctl disable "$UNIT"
        rm -f "$FILE"
        systemctl daemon-reload
    fi
}

abort_main() {
    if active; then die "流程已在執行"; fi
    lock
    target=$(get target)
    [[ -n $target ]] || die "沒有流程"
    if [[ $(version) == "$target" ]]; then
        completed || die "套件只裝了一半,不要重開"
        die "已升級，請重跑接續"
    fi
    [[ -n $(get original) && $(version) == "$(get original)" ]] || die "無法確認仍是原版本，拒絕放棄"
    audit_clean || die "套件只裝了一半,不要重開"
    ru abort
    remove_unit
    put result aborted
    systemctl reset-failed "$UNIT" onboard-release-upgrade.service || :
}

record_time() {
    local times
    times=$(get times) || return 1
    printf '%s\n' "$times" "$phase $started_at $EPOCHSECONDS" | write times
}

advance() {
    record_time
    put phase-start "$EPOCHSECONDS"
    put phase "$1"
    sync -f "$A"
    phase=$1
}

report() {
    local result=$1 n count=0
    {
        echo "原版本 $(get original)   新版本 $(version)   目標 $target"
        echo "核心 $(uname -r)   結果 $result"
        echo "開始時間 $(date -d "@$(get begin)" '+%F %T %Z')"
        echo "結束時間 $(date '+%F %T %Z')"
        awk 'NF==3 {print $1, $3-$2, "秒"}' "$A/times"
        for n in 1 2; do
            if [[ -f $A/down$n ]]; then
                (( ++count ))
                echo "reboot$n 停機 $(get "down$n") 秒"
            fi
        done
        echo "重開次數 $count"
        if [[ $result == stopped ]]; then
            echo "停在 $phase，原因 $reason"
            echo "下一步 請先檢查 run.log 和 upgrade.log，排除問題後重跑原指令接續"
        fi
        echo "保留舊版設定的檔案"
        find "$R/etc" -type f \( -name '*.dpkg-dist' -o -name '*.ucf-dist' \) -printf '/etc/%P\n'
        echo "仍停用的第三方來源"
        sources report
        echo "下一步 請核對設定和套件來源。這裡沒有跑 onboard/verify.sh,主機有上線設定時請另外跑"
        echo "sudo bash onboard/verify.sh here --admin \"\$ADMIN\" --subnet \"\$SUBNET\""
    } | sed -E 's/([0-9]{1,3}\.){3}[0-9]{1,3}/[隱藏]/g' | write report.txt
}

stopped() {
    trap - EXIT
    set +e
    local ng
    if (( SECONDS >= deadline )); then reason="階段執行超過 4 小時"; fi
    ng=$(tail -c "+$offset" "$A/run.log" | awk '
        /^錯誤:/ {error=$0}
        /^[[:space:]]*NG[[:space:]]/ {
            sub(/^[[:space:]]*/,"")
            sub(/LDAP 帳號 .*/,"LDAP 帳號")
            sub(/NG +帳號 .*/,"NG 帳號")
            sub(/NG +.* 的 rootless Docker/,"NG rootless Docker")
            sub(/背景工作 .*/,"背景工作")
            sub(/\/run\/user\/[0-9]+/,"/run/user/*")
            if (!seen[$0]++) printf " %s",$0
        }
        END {if (error) printf " %s",error}' | sed -E 's@/(home/[^[:space:]]+|root(/[^[:space:]]*)?)@[隱藏]@g; s/([0-9]{1,3}\.){3}[0-9]{1,3}/[隱藏]/g; s/([[:xdigit:]]{0,4}:){2,}[[:xdigit:]:]+/[隱藏]/g')
    reason="${reason:-$phase 執行失敗}$ng"
    if [[ $ng == *"dpkg --audit"* ]] || ! audit_clean; then
        reason+="，先看 run.log 和 upgrade.log，再執行 sudo dpkg --configure -a、sudo apt-get -f install，然後重跑同一指令"
    fi
    put reason "$reason"
    record_time
    systemctl disable "$UNIT"
    report stopped
    put result stopped
    exit 1
}

pause_for() {
    fast && return 0
    read -r -t "$1" -u 7 _ || :
}

wait_boot() {
    local rc=0
    timeout 300 systemctl is-system-running --wait || rc=$?
    (( rc <= 1 ))
}

reboot_stage() {
    local n=$1 boot allowed
    boot=$(cat "$BOOT")
    [[ -n $boot ]]
    if [[ $n == 2 && -s $A/finish.boot ]]; then
        local finished
        finished=$(get finish.boot)
        if [[ -n $finished && $boot != "$finished" ]]; then advance postcheck; return; fi
    fi
    local args=()
    if [[ $n == 1 ]]; then args=(--stage update)
    elif [[ -n $ldap ]]; then args=(--ldap-user "$ldap"); fi
    checks gate
    if (( n == 1 && !need )); then advance upgrade; return; fi
    jobs_clear
    allowed=$(get allowed)
    if [[ ! $allowed =~ ^[12]$ ]] || (( n == 1 && allowed < 2 )); then
        reason="需要再多重開一次,重跑同一指令並確認後繼續"
        exit 1
    fi
    ru precheck "${args[@]}"
    ru wait-apt
    checks gate
    jobs_clear
    put allowed "$((allowed-1))"
    put boot-id "$boot"
    put "reboot$n" "$EPOCHSECONDS"
    advance "rebooted$n"
    started_at=$EPOCHSECONDS
    trap - EXIT
    if systemctl reboot; then
        if [[ -n $R && $(cat "$BOOT") != "$(get boot-id)" ]]; then exit 0; fi
        pause_for 300
    fi
    phase=reboot$n
    trap stopped EXIT
    put phase "$phase"
    sync -f "$A"
    reason="重開機未發生"
    exit 1
}

after_boot() {
    local n=$1 next=$2 uptime boot down startup
    [[ -n $(cat "$BOOT") && -s $A/boot-id ]]
    if [[ $(cat "$BOOT") == "$(get boot-id)" ]]; then
        advance "reboot$n"
        return
    fi
    read -r uptime _ < "$R/proc/uptime"
    boot=$((EPOCHSECONDS - ${uptime%.*}))
    if [[ ! -f $A/down$n ]]; then
        startup=$((service_start - boot))
        down=$((boot - $(get "reboot$n") + startup))
        put "down$n" "$down"
    fi
    if [[ $n == 1 ]]; then wait_boot; fi
    advance "$next"
}

query_upgrade() {
    local rc=0
    local limit=()
    if command -v timeout >/dev/null; then limit=(timeout 20); fi
    state=$("${limit[@]}" systemctl is-active onboard-release-upgrade 2>/dev/null) || rc=$?
    case $rc:$state in
        [034]:inactive|[034]:failed|[034]:unknown) return 1 ;;
        *) return 0 ;;
    esac
}

wait_upgrade() {
    local missing=-1
    while (( SECONDS < deadline )); do
        if query_upgrade; then
            missing=-1
        elif [[ -s $BASE/upgrade.rc || $state == failed ]]; then
            return 0
        else
            if (( missing < 0 )); then missing=$SECONDS; fi
            if fast || (( SECONDS - missing >= 60 )); then return 0; fi
        fi
        pause_for 10
    done
    return 1
}

interrupted() {
    reason="升級中斷,套件可能只裝一半,不要重開,先看 upgrade.log"
    exit 1
}

require_complete() {
    if ! completed; then
        if [[ $(version) == "$target" ]]; then reason="套件只裝了一半,不要重開"; exit 1; fi
        interrupted
    fi
}

sources_changed() {
    local file
    for file in "$R/etc/apt/sources.list.distUpgrade" "$R"/etc/apt/sources.list.d/*.{list,sources}.distUpgrade; do
        if [[ $file -nt $BASE/upgrade.boot-id ]] && ! cmp -s "$file" "${file%.distUpgrade}"; then return 0; fi
    done
    return 1
}

upgrade_stage() {
    local retry=0 cut=0 path before times marked=0
    if [[ -e $A/started ]]; then marked=1; fi
    if query_upgrade || [[ -e $A/started && -f $BASE/upgrade.boot-id && ! -s $BASE/upgrade.rc ]]; then
        wait_upgrade
        if completed; then advance finish; return; fi
        if [[ -f $BASE/upgrade.boot-id ]]; then put started 1; marked=1; fi
    fi
    if [[ $(version) == "$target" ]]; then
        require_complete
        advance finish
        return
    fi
    [[ $(version) == "$(get original)" ]] || interrupted
    if [[ -f $BASE/upgrade.rc ]]; then
        local rc
        rc=$(cat "$BASE/upgrade.rc") || interrupted
        [[ $rc =~ ^[1-9][0-9]*$ ]] || interrupted
        retry=1
    elif [[ -e $A/started && -f $BASE/upgrade.boot-id ]]; then
        cut=1
    fi
    if (( retry || cut )) && audit_clean && sources_changed; then
        reason="升級中斷，套件來源已改成新版，請先放棄升級再從頭執行"
        exit 1
    fi
    if ! checks upgrade; then
        if (( retry || cut )); then interrupted; fi
        return 1
    fi
    if (( cut && (need || pending) )); then interrupted; fi
    if (( need && !pending )); then
        if (( marked && !retry )) || ! audit_clean; then interrupted; fi
        advance reboot1
        return
    fi
    if (( retry && pending )); then interrupted; fi
    if (( pending )); then
        times=$(get backtracks)
        if (( times >= 2 )); then reason="待更新套件已退回 update 兩次"; exit 1; fi
        put backtracks "$((times+1))"
        advance update
        return
    fi
    path=$(get backup)
    if [[ ! -s $path ]] || (( EPOCHSECONDS - $(stat -c %Y "$path") >= 82800 )); then
        if (( marked )); then
            audit_clean || interrupted
            backup
        else
            backup --force
        fi
    fi
    jobs_clear
    before=$(stat -c %y "$BASE/upgrade.boot-id" 2>/dev/null || :)
    put started 1
    if ! ru start; then
        if ! query_upgrade && [[ $(stat -c %y "$BASE/upgrade.boot-id" 2>/dev/null || :) == "$before" ]]; then
            if (( !marked )); then rm -f "$A/started"; fi
            return 1
        fi
    fi
    wait_upgrade
    require_complete
    advance finish
}

finish_stage() {
    ru finish --repo "$bin"
    if [[ -f $A/audit.before ]]; then ru wait-apt; bounded bash "$bin/host-audit.sh" here; fi
    if [[ -f $A/noise.before ]]; then ru wait-apt; bounded bash "$bin/host-noise.sh" here; fi
    local boot
    boot=$(cat "$BOOT")
    [[ -n $boot ]]
    put finish.boot "$boot"
    advance reboot2
}

postcheck_stage() {
    wait_boot
    local end=$((SECONDS + 300)) left
    while :; do
        left=$((end - SECONDS))
        (( left > 0 )) || return 1
        if timeout -k 5 "$left" env -u SUDO_USER bash "$bin/release-upgrade.sh" postcheck; then break; fi
        if fast || (( SECONDS >= end )); then return 1; fi
        pause_for "$((end-SECONDS < 10 ? end-SECONDS : 10))"
    done
    advance cleanup
}

run_main() {
    lock
    [[ $(get result) =~ ^(running|stopped)$ ]] || die "沒有待接續流程"
    target=$(get target)
    ldap=$(get ldap-user)
    phase=$(get phase)
    bin=$A/repo/onboard
    if [[ ! -e $A/run.log ]]; then install -m0600 /dev/null "$A/run.log"; fi
    exec >> "$A/run.log" 2>&1
    put result running
    put reason ""
    local fifo=$A/.wait.$$
    mkfifo -m0600 "$fifo"
    exec 7<>"$fifo"
    rm "$fifo"
    while :; do
        deadline=$((SECONDS + 14400))
        started_at=$EPOCHSECONDS
        offset=$(($(stat -c %s "$A/run.log")+1))
        trap stopped EXIT
        put phase-start "$started_at"
        log "$phase $started_at"
        case $phase in
            finish|reboot2|rebooted2|postcheck|cleanup|done) require_complete ;;
            update|reboot1|rebooted1)
                if [[ $(version) == "$target" ]]; then require_complete; advance finish; continue; fi ;;
        esac
        case $phase in
            update)
                ru wait-apt
                ru update
                checks update
                (( !pending ))
                if (( need )); then advance reboot1; else advance upgrade; fi ;;
            reboot1|reboot2) reboot_stage "${phase#reboot}" ;;
            rebooted1) after_boot 1 upgrade ;;
            upgrade) upgrade_stage ;;
            finish) finish_stage ;;
            rebooted2) after_boot 2 postcheck ;;
            postcheck) postcheck_stage ;;
            cleanup)
                ru wait-apt
                ru cleanup
                ru postcheck
                advance "done" ;;
            done)
                remove_unit
                rm -rf "$A/repo"
                record_time
                report "done"
                put result "done"
                trap - EXIT
                return ;;
            *) die "不認得的階段" ;;
        esac
    done
}

status_main() {
    local start key end=$EPOCHSECONDS
    for key in result phase reason; do echo "$key=$(get "$key")"; done
    start=$(get phase-start)
    if [[ $(get result) =~ ^(done|stopped)$ ]]; then end=$(awk 'END {print $3}' "$A/times"); fi
    echo "seconds=$((end - ${start:-$end}))"
}

cmd=${1:-}
case $cmd in
    plan|prepare|launch|run|status|abort) shift ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
while (( $# )); do
    (( $# >= 2 )) || usage
    case "$cmd:$1" in
        plan:--to|prepare:--to) target=${2:-}; shift ;;
        prepare:--ldap-user) ldap=${2:-}; shift ;;
        *) usage ;;
    esac
    shift
done
if [[ $cmd == plan || $cmd == prepare ]]; then [[ $target =~ ^[0-9]{2}\.[0-9]{2}$ ]] || usage; fi
[[ $cmd == status || $(id -u) == 0 ]] || die "要用 root 執行(sudo)"
"${cmd}_main"
