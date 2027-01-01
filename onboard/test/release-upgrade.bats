#!/usr/bin/env bats

load helper

S=/repo/onboard/release-upgrade.sh

setup() {
    common_setup
    export RU_ROOT="$T/root" SUDO_USER=admin
    R=$RU_ROOT
    D=$R/var/lib/onboard/release-upgrade
    cfg=$R/etc/update-manager/release-upgrades.d/99-onboard.cfg
    apt=$R/etc/apt/apt.conf.d/99zzz-onboard-release-upgrade
    boot_id=$R/proc/sys/kernel/random/boot_id
    mkdir -p "${boot_id%/*}"
    echo current > "$boot_id"
    N=$R/sys/class/net
    mkdir -p "$R"/{etc/update-manager,etc/apt/sources.list.d,boot/efi,boot/grub,run/user/1001,lib/modules/6.8,var/lib/NetworkManager} "$N/eth0/device"
    echo aa > "$N/eth0/address"
    echo Prompt=lts > "$R/etc/update-manager/release-upgrades"
    echo 'VERSION_ID=24.04' > "$R/etc/os-release"
    echo 'VERSION_CODENAME=noble' >> "$R/etc/os-release"
    echo 'Suites: noble' > "$R/etc/apt/sources.list.d/docker.sources"
    echo '/dev/root / ext4 defaults 0 1' > "$R/etc/fstab"
    touch "$R/boot/vmlinuz-6.8" "$R/lib/modules/6.8/modules.dep" "$R/run/user/1001/docker.sock"
    ln -s vmlinuz-6.8 "$R/boot/vmlinuz"
    truncate -s 11M "$R/boot/initrd.img-6.8"
    echo 'linux /boot/vmlinuz-6.8 root=UUID=x ro' > "$R/boot/grub/grub.cfg"
    for tool in reboot shutdown systemd-run apt-get apt-mark dkms dpkg-query loginctl sshd visudo ufw netplan journalctl systemd-analyze grub-script-check; do
        stub "$tool"
    done
    stub do-release-upgrade 'echo 升級'
    stub dpkg $'if [[ $1 == --compare-versions ]]; then [[ $2 == 24.04 && $4 == 22.04 ]]; fi'
    stub df 'echo 10737418240'
    stub docker $'if [[ $1 == inspect ]]; then exit 1; elif [[ $1 == ps ]]; then echo nas-node-exporter; echo nas-gpu-exporter; fi'
    stub systemctl 'case "$*" in
        get-default) echo multi-user.target ;;
        "show -p InvocationID --value onboard-release-upgrade"*) echo test ;;
        "is-active --quiet onboard-release-upgrade") exit 3 ;;
        "is-active --quiet apt-daily-upgrade.timer") exit 3 ;;
    esac'
    stub pgrep 'exit 1'
    stub lslocks
    stub mountpoint 'exit 1'
    stub uname 'echo 6.8'
    stub udevadm 'echo ID_NET_NAME_PATH=eth0'
    stub ip 'echo default via 1.2.3.4 dev eth0'
    stub nmcli $'case "$2" in
        GENERAL.STATE) echo 100 ;;
        GENERAL.CONNECTION) echo LAN ;;
        NAME,FILENAME) echo LAN:/etc/lan ;;
    esac'
    touch "$R/etc/lan"
    stub modinfo
    stub efibootmgr 'echo BootOrder: 0001,0002'
    stub findmnt 'echo /dev/nvme0n1p1'
    stub lsblk 'echo nvme0n1 disk'
    stub lsinitramfs 'echo lib/modules/nvme.ko.zst'
    setup_done
}

teardown() {
    setup_ok || return 0
    local bad
    bad=$(calls | grep -E '^(reboot|shutdown|systemctl .*reboot)( |$)' || true)
    common_teardown
    [[ -z $bad ]]
}

invoke() { run bash "$S" "$@"; }

reject() {
    invoke check
    [ "$status" -eq 1 ]
    [[ $output == *"NG   $1"* ]]
}

precheck_ng() {
    invoke precheck
    [ "$status" -eq 1 ]
    [[ $output == *"NG   $1"* ]]
}

baseline() {
    mkdir -p "$D"
    echo previous > "$D/upgrade.boot-id"
    echo 22.04 > "$D/version.before"
    echo 0 > "$D/upgrade.rc"
    echo 'eth0 aa device -' > "$D/nics.before"
    echo multi-user.target > "$D/target.before"
    touch "$D/uart.before"
}

