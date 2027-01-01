#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
將 Ubuntu 升級到下一個 LTS，請自行安排重開機。

用法:
  sudo bash release-upgrade.sh check
  sudo bash release-upgrade.sh backup [--force]
  sudo bash release-upgrade.sh update
  sudo bash release-upgrade.sh start
  sudo bash release-upgrade.sh status
  sudo bash release-upgrade.sh finish [--repo DIR]
  sudo bash release-upgrade.sh precheck [--stage update] [--ldap-user USER]
  sudo bash release-upgrade.sh postcheck
  sudo bash release-upgrade.sh cleanup
  sudo bash release-upgrade.sh abort
  sudo bash release-upgrade.sh wait-apt
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

R=${RU_ROOT:-}
R=${R%/}
STATE=$R/var/lib/onboard/release-upgrade
SNAPSHOT=$STATE/apt-sources
CFG=$R/etc/update-manager/release-upgrades.d/99-onboard.cfg
APT=$R/etc/apt/apt.conf.d/99zzz-onboard-release-upgrade
UNIT=onboard-release-upgrade
BOOT_ID=$R/proc/sys/kernel/random/boot_id
BOOT=$R/boot
NET=$R/sys/class/net
repo=$(dirname "$0")
stage=release
ldap_user=
force=0
export LC_ALL=C.UTF-8
unset DOCKER_CONTEXT
export DOCKER_HOST="unix://$R/run/docker.sock"

item() {
    local label=$1
    shift
    if "$@"; then echo "  OK   $label"
    else echo "  NG   $label"; fail=1; fi
}

empty() {
    local result
    result=$("$@") || return 1
    [[ -z $result ]] || { echo "$result"; return 1; }
}

installed() { [[ $(dpkg-query -W -f='${Status}' "$1" 2>/dev/null) == *" ok installed" ]]; }
os_field() {
    awk -F= -v key="$1" '$1==key {gsub(/["\047]/,"",$2); print $2; found=1} END {exit !found}' "$R/etc/os-release"
}

version() { os_field VERSION_ID; }
codename() { os_field UBUNTU_CODENAME || os_field VERSION_CODENAME; }
prepare() { install -d -m0700 "$STATE"; }

space() {
    local free
    free=$(df -B1 --output=avail "$1" | tail -1) || return 1
    [[ $free =~ ^[[:space:]]*([0-9]+)$ ]] && (( BASH_REMATCH[1] >= $2 * 1048576 ))
}

updated() {
    local result
    result=$(apt-get -s dist-upgrade) || return 1
    ! grep '^Inst ' <<< "$result"
}

sessions_clear() {
    local rows sid uid name props
    rows=$(loginctl list-sessions --no-legend --no-pager) || return 1
    while read -r sid uid name _; do
        [[ -n $sid && $name != "${SUDO_USER:-}" ]] || continue
        (( (uid >= 1000 && uid <= 60000) || uid > 65535 )) || continue
        props=$(loginctl show-session "$sid" -p TTY -p Seat) || return 1
        if grep -Eq '^(TTY|Seat)=.+' <<< "$props"; then echo "$name $sid"; return 1; fi
    done <<< "$rows"
}

containers_clear() {
    local names
    if ! command -v docker >/dev/null; then [[ ! -e $R/run/docker.sock ]]; return; fi
    names=$(docker ps --format '{{.Names}}') || return 1
    ! grep -Ev '^(nas-node-exporter|nas-gpu-exporter)?$' <<< "$names"
}

