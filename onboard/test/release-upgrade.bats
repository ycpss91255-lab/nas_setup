#!/usr/bin/env bats

load helper

S=/repo/onboard/release-upgrade.sh

setup() {
    common_setup
    export RU_ROOT="$T/root" SUDO_USER=admin
    R=$RU_ROOT
    D=$R/var/lib/onboard/release-upgrade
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
    echo vmlinuz-6.8 > "$R/boot/grub/grub.cfg"
    for tool in reboot shutdown systemd-run apt-get apt-mark dkms dpkg-query loginctl sshd visudo ufw netplan journalctl systemd-analyze grub-script-check; do
        stub "$tool"
    done
    stub do-release-upgrade 'echo 升級'
    stub dpkg $'if [[ $1 == --compare-versions ]]; then [[ $2 == 24.04 && $4 == 22.04 ]]; fi'
    stub df 'echo 10737418240'
    stub docker $'if [[ $1 == inspect ]]; then exit 1; elif [[ $1 == ps ]]; then echo nas-node-exporter; echo nas-gpu-exporter; fi'
    stub systemctl 'case "$*" in
        get-default) echo multi-user.target ;;
        "is-active --quiet onboard-release-upgrade") exit 3 ;;
        "is-active --quiet apt-daily-upgrade.timer") exit 3 ;;
    esac'
    stub pgrep 'exit 1'
    stub lslocks
    stub mountpoint 'exit 1'
    stub uname 'echo 6.8'
    stub udevadm 'echo ID_NET_NAME_PATH=eth0'
    stub ip 'echo default via 1.2.3.4 dev eth0'
    stub nmcli 'echo "100 (已連線)"'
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

baseline() {
    mkdir -p "$D"
    echo 22.04 > "$D/version.before"
    echo 0 > "$D/upgrade.rc"
    echo 'eth0 aa device -' > "$D/nics.before"
    echo multi-user.target > "$D/target.before"
    touch "$D/uart.before"
}

@test "check 接受兩個 exporter、無互動登入與豁免帳號" {
    stub loginctl $'if [[ $1 == list-sessions ]]; then printf "1 1000 admin\\n2 65534 nobody\\n3 999 sys\\n4 1001 test\\n"; elif [[ $2 != 4 ]]; then echo TTY=tty1; fi'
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
    for f in "$D"/*.before; do [ "$(cat "$f")" = 原本 ]; done
    bash "$S" backup --force
    for f in "$D"/*.before; do [ "$(cat "$f")" != 原本 ]; done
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
    cfg=$R/etc/update-manager/release-upgrades.d/99-onboard.cfg
    apt=$R/etc/apt/apt.conf.d/99zzz-onboard-release-upgrade
    diff - "$cfg" <<'CONF'
[Distro]
RemoveObsoletes=no
PurgeObsoletes=no
[NonInteractive]
RealReboot=no
TerminalTimeout=2400
CONF
    grep -F 'DPkg::Options' "$apt"
    grep -F -- '--force-confdef' "$apt"
    grep -F -- '--force-confold' "$apt"
    [ ! -e "$D/upgrade.rc" ]
    [ "$(stat -c %a "$D/release-upgrade.sh")" = 700 ]
    [[ $(calls) == *"systemd-run --unit=onboard-release-upgrade --collect --property=Type=exec $D/release-upgrade.sh run"* ]]
    stub dpkg-query 'echo install ok installed'
    stub docker-engine.sh
    bash "$S" finish --repo "$T/bin"
    [ ! -e "$cfg" ]
    [ ! -e "$apt" ]
    [[ $(calls) == *"systemctl start apt-daily.timer"* ]]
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
