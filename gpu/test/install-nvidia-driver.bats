#!/usr/bin/env bats

load helper
load packages

setup() {
    package_setup
    SCRIPT=/repo/gpu/install-nvidia-driver.sh
    state="$R/var/lib/onboard/nvidia-driver"
    driver=nvidia-driver-595-open
    modules=linux-modules-nvidia-595-open-generic
    echo linux-image-generic > "$T/installed"
    touch "$R/boot/vmlinuz-6.8.0-9-generic" "$R/boot/vmlinuz-6.8.0-10-generic"
    stub modinfo 'echo 595.45.01'
    stub nvidia-smi 'echo "GPU 0: NVIDIA"'
}
teardown() { common_teardown; }
install_driver() { bash "$SCRIPT" here --branch 595 "$@"; }
loaded() { echo "NVRM version: NVIDIA UNIX Open Kernel Module for x86_64  595.45.01  Release Build" > "$R/proc/driver/nvidia/version"; }
check_ng() {
    run bash "$SCRIPT" check
    [ "$status" -eq 1 ]
    grep -q '^  NG   ' <<< "$output"
}

@test "驅動在 Jetson 和 DGX 略過套件操作" {
    vendor_images --branch 595 --require-gpu
}

@test "驅動忽略音效卡和其他廠牌，指定 --require-gpu 才擋下錯誤類別" {
    no_display --branch 595
    run install_driver --require-gpu
    [ "$status" -eq 1 ]
    [[ "$output" == *類別* ]]
    refute_calls '^apt'
}

@test "既有驅動不換分支也不改 hold，仍檢查下次開機核心" {
    for pkg in nvidia-driver-550 nvidia-headless-550-open nvidia-dkms-550; do
        echo "$pkg" > "$T/installed"
        run install_driver
        [ "$status" -eq 0 ]
        [[ "$output" == *550* && "$output" == *595* ]]
    done
    echo "$driver" > "$T/installed"
    run install_driver
    [ "$status" -eq 0 ]
    : > "$T/installed"
    loaded
    run install_driver
    [ "$status" -eq 0 ]
    stub modinfo 'exit 1'
    run install_driver
    [ "$status" -eq 1 ]
    calls | grep -q '^modinfo .*6.8.0-10-generic.*nvidia'
    refute_calls '^apt'
    [ ! -e "$state/holds" ]
}

@test "非 Ubuntu、非 x86_64 或找不到核心 meta 時停止" {
    echo ID=debian > "$R/etc/os-release"
    run install_driver
    [ "$status" -eq 1 ]
    [[ "$output" == *Ubuntu* ]]
    echo ID=ubuntu > "$R/etc/os-release"
    stub uname 'echo aarch64'
    run install_driver
    [ "$status" -eq 1 ]
    [[ "$output" == *aarch64* || "$output" == *x86_64* ]]
    stub uname 'echo x86_64'
    echo linux-image-6.8.0-9-generic > "$T/installed"
    run install_driver
    [ "$status" -eq 1 ]
    refute_calls '^apt-get'
}

@test "模擬安裝出現 DKMS 或移除套件就列出並停止" {
    for entry in 'Inst nvidia-dkms-595-open (595 Ubuntu)' 'Remv linux-tools-common [1]'; do
        echo "$entry" > "$T/simulation"
        run install_driver
        [ "$status" -eq 1 ]
        [[ "$output" == *"$(cut -d' ' -f2 <<< "$entry")"* ]]
    done
    [ "$(calls | grep -c '^apt-get .*install ')" -eq 2 ]
    [ "$(calls | grep '^apt-get ' | grep -c ' -s ')" -eq 2 ]
    refute_calls '^apt-mark hold'
}

@test "選最新 HWE，先模擬再安裝，核心與同分支模組一起 hold" {
    suffix=generic-hwe-24.04
    printf '%s\n' linux-image-generic-hwe-22.04 "linux-image-$suffix" "linux-$suffix" \
        libnvidia-compute-595 nvidia-utils-595 xserver-xorg-video-nvidia-595 libnvidia-compute-550 >> "$T/installed"
    echo nvidia-utils-595 > "$T/holds"
    run install_driver
    [ "$status" -eq 0 ]
    mapfile -t apt < <(calls | grep '^apt-get ')
    [ "${#apt[@]}" -eq 3 ]
    [[ "${apt[0]}" == *update* && "${apt[1]}" == *" -s "* && "${apt[2]}" != *" -s "* ]]
    for line in "${apt[@]:1}"; do
        [[ "$line" == *" install "* && "$line" == *--no-install-recommends* ]]
        for p in "$driver" "$modules-hwe-24.04" "linux-image-$suffix" "linux-headers-$suffix"; do
            [[ " $line " == *" $p "* ]]
        done
    done
    for p in "$driver" "$modules-hwe-24.04" "linux-image-$suffix" "linux-headers-$suffix" "linux-$suffix" libnvidia-compute-595 xserver-xorg-video-nvidia-595; do
        grep -Fxq "$p" "$T/holds"
        grep -Fxq "$p" "$state/holds"
    done
    ! grep -Eq '550|nvidia-utils-595' "$state/holds" || false
    ! grep -q 550 "$T/holds" || false
    [ -e "$R/run/reboot-required" ]
    grep -Fxq "$driver" "$R/run/reboot-required.pkgs"
    : > "$T/log/calls"
    run install_driver
    [ "$status" -eq 0 ]
    refute_calls '^apt-get|^apt-mark hold'
    [ "$(grep -Fxc "$driver" "$R/run/reboot-required.pkgs")" -eq 1 ]
}

