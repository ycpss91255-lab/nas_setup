#!/usr/bin/env bats

load helper

setup() {
    common_setup
    export REBOOT_ROOT="$T/root"
    D="$REBOOT_ROOT"
    mkdir -p "$D"/{run,boot,etc/default/grub.d,sys/bus/pci/devices/01,proc/driver/nvidia}
    touch "$D/run/reboot-required" "$D/boot/vmlinuz-6.9.0-9-generic" "$D/boot/vmlinuz-6.10.0-10-generic"
    : > "$T/sessions"
    stub loginctl 'case "$*" in
        "list-sessions --no-legend --no-pager") cut -d" " -f1-3 "$T/sessions" ;;
        "show-session $2 -p Name -p Class")
            while read -r id uid name class; do
                [ "$id" = "$2" ] || continue
                [ "$class" != gone ] || exit 1
                printf "Class=%s\nName=%s\n" "${class:-user}" "$name"
                exit 0
            done < "$T/sessions"
            exit 1 ;;
        *) exit 1 ;;
    esac'
    stub dpkg-query 'exit 1'
    stub modinfo 'exit 1'
    stub systemd-run
    stub systemctl 'exit 1'
    setup_done
}
teardown() { common_teardown; }
rb() { bash /repo/onboard/reboot.sh "$@"; }
scheduled() { grep -qx 'systemd-run --on-active=5 --timer-property=AccuracySec=100ms systemctl reboot' "$T/log/calls"; }
no_reboot() { [[ "$(calls)" != *systemd-run* && "$(calls)" != *"systemctl reboot"* ]]; }
driver() {
    stub dpkg-query 'case "$*" in
        *db:Status-Abbrev*) echo "ii  nvidia-driver-550" ;;
        *Status*) echo "install ok installed" ;;
        *) echo nvidia-driver-550 ;;
    esac'
}
gpu() {
    echo 0x10de > "$D/sys/bus/pci/devices/01/vendor"
    echo 0x030200 > "$D/sys/bus/pci/devices/01/class"
}

@test "reboot:沒有待重開標記時 check 和 auto 都回 0" {
    rm "$D/run/reboot-required"
    run rb check
    [ "$status" -eq 0 ]
    [[ "$output" == *重開* ]]
    run rb here --mode auto
    [ "$status" -eq 0 ]
    [ "${#lines[@]}" -eq 1 ]
    no_reboot
}

@test "reboot:check 列出待重開原因及所有套件，沒有套件檔仍回 1" {
    run rb check
    [ "$status" -eq 1 ]
    [[ "$output" == *重開* ]]
    printf 'linux-image-generic\nlibc6\n' > "$D/run/reboot-required.pkgs"
    run rb check
    [ "$status" -eq 1 ]
    [[ "$output" == *linux-image-generic* && "$output" == *libc6* ]]
    no_reboot
}

@test "reboot:manual 只有後續需要尚未載入的 NVIDIA 顯示卡時回 4" {
    gpu
    run rb here --mode manual
    [ "$status" -eq 0 ]
    [[ "$output" == *這台還需要重開機* ]]
    run rb here --mode manual --gpu
    [ "$status" -eq 4 ]
    touch "$D/proc/driver/nvidia/version"
    run rb here --mode manual --gpu
    [ "$status" -eq 0 ]
    rm "$D/proc/driver/nvidia/version"
    touch "$D/etc/nv_tegra_release"
    run rb here --mode manual --gpu
    [ "$status" -eq 0 ]
    rm "$D/etc/nv_tegra_release"
    echo 0x040300 > "$D/sys/bus/pci/devices/01/class"
    run rb here --mode manual --gpu
    [ "$status" -eq 0 ]
    no_reboot
}

@test "reboot:auto 略過 gdm-greeter、manager 和已結束的 session" {
    printf 'c1 60578 gdm-greeter greeter\n2 1001 alice manager\n3 1002 bob gone\n' > "$T/sessions"
    run rb here --mode auto
    [ "$status" -eq 5 ]
    [ "$(calls | grep -c '^loginctl show-session ')" -eq 3 ]
}

