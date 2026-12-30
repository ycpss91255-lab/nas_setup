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
    [ -f /repo/onboard/server-mode.sh ]
    ! grep -q 'gnome-mines\|thunderbird\|ubuntu-desktop' /repo/onboard/server-mode.sh || false
    grep -q '^remove-apt,ubuntu-desktop$' /repo/onboard/server-mode.csv
}

@test "server-mode:csv 包含必刪的桌面套件與 snap,保留伺服器套件" {
    local csv=/repo/onboard/server-mode.csv name patterns
    for name in ubuntu-desktop ubuntu-desktop-minimal gdm3 gnome-mines aisleriot gnome-sudoku gnome-mahjongg \
                thunderbird rhythmbox shotwell cheese remmina; do
        grep -Fxq "remove-apt,$name" "$csv"
    done
    grep -q '^remove-apt,libreoffice-' "$csv"
    grep -q '^remove-apt,transmission' "$csv"
    for name in firefox firmware-updater snap-store; do
        grep -Fxq "remove-snap,$name" "$csv"
    done
    for name in openssh-server 'sssd*' 'docker*' 'nvidia-*' 'nvidia-l4t-*' 'cuda*' auditd rsyslog network-manager netplan.io; do
        grep -Fxq "keep,$name" "$csv"
    done
    patterns="$(sed -n 's/^keep,//p' "$csv" | paste -sd '|')"
    for name in nvidia-l4t-core cuda-toolkit-12-6 sssd docker-ce libnvidia-gl-550:i386; do
        [[ "${name%%:*}" == @($patterns) ]]
    done
    [[ gdm3 != @($patterns) ]]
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

@test "server-mode:here 先模擬再標成手動安裝" {
    run s here
    [ "$status" -eq 0 ]
    calls | awk '/^apt-get -s / {sim=NR} /^apt-mark manual / && !mark {mark=NR} END {exit !(sim && sim < mark)}'
}

@test "server-mode:apt-mark manual 保留套件的架構後綴" {
    printf 'libnvidia-gl-550:i386 install ok installed\n' >> "$T/dpkg"
    run s here
    [ "$status" -eq 0 ]
    calls | grep -E '^apt-mark manual ' | grep -Eq ' libnvidia-gl-550:i386( |$)'
    calls | grep '^dpkg-query ' | grep -Fq '${binary:Package}'
}

@test "server-mode:模擬會移除保留套件時停下,什麼都不改" {
    printf 'Purg gdm3 [1]\nPurg nvidia-driver-550 [1]\n' > "$T/sim"
    run s here
    [ "$status" -ne 0 ]
    [[ "$output" == *"nvidia-driver-550"* ]]
    ! calls | grep -q '^apt-mark ' || false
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

@test "server-mode:snap list 失敗時仍可預覽" {
    stub snap 'exit 1'
    run s here --dry-run
    [ "$status" -eq 0 ]
    calls | grep -q '^snap list'
    calls | grep -q '^apt-get -s purge'
}

@test "server-mode:snap list 失敗時 check 仍依開機目標與 apt 套件判斷" {
    stub snap 'exit 1'
    echo multi-user.target > "$T/target"
    : > "$T/dpkg"
    run s check
    [ "$status" -eq 0 ]
    calls | grep -q '^snap list'
    echo 'gdm3 install ok installed' > "$T/dpkg"
    run s check
    [ "$status" -ne 0 ]
    [[ "$output" == *gdm3* ]]
}

@test "server-mode:check 在 multi-user.target 仍有 gdm3 時失敗並列出套件" {
    echo multi-user.target > "$T/target"
    echo 'Name Version' > "$T/snaps"
    echo 'gdm3:amd64 install ok installed' > "$T/dpkg"
    run s check
    [ "$status" -ne 0 ]
    [[ "$output" == *gdm3* ]]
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

@test "server-mode:remove 只有 snap 記錄時先更新再安裝預設桌面與 gdm3" {
    mkdir -p /var/lib/server-mode
    echo 'snap,firefox' > /var/lib/server-mode/removed.csv
    run s remove
    [ "$status" -eq 0 ]
    calls | awk '/^apt-get .*update$/ {update=NR} /^apt-get .*install -y / && !install {install=NR} END {exit !(update && update < install)}'
    calls | grep '^apt-get .*install -y ' | grep -E ' ubuntu-desktop-minimal( |$)' | grep -Eq ' gdm3( |$)'
}

@test "server-mode:remove 沒有記錄時重裝 ubuntu-desktop-minimal" {
    run s remove
    [ "$status" -eq 0 ]
    calls | grep 'apt-get .*install -y' | grep -q 'ubuntu-desktop-minimal'
    calls | grep -q 'systemctl set-default graphical.target'
}