@test "下次開機缺模組時停止，重跑接續同分支未完成的安裝" {
    stub modinfo 'exit 1'
    run install_driver
    [ "$status" -eq 1 ]
    grep -Fxq "$driver" "$T/installed"
    [ -e "$state/installing" ] || grep -rq installing "$state"
    refute_calls '^apt-mark hold'
    [ ! -e "$R/run/reboot-required" ]
    stub modinfo 'echo 595.45.01'
    run install_driver
    [ "$status" -eq 0 ]
    grep -Fxq "$modules" "$state/holds"
    grep -Fxq linux-image-generic "$state/holds"
}

@test "驅動檢查會比對執行中版本、下次核心與 nvidia-smi" {
    loaded
    run bash "$SCRIPT" check
    [ "$status" -eq 0 ]
    grep -q '^  OK   ' <<< "$output"
    calls | grep -qx 'nvidia-smi -L'
    stub modinfo 'case "$*" in *6.8.0-10-generic*) exit 1 ;; *) echo 595.45.01 ;; esac'
    check_ng
    stub modinfo 'case "$*" in *6.8.0-10-generic*) echo 595.45.01 ;; *) echo 550.10 ;; esac'
    check_ng
    stub modinfo 'echo 595.45.01'
    stub nvidia-smi 'exit 1'
    check_ng
}

@test "核心與模組 meta 單邊 hold 才報錯，略過版本套件和 DKMS" {
    loaded
    echo "$modules" >> "$T/installed"
    for p in "$modules" linux-image-generic; do
        echo "$p" > "$T/holds"
        check_ng
    done
    echo "$modules" >> "$T/holds"
    run bash "$SCRIPT" check
    [ "$status" -eq 0 ]
    : > "$T/holds"
    run bash "$SCRIPT" check
    [ "$status" -eq 0 ]
    echo linux-image-generic > "$T/holds"
    echo nvidia-dkms-595-open >> "$T/installed"
    run bash "$SCRIPT" check
    [ "$status" -eq 0 ]
    printf '%s\n' linux-image-generic linux-modules-nvidia-595-open-6.8.0-9-generic > "$T/installed"
    run bash "$SCRIPT" check
    [ "$status" -eq 0 ]
}

@test "移除只解除新增的 hold 並移除自裝驅動，保留核心" {
    echo "$driver" >> "$T/installed"
    run bash "$SCRIPT" remove
    [ "$status" -ne 0 ]
    echo linux-image-generic > "$T/installed"
    refute_calls '^apt-get|^apt-mark unhold'
    echo linux-image-generic > "$T/holds"
    run install_driver
    [ "$status" -eq 0 ]
    : > "$T/log/calls"
    run bash "$SCRIPT" remove
    [ "$status" -eq 0 ]
    calls | grep '^apt-mark unhold ' | grep -w "$modules"
    calls | grep '^apt-mark unhold ' | grep -w linux-headers-generic
    refute_calls '^apt-mark unhold .*linux-image-generic'
    calls | grep -E '^apt-get .*(remove|purge) ' | grep -w "$driver"
    calls | grep -E '^apt-get .*(remove|purge) ' | grep -w "$modules"
    refute_calls '^apt-get .*linux-(image|headers|generic)'
}

@test "模擬移除含額外 Purg 時不解鎖也不移除" {
    install_driver
    echo 'Purg unrelated [1]' > "$T/simulation"
    run bash "$SCRIPT" remove
    [ "$status" -ne 0 ]
    [[ "$output" == *unrelated* ]]
    refute_calls '^apt-mark unhold|^apt-get -y remove'
}

@test "移除失敗保留 holds，重試成功才刪除" {
    install_driver
    cp "$state/holds" "$T/original"
    stub apt-get '[[ "$1" = -s || -f "$T/retry" ]]'
    run bash "$SCRIPT" remove
    [ "$status" -ne 0 ]
    cmp "$T/original" "$state/holds"
    touch "$T/retry"
    run bash "$SCRIPT" remove
    [ "$status" -eq 0 ]
    [ ! -e "$state/holds" ]
}