@test "check 接受兩個 exporter、無互動登入與豁免帳號" {
    stub loginctl $'if [[ $1 == list-sessions ]]; then printf "1 1000 admin\\n2 65534 nobody\\n3 999 sys\\n4 1001 test\\n5 60578 gdm-greeter\\n"; elif [[ $2 != 4 ]]; then echo TTY=tty1; fi'
    invoke check
    [ "$status" -eq 0 ]
    rm "$T/bin/dkms" "$R/run/user/1001/docker.sock"
    rmdir "$R/boot/efi"
    invoke check
    [ "$status" -eq 0 ]
}

@test "check 沒有新版或非 LTS" {
    stub do-release-upgrade 'exit 1'
    reject 有新版
    stub do-release-upgrade
    echo Prompt=normal > "$R/etc/update-manager/release-upgrades"
    reject Prompt
}

@test "check 拒絕 dpkg 異常、鎖定、DKMS 和待更新套件" {
    stub dpkg 'echo 壞掉'
    reject dpkg
    stub dpkg
    stub apt-mark 'echo linux'
    reject 沒有鎖定
    stub apt-mark
    stub dkms 'echo 驅動'
    reject "沒有 DKMS"
    stub dkms
    stub apt-get 'echo Inst linux'
    reject 沒有待更新
}

@test "check 三個分割區空間不足" {
    for path in / /boot /boot/efi; do
        export LOW="$R$path"
        stub df $'if [[ ${@: -1} == "$LOW" ]]; then echo 1; else echo 10737418240; fi'
        reject "$path 可用"
    done
}

@test "check 提示先重開機的套件" {
    for pkg in libc6 linux-base linux-image-6.8; do
        echo "$pkg" > "$R/run/reboot-required.pkgs"
        reject 請先重開機
    done
}

@test "check 其他帳號的 TTY 或 Seat" {
    for prop in TTY=pts/1 Seat=seat0; do
        export PROP=$prop
        stub loginctl $'if [[ $1 == list-sessions ]]; then echo 2 1001 bob; else echo "$PROP"; fi'
        reject 沒有其他使用者
    done
}

@test "check rootful 和每個 rootless daemon" {
    stub docker $'if [[ $1 == ps ]]; then echo db; fi'
    reject 沒有額外
    mkdir "$R/run/user/1002"
    touch "$R/run/user/1002/docker.sock"
    stub docker $'if [[ $2 == */1002/docker.sock ]]; then echo db; fi'
    reject "$R/run/user/1002/docker.sock"
}

@test "backup 保存封存檔與權限，只有 force 才覆寫基準" {
    bash "$S" backup
    [ "$(stat -c %a "$D")" = 700 ]
    [ "$(stat -c %a "$D"/backup-*)" = 600 ]
    tar -tzf "$D"/backup-* > "$T/files"
    grep -Fx state/nics "$T/files"
    grep -Fx etc/os-release "$T/files"
    grep -Fx var/lib/NetworkManager/ "$T/files"
    for f in "$D"/{nics,target,boot,uart,conffiles,version}.before; do
        [ -f "$f" ]
        echo 原本 > "$f"
    done
    bash "$S" backup
    for f in "$D"/{nics,target,boot,uart,conffiles,version}.before; do [ "$(cat "$f")" = 原本 ]; done
    bash "$S" backup --force
    for f in "$D"/{nics,target,boot,uart,conffiles,version}.before; do [ "$(cat "$f")" != 原本 ]; done
}

@test "start 缺少備份、檢查失敗或 unit 執行中就停止" {
    invoke start
    [ "$status" -eq 1 ]
    bash "$S" backup
    stub apt-mark 'echo held'
    invoke start
    [ "$status" -eq 1 ]
    [[ $output == *NG* ]]
    stub apt-mark
    stub systemctl
    invoke start
    [ "$status" -eq 1 ]
    [[ $(calls) != *systemd-run* ]]
}

