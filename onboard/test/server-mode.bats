#!/usr/bin/env bats

load helper

setup() {
    common_setup
    export KEEP_FILE=/etc/apt/apt.conf.d/90-server-mode-keep
    rm -f "$KEEP_FILE"
    printf 'ubuntu-desktop install ok installed\ngdm3 install ok installed\ngnome-mines install ok installed\nopenssh-server install ok installed\nnautilus deinstall ok config-files\n' > "$T/dpkg"
    printf 'Name Version Rev Tracking Publisher Notes\nfirefox 1 1 latest/stable x -\ncore22 1 1 latest/stable x base\n' > "$T/snaps"
    echo graphical.target > "$T/target"
    export SERVER_MODE_ROOT="$T/root"
    mkdir -p "$SERVER_MODE_ROOT"
    export NETPLAN_LIB="$SERVER_MODE_ROOT/usr/lib/netplan/00-network-manager-all.yaml"
    export NETPLAN_ETC="$SERVER_MODE_ROOT/etc/netplan/00-network-manager-all.yaml"
    : > "$T/metadata"
    : > "$T/available"
    stub dpkg-query 'case "$*" in
        *Section*Provides*|*Provides*Section*) cat "$T/metadata" ;;
        *) cat "$T/dpkg" ;;
    esac'
    stub dpkg 'exit 1'
    stub apt-cache 'case "$1" in
        show) grep -Fxq "$2" "$T/available" && echo "Package: $2" ;;
        policy) exit 0 ;;
    esac'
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
            for name in "$@"; do
                [[ "$name" == *- ]] || printf 'Purg %s [1]\n' "$name"
            done
        fi > "$T/plan"
        cat "$T/plan"
        exit "${SIM_STATUS:-0}"
        ;;
    purge)
        if [ -f "$NETPLAN_ETC" ]; then cp "$NETPLAN_ETC" "$T/netplan-at-purge"; fi
        echo "${NEEDRESTART_SUSPEND:-}" > "$T/suspend"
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
        if [ -f "$T/netplan-to-install" ]; then cp "$T/netplan-to-install" "$NETPLAN_LIB"; fi
        ;;
    update) ;;
    *) exit 1 ;;
esac
STUB
)"
    stub apt-mark
    : > "$T/failed"
    stub systemctl 'case "$1" in
        get-default) cat "$T/target" ;;
        set-default) echo "$2" > "$T/target" ;;
        list-units) cat "$T/failed" ;;
        reset-failed) exit "${RESET_STATUS:-0}" ;;
    esac'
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
                firefox thunderbird apport-gtk rhythmbox shotwell cheese remmina; do
        grep -Fxq "remove-apt,$name" "$csv"
    done
    grep -q '^remove-apt,libreoffice-' "$csv"
    grep -q '^remove-apt,transmission' "$csv"
    for name in firefox firmware-updater snap-store desktop-security-center prompting-client 'gnome-*' 'mesa-*' bare; do
        grep -Fxq "remove-snap,$name" "$csv"
    done
    for name in unattended-upgrades kdump-tools 'memtest86*' dgxstation-grub dmraid kpartx-boot cowsay libgomp1 bubblewrap; do
        grep -Fxq "keep,$name" "$csv"
    done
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

@test "server-mode:here 有改動時建立重開機標記,已是伺服器模式時不建立" {
    s here
    [ -e "$SERVER_MODE_ROOT/run/reboot-required" ]
    [ "$(grep -cx server-mode "$SERVER_MODE_ROOT/run/reboot-required.pkgs")" = 1 ]
    rm -r "$SERVER_MODE_ROOT/run"
    s here
    [ ! -e "$SERVER_MODE_ROOT/run/reboot-required" ]
}

@test "server-mode:here 開機目標原本就是 multi-user.target 時,只移除套件不建立重開機標記" {
    echo multi-user.target > "$T/target"
    run s here
    [ "$status" -eq 0 ]
    calls | grep -q '^apt-get .* purge -y '
    [ ! -e "$SERVER_MODE_ROOT/run/reboot-required" ]
    [ ! -e "$SERVER_MODE_ROOT/run/reboot-required.pkgs" ]
}