check_main() {
    local fail=0 sock pkgs=$R/run/reboot-required.pkgs
    item "有新版可升級" do-release-upgrade -c
    item "Prompt=lts" grep -Eq '^[[:space:]]*Prompt[[:space:]]*=[[:space:]]*lts[[:space:]]*$' "$R/etc/update-manager/release-upgrades"
    item "dpkg --audit 無輸出" empty dpkg --audit
    item "沒有鎖定套件" empty apt-mark showhold
    if command -v dkms >/dev/null; then item "沒有 DKMS 模組" empty dkms status
    else item "未安裝 DKMS" true; fi
    item "/ 可用至少 10 GiB" space "$R/" 10240
    item "/boot 可用至少 500 MiB" space "$BOOT" 500
    if [[ -d $R/sys/firmware/efi ]]; then item "/boot/efi 已掛載" mountpoint -q "$BOOT/efi"; fi
    if [[ -d $BOOT/efi ]]; then item "/boot/efi 可用至少 50 MiB" space "$BOOT/efi" 50; fi
    item "沒有待更新套件" updated
    if [[ -f $pkgs ]] && grep -E '^(libc6|linux-base|linux-image-.*)(:.*)?$' "$pkgs"; then
        item "請先重開機" false
    else item "沒有需要先重開機的套件" true; fi
    item "沒有其他使用者互動登入" sessions_clear
    item "沒有額外的 rootful 容器" containers_clear
    for sock in "$R"/run/user/*/docker.sock; do
        [[ -e $sock ]] || continue
        item "$sock 沒有執行中的容器" empty docker -H "unix://$sock" ps -q
    done
    return "$fail"
}

nics() {
    local d driver
    for d in "$NET"/*; do
        [[ -d $d/device ]] || continue
        driver=-
        if [[ -L $d/device/driver ]]; then driver=$(readlink "$d/device/driver"); fi
        echo "${d##*/} $(cat "$d/address") $(basename "$(readlink -f "$d/device")") ${driver##*/}"
    done | sort
}

uart() {
    local f
    for f in "$R"/dev/*_uart; do
        [[ -L $f ]] || continue
        echo "${f##*/} $(readlink "$f")"
    done
}

capture() {
    local file=$out/$1
    shift
    command -v "$1" >/dev/null || return 0
    "$@" > "$file" || log "無法完整記錄 $*"
}