@test "start 寫入暫時設定，finish 恢復 timer 並依序設定和升級 Docker" {
    bash "$S" backup
    echo 1 > "$D/upgrade.rc"
    bash "$S" start
    diff - "$cfg" <<'CONF'
[Distro]
RemoveObsoletes=no
PurgeObsoletes=no
[NonInteractive]
RealReboot=no
TerminalTimeout=14400
CONF
    grep -F 'DPkg::Options' "$apt"
    grep -F -- '--force-confdef' "$apt"
    grep -F -- '--force-confold' "$apt"
    [ ! -e "$D/upgrade.rc" ]
    [ "$(stat -c %a "$D/release-upgrade.sh")" = 700 ]
    [[ $(calls) == *"systemd-run --unit=onboard-release-upgrade --collect --property=Type=exec $D/release-upgrade.sh run"* ]]
    stub dpkg-query 'echo install ok installed'
    baseline
    stub docker-engine.sh $'test -f "$RU_ROOT/etc/apt/apt.conf.d/99zzz-onboard-release-upgrade"'
    bash "$S" finish --repo "$T/bin"
    [ ! -e "$cfg" ]
    [ ! -e "$apt" ]
    [[ $(calls) == *"docker-engine.sh upgrade"*"systemctl unmask --runtime apt-daily.timer"*"systemctl start apt-daily.timer"* ]]
    [[ $(calls) != *"systemctl start apt-daily-upgrade.timer"* ]]
    [ "$(calls | grep '^docker-engine.sh ')" = $'docker-engine.sh here\ndocker-engine.sh upgrade' ]
}

@test "update 非互動更新並提示重開機" {
    touch "$R/run/reboot-required"
    invoke update
    [ "$status" -eq 0 ]
    [[ $output == *需要重開機* ]]
    [[ $(calls) == *'apt-get update'*'apt-get -y dist-upgrade'*'--force-confdef'*'--force-confold'* ]]
}

@test "run 保存結果，status 區分執行中、成功和失敗" {
    invoke status
    [ "$status" -eq 1 ]
    baseline
    mkdir -p "${cfg%/*}"
    touch "$cfg"
    local -x INVOCATION_ID=test
    stub do-release-upgrade $'[[ $* == "-f DistUpgradeViewNonInteractive" && $UCF_FORCE_CONFFOLD == 1 && $RELEASE_UPGRADER_NO_SCREEN == 1 ]] || exit 2
        echo 升級'
    bash "$S" run
    [ "$(stat -c %a "$D/upgrade.log")" = 600 ]
    invoke status
    [ "$status" -eq 0 ]
    [[ $output == *升級* ]]
    stub do-release-upgrade 'exit 7'
    invoke run
    [ "$status" -eq 7 ]
    invoke status
    [ "$status" -eq 1 ]
    [[ $output == *upgrade.rc=7* ]]
    stub systemctl
    invoke status
    [ "$status" -eq 3 ]
}

@test "precheck 預測改名、循環和缺少 nofail 均失敗" {
    baseline
    bash "$S" precheck
    rm "$D/upgrade.rc" "$D/version.before"
    bash "$S" precheck --stage update
    stub udevadm 'echo ID_NET_NAME_PATH=eth0; echo ID_NET_NAME_SLOT=eth1'
    invoke precheck --stage update
    [ "$status" -eq 1 ]
    [[ $output == *"NG   網卡名稱"* ]]
    stub udevadm 'echo ID_NET_NAME_FROM_DATABASE=eth0'
    stub systemd-analyze 'echo ordering cycle >&2; exit 1'
    invoke precheck --stage update
    [ "$status" -eq 1 ]
    [[ $output == *"NG   沒有啟動循環"* ]]
    stub systemd-analyze 'echo 其他警告 >&2; exit 1'
    echo '/dev/x /mnt ext4 defaults 0 2' >> "$R/etc/fstab"
    invoke precheck --stage update
    [ "$status" -eq 1 ]
    [[ $output == *"NG   額外掛載"* ]]
    [[ $output == *其他警告* ]]
}

@test "postcheck 網卡少一張時阻擋清理" {
    baseline
    bash "$S" postcheck
    echo 'eth1 bb device -' >> "$D/nics.before"
    invoke postcheck
    [ "$status" -eq 1 ]
    [[ $output == *"NG   網卡清單"* ]]
    invoke cleanup
    [ "$status" -eq 1 ]
    [[ $(calls) != *apt-get* ]]
}