@test "server-mode:here 只改開機目標也建立重開機標記,已有紀錄時不重複" {
    echo 'nautilus deinstall ok config-files' > "$T/dpkg"
    echo 'Name Version' > "$T/snaps"
    mkdir -p "$SERVER_MODE_ROOT/run"
    echo server-mode > "$SERVER_MODE_ROOT/run/reboot-required.pkgs"
    s here
    [ -e "$SERVER_MODE_ROOT/run/reboot-required" ]
    [ "$(cat "$SERVER_MODE_ROOT/run/reboot-required.pkgs")" = server-mode ]
}

@test "server-mode:here 正式 purge 後只重設 not-found 的失敗單元" {
    printf 'apport.service not-found failed failed\nother.service loaded failed failed\n' > "$T/failed"
    run s here
    [ "$status" -eq 0 ]
    [ "$(calls | sed -n '/^apt-get .* purge -y /s/.*/purge/p; /^systemctl list-units/p; /^systemctl reset-failed/p')" = 'purge
systemctl list-units --all --state=failed --plain --no-legend
systemctl reset-failed apport.service' ]
}

@test "server-mode:here 沒有 not-found 單元時不呼叫 reset-failed" {
    echo 'other.service loaded failed failed' > "$T/failed"
    run s here
    [ "$status" -eq 0 ]
    ! calls | grep -q '^systemctl reset-failed' || false
}

@test "server-mode:here 在 reset-failed 失敗時仍設成 multi-user.target" {
    echo 'apport.service not-found failed failed' > "$T/failed"
    export RESET_STATUS=1
    run s here
    [ "$status" -eq 0 ]
    calls | grep -Fxq 'systemctl reset-failed apport.service'
    [ "$(cat "$T/target")" = multi-user.target ]
}

setup_netplan() {
    mkdir -p "${NETPLAN_LIB%/*}" "${NETPLAN_ETC%/*}"
    printf 'network:\n  version: 2\n  renderer: NetworkManager\n' > "$NETPLAN_LIB"
    chmod 644 "$NETPLAN_LIB"
}

@test "server-mode:here 在正式 purge 前複製 Netplan 設定到 /etc,權限為 600" {
    setup_netplan
    run s here
    [ "$status" -eq 0 ]
    cmp "$NETPLAN_LIB" "$T/netplan-at-purge"
    cmp "$NETPLAN_LIB" "$NETPLAN_ETC"
    [ "$(stat -c %a "$NETPLAN_ETC")" = 600 ]
}

@test "server-mode:here 不覆蓋 /etc 既有的 Netplan 設定" {
    setup_netplan
    echo 'network: {version: 2, renderer: networkd}' > "$NETPLAN_ETC"
    chmod 640 "$NETPLAN_ETC"
    run s here
    [ "$status" -eq 0 ]
    [ "$(cat "$NETPLAN_ETC")" = 'network: {version: 2, renderer: networkd}' ]
    [ "$(stat -c %a "$NETPLAN_ETC")" = 640 ]
}

@test "server-mode:here 複製 Netplan 設定失敗就中止,不執行正式 purge" {
    setup_netplan
    rmdir "${NETPLAN_ETC%/*}"
    touch "${NETPLAN_ETC%/*}"
    run s here
    [ "$status" -ne 0 ]
    calls | grep -q '^apt-get .* -s '
    ! calls | grep -q '^apt-get .* purge -y ' || false
}

@test "server-mode:模擬與正式 purge 都帶全部 NeverAutoRemove 樣式,永久設定排除 linux- 開頭的樣式" {
    local options='' regex packages='ubuntu-desktop gdm3 gnome-mines'
    while read -r regex; do
        options+=" -o APT::NeverAutoRemove::=$regex"
        [[ "$regex" == '^linux-'* ]] && continue
        printf 'APT::NeverAutoRemove:: "%s";\n' "$regex"
    done < <(sed -n '/^keep,/{s/^keep,/^/;s/\./[.]/g;s/\*/.*/g;s/$/$/;p;}' /repo/onboard/server-mode.csv) > "$T/expected"

    run s here
    [ "$status" -eq 0 ]
    [ "$(calls | grep '^apt-get ')" = "apt-get$options -s -y purge --autoremove $packages
apt-get -o DPkg::Lock::Timeout=120$options purge -y --autoremove $packages" ]
    for regex in '^nvidia-l4t-.*$' '^openssh-server$' '^netplan[.]io$' '^linux-modules-nvidia-.*$'; do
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
    ! calls | grep -Eq '^apt-get |^snap remove |^systemctl (list-units|reset-failed)' || false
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
    echo 'Inst libreplacement1 (407-1ubuntu1 Ubuntu:24.04 [amd64])' >> "$T/sim"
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
    setup_netplan
    complete_plan
    export SIM_STATUS=100
    reject_plan
    [ ! -e "$NETPLAN_ETC" ]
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

@test "server-mode:remove 安裝 restore-default 後刪除與套件內容相同的 /etc Netplan 設定" {
    setup_netplan
    cp "$NETPLAN_LIB" "$NETPLAN_ETC"
    mv "$NETPLAN_LIB" "$T/netplan-to-install"
    run s remove
    [ "$status" -eq 0 ]
    cmp "$T/netplan-to-install" "$NETPLAN_LIB"
    [ ! -e "$NETPLAN_ETC" ]
}

@test "server-mode:remove 保留與套件內容不同的 /etc Netplan 設定" {
    setup_netplan
    echo 'network: {version: 2, renderer: networkd}' > "$NETPLAN_ETC"
    run s remove
    [ "$status" -eq 0 ]
    [ "$(cat "$NETPLAN_ETC")" = 'network: {version: 2, renderer: networkd}' ]
}

@test "server-mode:remove 在 /usr/lib 沒有 Netplan 設定時保留 /etc 的檔案" {
    setup_netplan
    mv "$NETPLAN_LIB" "$NETPLAN_ETC"
    cp "$NETPLAN_ETC" "$T/original"
    run s remove
    [ "$status" -eq 0 ]
    cmp "$T/original" "$NETPLAN_ETC"
}

@test "server-mode:remove 刪除保留設定、更新套件清單、安裝 restore-default 並設回 graphical.target" {
    echo 'APT::NeverAutoRemove:: "^openssh-server$";' > "$KEEP_FILE"
    run s remove
    [ "$status" -eq 0 ]
    [ ! -e "$KEEP_FILE" ]
    [ "$(calls | grep -v '^apt-cache policy ' | sed 's/ -o DPkg::Lock::Timeout=120//')" = 'apt-get update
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
    stub apt-cache 'exec /usr/bin/apt-cache "$@"'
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
[[ "$*" != *Section* ]] || exit 0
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

station_packages() {
    printf '%s\n' nvidia-system-station{,-apps,-common,-core,-games,-localization,-utils}
}

@test "server-mode:csv 只有七個 station 與三個 oobe 套件以完整名稱移除且符合 keep" {
    local csv=/repo/onboard/server-mode.csv name pattern
    {
        station_packages
        printf '%s\n' dgx-oobe dgx-oobe-desktop dgx-spark-oobe-customize
    } | sort > "$T/expected"
    while read -r name; do
        while read -r pattern; do
            if [[ "$name" == $pattern ]]; then
                echo "$name"
                break
            fi
        done < <(sed -n 's/^keep,//p' "$csv")
    done < <(sed -n 's/^remove-apt,\([^*]*\)$/\1/p' "$csv") | sort > "$T/overlap"
    diff -u "$T/expected" "$T/overlap"
}

station_plan() {
    station_packages | sed 's/$/ install ok installed/' > "$T/dpkg"
    station_packages | sed 's/.*/Purg & [1]/' > "$T/sim"
}

purge_packages() {
    calls | sed -n 's/^apt-get .* purge -y --autoremove //p' | tr ' ' '\n' | sort
}

@test "server-mode:七個 nvidia-system-station 套件符合 keep 仍照清單移除" {
    station_plan
    run s here
    [ "$status" -eq 0 ]
    diff -u <(station_packages | sort) <(purge_packages)
}

@test "server-mode:移除七個 station 套件時模擬多出 nvidia-plymouth 就中止" {
    station_plan
    echo 'Remv nvidia-plymouth [1]' >> "$T/sim"
    reject_plan
    [[ "$output" == *nvidia-plymouth* ]]
}

@test "server-mode:萬用字元只移除已安裝且不符合 keep 的套件,重疊只移除一次" {
    printf '%s install ok installed\n' gnome-keyring gnome-extra gnome-shell gst-video-thumbnailer > "$T/dpkg"
    run s here
    [ "$status" -eq 0 ]
    [ "$(purge_packages)" = 'gnome-extra
gnome-shell
gst-video-thumbnailer' ]
    ! calls | grep -q '^dpkg -S' || false
}

@test "server-mode:自動偵測到的桌面套件被 hold 時中止" {
    echo 'puzzle hold ok installed' > "$T/dpkg"
    printf 'puzzle\tgames\n' > "$T/metadata"
    run s here
    [ "$status" -ne 0 ]
    no_changes
    [[ "$output" == *"apt-mark unhold"* ]]
    [[ "$output" == *puzzle* ]]
}

@test "server-mode:模擬移除 memtest86+ 時中止" {
    complete_plan
    echo 'Purg memtest86+ [1]' >> "$T/sim"
    reject_plan
    [[ "$output" == *memtest86+* ]]
}

desktop_files() {
    local share="$SERVER_MODE_ROOT/usr/share" snaps="$SERVER_MODE_ROOT/var/lib/snapd/desktop/applications" key
    mkdir -p "$share"/{xsessions,wayland-sessions,applications} "$snaps"
    touch "$share/xsessions/x.desktop" "$share/wayland-sessions/w.desktop"
    printf '[Desktop Entry]\nName=Paint\n[Desktop Action Edit]\nHidden=true\n' > "$share/applications/paint.desktop"
    printf '[Desktop Entry]\nName=Missing\n' > "$share/applications/missing.desktop"
    for key in Terminal NoDisplay Hidden; do
        printf '[Desktop Entry]\n%s=true\n' "$key" > "$share/applications/$key.desktop"
    done
    touch "$snaps/draw_draw.desktop" "$snaps/absent_app.desktop"
    printf 'Name Version\ndraw 1\n' > "$T/snaps"
    printf '%s install ok installed\n' x-session way-session paint paint-tools diverted cli agent secret > "$T/dpkg"
    stub dpkg '[[ "$1" == -S ]] || exit 1
    shift
    rc=0
    for path in "$@"; do
        case "$path" in
            /usr/share/xsessions/x.desktop) echo "x-session:amd64: $path" ;;
            /usr/share/wayland-sessions/w.desktop) echo "way-session: $path" ;;
            /usr/share/applications/paint.desktop)
                echo "diversion by diverted from: $path"
                echo "paint, paint-tools: $path" ;;
            /usr/share/applications/Terminal.desktop) echo "cli: $path" ;;
            /usr/share/applications/NoDisplay.desktop) echo "agent: $path" ;;
            /usr/share/applications/Hidden.desktop) echo "secret: $path" ;;
            *) rc=1 ;;
        esac
    done
    exit "$rc"'
}