@test "reboot:auto 只列出未獲允許的 user 和 user-early 帳號" {
    printf '1 999 alice user\n2 1001 bob user-early\n3 1002 carol manager\n4 0 root user\n5 1003 installer user-early\n' > "$T/sessions"
    run rb here --mode auto --allow-users installer
    [ "$status" -eq 0 ]
    [[ "$output" == *"(alice,bob)"* ]]
    no_reboot
}

@test "reboot:list-sessions 失敗時停止" {
    stub loginctl 'exit 1'
    run rb here --mode auto
    [ "$status" -eq 1 ]
    no_reboot
}

@test "reboot:auto 用 100ms 精度排定 5 秒後重開" {
    run rb here --mode auto
    [ "$status" -eq 5 ]
    scheduled
}

@test "reboot:auto 只剩允許的帳號、root 和系統帳號時排定重開並回 5" {
    printf '1 0 root\n2 120 gdm greeter\n3 999 daemon manager\n4 1000 installer\n5 1001 opsadmin\n' > "$T/sessions"
    run rb here --mode auto --allow-users opsadmin,installer
    [ "$status" -eq 5 ]
    scheduled
}

@test "reboot:auto 有其他人登入時列出帳號並依 manual 判斷 GPU" {
    printf '1 1000 alice\n2 1001 bob\n3 1002 opsadmin\n' > "$T/sessions"
    run rb here --mode auto --allow-users opsadmin
    [ "$status" -eq 0 ]
    [[ "$output" == *alice* && "$output" == *bob* && "$output" == *這台還需要重開機* ]]
    gpu
    run rb here --mode auto --allow-users opsadmin --gpu
    [ "$status" -eq 4 ]
    [[ "$output" == *alice* && "$output" == *bob* ]]
    no_reboot
}

@test "reboot:預設選版本最高的核心，缺 NVIDIA 模組時兩種模式都停止" {
    driver
    echo GRUB_DEFAULT=0 > "$D/etc/default/grub"
    for mode in auto manual; do
        run rb here --mode "$mode"
        [ "$status" -eq 1 ]
        [[ "$output" == *GPU* && "$output" == *重開* ]]
    done
    grep -qx 'modinfo -k 6.10.0-10-generic -F version nvidia' "$T/log/calls"
    no_reboot
}

@test "reboot:依最後生效的 GRUB_DEFAULT 選取 vmlinuz 和 gnulinux 核心" {
    driver
    stub modinfo 'echo 550.1'
    echo 'GRUB_DEFAULT="vmlinuz-6.9.0-9-generic"' > "$D/etc/default/grub"
    run rb here --mode auto
    [ "$status" -eq 5 ]
    grep -qx 'modinfo -k 6.9.0-9-generic -F version nvidia' "$T/log/calls"
    scheduled
    echo GRUB_DEFAULT=0 > "$D/etc/default/grub.d/10-default.cfg"
    echo 'GRUB_DEFAULT="gnulinux-advanced-uuid>gnulinux-6.8.0-42-generic-advanced-uuid"' > "$D/etc/default/grub.d/90-local.cfg"
    touch "$D/boot/vmlinuz-6.8.0-42-generic"
    stub modinfo 'exit 1'
    : > "$T/log/calls"
    run rb here --mode auto
    [ "$status" -eq 1 ]
    grep -qx 'modinfo -k 6.8.0-42-generic -F version nvidia' "$T/log/calls"
    no_reboot
}

@test "共用 next_kernel 預設取最新版，GRUB 指定時優先" {
    ROOT="$D"
    source /repo/gpu/next-kernel.sh
    [ "$(next_kernel)" = 6.10.0-10-generic ]
    echo 'GRUB_DEFAULT="vmlinuz-6.9.0-9-generic"' > "$D/etc/default/grub.d/99-local.cfg"
    [ "$(next_kernel)" = 6.9.0-9-generic ]
}