@test "cleanup 列出受保護套件並在實際移除前停止" {
    baseline
    stub apt-get 'echo Purg openssh-server:amd64'
    invoke cleanup
    [ "$status" -eq 1 ]
    [[ $output == *openssh-server*受保護* ]]
    [[ $(calls) != *"apt-get -y"* ]]
    stub apt-get 'echo Remv old'
    bash "$S" cleanup
    [[ $(calls) == *"apt-get -y autoremove --purge"*'apt-get clean'* ]]
}

@test "start 啟動失敗時移除暫時設定並恢復原本有啟動的 timer" {
    bash "$S" backup
    stub systemd-run 'exit 1'
    invoke start
    [ "$status" -eq 1 ]
    [ ! -e "$R/etc/update-manager/release-upgrades.d/99-onboard.cfg" ]
    [ ! -e "$R/etc/apt/apt.conf.d/99zzz-onboard-release-upgrade" ]
    [[ $(calls) == *"systemctl start apt-daily.timer"* ]]
    [[ $(calls) != *"systemctl start apt-daily-upgrade.timer"* ]]
}

@test "cleanup 只列出並 purge linux- 殘留套件" {
    baseline
    stub dpkg-query $'if [[ $2 == *Abbrev* ]]; then printf "rc docker.io\nrc linux-image-a\nrc linux-modules-b\nrc linux-headers-c\nrc linux-main-modules-d\nrc other\nii linux-new\n"; fi'
    invoke cleanup
    [ "$status" -eq 0 ]
    [[ $output == *linux-image-a*linux-modules-b*linux-headers-c*linux-main-modules-d* ]]
    [ "$(calls | grep '^apt-get -y purge')" = "apt-get -y purge linux-image-a linux-modules-b linux-headers-c linux-main-modules-d" ]
}

@test "postcheck 只檢查使用者或全域啟用的 rootless Docker" {
    baseline
    stub dpkg-query 'echo install ok installed'
    stub getent 'echo bob:x:1001:1001::/home/bob:/bin/bash'
    mkdir -p "$R/var/lib/systemd/linger" "$R/etc/systemd/user"
    touch "$R/var/lib/systemd/linger/bob" "$R/etc/systemd/user/docker.service"
    bash "$S" postcheck
    for dir in "$R/home/bob/.config/systemd/user" "$R/etc/systemd/user"; do
        mkdir -p "$dir/default.target.wants"
        ln -s missing "$dir/default.target.wants/docker.service"
        invoke postcheck
        [ "$status" -eq 1 ]
        [[ $output == *"NG   bob 的 rootless Docker"* ]]
        rm "$dir/default.target.wants/docker.service"
    done
}

@test "start 保存 boot_id，postcheck 拒絕未重開或缺少紀錄" {
    bash "$S" backup
    bash "$S" start
    cmp "$boot_id" "$D/upgrade.boot-id"
    echo 22.04 > "$D/version.before"
    for id in current missing; do
        if [[ $id == missing ]]; then rm "$D/upgrade.boot-id"; fi
        invoke postcheck
        [ "$status" -eq 1 ]
        [[ $output == *"NG   已重新開機"* ]]
    done
    echo previous > "$D/upgrade.boot-id"
    bash "$S" postcheck
}

@test "status 即使 rc=0 也要求版本提升" {
    baseline
    echo 24.04 > "$D/version.before"
    invoke status
    [ "$status" -eq 1 ]
}

@test "finish 拒絕執行中、非零結果及未升版，保留設定" {
    mkdir -p "${cfg%/*}" "${apt%/*}"
    for reason in failed unchanged active; do
        baseline
        touch "$cfg" "$apt" "$D/apt-daily.timer.active"
        case $reason in
            failed) echo 1 > "$D/upgrade.rc" ;;
            unchanged) echo 24.04 > "$D/version.before" ;;
            active) stub systemctl ;;
        esac
        invoke finish
        [ "$status" -eq 1 ]
        [[ -f $cfg && -f $apt && -f $D/apt-daily.timer.active ]]
        [[ $(calls) != *"systemctl start"* && $(calls) != *unmask* ]]
    done
}

