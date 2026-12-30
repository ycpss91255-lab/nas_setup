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
    stub systemctl 'case "$1" in get-default) cat "$T/target" ;; set-default) echo "$2" > "$T/target" ;; esac'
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
    ! grep -Eq '^remove-snap,(desktop-security-center|prompting-client)$' "$csv" || false
    for name in 'libcufft*' 'libcufile*' 'libcurand*' 'libcusolver*' 'libcusparse*' 'libnpp*' 'libnvjitlink*' 'libnvfatbin*' 'libnvjpeg*' \
                openssh-server 'sssd*' 'docker*' 'nvidia-*' 'nvidia-l4t-*' 'cuda*' auditd rsyslog network-manager netplan.io; do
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
    [ "$(calls | grep '^snap remove ')" = 'snap remove firefox' ]
    ! calls | grep -q '^apt-mark ' || false
    [ ! -e /var/lib/server-mode/removed.csv ]
}

@test "server-mode:模擬與正式 purge 都用 --autoremove 和相同套件" {
    run s here
    [ "$status" -eq 0 ]
    [ "$(calls | grep '^apt-get ' | sed 's/ -o DPkg::Lock::Timeout=120//')" = 'apt-get -s purge --autoremove ubuntu-desktop gdm3 gnome-mines
apt-get purge -y --autoremove ubuntu-desktop gdm3 gnome-mines' ]
}

@test "server-mode:沒有要移除的套件與 snap 時只改開機目標" {
    echo 'nautilus deinstall ok config-files' > "$T/dpkg"
    echo 'Name Version' > "$T/snaps"
    run s here
    [ "$status" -eq 0 ]
    [ "$(cat "$T/target")" = multi-user.target ]
    ! calls | grep -Eq '^apt-get |^snap remove ' || false
}

no_changes() {
    ! calls | grep -Eq '^apt-mark |^systemctl set-default |^snap remove ' || false
    ! calls | grep '^apt-get ' | grep -vq ' -s ' || false
    [ ! -e /var/lib/server-mode/removed.csv ]
}

@test "server-mode:模擬出現 Remv 保留套件時中止,什麼都不改" {
    printf 'Purg gdm3 [1]\nRemv nvidia-driver-550 [1]\n' > "$T/sim"
    run s here
    [ "$status" -ne 0 ]
    [[ "$output" == *"nvidia-driver-550"* ]]
    no_changes
}

@test "server-mode:autoremove 會帶走的保留套件加上 + 留下,模擬與正式指令相同" {
    printf 'network-manager install ok installed\n' >> "$T/dpkg"
    stub apt-get '[ "$1" = -s ] && [[ " $* " != *" network-manager+ "* ]] && echo "Purg network-manager [1]"; exit 0'
    run s here
    [ "$status" -eq 0 ]
    [ "$(calls | grep '^apt-get ' | sed 's/ -o DPkg::Lock::Timeout=120//')" = 'apt-get -s purge --autoremove ubuntu-desktop gdm3 gnome-mines
apt-get -s purge --autoremove ubuntu-desktop gdm3 gnome-mines network-manager+
apt-get purge -y --autoremove ubuntu-desktop gdm3 gnome-mines network-manager+' ]
    ! calls | grep -q '^apt-mark ' || false
}

@test "server-mode:模擬出現 Purg libcufft 時中止,什麼都不改" {
    echo 'Purg libcufft-13-1 [1]' > "$T/sim"
    run s here
    [ "$status" -ne 0 ]
    calls | grep -q '^apt-get -s purge '
    no_changes
}

@test "server-mode:snap list 失敗時 here 中止" {
    stub snap 'exit 1'
    run s here
    [ "$status" -ne 0 ]
    calls | grep -q '^snap list'
    no_changes
}

@test "server-mode:snap list 失敗時 check 回報問題" {
    stub snap 'exit 1'
    echo multi-user.target > "$T/target"
    : > "$T/dpkg"
    run s check
    [ "$status" -ne 0 ]
    [[ "$output" == *snap* ]]
}

@test "server-mode:hold 的 gdm3 讓 check 失敗" {
    echo multi-user.target > "$T/target"
    echo 'Name Version' > "$T/snaps"
    echo 'gdm3 hold ok installed' > "$T/dpkg"
    run s check
    [ "$status" -ne 0 ]
    [[ "$output" == *gdm3* ]]
}

@test "server-mode:here 也移除 hold 的 gdm3" {
    echo 'gdm3 hold ok installed' > "$T/dpkg"
    run s here
    [ "$status" -eq 0 ]
    calls | grep -q '^apt-get .*purge -y --autoremove gdm3$'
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

@test "server-mode:remove 只更新套件清單、安裝 restore-default 並設回 graphical.target" {
    mkdir -p /var/lib/server-mode
    printf 'apt,ubuntu-desktop\nsnap,firefox\n' > /var/lib/server-mode/removed.csv
    run s remove
    [ "$status" -eq 0 ]
    [ "$(calls | sed 's/ -o DPkg::Lock::Timeout=120//')" = 'apt-get update
apt-get install -y ubuntu-desktop-minimal gdm3
systemctl set-default graphical.target' ]
}

@test "server-mode:here 後 check 通過,remove 恢復圖形桌面開機" {
    run s here
    [ "$status" -eq 0 ]
    [ "$(cat "$T/target")" = multi-user.target ]
    echo 'openssh-server install ok installed' > "$T/dpkg"
    printf 'Name Version\ncore22 1\n' > "$T/snaps"
    run s check
    [ "$status" -eq 0 ]
    : > "$T/log/calls"
    run s remove
    [ "$status" -eq 0 ]
    calls | grep -q '^apt-get .*install -y ubuntu-desktop-minimal gdm3$'
    ! calls | grep -q '^snap install ' || false
    [ "$(cat "$T/target")" = graphical.target ]
}