conffiles() {
    local path hash flag actual
    dpkg-query -W -f='${Conffiles}\n' | while read -r path hash flag; do
        [[ $path == /* && -z $flag ]] || continue
        actual=$(md5sum 2>/dev/null < "$R$path" || true)
        if [[ ${actual%% *} != "$hash" ]]; then echo "$path"; fi
    done
}

backup_main() (
    umask 077
    prepare
    tmp=$(mktemp -d "$STATE/.backup.XXXXXXXX")
    trap 'rm -rf "$tmp"' EXIT
    out=$tmp/state
    mkdir "$out"
    capture dpkg-selections dpkg --get-selections
    capture versions dpkg-query -W -f="\${binary:Package}\t\${Version}\n"
    capture manual apt-mark showmanual
    capture hold apt-mark showhold
    capture link ip -br link
    capture addr ip -br addr
    capture route ip route
    nics > "$out/nics"
    capture enabled systemctl list-unit-files --state=enabled
    capture docker-ps docker ps -a
    capture docker-volumes docker volume ls
    if command -v docker >/dev/null; then
        ids=$(docker ps -aq || true)
        if [[ -n $ids ]]; then
            mapfile -t containers <<< "$ids"
            capture docker-inspect docker inspect "${containers[@]}"
        fi
    fi
    capture lsblk lsblk -f
    capture findmnt findmnt
    capture efibootmgr efibootmgr -v
    capture uname uname -a
    cp -L "$R/etc/os-release" "$out/os-release"
    version > "$out/version"
    if command -v du >/dev/null; then
        for d in "$R"/home/{*,.[!.]*,..?*}; do
            if [[ -d $d ]]; then du -sh -x "$d" || log "無法完整統計 $d" >&2; fi
        done > "$out/home"
    fi
    uart > "$out/uart"
    capture target systemctl get-default
    if [[ -f $out/efibootmgr ]]; then
        awk -F'[ ,]+' '/^BootOrder:/ {print $2; exit}' "$out/efibootmgr" > "$out/boot"
    fi
    if command -v dpkg-query >/dev/null && command -v md5sum >/dev/null; then conffiles > "$out/conffiles"; fi
    paths=(etc)
    if [[ -d $R/var/lib/NetworkManager ]]; then paths+=(var/lib/NetworkManager); fi
    archive=$STATE/backup-$(date +%Y%m%d-%H%M%S-%N).tar.gz
    tar -czf "$tmp/archive" -C "$R/" "${paths[@]}" -C "$tmp" state || { rc=$?; (( rc == 1 )) || exit "$rc"; }
    for key in nics target uart boot conffiles version; do
        if [[ -f $out/$key && ( $force == 1 || ! -e $STATE/$key.before ) ]]; then
            install -m0600 "$out/$key" "$STATE/$key.before"
        fi
    done
    if grep -Eq '(^|[[:space:]])nas-node-exporter$' "$out/docker-ps" 2>/dev/null; then touch "$STATE/node-exporter.before"; fi
    mv "$tmp/archive" "$archive"
    log "備份完成 $archive"
    sha256sum "$archive"
)

update_main() {
    apt-get update </dev/null
    DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 apt-get -y dist-upgrade \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold </dev/null
    if [[ -e $R/run/reboot-required || -s $R/run/reboot-required.pkgs ]]; then log "需要重開機"
    else log "不需要重開機"; fi
}

active() { systemctl is-active --quiet "$UNIT"; }

wait_apt() {
    local locks deadline=$((SECONDS + 300))
    while :; do
        locks=$(lslocks -rn -o PATH --notruncate) || die "無法讀取檔案鎖"
        if ! grep -Fxq -e "$R/var/lib/dpkg/lock" -e "$R/var/lib/dpkg/lock-frontend" \
            -e "$R/var/lib/apt/lists/lock" -e "$R/var/cache/apt/archives/lock" <<< "$locks" &&
            ! pgrep -f '(^|/)unattended-upgrade(s)?( |$)' >/dev/null; then return 0; fi
        (( SECONDS < deadline )) || die "等待 apt 解鎖逾時"
        sleep 1
    done
}

start_main() {
    local timer
    check_main
    [[ -s $STATE/version.before && $(cat "$STATE/version.before") == "$(version)" ]] || die "請執行 backup --force"
    local archive found=0
    for archive in "$STATE"/backup-*.tar.gz; do
        if [[ -s $archive && -f $archive ]] && (( $(stat -c %Y "$archive") > $(date +%s) - 86400 )); then found=1; break; fi
    done
    (( found )) || die "請重新備份，需有 24 小時內的備份"
    prepare
    exec 9>"$STATE/start.lock"
    flock -n 9 || die "正在啟動升級"
    if active; then die "升級已在執行"; fi
    sources_ok || die "套件來源已改成新版，請先放棄升級再從頭執行"
    trap 'if ! active; then restore_settings; fi' EXIT
    mkdir -p "$(dirname "$CFG")" "$(dirname "$APT")"
    cat > "$CFG" <<'CONF'
[Distro]
RemoveObsoletes=no
PurgeObsoletes=no
[NonInteractive]
RealReboot=no
TerminalTimeout=14400
CONF
    cat > "$APT" <<'CONF'
DPkg::Options {
    "--force-confdef";
    "--force-confold";
};
CONF
    for timer in apt-daily.timer apt-daily-upgrade.timer; do
        if systemctl is-active --quiet "$timer"; then touch "$STATE/$timer.active"; fi
        systemctl mask --runtime --now "$timer"
    done
    wait_apt
    if [[ ! $0 -ef $STATE/release-upgrade.sh ]]; then install -m0700 "$0" "$STATE/release-upgrade.sh"; fi
    save_sources
    cp "$BOOT_ID" "$STATE/upgrade.boot-id"
    rm -f "$STATE/upgrade.rc"
    systemd-run --unit="$UNIT" --collect --property=Type=exec "$STATE/release-upgrade.sh" run
    trap - EXIT
}

run_main() {
    [[ -n ${INVOCATION_ID:-} && -f $CFG && $(systemctl show -p InvocationID --value "$UNIT") == "$INVOCATION_ID" ]] || die "請用 start 啟動升級服務"
    local rc=0
    prepare
    umask 077
    install -m0600 /dev/null "$STATE/upgrade.log"
    DEBIAN_FRONTEND=noninteractive UCF_FORCE_CONFFOLD=1 NEEDRESTART_SUSPEND=1 \
        RELEASE_UPGRADER_NO_SCREEN=1 do-release-upgrade -f DistUpgradeViewNonInteractive \
        </dev/null > "$STATE/upgrade.log" 2>&1 || rc=$?
    echo "$rc" > "$STATE/upgrade.rc"
    return "$rc"
}

success() { [[ -f $STATE/upgrade.rc && $(cat "$STATE/upgrade.rc") == 0 ]]; }

status_main() {
    systemctl status "$UNIT" --no-pager || true
    if [[ -f $STATE/upgrade.rc ]]; then echo "upgrade.rc=$(cat "$STATE/upgrade.rc")"; fi
    if [[ -f $STATE/upgrade.log ]]; then tail -15 "$STATE/upgrade.log"; fi
    echo "VERSION_ID=$(version)"
    if active; then return 3; fi
    success && newer
}

restore_settings() {
    local timer
    rm -f "$CFG" "$APT"
    for timer in apt-daily.timer apt-daily-upgrade.timer; do
        systemctl unmask --runtime "$timer"
        if [[ -f $STATE/$timer.active ]]; then
            systemctl start "$timer"
            rm "$STATE/$timer.active"
        fi
    done
}

snapshot_valid() { [[ -s $SNAPSHOT/version && $(cat "$SNAPSHOT/version") == "$(version)" ]]; }

drop_snapshot() {
    [[ -e $SNAPSHOT ]] || return 0
    rm -f "$SNAPSHOT/version"
    sync -f "$SNAPSHOT"
    rm -rf "$SNAPSHOT"
}

save_sources() {
    if snapshot_valid; then return; fi
    drop_snapshot
    mkdir -p "$SNAPSHOT/sources.list.d"
    cp -aL "$R/etc/apt/sources.list.d" "$SNAPSHOT/"
    if [[ -e $R/etc/apt/sources.list ]]; then cp -aL "$R/etc/apt/sources.list" "$SNAPSHOT/"; fi
    sync -f "$SNAPSHOT"
    version > "$SNAPSHOT/version"
    sync -f "$SNAPSHOT"
}

sources_ok() {
    snapshot_valid || return 0
    diff -rq -x '*.distUpgrade' "$SNAPSHOT/sources.list.d" "$R/etc/apt/sources.list.d" >/dev/null 2>&1 || return 1
    if [[ -e $SNAPSHOT/sources.list || -e $R/etc/apt/sources.list ]]; then
        cmp -s "$SNAPSHOT/sources.list" "$R/etc/apt/sources.list"
    fi
}

restore_sources() {
    local old name
    snapshot_valid || return 0
    if ! sources_ok; then
        old=$(mktemp -d "$STATE/apt-sources.aborted.XXXXXX")
        for name in sources.list sources.list.d; do
            if [[ -e $R/etc/apt/$name ]]; then mv "$R/etc/apt/$name" "$old/"; fi
            if [[ -e $SNAPSHOT/$name ]]; then cp -a "$SNAPSHOT/$name" "$R/etc/apt/"; fi
        done
        log "已還原套件來源，換下的檔在 $old"
    fi
    wait_apt
    apt-get update </dev/null || die "套件來源已還原，但 apt-get update 失敗，請排除後再放棄一次"
    sync -f "$R/etc/apt"
    drop_snapshot
}

abort_main() {
    local state
    state=$(systemctl is-active "$UNIT") || :
    case $state in
        inactive|failed|unknown) restore_sources; restore_settings ;;
        *) die "升級仍在執行或無法確認狀態" ;;
    esac
}

finish_main() {
    if active; then die "升級仍在執行"; fi
    if ! success || ! newer; then die "升級尚未成功"; fi
    trap restore_settings EXIT
    if installed docker-ce; then
        [[ -f $repo/docker-engine.sh ]] || die "找不到 $repo/docker-engine.sh"
        log "設定 $(codename) 的 Docker 來源"
        bash "$repo/docker-engine.sh" here
        bash "$repo/docker-engine.sh" upgrade
    fi
    restore_settings
    trap - EXIT
    find "$R/etc" -type f \( -name '*.dpkg-dist' -o -name '*.dpkg-new' -o -name '*.ucf-dist' -o -name '*.distUpgrade' -o -name '*.dpkg-old' \)
}

newer() {
    local old now
    old=$(cat "$STATE/version.before") && now=$(version) &&
        [[ -n $old && -n $now ]] && dpkg --compare-versions "$now" gt "$old"
}

kernel() {
    local name
    name=$(awk '$1 ~ /^linux(efi)?$/ && $2 ~ /\/vmlinuz-/ {sub(/.*\/vmlinuz-/, "", $2); print $2; exit}' "$BOOT/grub/grub.cfg") || return 1
    [[ -n $name && -f $BOOT/vmlinuz-$name ]] || return 1
    echo "$name"
}

grub_first() {
    local value
    value=$(cat "$R/etc/default/grub" "$R"/etc/default/grub.d/*.cfg 2>/dev/null | sed -n "s/^[[:space:]]*GRUB_DEFAULT=//p" | tail -1 | tr -d "\"' ") || true
    [[ -z $value || $value == 0 ]] || { echo "GRUB_DEFAULT=$value"; return 1; }
}

controller() {
    local path
    path=$(readlink -f "$R/sys/block/$1") || return 1
    while [[ $path == "$R/sys/"* ]]; do
        if [[ -L $path/driver && $(readlink "$path/subsystem") == */pci ]]; then
            basename "$(readlink "$path/driver")"
            return
        fi
        path=${path%/*}
    done
    return 1
}

disk_driver() {
    local source disks disk type driver list tool=lsinitramfs found=0
    source=$(findmnt -n -o SOURCE "$R/") || return 1
    disks=$(lsblk -srno KNAME,TYPE "${source%%\[*}") || return 1
    command -v lsinitramfs >/dev/null || tool=lsinitrd
    list=$("$tool" "$initrd") || return 1
    if [[ -f $modules/modules.builtin ]]; then list+=$'\n'$(cat "$modules/modules.builtin"); fi
    while read -r disk type; do
        [[ $type == disk ]] || continue
        case "$disk" in
            nvme*) driver=nvme ;;
            sd*) driver=sd_mod ;;
            vd*) driver=virtio_blk ;;
            xvd*) driver=xen-blkfront ;;
            mmcblk*) driver=mmc_block ;;
            *) echo "無法辨識根磁碟 $disk"; return 1 ;;
        esac
        grep -Eq "(^|/)${driver//[-_]/[-_]}[.]ko([.]|$)" <<< "$list" || { echo "缺少 $driver"; return 1; }
        if [[ $disk == sd* ]]; then
            driver=$(controller "$disk") || { echo "找不到 $disk 控制器"; return 1; }
            grep -Eq "(^|/)${driver//[-_]/[-_]}[.]ko([.]|$)" <<< "$list" || { echo "缺少 $driver"; return 1; }
        fi
        found=1
    done <<< "$disks"
    (( found ))
}

boot_order() {
    local first
    first=$(efibootmgr | awk -F'[ ,]+' '/^BootOrder:/ {print $2}') || return 1
    [[ -n $first && -f $STATE/boot.before && $first == "$(cat "$STATE/boot.before")" ]]
}

boot_checks() {
    local k=$1 initrd modules grub=$BOOT/grub/grub.cfg
    initrd=$BOOT/initrd.img-$k
    modules=$R/lib/modules/$k
    item "GRUB 預設是第一個項目" grub_first
    item "預設核心檔案 $k" test -n "$k"
    item "initrd 大於 10 MB" test "$(stat -Lc %s "$initrd" || echo 0)" -gt 10000000
    item "核心模組目錄" test -d "$modules"
    item "modules.dep" test -f "$modules/modules.dep"
    item "根磁碟驅動" disk_driver
    item "GRUB 包含 $k" grep -Fwq "vmlinuz-$k" "$grub"
    item "GRUB 語法" grub-script-check "$grub"
    if mountpoint -q "$BOOT/efi"; then
        item "EFI 開機順序" boot_order
        item "EFI 啟動檔" test -n "$(find "$BOOT/efi" -type f \( -ipath '*/EFI/ubuntu/grubx64.efi' -o -ipath '*/EFI/ubuntu/shimx64.efi' \) -print -quit)"
    elif [[ -d $R/sys/firmware/efi ]]; then
        item "/boot/efi 已掛載" false
    fi
}

same_macs() {
    local before current
    before=$(awk '{print $2}' "$STATE/nics.before" | sort -u) || return 1
    current=$(awk '{print $2}' | sort -u) || return 1
    [[ $before == "$current" ]]
}

nic_driver() { modinfo -k "$1" "$2" >/dev/null; }

predict() {
    local props old key name
    old=$(awk -v mac="$2" '$2==mac {print $1}' "$STATE/nics.before") || return 1
    props=$(udevadm test-builtin net_id "$NET/$1" 2>&1) || return 1
    local keys=(FROM_DATABASE ONBOARD SLOT PATH)
    if [[ $old == enx* ]]; then keys=(MAC); fi
    for key in "${keys[@]}"; do
        name=$(sed -n "s/^ID_NET_NAME_$key=//p" <<< "$props")
        [[ -n $name ]] || continue
        [[ $name == "$old" ]] && return 0
        echo "原名 $old，預測 $name"
        return 1
    done
    return 1
}

connection_saved() {
    local dev=$1 connection rows name file mac
    connection=$(nmcli -g GENERAL.CONNECTION device show "$dev") || return 1
    [[ -n $connection ]] || return 1
    rows=$(nmcli -g NAME,FILENAME connection show) || return 1
    while IFS=: read -r name file; do
        [[ $name == "$connection" ]] || continue
        case $file in
            /run/NetworkManager/system-connections/netplan-*)
                mac=$(cat "$NET/$dev/address") || return 1
                [[ -n $mac ]] && netplan get | grep -Fi -e "$dev" -e "$mac" >/dev/null ;;
            /run/*) echo "$connection 只存在 /run，重開後會消失"; return 1 ;;
            *) [[ -f $R$file ]] ;;
        esac
        return
    done <<< "$rows"
    return 1
}

network_enabled() {
    local dev state
    dev=$(ip route show default | awk '/^default/ && !seen {for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);seen=1;break}}') || return 1
    [[ -n $dev ]] || return 1
    state=$(nmcli -g GENERAL.STATE device show "$dev" 2>/dev/null || true)
    if [[ $state == 100* ]]; then systemctl is-enabled --quiet NetworkManager.service && connection_saved "$dev"
    else networkctl status "$dev" --no-pager 2>/dev/null | grep -E 'Network File: +/|\(configured\)' &&
        systemctl is-enabled --quiet systemd-networkd.service; fi
}

verify_fstab() {
    local report rc=0
    report=$(findmnt --verify --tab-file "$R/etc/fstab" 2>&1) || rc=$?
    echo "$report"
    (( rc == 0 )) && ! grep -Eiq '(^|[^0-9])[1-9][0-9]* (parse )?errors?' <<< "$report"
}

fstab_safe() {
    awk 'NF && !/^[[:space:]]*#/ && $2!="/" && $2!="/boot" && $2!="/boot/efi" && $3!="swap" &&
        $4 !~ /(^|,)(nofail|noauto)(,|$)/ {print $2; bad=1} END {exit bad}' "$R/etc/fstab"
}

no_cycle() {
    local result
    command -v systemd-analyze >/dev/null || return 1
    result=$(systemd-analyze verify default.target 2>&1 || true)
    if [[ -n $result ]]; then echo "$result"; fi
    ! grep -Eiq 'ordering cycle|Found dependency cycle|to break' <<< "$result"
}

same_target() {
    local target
    target=$(systemctl get-default) && [[ -n $target && -f $STATE/target.before && $target == "$(cat "$STATE/target.before")" ]]
}

ssh_enabled() { systemctl is-enabled --quiet ssh.service || systemctl is-enabled --quiet ssh.socket; }

precheck_main() {
    local fail=0 name mac driver k current
    if [[ $stage != update ]]; then
        item "VERSION_ID 已升級" newer
        item "upgrade.rc 為 0" success
    fi
    item "dpkg --audit 無輸出" empty dpkg --audit
    item "套件相依性" apt-get check
    k=$(kernel || true)
    boot_checks "$k"
    current=$(nics)
    item "網卡 MAC 集合相同" same_macs <<< "$current"
    while read -r name mac _ driver; do
        [[ -n $name ]] || continue
        item "網卡名稱 $name" predict "$name" "$mac"
        if [[ $driver != - ]]; then item "網卡驅動 $driver" nic_driver "$k" "$driver"; fi
    done <<< "$current"
    item "Netplan 設定" netplan generate
    item "預設路由網卡開機啟用" network_enabled
    item "SSH 設定" sshd -t
    item "SSH 開機啟用" ssh_enabled
    item "sudo 設定" visudo -c
    if installed sssd || installed sssd-common; then
        item "SSSD 設定" sssctl config-check
        item "SSSD 開機啟用" systemctl is-enabled --quiet sssd
        item "SSSD 執行中" systemctl is-active --quiet sssd
    fi
    if [[ -n $ldap_user ]]; then item "LDAP 帳號 $ldap_user" getent passwd "$ldap_user"; fi
    item "fstab 驗證" verify_fstab
    item "額外掛載含 nofail 或 noauto" fstab_safe
    item "沒有啟動循環" no_cycle
    item "預設啟動目標相同" same_target
    if command -v ufw >/dev/null; then ufw status | sed -n '1p' || true; fi
    return "$fail"
}

same_list() { "$1" | diff -u "$STATE/$1.before" -; }
running_kernel() {
    local k
    k=$(kernel) && [[ $(uname -r) == "$k" ]]
}
journal_clear() { journalctl -b --no-pager | awk 'tolower($0) ~ /ordering cycle/ {print; bad=1} END {exit bad}'; }

docker_source() {
    local suite
    suite=$(codename) && [[ -n $suite && $(awk '$1=="Suites:" && NF==2 {print $2}' "$R/etc/apt/sources.list.d/docker.sources") == "$suite" ]]
}

rootless_checks() {
    local file user entry uid home unit global=$R/etc/systemd/user/default.target.wants/docker.service
    for file in "$R"/var/lib/systemd/linger/*; do
        [[ -f $file ]] || continue
        user=${file##*/}
        if ! entry=$(getent passwd "$user"); then item "帳號 $user" false; continue; fi
        IFS=: read -r _ _ uid _ _ home _ <<< "$entry"
        unit=$R$home/.config/systemd/user/default.target.wants/docker.service
        if [[ -e $unit || -L $unit || -e $global || -L $global ]]; then
            item "$user 的 rootless Docker" test -S "$R/run/user/$uid/docker.sock"
        fi
    done
}