@test "Docker 失敗後也解除兩個 runtime mask 並只重啟原先 active 的 timer" {
    bash "$S" backup
    bash "$S" start
    echo 22.04 > "$D/version.before"
    echo 0 > "$D/upgrade.rc"
    stub dpkg-query 'echo install ok installed'
    stub docker-engine.sh 'exit 7'
    invoke finish --repo "$T/bin"
    [ "$status" -eq 7 ]
    for timer in apt-daily.timer apt-daily-upgrade.timer; do
        [[ $(calls) == *"systemctl mask --runtime --now $timer"*"docker-engine.sh here"*"systemctl unmask --runtime $timer"* ]]
    done
    [[ $(calls) == *"unmask --runtime apt-daily.timer"*"systemctl start apt-daily.timer"* ]]
    [[ $(calls) != *"systemctl start apt-daily-upgrade.timer"* ]]
}

@test "run 缺 invocation 或設定時不動 log" {
    baseline
    echo keep > "$D/upgrade.log"
    mkdir -p "${cfg%/*}"
    touch "$cfg"
    unset INVOCATION_ID
    invoke run
    [ "$status" -eq 1 ]
    [ "$(cat "$D/upgrade.log")" = keep ]
    run env INVOCATION_ID=other bash "$S" run
    [ "$status" -eq 1 ]
    [ "$(cat "$D/upgrade.log")" = keep ]
    rm "$cfg"
    run env INVOCATION_ID=test bash "$S" run
    [ "$status" -eq 1 ]
    [ "$(cat "$D/upgrade.log")" = keep ]
}

@test "backup 容忍 du 失敗與 tar 1，tar 2 不發布備份" {
    mkdir -p "$R/home/bob"
    stub du 'exit 1'
    stub tar $'touch "$2"; exit "$TAR_RC"'
    export TAR_RC=1
    bash "$S" backup
    [[ $(calls) == *"du -sh -x $R/home/bob"* ]]
    export TAR_RC=2
    invoke backup
    [ "$status" -eq 2 ]
    [ "$(find "$D" -name 'backup-*' | wc -l)" -eq 1 ]
}

@test "start 版本基準過期須 force，最新備份不到 24 小時才可用" {
    bash "$S" backup
    echo 22.04 > "$D/version.before"
    invoke start
    [ "$status" -eq 1 ]
    [[ $output == *"backup --force"* ]]
    echo 24.04 > "$D/version.before"
    touch -d '24 hours ago' "$D"/backup-*
    invoke start
    [ "$status" -eq 1 ]
    [[ $output == *重新備份* ]]
    [[ $(calls) != *systemd-run* ]]
    bash "$S" backup
    bash "$S" start
}

@test "precheck 找不到 systemd-analyze" {
    baseline
    rm "$T/bin/systemd-analyze"
    for tool in bash dirname id awk grep stat readlink basename cat sort diff sed; do
        ln -s "$(command -v "$tool")" "$T/bin/$tool"
    done
    run env PATH="$T/bin" bash "$S" precheck
    [ "$status" -eq 1 ]
    [[ $output == *"NG   沒有啟動循環"* ]]
}

@test "precheck 拒絕少一張網卡" {
    baseline
    echo 'eth1 bb device -' >> "$D/nics.before"
    precheck_ng "網卡 MAC"
}

@test "precheck enx 只按 MAC 預測" {
    baseline
    echo 'enxaa aa device -' > "$D/nics.before"
    stub udevadm 'echo ID_NET_NAME_PATH=eth0; echo ID_NET_NAME_MAC=enxaa'
    bash "$S" precheck
    stub udevadm 'echo ID_NET_NAME_PATH=enxaa; echo ID_NET_NAME_MAC=enxbb'
    precheck_ng 網卡名稱
}

@test "UEFI 未掛載阻擋 check 和 precheck，掛載後驗證順序及啟動檔" {
    baseline
    mkdir -p "$R/sys/firmware/efi" "$R/boot/efi/EFI/ubuntu"
    reject "/boot/efi 已掛載"
    precheck_ng "/boot/efi 已掛載"
    stub mountpoint
    bash "$S" check
    precheck_ng "EFI 開機順序"
    echo 0001 > "$D/boot.before"
    precheck_ng "EFI 啟動檔"
    touch "$R/boot/efi/EFI/ubuntu/shimx64.efi"
    bash "$S" precheck
}

@test "precheck 逐張檢查新核心網卡驅動，略過未知驅動" {
    baseline
    stub modinfo 'exit 1'
    bash "$S" precheck
    [[ $(calls) != *modinfo* ]]
    ln -s /drivers/igb "$N/eth0/device/driver"
    precheck_ng "網卡驅動 igb"
    [[ $(calls) == *"modinfo -k 6.8 igb"* ]]
}

