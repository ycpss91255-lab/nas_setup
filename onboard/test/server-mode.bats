#!/usr/bin/env bats

load helper

setup() {
    common_setup
    export KEEP_FILE=/etc/apt/apt.conf.d/90-server-mode-keep
    rm -f "$KEEP_FILE"
    printf 'ubuntu-desktop install ok installed\ngdm3 install ok installed\ngnome-mines install ok installed\nopenssh-server install ok installed\nnautilus deinstall ok config-files\n' > "$T/dpkg"
    printf 'Name Version Rev Tracking Publisher Notes\nfirefox 1 1 latest/stable x -\ncore22 1 1 latest/stable x base\n' > "$T/snaps"
    echo graphical.target > "$T/target"
    stub dpkg-query "cat $T/dpkg"
    stub snap 'case "$1" in
        list) cat "$T/snaps" ;;
        remove) sed -i "/^$2 /d" "$T/snaps" ;;
    esac'
    stub apt-get "$(cat <<'STUB'
set -eu
while [ "$1" = -o ]; do shift 2; done
case "$1" in
    -s)
        if [ -f "$T/sim" ]; then
            cat "$T/sim"
        else
            while [ "$1" != --autoremove ]; do shift; done
            shift
            printf 'Purg %s [1]\n' "$@"
        fi > "$T/plan"
        cat "$T/plan"
        exit "${SIM_STATUS:-0}"
        ;;
    purge)
        if [ -f "$KEEP_FILE" ]; then cp "$KEEP_FILE" "$T/keep-at-purge"; fi
        awk 'FILENAME == ARGV[1] {
            if ($1 == "Purg" || $1 == "Remv") removed[$2]=1
            next
        }
        !($1 in removed)' "$T/plan" "$T/dpkg" > "$T/remaining"
        mv "$T/remaining" "$T/dpkg"
        ;;
    install)
        shift 2
        printf '%s install ok installed\n' "$@" >> "$T/dpkg"
        ;;
    update) ;;
    *) exit 1 ;;
esac
STUB
)"
    stub apt-mark
    stub systemctl 'case "$1" in get-default) cat "$T/target" ;; set-default) echo "$2" > "$T/target" ;; esac'
    setup_done
}
teardown() { setup_ok || return 0; rm -f "$KEEP_FILE"; common_teardown; }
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
    for name in wpasupplicant ca-certificates nfs-common acl chrony systemd-timesyncd \
                'tensorrt*' 'libnvinfer*' 'libnvonnxparsers*' 'libnvparsers*' 'vpi*' 'deepstream-*'; do
        grep -Fxq "keep,$name" "$csv"
    done
    ! grep -Fxq 'keep,jetson-*' "$csv" || false
}

@test "server-mode:here 移除清單上有裝的套件與 snap,設成 multi-user.target" {
    run s here
    [ "$status" -eq 0 ]
    calls | grep -q 'systemctl set-default multi-user.target'
    [ "$(calls | grep '^snap remove ')" = 'snap remove firefox' ]
    ! calls | grep -q '^apt-mark ' || false
}