rebooted() {
    local id
    id=$(cat "$BOOT_ID") && [[ -n $id && -s $STATE/upgrade.boot-id && $id != "$(cat "$STATE/upgrade.boot-id")" ]]
}

postcheck_main() {
    local fail=0
    item "VERSION_ID 已升級" newer
    item "已重新開機" rebooted
    item "執行中的核心符合預設" running_kernel
    item "沒有失敗的 unit" empty systemctl --failed --no-legend --no-pager
    item "網卡清單相同" same_list nics
    item "UART 連結相同" same_list uart
    item "預設啟動目標相同" same_target
    item "本次開機沒有啟動循環" journal_clear
    if ! installed docker-ce && ! installed docker.io; then return "$fail"; fi
    item "Docker 執行中" systemctl is-active --quiet docker
    if [[ -e $STATE/node-exporter.before || -e $R/etc/systemd/system/nas-node-exporter.service ]] || docker inspect nas-node-exporter >/dev/null 2>&1; then
        item "nas-node-exporter 執行中" test "$(docker inspect -f '{{.State.Running}}' nas-node-exporter)" = true
    fi
    if installed docker-ce; then item "Docker 來源符合 $(codename)" docker_source; fi
    rootless_checks
    return "$fail"
}

cleanup_main() {
    local simulation packages rc
    postcheck_main
    simulation=$(apt-get -s autoremove --purge) || die "模擬移除失敗"
    packages=$(awk '/^(Remv|Purg) / {print $2}' <<< "$simulation")
    log "預計移除的套件"
    echo "$packages"
    if grep -Eq '^(openssh-server|sssd|network-manager|netplan\.io|docker-ce|containerd\.io|rsyslog|auditd|nfs-common|slirp4netns|uidmap)(:.*)?$' <<< "$packages"; then
        die "清單包含受保護套件，停止清理"
    fi
    apt-get -y autoremove --purge
    rc=$(dpkg-query -W -f='${db:Status-Abbrev} ${binary:Package}\n' | awk '$1=="rc" && $2 ~ /^linux-/ {print $2}')
    if [[ -n $rc ]]; then
        log "預計清除設定的套件"
        echo "$rc"
        local residual
        mapfile -t residual <<< "$rc"
        apt-get -y purge "${residual[@]}"
    fi
    apt-get clean
    rm -rf -- "$R"/tmp/ubuntu-release-upgrader-* "$R"/var/tmp/ubuntu-release-upgrader-*
    rm -f "$R/etc/apt/sources.list.distUpgrade" "$R"/etc/apt/sources.list.d/*.{list,sources}.distUpgrade
    drop_snapshot
}

cmd=${1:-}
case $cmd in
    check|backup|update|start|run|status|finish|precheck|postcheck|cleanup|abort) shift ;;
    wait-apt) [[ $# == 1 ]] || usage; cmd=wait_apt; shift ;;
    sources-ok) [[ $# == 1 ]] || usage; cmd=sources_ok; shift ;;
    help|-h|--help) usage 0 ;;
    *) usage ;;
esac
while (( $# )); do
    case "$cmd:$1" in
        backup:--force) force=1 ;;
        finish:--repo) [[ -n ${2:-} ]] || usage; repo=$2; shift ;;
        precheck:--stage) [[ ${2:-} == update ]] || usage; stage=update; shift ;;
        precheck:--ldap-user) [[ -n ${2:-} ]] || usage; ldap_user=$2; shift ;;
        *) die "不認得的參數 $1" ;;
    esac
    shift
done
[[ $(id -u) == 0 ]] || die "要用 root 執行(sudo)"
if [[ $cmd == wait_apt || $cmd == sources_ok ]]; then "$cmd"; exit; fi
"${cmd}_main"