@test "precheck SATA 要有 PCI 控制器驅動" {
    baseline
    stub lsblk 'echo sda disk'
    stub lsinitramfs 'echo kernel/sd_mod.ko'
    pci=$R/sys/devices/pci0
    mkdir -p "$pci/ata/block/sda" "$R/sys/block"
    ln -s "$pci/ata/block/sda" "$R/sys/block/sda"
    ln -s /bus/pci "$pci/subsystem"
    ln -s /drivers/ahci "$pci/driver"
    ln -s /drivers/sd "$pci/ata/block/sda/driver"
    precheck_ng 根磁碟驅動
    echo kernel/ahci.ko > "$R/lib/modules/6.8/modules.builtin"
    bash "$S" precheck
    rm "$R/lib/modules/6.8/modules.builtin"
    stub lsinitramfs 'echo kernel/sd_mod.ko; echo kernel/ahci.ko.zst'
    bash "$S" precheck
    ln -sfn /drivers/virtio-pci "$pci/driver"
    stub lsinitramfs 'echo kernel/sd_mod.ko; echo kernel/virtio_pci.ko.zst'
    bash "$S" precheck
}

@test "precheck GRUB_DEFAULT 不是第一個項目時不通過" {
    baseline
    mkdir -p "$R/etc/default"
    echo 'GRUB_DEFAULT=saved' > "$R/etc/default/grub"
    precheck_ng "GRUB 預設"
    echo 'GRUB_DEFAULT="0"' > "$R/etc/default/grub"
    bash "$S" precheck
}

@test "precheck 管理連線須有名稱與設定檔，netplan 須含網卡或 MAC" {
    baseline
    rm "$R/etc/lan"
    precheck_ng 預設路由
    stub nmcli $'case "$2" in
        GENERAL.STATE) echo 100 ;;
        GENERAL.CONNECTION) echo LAN ;;
        NAME,FILENAME) echo "$PROFILE" ;;
    esac'
    export PROFILE=LAN2:/etc/fstab
    precheck_ng 預設路由
    export PROFILE=LAN:/run/NetworkManager/system-connections/lan
    precheck_ng 預設路由
    export PROFILE=LAN:/run/NetworkManager/system-connections/netplan-lan
    stub netplan 'echo eth1'
    precheck_ng 預設路由
    stub netplan 'echo eth0'
    bash "$S" precheck
    stub netplan 'echo AA'
    bash "$S" precheck
    [[ $(calls) == *"nmcli -g GENERAL.CONNECTION device show eth0"*"nmcli -g NAME,FILENAME connection show"*"netplan get"* ]]
}

@test "precheck fstab 只印掛載點" {
    baseline
    echo '//host/share /mnt cifs password=secret 0 0' >> "$R/etc/fstab"
    precheck_ng 額外掛載
    [[ $output == */mnt* && $output != *secret* && $output != *host/share* ]]
}

@test "postcheck 沒有 Docker 時略過，docker.io 仍檢查服務" {
    baseline
    rm "$R/etc/apt/sources.list.d/docker.sources"
    invoke postcheck
    [ "$status" -eq 0 ]
    [[ $output != *Docker* && $(calls) != *"docker inspect"* ]]
    stub dpkg-query $'if [[ $3 == docker.io ]]; then echo install ok installed; fi'
    stub systemctl $'case "$*" in get-default) echo multi-user.target ;; "is-active --quiet docker") exit 3 ;; esac'
    invoke postcheck
    [[ $output == *"NG   Docker 執行中"* && $output != *"Docker 來源"* ]]
}

@test "precheck initrd 太小" {
    baseline
    truncate -s 1M "$R/boot/initrd.img-6.8"
    precheck_ng initrd
}

@test "precheck GRUB 缺核心" {
    baseline
    echo vmlinuz-6.7 > "$R/boot/grub/grub.cfg"
    precheck_ng "GRUB 包含"
}

@test "precheck sshd -t 失敗" {
    baseline
    stub sshd 'exit 1'
    precheck_ng "SSH 設定"
    [[ $(calls) == *"sshd -t"* ]]
}

