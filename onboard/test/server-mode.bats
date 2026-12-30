#!/usr/bin/env bats

load helper

setup() {
    common_setup
    rm -rf /var/lib/server-mode
    printf 'ubuntu-desktop install ok installed\ngdm3 install ok installed\ngnome-mines install ok installed\nopenssh-server install ok installed\nnautilus deinstall ok config-files\n' > "$T/dpkg"
    printf 'Name Version Rev Tracking Publisher Notes\nfirefox 1 1 latest/stable x -\ncore22 1 1 latest/stable x base\n' > "$T/snaps"
    : > "$T/sim"
    echo graphical.target > "$T/target"
    stub dpkg-query "cat $T/dpkg"
    stub snap "[ \"\$1\" = list ] && cat $T/snaps; exit 0"
    stub apt-get "[ \"\$1\" = -s ] && cat $T/sim; exit 0"
    stub apt-mark
    stub systemctl "[ \"\$1\" = get-default ] && cat $T/target; exit 0"
    setup_done
}
teardown() { setup_ok || return 0; rm -rf /var/lib/server-mode; common_teardown; }
s() { bash /repo/onboard/server-mode.sh "$@"; }

@test "server-mode:套件清單從 csv 讀,腳本沒有寫死套件名稱" {
    ! grep -q 'gnome-mines\|thunderbird\|ubuntu-desktop' /repo/onboard/server-mode.sh || false
    grep -q '^remove-apt,ubuntu-desktop$' /repo/onboard/server-mode.csv
}

@test "server-mode:here 移除清單上有裝的套件與 snap,設成 multi-user.target" {
    run s here
    [ "$status" -eq 0 ]
    calls | grep -q 'systemctl set-default multi-user.target'
    calls | grep 'apt-get .*purge -y' | grep -q 'ubuntu-desktop gdm3 gnome-mines'
    ! calls | grep 'apt-get .*purge -y' | grep -q 'nautilus\|thunderbird' || false
    calls | grep -q 'apt-get .*autoremove --purge -y'
    calls | grep -q 'snap remove --purge firefox'
    ! calls | grep -q 'snap remove --purge core22' || false
    grep -qx 'apt,ubuntu-desktop' /var/lib/server-mode/removed.csv
    grep -qx 'snap,firefox' /var/lib/server-mode/removed.csv
}

@test "server-mode:保留套件標成手動安裝,避免 autoremove" {
    run s here
    [ "$status" -eq 0 ]
    calls | grep -q 'apt-mark manual openssh-server'
}

@test "server-mode:模擬會移除保留套件時停下,什麼都不改" {
    printf 'Remv gdm3 [1]\nRemv nvidia-driver-550 [1]\n' > "$T/sim"
    run s here
    [ "$status" -ne 0 ]
    [[ "$output" == *"nvidia-driver-550"* ]]
    ! calls | grep 'apt-get' | grep -q 'purge -y' || false
    ! calls | grep -q 'set-default' || false
    ! calls | grep -q 'snap remove' || false
}

@test "server-mode:--dry-run 不改任何東西" {
    run s here --dry-run
    [ "$status" -eq 0 ]
    ! calls | grep 'apt-get' | grep -q 'purge -y' || false
    ! calls | grep -q 'set-default\|snap remove\|apt-mark' || false
    [ ! -e /var/lib/server-mode/removed.csv ]
}

@test "server-mode:check 有桌面時失敗,純 server 時成功" {
    run s check
    [ "$status" -ne 0 ]
    [[ "$output" == *"graphical.target"* ]]
    echo multi-user.target > "$T/target"
    printf 'openssh-server install ok installed\n' > "$T/dpkg"
    printf 'Name Version\ncore22 1\n' > "$T/snaps"
    run s check
    [ "$status" -eq 0 ]
}

@test "server-mode:remove 重裝記錄的套件並設回 graphical.target" {
    mkdir -p /var/lib/server-mode
    printf 'apt,ubuntu-desktop\napt,gdm3\nsnap,firefox\n' > /var/lib/server-mode/removed.csv
    run s remove
    [ "$status" -eq 0 ]
    calls | grep 'apt-get .*install -y' | grep -q 'ubuntu-desktop gdm3'
    calls | grep -q 'snap install firefox'
    calls | grep -q 'systemctl set-default graphical.target'
}

@test "server-mode:remove 沒有記錄時重裝 ubuntu-desktop-minimal" {
    run s remove
    [ "$status" -eq 0 ]
    calls | grep 'apt-get .*install -y' | grep -q 'ubuntu-desktop-minimal'
    calls | grep -q 'systemctl set-default graphical.target'
}