@test "server-mode:模擬與正式 purge 都只用 NeverAutoRemove 保留套件,正式 purge 前寫入設定" {
    local options='' regex packages='ubuntu-desktop gdm3 gnome-mines'
    while read -r regex; do
        options+=" -o APT::NeverAutoRemove::=$regex"
        printf 'APT::NeverAutoRemove:: "%s";\n' "$regex"
    done < <(sed -n '/^keep,/{s/^keep,/^/;s/\./[.]/g;s/\*/.*/g;s/$/$/;p;}' /repo/onboard/server-mode.csv) > "$T/expected"

    run s here
    [ "$status" -eq 0 ]
    [ "$(calls | grep '^apt-get ')" = "apt-get$options -s -y purge --autoremove $packages
apt-get -o DPkg::Lock::Timeout=120$options purge -y --autoremove $packages" ]
    for regex in '^nvidia-l4t-.*$' '^openssh-server$' '^netplan[.]io$'; do
        [ "$(calls | grep '^apt-get ' | grep -Fc -- " -o APT::NeverAutoRemove::=$regex ")" -eq 2 ]
    done
    ! calls | grep -Eq '^apt-mark |[+]($| )' || false
    grep -Fxq 'APT::NeverAutoRemove:: "^nvidia-l4t-.*$";' "$KEEP_FILE"
    diff -u "$T/expected" "$T/keep-at-purge"
    diff -u "$T/expected" "$KEEP_FILE"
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
    [ ! -e "$KEEP_FILE" ]
}

complete_plan() {
    printf 'Purg ubuntu-desktop [1]\nRemv gdm3 [1]\nPurg gnome-mines [1]\n' > "$T/sim"
}

reject_plan() {
    run s here
    [ "$status" -ne 0 ]
    no_changes
    [ "$(calls | grep '^apt-get ' | grep -c ' -s ')" -eq 1 ]
}

@test "server-mode:模擬出現 Remv 保留套件時中止,什麼都不改" {
    complete_plan
    echo 'Remv nvidia-driver-550 [1]' >> "$T/sim"
    reject_plan
    [[ "$output" == *"nvidia-driver-550"* ]]
}

@test "server-mode:模擬出現 Purg libcufft 時中止,什麼都不改" {
    complete_plan
    echo 'Purg libcufft-13-1 [1]' >> "$T/sim"
    reject_plan
}

@test "server-mode:模擬出現 Inst 升級 nvidia-driver-550 時中止" {
    complete_plan
    echo 'Inst nvidia-driver-550 [1] (2 Ubuntu:24.04 [amd64])' >> "$T/sim"
    reject_plan
}

@test "server-mode:模擬只新安裝替代套件時照常移除" {
    complete_plan
    echo 'Inst xterm (407-1ubuntu1 Ubuntu:24.04 [amd64])' >> "$T/sim"
    run s here
    [ "$status" -eq 0 ]
    calls | grep -q '^apt-get .* purge -y --autoremove ubuntu-desktop gdm3 gnome-mines$'
}

@test "server-mode:模擬沒有輸出時中止" {
    : > "$T/sim"
    reject_plan
}

@test "server-mode:模擬少移除一個要求的套件時中止" {
    printf 'Purg ubuntu-desktop [1]\nRemv gdm3 [1]\nPurg libfoo1 [1]\n' > "$T/sim"
    reject_plan
}

@test "server-mode:模擬輸出無法解析時中止" {
    echo 'The following packages will be REMOVED: ubuntu-desktop gdm3 gnome-mines' > "$T/sim"
    reject_plan
}

@test "server-mode:apt-get -s 回傳非零時即使清單完整也中止" {
    complete_plan
    export SIM_STATUS=100
    reject_plan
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

@test "server-mode:here 遇到 hold 的 gdm3 時中止並提示解除保留" {
    echo 'gdm3 hold ok installed' > "$T/dpkg"
    run s here
    [ "$status" -ne 0 ]
    no_changes
    [[ "$output" == *gdm3* ]]
    [[ "$output" == *"apt-mark unhold"* ]]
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

@test "server-mode:remove 刪除保留設定、更新套件清單、安裝 restore-default 並設回 graphical.target" {
    echo 'APT::NeverAutoRemove:: "^openssh-server$";' > "$KEEP_FILE"
    run s remove
    [ "$status" -eq 0 ]
    [ ! -e "$KEEP_FILE" ]
    [ "$(calls | sed 's/ -o DPkg::Lock::Timeout=120//')" = 'apt-get update
apt-get install -y ubuntu-desktop-minimal gdm3
systemctl set-default graphical.target' ]
}

@test "server-mode:here 後 check 通過,remove 還原桌面套件與開機目標並刪除保留設定" {
    run s here
    [ "$status" -eq 0 ]
    [ "$(cat "$T/target")" = multi-user.target ]
    [ -f "$KEEP_FILE" ]
    run s check
    [ "$status" -eq 0 ]
    run s remove
    [ "$status" -eq 0 ]
    grep -Fxq 'ubuntu-desktop-minimal install ok installed' "$T/dpkg"
    grep -Fxq 'gdm3 install ok installed' "$T/dpkg"
    ! calls | grep -q '^snap install ' || false
    [ "$(cat "$T/target")" = graphical.target ]
    [ ! -e "$KEEP_FILE" ]
    run s check
    [ "$status" -ne 0 ]
    [[ "$output" == *gdm3* ]]
}

setup_resolver() {
    export APT_CONFIG="$T/apt.conf" LC_ALL=C
    mkdir -p "$T"/{state,lists/partial,cache/archives/partial,empty,log/apt,repo,sm}
    cat > "$APT_CONFIG" <<EOF
Dir::State "$T/state";
Dir::State::status "$T/state/status";
Dir::State::extended_states "$T/state/extended_states";
Dir::State::lists "$T/lists";
Dir::Cache "$T/cache";
Dir::Etc::sourcelist "$T/sources.list";
Dir::Etc::sourceparts "$T/empty";
Dir::Etc::parts "$T/empty";
Dir::Etc::preferencesparts "$T/empty";
Dir::Log "$T/log/apt";
Dir::Bin::dpkg "/bin/true";
Debug::NoLocking "true";
APT::Architecture "amd64";
APT::Sandbox::User "root";
EOF
    echo "deb [trusted=yes] file:$T/repo ./" > "$T/sources.list"
    local name
    for name in ubuntu-desktop-minimal gdm3 network-manager nvidia-l4t-core cuda-toolkit-12-6 libfoo1; do
        printf 'Package: %s\nStatus: install ok installed\nArchitecture: amd64\nVersion: 1\n' "$name"
        case "$name" in
            ubuntu-desktop-minimal) echo 'Depends: gdm3, network-manager, nvidia-l4t-core, cuda-toolkit-12-6' ;;
            gdm3) echo 'Depends: libfoo1' ;;
        esac
        printf 'Description: %s\n\n' "$name"
        if [ "$name" != ubuntu-desktop-minimal ]; then
            printf 'Package: %s\nArchitecture: amd64\nAuto-Installed: 1\n\n' "$name" >> "$T/state/extended_states"
        fi
    done > "$T/state/status"
    for name in nvidia-l4t-core cuda-toolkit-12-6; do
        printf 'Package: %s\nArchitecture: amd64\nVersion: 2\nFilename: ./%s.deb\nSize: 1\nDescription: %s\n\n' "$name" "$name" "$name"
    done > "$T/repo/Packages"
    /usr/bin/apt-get update
    for name in nvidia-l4t-core cuda-toolkit-12-6; do
        apt-cache policy "$name" | grep -Fxq '  Candidate: 2'
    done

    cp /repo/onboard/server-mode.sh "$T/sm/"
    cat > "$T/sm/server-mode.csv" <<'EOF'
action,name
remove-apt,ubuntu-desktop-minimal
remove-apt,gdm3
keep,network-manager
keep,nvidia-l4t-*
keep,cuda*
restore-default,ubuntu-desktop-minimal
restore-default,gdm3
EOF
    stub dpkg-query "$(cat <<'STUB'
awk '/^Package:/ {name=$2} /^Status:/ {print name,$2,$3,$4}' "$T/state/status"
STUB
)"
    stub apt-get 'set -o pipefail
if [[ " $* " == *" -s "* ]]; then
    /usr/bin/apt-get "$@" | tee -a "$T/resolver"
else
    exec /usr/bin/apt-get "$@"
fi'
}

@test "server-mode:真實 APT 移除桌面與 libfoo1,保留網路與 GPU 套件且不升級" {
    setup_resolver
    run bash "$T/sm/server-mode.sh" here
    [ "$status" -eq 0 ]
    local name
    awk '/^(Purg|Remv) / {sub(/:.*/, "", $2); print $2}' "$T/resolver" > "$T/removed"
    for name in ubuntu-desktop-minimal gdm3 libfoo1; do
        grep -Fxq "$name" "$T/removed"
    done
    ! grep -Exq 'network-manager|nvidia-l4t-core|cuda-toolkit-12-6' "$T/removed" || false
    ! grep -q '^Inst ' "$T/resolver" || false
    run /usr/bin/apt-mark showauto
    [ "$status" -eq 0 ]
    for name in network-manager nvidia-l4t-core cuda-toolkit-12-6; do
        grep -Fxq "$name" <<< "$output"
    done
    run /usr/bin/apt-mark showhold
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "server-mode:真實 APT 遇到 hold 的 gdm3 時中止,保留 hold 且不 purge" {
    setup_resolver
    sed -i '/^Package: gdm3$/,/^$/s/^Status: install ok installed$/Status: hold ok installed/' "$T/state/status"
    cp "$T/state/status" "$T/status.before"
    run bash "$T/sm/server-mode.sh" here
    [ "$status" -ne 0 ]
    [[ "$output" == *gdm3* ]]
    [[ "$output" == *"apt-mark unhold"* ]]
    run /usr/bin/apt-mark showhold
    [ "$status" -eq 0 ]
    grep -Fxq gdm3 <<< "$output"
    cmp "$T/status.before" "$T/state/status"
    if [ -e "$T/resolver" ]; then
        ! grep -Eq '^(Purg|Remv) ' "$T/resolver" || false
    fi
}