@test "precheck sssd 沒在跑" {
    baseline
    stub dpkg-query 'echo install ok installed'
    stub sssctl
    stub systemctl $'if [[ $* == "is-active --quiet sssd" ]]; then exit 3; else echo multi-user.target; fi'
    precheck_ng "SSSD 執行中"
}

@test "README 升級流程先查服務，兩次重開都由 precheck 把關" {
    section=$(sed -n '/^### 升級 Ubuntu 版本$/,/^### 管理帳號/p' "${S%/*}/README.md")
    [[ $section == *"systemctl is-active onboard-release-upgrade"*"release-upgrade.sh status"*"release-upgrade.sh finish"* ]]
    [[ $section == *'precheck --stage update && sudo reboot'*LDAP_ACCOUNT=*$'precheck --ldap-user "$LDAP_ACCOUNT" && sudo reboot'* ]]
    [[ $section == *"backup --force"*sudo*暫時不能用*不要重開機*不要執行*upgrade.log*"/var/log/dist-upgrade/"*第三方來源*自行恢復*預設隱藏*"30 秒"* ]]
}

@test "precheck 以 GRUB 第一個項目為預設核心，不看 vmlinuz 連結" {
    baseline
    touch "$R/boot/vmlinuz-5.0"
    ln -sf vmlinuz-5.0 "$R/boot/vmlinuz"
    invoke precheck
    [ "$status" -eq 0 ]
    [[ $output == *"預設核心檔案 6.8"* ]]
    echo 'linux /boot/vmlinuz-9.9 root=UUID=x ro' > "$R/boot/grub/grub.cfg"
    invoke precheck
    [ "$status" -eq 1 ]
    [[ $output == *"NG   預設核心檔案"* ]]
}

@test "abort 拒絕執行中的服務，停止後才還原設定" {
    mkdir -p "${cfg%/*}"
    touch "$cfg"
    stub systemctl
    invoke abort
    [ "$status" -eq 1 ]
    [ -f "$cfg" ]
    stub systemctl 'exit 3'
    invoke abort
    [ "$status" -eq 1 ]
    [ -f "$cfg" ]
    for state in inactive failed unknown; do
        touch "$cfg"
        stub systemctl "if [[ \$1 == is-active ]]; then echo $state; exit 3; fi"
        invoke abort
        [ "$status" -eq 0 ]
        [ ! -e "$cfg" ]
    done
    invoke wait-apt
    [ "$status" -eq 0 ]
    calls | grep '^lslocks '
}

@test "真實 check 的 NG 標籤符合自動升級 checks" {
    stub dpkg 'echo broken'
    stub apt-get 'echo "Inst test"'
    stub loginctl 'exit 1'
    stub docker 'echo extra'
    echo libc6 > "$R/run/reboot-required.pkgs"
    invoke check
    [ "$status" -eq 1 ]
    for label in '沒有待更新套件' '請先重開機' '沒有其他使用者互動登入' '沒有額外的 rootful 容器' 'dpkg --audit 無輸出' "$R/run/user/1001/docker.sock 沒有執行中的容器"; do
        grep -Fx "  NG   $label" <<< "$output"
    done
    local auto=$D-auto
    mkdir -p "$auto/repo/onboard"
    cp "$S" "$auto/repo/onboard/"
    echo 26.04 > "$auto/target"
    echo running > "$auto/result"
    echo reboot1 > "$auto/phase"
    date +%s > "$auto/begin"
    run bash /repo/onboard/release-upgrade-auto.sh run
    [ "$status" -eq 1 ]
    grep '沒有其他使用者互動登入' "$auto/reason"
    grep '沒有額外的 rootful 容器' "$auto/reason"
    grep 'dpkg --audit 無輸出' "$auto/reason"
    if grep -E '沒有待更新套件|請先重開機' "$auto/reason"; then false; fi
}

sources_setup() {
    L=$R/etc/apt/sources.list.d
    Q=$D/apt-sources
    stub systemctl 'if [[ $1 == is-active ]]; then echo inactive; exit 3; fi'
    mkdir -p "$Q"
    echo noble > "$R/etc/apt/sources.list"
    echo noble > "$L/ubuntu.sources"
    cp -a "$R/etc/apt/sources.list" "$L" "$Q/"
    echo 24.04 > "$Q/version"
}

