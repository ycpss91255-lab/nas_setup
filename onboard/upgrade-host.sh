#!/usr/bin/env bash
set +x
set -euo pipefail
set +a
unset password
umask 077
trap 'echo "已取消，這次沒有啟動升級"; exit 130' INT

usage() {
    cat <<'TXT'
用法:
  bash onboard/upgrade-host.sh [--host H] [--user 管理帳號] [--to VER] [--ldap-user U]
      [--backup-to 主機:資料夾] [--password-file F] [--yes]
  bash onboard/upgrade-host.sh status --host H [--user 管理帳號]
  bash onboard/upgrade-host.sh abort --host H [--user 管理帳號] [--password-file F]
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }
now() { date +%s; }
begin=$(now)
repo=$(cd "$(dirname "$0")/.." && pwd)
mode=upgrade
host=
target=
file=
unset ldap destination account
yes=0
remote=
tmp=
master=0
human=0
opts=(-T -o BatchMode=yes -o ConnectTimeout=8 -o ServerAliveInterval=5 -o ServerAliveCountMax=3)
direct=(-o ControlMaster=no -o ControlPath=none)
base=/var/lib/onboard/release-upgrade-auto
case ${1:-} in
    status|abort) mode=$1; shift ;;
    help|-h|--help) usage 0 ;;
esac
while (( $# )); do
    if [[ $1 != --yes && $# -lt 2 ]]; then usage; fi
    case $1 in
        --host) host=${2:-}; shift ;;
        --user) account=$2; shift ;;
        --to) target=${2:-}; shift ;;
        --password-file) file=${2:-}; shift ;;
        --backup-to) destination=$2; shift ;;
        --ldap-user) ldap=$2; shift ;;
        --yes) yes=1 ;;
        *) usage ;;
    esac
    shift
done

ask() {
    printf '%s ' "$1" >&2
    IFS= read -r "$2" || die "輸入中斷"
}

valid_host() { [[ $1 =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.@:-]*$ ]]; }
if [[ -z $host ]]; then ask "SSH 主機" host; fi
valid_host "$host" || die "主機格式錯誤"
if [[ $host == *@* ]]; then
    [[ ! -v account ]] || die "管理帳號重複指定，--host 已含帳號"
    account=${host%@*}
    host=${host##*@}
    valid_host "$host" || die "主機格式錯誤"
elif [[ ! -v account && $mode != status ]]; then
    ask "管理帳號（沒有預設值）" account
fi
if [[ -v account ]]; then
    [[ $account =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ ]] || die "必須指定管理帳號，只能用英數字、底線、點和減號"
    host=$account@$host
fi
if [[ $mode == upgrade ]]; then
    if [[ -z $target ]]; then ask "目標版本 [26.04]" target; target=${target:-26.04}; fi
    [[ $target =~ ^[0-9]{2}\.[0-9]{2}$ ]] || die "版本格式錯誤"
    if [[ ! -v ldap ]]; then ask "LDAP 測試帳號（可空白）" ldap; fi
    [[ $ldap =~ ^[a-zA-Z0-9_.@-]*$ ]] || die "LDAP 帳號格式錯誤"
    if [[ ! -v destination ]]; then ask "備份另存位置 主機:資料夾（可空白）" destination; fi
    if [[ -n $destination ]]; then
        vault=${destination%%:*}
        folder=${destination#*:}
        valid_host "$vault" && [[ $destination == *:* && $folder =~ ^[a-zA-Z0-9_./-]+$ ]] || die "備份位置格式錯誤"
    fi
fi
if [[ $mode != status ]]; then
    if [[ -n $file ]]; then
        [[ -f $file && $(stat -Lc %a "$file") =~ ^(400|600)$ ]] || die "密碼檔權限必須是 600 或 400"
        IFS= read -r password < "$file" || [[ -n $password ]] || die "無法讀取密碼"
    else
        printf 'sudo 密碼 ' >&2
        IFS= read -rs password || die "輸入中斷"
        echo >&2
    fi
fi

shell_command() { printf "sh -c '%s'" "${1//\'/\'\\\'\'}"; }

snapshot=$(cat <<'EOF'
for k in result phase reason target backup sha256 phase-start boot-id; do
    value=
    if [ -e "/var/lib/onboard/release-upgrade-auto/$k" ]; then
        value=$(cat "/var/lib/onboard/release-upgrade-auto/$k") || exit 1
        if [ "$k" = phase ]; then echo has_phase=1; fi
    fi
    printf '%s=%s\n' "$k" "$value"
done
boot=$(cat /proc/sys/kernel/random/boot_id) || exit 1
echo "boot=$boot"
rc=0
unit=$(systemctl is-active onboard-release-upgrade-auto.service) || rc=$?
case $rc in 0|3|4) echo "unit=$unit" ;; *) exit 1 ;; esac
echo complete=1
EOF
)