@test "server-mode:一次查詢所有工作階段與可見應用程式的套件,略過查不到的檔案" {
    desktop_files
    run s here
    [ "$status" -eq 0 ]
    [ "$(calls | grep -c '^dpkg -S ')" -eq 1 ]
    calls | grep '^dpkg -S ' | grep -Fq ' /usr/share/applications/missing.desktop'
    [ "$(purge_packages)" = 'paint
paint-tools
way-session
x-session' ]
    [ "$(calls | grep '^snap remove ')" = 'snap remove draw' ]
}

@test "server-mode:check 列出 csv 沒列的圖形套件與 snap" {
    desktop_files
    echo multi-user.target > "$T/target"
    run s check
    [ "$status" -ne 0 ]
    [[ "$output" == *paint-tools* ]]
    [[ "$output" == *draw* ]]
    no_changes
}

@test "server-mode:自動偵測 games 與桌面 Provides,排除 keep 與未安裝套件" {
    printf '%s install ok installed\n' puzzle cards display window session terminal notify auth gnome-keyring > "$T/dpkg"
    cat > "$T/metadata" <<'EOF'
puzzle	games
cards	universe/games
display	x11	x-display-manager
window	x11	x-window-manager
session	x11	x-session-manager
terminal	x11	other, x-terminal-emulator
notify	x11	notification-daemon
auth	x11	polkit-1-auth-agent
gnome-keyring	x11	notification-daemon
absent	games
EOF
    run s here
    [ "$status" -eq 0 ]
    [ "$(calls | grep -c '^dpkg-query ')" -eq 2 ]
    calls | grep -Fq 'dpkg-query -W -f=${binary:Package} ${Status}\n'
    calls | grep '^dpkg-query ' | grep 'Section' | grep -q 'Provides'
    [ "$(purge_packages)" = 'auth
cards
display
notify
puzzle
session
terminal
window' ]
}

@test "server-mode:先移除桌面 snap,平台依 csv 順序移除,bare 最後" {
    desktop_files
    printf '%s 1\n' bare mesa-2404 gtk-common-themes gnome-46-2404 firefox core22 >> "$T/snaps"
    run s here
    [ "$status" -eq 0 ]
    calls | sed -n 's/^snap remove //p' > "$T/order"
    [ "$(head -n 2 "$T/order" | sort)" = 'draw
firefox' ]
    [ "$(tail -n +3 "$T/order")" = 'gnome-46-2404
gtk-common-themes
mesa-2404
bare' ]
}

@test "server-mode:模擬與正式 purge 只追加未安裝且查得到的 block-apt" {
    printf 'metacity\nmarco\n' > "$T/available"
    echo 'marco install ok installed' >> "$T/dpkg"
    printf 'marco\tx11\tx-window-manager\n' > "$T/metadata"
    run s here
    [ "$status" -eq 0 ]
    [ "$(calls | sed -n 's/^apt-get .* --autoremove //p')" = 'ubuntu-desktop gdm3 gnome-mines marco metacity-
ubuntu-desktop gdm3 gnome-mines marco metacity-' ]
}

@test "server-mode:模擬新安裝 metacity 時中止" {
    complete_plan
    echo 'Inst metacity (1 Ubuntu:24.04 [amd64])' >> "$T/sim"
    reject_plan
}

@test "server-mode:模擬新安裝 remove-apt 列出的套件時中止" {
    complete_plan
    echo 'Inst gnome-terminal (1 Ubuntu:24.04 [amd64])' >> "$T/sim"
    reject_plan
}

@test "server-mode:正式 purge 設定 NEEDRESTART_SUSPEND=1" {
    unset NEEDRESTART_SUSPEND
    run s here
    [ "$status" -eq 0 ]
    [ "$(cat "$T/suspend")" = 1 ]
}

@test "server-mode:remove 只加裝有 Candidate 的 restore-available 套件" {
    stub apt-cache 'case "$2" in
        nvidia-system-station|dgx-oobe) echo "  Candidate: 1" ;;
        nvidia-system-station-apps) echo "  Candidate: (none)" ;;
        dgx-oobe-desktop) echo "  Candidate:" ;;
        *) exit 1 ;;
    esac'
    run s remove
    [ "$status" -eq 0 ]
    [ "$(calls | sed -n 's/^apt-get .* install -y //p')" = 'ubuntu-desktop-minimal gdm3 nvidia-system-station dgx-oobe' ]
}

@test "server-mode:remove 沒有 Candidate 仍安裝 restore-default,安裝失敗就中止" {
    stub apt-cache 'echo "  Candidate: (none)"'
    stub apt-get '[[ " $* " != *" install "* ]]'
    run s remove
    [ "$status" -ne 0 ]
    calls | grep -q '^apt-get .* install -y ubuntu-desktop-minimal gdm3$'
    ! calls | grep -q '^systemctl set-default ' || false
}

@test "server-mode:真實 APT 移除 gnome-shell 時一起移除相依套件,不新裝 metacity" {
    setup_resolver
    cat >> "$T/state/status" <<'EOF'
Package: gnome-shell
Status: install ok installed
Architecture: amd64
Version: 1
Description: gnome-shell

Package: desktop-client
Status: install ok installed
Architecture: amd64
Version: 1
Depends: gnome-shell | metacity
Description: desktop-client

EOF
    cat >> "$T/repo/Packages" <<'EOF'
Package: metacity
Architecture: amd64
Version: 1
Filename: ./metacity.deb
Size: 1
Description: metacity

EOF
    /usr/bin/apt-get update
    apt-cache show metacity | grep -Fxq 'Package: metacity'
    printf 'remove-apt,gnome-shell\nblock-apt,metacity\n' >> "$T/sm/server-mode.csv"
    run bash "$T/sm/server-mode.sh" here
    [ "$status" -eq 0 ]
    grep -Eq '^(Purg|Remv) desktop-client(:amd64)? ' "$T/resolver"
    ! grep -q '^Inst ' "$T/resolver" || false
}