@test "start 前存下套件來源，來源已改就拒絕再啟動" {
    sources_setup
    rm -rf "$Q"
    stub systemctl 'case "$*" in "is-active --quiet"*) exit 3 ;; esac'
    invoke backup
    [ "$status" -eq 0 ]
    invoke start
    [ "$status" -eq 0 ]
    [ "$(cat "$Q/version")" = 24.04 ]
    diff -r "$L" "$Q/sources.list.d"
    diff "$R/etc/apt/sources.list" "$Q/sources.list"
    invoke sources-ok
    [ "$status" -eq 0 ]
    touch "$L/ubuntu.sources.distUpgrade"
    invoke sources-ok
    [ "$status" -eq 0 ]
    echo resolute > "$L/ubuntu.sources"
    invoke sources-ok
    [ "$status" -eq 1 ]
    invoke start
    [ "$status" -eq 1 ]
    [[ $output == *放棄* ]]
    grep noble "$Q/sources.list.d/ubuntu.sources"
}

@test "abort 整組還原套件來源，換下的檔另存" {
    sources_setup
    : > "$L/ubuntu.sources.distUpgrade"
    echo resolute > "$L/ubuntu.sources"
    echo resolute > "$L/new.sources"
    rm "$R/etc/apt/sources.list"
    invoke abort
    [ "$status" -eq 0 ]
    [ "$(cat "$R/etc/apt/sources.list" "$L/ubuntu.sources")" = $'noble\nnoble' ]
    [ ! -e "$L/new.sources" ]
    grep resolute "$D"/apt-sources.aborted.*/sources.list.d/new.sources
    [ ! -e "$Q" ]
    calls | grep '^lslocks '
    [ "$(calls | grep -c '^apt-get update')" -eq 1 ]
}

@test "abort 更新清單失敗保留快照，可以重跑" {
    sources_setup
    mkdir -p "${cfg%/*}"
    touch "$cfg"
    echo resolute > "$L/ubuntu.sources"
    stub apt-get 'exit 100'
    for _ in 1 2; do
        invoke abort
        [ "$status" -eq 1 ]
        [[ $output == *"apt-get update"* ]]
        grep noble "$L/ubuntu.sources"
        [ -e "$Q/version" ]
        [ -e "$cfg" ]
    done
    stub apt-get
    invoke abort
    [ "$status" -eq 0 ]
    [ ! -e "$Q" ]
    [ ! -e "$cfg" ]
}

@test "已升級或快照不完整時不動套件來源" {
    sources_setup
    echo resolute > "$L/ubuntu.sources"
    echo 'VERSION_ID=26.04' > "$R/etc/os-release"
    invoke abort
    [ "$status" -eq 0 ]
    grep resolute "$L/ubuntu.sources"
    echo 'VERSION_ID=24.04' > "$R/etc/os-release"
    rm "$Q/version"
    invoke abort
    [ "$status" -eq 0 ]
    grep resolute "$L/ubuntu.sources"
    if calls | grep '^apt-get update'; then false; fi
}

@test "快照保存連結指到的內容，已有有效快照就不覆寫" {
    sources_setup
    rm -rf "$Q"
    mv "$L/ubuntu.sources" "$T/real.sources"
    ln -s "$T/real.sources" "$L/ubuntu.sources"
    stub systemctl 'case "$*" in "is-active --quiet"*) exit 3 ;; is-active*) echo inactive; exit 3 ;; esac'
    invoke backup
    invoke start
    [ "$status" -eq 0 ]
    echo first > "$Q/mark"
    invoke start
    [ "$status" -eq 0 ]
    [ -e "$Q/mark" ]
    echo resolute > "$T/real.sources"
    invoke sources-ok
    [ "$status" -eq 1 ]
    invoke abort
    [ "$status" -eq 0 ]
    grep noble "$L/ubuntu.sources"
}

@test "還原的來源落盤後才刪快照，刪除時先移除版本檔" {
    sources_setup
    export Q
    echo resolute > "$L/ubuntu.sources"
    stub sync 'if [[ $2 == */etc/apt && -e $Q/version ]]; then touch "$T/first"; fi
        if [[ $2 != */etc/apt && ! -e $Q/version && -d $Q/sources.list.d ]]; then touch "$T/second"; fi'
    invoke abort
    [ "$status" -eq 0 ]
    [ -e "$T/first" ]
    [ -e "$T/second" ]
    [ ! -e "$Q" ]
}