pre() { ssh "${opts[@]}" -S "$tmp/ctl" "$host" "$(shell_command "$1")"; }
close_master() {
    if [[ -n $remote ]]; then pre "rm -rf -- '$remote'" </dev/null || log "遠端暫存目錄清除失敗"; remote=; fi
    if (( master )); then
        ssh "${opts[@]}" -S "$tmp/ctl" -O exit "$host" >/dev/null 2>&1 || :
        master=0
    fi
    if [[ -n $tmp ]]; then rm -rf "$tmp"; tmp=; fi
}
trap close_master EXIT

read_state() {
    local data key value complete="" has_phase="" rc=0
    problem=狀態讀不到
    if [[ $1 == poll ]]; then
        data=$(timeout 30 ssh "${opts[@]}" "${direct[@]}" "$host" "$(shell_command "$snapshot")" </dev/null 2>/dev/null) || rc=$?
    else
        data=$(timeout 30 ssh "${opts[@]}" -S "$tmp/ctl" "$host" "$(shell_command "$snapshot")" </dev/null) || rc=$?
    fi
    if (( rc == 255 || rc == 124 )); then problem=暫時連不上; fi
    (( rc == 0 )) || return 1
    result="" phase="" reason="" unit="" previous="" archive="" digest="" phase_start="" boot="" saved_boot=""
    while IFS='=' read -r key value; do
        case $key in
            complete) complete=$value ;;
            has_phase) has_phase=$value ;;
            result) result=$value ;;
            phase) phase=$value ;;
            reason) reason=$value ;;
            unit) unit=$value ;;
            target) previous=$value ;;
            backup) archive=$value ;;
            sha256) digest=$value ;;
            phase-start) phase_start=$value ;;
            boot-id) saved_boot=$value ;;
            boot) boot=$value ;;
        esac
    done <<< "$data"
    [[ $complete == 1 && -n $boot && -n $unit ]] || return 1
    if [[ -z ${result//[[:space:]]/} ]]; then
        [[ $1 == initial && ( $phase == prepare || ( -z $has_phase && -z $phase ) ) ]]
    else
        [[ $result =~ ^(running|stopped|done|aborted)$ && -n $phase && ( $result != running || $unit =~ ^(active|activating|inactive|failed)$ ) ]]
    fi
}

connect_error() { die "SSH 連不上，請先確認網路、主機金鑰與登入 key 已設定好（BatchMode=yes）"; }

pack() {
    local dirs=(onboard ldap syslog monitor)
    if command -v git >/dev/null && [[ -e $repo/.git ]]; then
        git -C "$repo" ls-files -z -- "${dirs[@]}" |
            tar -C "$repo" --exclude=test --null -T - -cf -
    else
        tar -C "$repo" --exclude=test -cf - "${dirs[@]}"
    fi
}

upload() {
    local path
    path=$(pre 'umask 077; mktemp -d' </dev/null) || connect_error
    [[ $path =~ ^/tmp/tmp\.[a-zA-Z0-9]+$ ]] || die "遠端暫存路徑錯誤"
    remote=$path
    pack | pre "tar -xf - -C '$remote' && test -f '$remote/onboard/release-upgrade-auto.sh'" ||
        die "傳送程式失敗，請確認 release-upgrade-auto.sh 已由 Git 追蹤"
}

sudo_remote() {
    local rc=0
    builtin printf '%s\n' "$password" | pre "sudo -S -p '' $1" || rc=$?
    if (( rc == 255 )); then connect_error; fi
    if (( rc == 1 )); then echo "sudo 或指令失敗，若密碼錯誤請核對後重跑，不會重試密碼" >&2; fi
    return "$rc"
}

auto() { sudo_remote "bash $remote/onboard/release-upgrade-auto.sh $*"; }

save_backup() {
    local path receive
    local transport=(ssh "${opts[@]}" "${direct[@]}" "$vault")
    [[ $archive =~ ^/var/lib/onboard/release-upgrade/backup-[a-zA-Z0-9.-]+\.tar\.gz$ && $digest =~ ^[0-9a-f]{64}$ ]] || die "無法確認備份檔名與 sha256"
    path=$folder/${archive##*/}
    receive=$(cat <<'EOF'
set -eu
umask 077
mkdir -p -- "$folder"
rm -f -- "$path.part"
set -C
exec 3>"$path.part"
trap 'rm -f -- "$path.part"' EXIT
cat >&3
exec 3>&-
hash=$(sha256sum -- "$path.part")
test "${hash%% *}" = "$expected"
mv -- "$path.part" "$path"
trap - EXIT
EOF
)
    sudo_remote "cat '$archive'" | "${transport[@]}" "$(shell_command "folder='$folder'; path='$path'; expected='$digest'; $receive")" ||
        die "備份傳輸或 sha256 比對失敗，不啟動升級，請檢查備份主機金鑰、登入 key 和 .part 檔案"
    log "備份已驗證 $vault:$path"
}

confirm() {
    local answer
    if (( !yes )); then
        ask "要開始嗎?輸入 yes" answer
        [[ $answer == yes ]] || die "未確認，取消升級"
    fi
    human=$(($(now)-begin))
}

read_report() {
    timeout 30 ssh "${opts[@]}" "${direct[@]}" "$host" "$(shell_command "cat '$base/report.txt'")" </dev/null
}

save_report() {
    local alias=${host##*@} path
    path=$PWD/upgrade-report-${alias//:/_}-$(date +%Y%m%d-%H%M%S).txt
    if ! read_report > "$path"; then
        rm -f "$path"
        echo "無法下載報告，請查看主機 $base/report.txt" >&2
        return
    fi
    printf '\n人操作 %s 秒\n腳本 %s 秒\n' "$human" "$(($(now)-begin-human))" >> "$path"
    log "報告 $path"
}

is_active() { [[ $unit == active || $unit == activating ]]; }

unreadable() {
    local t
    t=$(now)
    if (( lost < 0 )); then lost=$t; fi
    log "$problem"
    if (( t-lost >= 900 )); then
        echo "已停止追蹤，流程仍可能在主機上繼續，重跑同一個指令會接上"
        echo "請在現場接螢幕查看 GRUB、開機錯誤、ip -br link、nmcli device 和 journalctl -u onboard-release-upgrade-auto"
        exit 5
    fi
}

track() {
    trap 'echo "已停止追蹤，主機上的流程仍會繼續"; exit 130' INT
    local last="" lost=-1 dead=-1 t last_boot=$boot limit=180
    unset password
    close_master
    while :; do
        if read_state poll; then
            t=$(now)
            lost=-1
            if [[ $last != "$phase" ]]; then log "$(date '+%F %T') $phase"; last=$phase; fi
            case $result in
                done|stopped)
                    if [[ $result == stopped ]]; then echo "NG $reason"; else echo "OK 升級完成"; fi
                    save_report
                    [[ $result == "done" ]] && exit 0
                    exit 1 ;;
                aborted) die "已放棄升級" ;;
            esac
            if [[ $boot != "$last_boot" ]]; then
                last_boot=$boot
                dead=-1
                limit=300
            fi
            if [[ $result == running && ( $unit == inactive || $unit == failed ) ]]; then
                if (( dead < 0 )); then dead=$t; fi
                (( t-dead < limit )) || die "升級服務已停止超過 $((limit/60)) 分鐘，請查看 run.log 後重跑指令接續"
            else
                dead=-1
                if [[ $unit == active ]]; then limit=180; fi
            fi
        else
            dead=-1
            unreadable
        fi
        sleep 15
    done
}

tmp=$(mktemp -d)
chmod 0700 "$tmp"
ssh "${opts[@]}" -S "$tmp/ctl" -MNf "$host" || connect_error
master=1
lost=-1
until read_state initial; do unreadable; sleep 15; done
if [[ $mode == status ]]; then
    printf 'result=%s\nphase=%s\nreason=%s\nunit=%s\n' "$result" "$phase" "$reason" "$unit"
    if [[ $phase_start =~ ^[0-9]+$ ]]; then echo "seconds=$(($(now)-phase_start))"; fi
    exit 0
fi
if [[ $mode == abort ]]; then
    upload
    auto abort
    log "已放棄升級"
    exit 0
fi
if is_active; then log "接上執行中的流程"; human=$(($(now)-begin)); track; fi
if [[ $result == "done" && $previous == "$target" ]]; then read_report; exit 0; fi
if [[ $result == running || $result == stopped ]] && [[ $phase != prepare ]]; then
    [[ $target == "$previous" ]] || die "上次的目標版本是 $previous"
    case $phase in
        update|reboot1) remaining=2 ;;
        rebooted1|upgrade|finish|reboot2) remaining=1 ;;
        *) remaining=0 ;;
    esac
    if [[ $phase == rebooted[12] && -n $boot && $boot == "$saved_boot" ]]; then (( ++remaining )); fi
    log "接續上次的流程:$phase，最多還會重開 $remaining 次，原因 ${reason:-服務未執行}"
    confirm
    upload
    if [[ $phase != update || $result == stopped ]]; then destination=; fi
else
    upload
    log "主機 ${host##*@}，管理帳號 $account"
    auto plan --to "$target"
    confirm
    args=(prepare --to "$target")
    if [[ -n $ldap ]]; then args+=(--ldap-user "$ldap"); fi
    prepared=$(auto "${args[@]}") || { echo "$prepared"; exit 1; }
    echo "$prepared"
    read -r digest archive <<< "${prepared##*$'\n'}"
fi
if [[ -n $destination ]]; then save_backup; fi
trap 'echo "已停止追蹤，升級可能已在主機上開始，請用 status 查詢"; exit 130' INT
auto launch
track
