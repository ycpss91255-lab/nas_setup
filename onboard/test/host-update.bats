#!/usr/bin/env bats

load helper

pkg() {
    cat >> "$HU_ROOT/var/lib/dpkg/status" <<PKG
Package: $1
Status: ${3:-install} ok ${4:-installed}
Architecture: ${5:-amd64}
Multi-Arch: ${6:-no}
Version: $2
Maintainer: Test
Description: test

PKG
    if [ "${3:-}" = hold ]; then echo "$1" >> "$HU_ROOT/holds"; fi
}

setup() {
    common_setup
    export HU_ROOT="$T/node-01" old=6.9.0-1-generic next=6.10.0-2-generic
    script=/repo/onboard/host-update.sh
    state="$HU_ROOT/var/lib/onboard/host-update"
    plan="$HU_ROOT/plan"
    mkdir -p "$HU_ROOT"/{boot,etc,run,lib/modules,proc/device-tree,sys/class/dmi/id,var/lib/{dpkg,apt/lists,onboard}}
    touch "$HU_ROOT/boot/vmlinuz-$old" "$HU_ROOT/var/lib/apt/lists/index" "$HU_ROOT/holds" "$plan"
    echo 'PRETTY_NAME="Test OS"' > "$HU_ROOT/etc/os-release"
    echo 'GROUP_lab=node-01,node-02' > "$T/config"
    pkg "linux-image-$old" 1
    stub uname 'case "$1" in -r) echo "$old";; -m) echo x86_64;; esac'
    stub dpkg-query 'exec /usr/bin/dpkg-query --admindir="$HU_ROOT/var/lib/dpkg" "$@"'
    stub dpkg 'case "$1" in --audit) printf "%s" "$AUDIT";; --print-architecture) echo amd64;; *) exit 1;; esac'
    stub apt-config 'echo "APT::Periodic::Unattended-Upgrade \"0\";"'
    stub apt-mark '
        f="$HU_ROOT/holds"
        case "$1" in
            showhold) cat "$f";;
            unhold)
                cmp "$f" "$HU_ROOT/var/lib/onboard/host-update/pending-holds" || exit 1
                shift
                for p; do sed -i "/^$p$/d" "$f"; done;;
            hold)
                [ -z "$FAIL_HOLD" ] || exit 1
                shift
                printf "%s\n" "$@" >> "$f";;
            *) exit 1;;
        esac'
    stub apt-get '
        case " $* " in
            *" update "*)
                flock -n "$HU_ROOT/var/lib/onboard/host-update/lock" true && exit 1
                exit "${UPDATE_RC:-0}";;
            *" dist-upgrade "*) ;;
            *) exit 1;;
        esac
        if [[ " $* " == *" -s "* ]]; then
            [ "$LC_ALL" = C ] && [ -z "$FAIL_SIM" ] || exit 100
            for arg; do
                case "$arg" in
                    Dir::State::status=*) file=${arg#*=};;
                esac
            done
            orig="$HU_ROOT/var/lib/dpkg/status"
            [ -f "$file" ] && [ ! "$file" -ef "$orig" ] || exit 1
            sed "s/^Status: hold ok /Status: install ok /" "$orig" | cmp - "$file" || exit 1
            cat "$HU_ROOT/plan"
        else
            [ ! -s "$HU_ROOT/holds" ] || exit 1
            flock -n "$HU_ROOT/var/lib/onboard/host-update/lock" true && exit 1
            echo "$DEBIAN_FRONTEND $NEEDRESTART_MODE"
            echo upgrade-stderr >&2
            exit "${UPGRADE_RC:-0}"
        fi'
    stub systemd-run '
        root=$HU_ROOT
        unset HU_ROOT DEBIAN_FRONTEND NEEDRESTART_MODE
        while [ "$#" -gt 0 ]; do
            case "$1" in
                StandardOutput=append:*) out=${1#*=append:};;
                StandardError=append:*) err=${1#*=append:};;
                --setenv=*) export "${1#--setenv=}";;
                bash)
                    [ "$HU_ROOT" = "$root" ] || exit 1
                    flock -n "$root/var/lib/onboard/host-update/lock" true || exit 1
                    echo unit-start
                    exec "$@" >> "$out" 2>> "$err";;
            esac
            shift
        done
        exit 1'
    stub modinfo '
        while [ "$#" -gt 0 ]; do
            if [ "$1" = -k ]; then exec cat "$HU_ROOT/lib/modules/$2/version"; fi
            shift
        done
        exit 1'
    stub getent '[ "$*" = "group docker" ] && cat "$HU_ROOT/group"'
    stub ssh '
        while [ "$#" -gt 0 ] && [ "$1" != -- ]; do shift; done
        [ "$3 $4" = "bash -s" ] || exit 1
        export HU_ROOT="$T/${2#*@}"
        [ -d "$HU_ROOT" ] || exit 255
        exec bash -s'
    stub systemctl 'case "$*" in *is-active*) echo active;; esac'
    stub docker
    stub nvidia-smi
    stub reboot 'exit 1'
    stub shutdown 'exit 1'
    stub sudo 'exit 1'
    setup_done
}

teardown() { common_teardown; }
s() { bash "$script" "$@"; }
no_call() { [ -z "$(calls | grep -E "$1" || true)" ]; }
align() { s align --config "$T/config" "$@"; }

gpu() {
    mkdir -p "$HU_ROOT/sys/module/nvidia" "$HU_ROOT/lib/modules/$old"
    echo 580.1 > "$HU_ROOT/sys/module/nvidia/version"
    echo 580.1 > "$HU_ROOT/lib/modules/$old/version"
}

docker_update() {
    pkg docker-ce 1.0 hold
    echo 'Inst docker-ce [1.0] (2.0 Test [amd64])' > "$plan"
}

blocked() {
    run s preview
    [ "$status" -eq 1 ]
    [[ "$output" == *"$1"* ]]
    run s apply --yes
    [ "$status" -eq 1 ]
    grep -E '^apt-get .*update( |$)' "$T/log/calls"
    [ -z "$(calls | grep -v " -s " | grep -E "^(systemd-run|apt-mark unhold)|^apt-get .*dist-upgrade" || true)" ]
}

@test "preview 顯示 hold 的 Docker 更新與容器中斷提醒，保留原始狀態" {
    docker_update
    cp "$HU_ROOT/var/lib/dpkg/status" "$T/orig"
    run s preview
    [ "$status" -eq 0 ]
    [[ "$output" == *"docker-ce 1.0 -> 2.0"* ]]
    [[ "$output" == *容器*中斷* ]]
    cmp "$T/orig" "$HU_ROOT/var/lib/dpkg/status"
    no_call '^apt-mark (unhold|hold)|^apt-get .*update( |$)'
}

@test "一般帳號讀不到 lists/partial 時 preview 不印權限錯誤" {
    local lists="$HU_ROOT/var/lib/apt/lists" latest
    mkdir "$lists/partial"
    touch -d @1800000000 "$lists/partial/hidden"
    chmod -R a+rX "$T"
    chmod 700 "$HU_ROOT/var/lib/apt/lists/partial"
    : > "$T/log/calls"
    chmod 666 "$T/log/calls"
    for latest in "$lists" "$lists/partial" "$lists/index"; do
        touch -d @1600000000 "$lists" "$lists/partial" "$lists/index"
        touch -d @1700000000 "$latest"
        run setpriv --reuid=65534 --regid=65534 --clear-groups bash "$script" preview
        [ "$status" -eq 0 ]
        [[ "$output" != *partial* && "$output" != *"Permission denied"* ]]
        [[ "$output" == *"$(LC_ALL=C.UTF-8 date -d @1700000000)"* ]]
    done
}

@test "Ada 已裝新核心，解除 meta hold 後會補模組，更新前不可重開機" {
    gpu
    pkg nvidia-driver-580 580.1
    touch "$HU_ROOT/boot/vmlinuz-$next"
    pkg "linux-image-$next" 2
    pkg linux-modules-nvidia-580-generic 1 hold
    echo "Inst linux-modules-nvidia-580-generic [1] (2 Test [amd64])
Inst linux-modules-nvidia-580-$next (2 Test [amd64])" > "$plan"
    run s preview
    [ "$status" -eq 0 ]
    [[ "$output" == *"linux-modules-nvidia-580-$next"* ]]
    [[ "$output" == *新增* ]]
    [[ "$output" == *更新前不可重開機* ]]
}

@test "hi 驅動也算已安裝，新核心只有 nvidia-fs 時禁止升級" {
    pkg nvidia-driver-580 580.1 hold
    echo "Inst linux-image-$next (2 Test [amd64])
Inst linux-modules-nvidia-fs-$next (2 Test [amd64])" > "$plan"
    blocked "核心 $next 沒有對應的 NVIDIA 模組"
}

@test "DKMS 缺目標 headers 時 NG，模擬會補 headers 時通過" {
    gpu
    pkg nvidia-driver-580 580.1
    pkg nvidia-dkms-580 580.1 hold
    echo "Inst linux-image-$next (2 Test [amd64])" > "$plan"
    run s preview
    [ "$status" -eq 1 ]
    [[ "$output" == *"$next 沒有對應的 NVIDIA 模組"* ]]
    echo "Inst linux-headers-$next (2 Test [amd64])" >> "$plan"
    run s preview
    [ "$status" -eq 0 ]
}

@test "即將移除的 NVIDIA 模組不可用來通過檢查" {
    pkg nvidia-driver-580 580.1
    pkg "linux-modules-nvidia-580-$next" 1
    echo "Inst linux-image-$next (2 Test [amd64])
Remv linux-modules-nvidia-580-$next [1]" > "$plan"
    blocked "$next 沒有對應的 NVIDIA 模組"
}

@test "已開機核心查不到模組，既有模組套件與 DKMS 不足以通過，無更新也禁止重開" {
    pkg nvidia-driver-580 1
    pkg "linux-modules-nvidia-580-$old" 1
    pkg nvidia-dkms-580 1
    pkg "linux-headers-$old" 1
    blocked "$old 沒有對應的 NVIDIA 模組"
    [[ "$output" == *不可重開機* ]]
    echo "Inst nvidia-utils-580 (2 Test [amd64])" > "$plan"
    blocked "$old 沒有對應的 NVIDIA 模組"
}

@test "已裝核心更新 DKMS、核心原始碼或目標 headers 可重建模組" {
    pkg nvidia-driver-580 1
    pkg nvidia-dkms-580 1
    pkg nvidia-kernel-source-580 1
    pkg "linux-headers-$old" 1
    local name
    for name in nvidia-dkms-580 nvidia-kernel-source-580 "linux-headers-$old"; do
        echo "Inst $name [1] (2 Test [amd64])" > "$plan"
        run s preview
        [ "$status" -eq 0 ]
    done
}

@test "計畫驅動優先於已安裝，取計畫最大分支，模組版號須完整相符" {
    pkg nvidia-driver-600 1
    echo "Inst linux-image-$next (2 Test [amd64])
Inst nvidia-driver-580-server-open:amd64 (2 Test [amd64])
Inst nvidia-driver-99-open (2 Test [amd64])
Inst linux-modules-nvidia-600-$next (2 Test [amd64])
Inst linux-modules-nvidia-99-$next (2 Test [amd64])
Inst linux-modules-nvidia-5800-$next (2 Test [amd64])" > "$plan"
    blocked "$next 沒有對應的 NVIDIA 模組"
    echo "Inst linux-modules-nvidia-580-server-open-$next:amd64 (2 Test [amd64])" >> "$plan"
    run s preview
    [ "$status" -eq 0 ]
}

@test "headless 主機取已安裝最大分支，其他分支 DKMS 有 headers 仍不通過" {
    pkg nvidia-headless-580 1
    pkg nvidia-headless-99 1
    pkg nvidia-dkms-99 1
    echo "Inst linux-image-$next (2 Test [amd64])
Inst linux-headers-$next (2 Test [amd64])" > "$plan"
    blocked "$next 沒有對應的 NVIDIA 模組"
    echo "Inst nvidia-dkms-580-open (2 Test [amd64])" >> "$plan"
    run s preview
    [ "$status" -eq 0 ]
}

@test "無編號驅動與非套件安裝只看 modinfo" {
    gpu
    rm "$HU_ROOT/lib/modules/$old/version"
    echo "Inst linux-modules-nvidia-580-$old (2 Test [amd64])" > "$plan"
    blocked "$old 沒有對應的 NVIDIA 模組"
    rm "$HU_ROOT/sys/module/nvidia/version"
    pkg nvidia-driver 1
    blocked "$old 沒有對應的 NVIDIA 模組"
    echo 580.1 > "$HU_ROOT/lib/modules/$old/version"
    run s preview
    [ "$status" -eq 0 ]
}

@test "Purg 等同移除，禁止清除非核心套件" {
    pkg example-app 1
    echo 'Purg example-app:amd64 [1]' > "$plan"
    blocked "不允許移除 example-app"
}

@test "L4T 更新列入重開原因" {
    touch "$HU_ROOT/etc/nv_tegra_release"
    pkg nvidia-l4t-core 1
    echo 'Inst nvidia-l4t-core [1] (2 Test [amd64])' > "$plan"
    run s preview
    [ "$status" -eq 0 ]
    [[ "$output" == *需要重開機*nvidia-l4t-core* ]]
    run s apply --yes
    [ "$status" -eq 0 ]
    grep -q 請手動重開 "$state"/????????-??????/result
}

@test "移除非核心套件時列出名稱並禁止升級" {
    docker_update
    pkg example-app 1
    echo 'Remv example-app [1]' >> "$plan"
    blocked example-app
}

@test "模擬失敗時 apply 停在解除 hold 之前" {
    docker_update
    export FAIL_SIM=1
    run s apply --yes
    [ "$status" -ne 0 ]
    grep "^apt-get " "$T/log/calls" | grep -F " -s "
    no_call '^(systemd-run|apt-mark unhold)'
}

@test "run 不列入用法，apply 和 run 都需要 root" {
    run s --help
    [ "$status" -eq 0 ]
    [[ "$output" != *" run"* ]]
    mkdir -p "$state/record"
    touch "$state/record/holds" "$T/log/calls"
    chmod -R a+rX "$T"
    chown 65534 "$T/log/calls"
    local cmd arg
    for cmd in apply run; do
        arg=--yes
        if [ "$cmd" = run ]; then arg="$state/record"; fi
        run setpriv --reuid=65534 --regid=65534 --clear-groups bash "$script" "$cmd" "$arg"
        [ "$status" -ne 0 ]
        [[ "$output" == *root* ]]
    done
    no_call '^(apt-get|systemd-run|apt-mark) '
}

@test "任一來源更新失敗即停止，不模擬也不解除 hold" {
    docker_update
    export UPDATE_RC=100
    run s apply --yes
    [ "$status" -ne 0 ]
    grep -E '^apt-get .*update( |$)' "$T/log/calls" | grep -F -- '-o APT::Update::Error-Mode=any'
    no_call '^(systemd-run|apt-mark unhold)|^apt-get .*dist-upgrade'
}

@test "取消確認時只做預覽，不建立紀錄" {
    docker_update
    run s apply <<< n
    [ "$status" -eq 0 ]
    [[ "$output" == *docker-ce*取消* ]]
    [ -z "$(compgen -G "$state/????????-??????" || true)" ]
    no_call '^(systemd-run|apt-mark unhold)'
}

@test "systemd-run 沒有留下 result 即使回傳成功也不可重開機" {
    docker_update
    stub systemd-run 'exit 0'
    run s apply --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *更新*未完成* || "$output" == *更新*沒有完成* ]]
    [[ "$output" == *不可重開機* && "$output" != *請手動重開* ]]
    no_call '^apt-mark unhold'
}

failed_result() {
    [ "$status" -ne 0 ]
    local result
    result=$(cat "$state"/????????-??????/result)
    [[ "$output" == *"$result"* ]]
    grep -E "^NG .*$1" <<< "$result"
    [[ "$result" == *不可重開機，先排除上面的問題* ]]
    [[ "$output" != *請手動重開* ]]
}

@test "apply 升級失敗仍恢復 hold" {
    docker_update
    gpu
    stub snap
    touch "$HU_ROOT/run/reboot-required"
    export UPGRADE_RC=100
    run s apply --yes
    failed_result "APT 更新失敗"
    grep -q '^OK .*dpkg --audit' "$state"/????????-??????/result
    grep -qx 'docker-ce 1.0' "$state"/????????-??????/after.versions
    [[ "$(calls)" == *"apt-get -y"*"modinfo -k $old"* ]]
    no_call '^snap refresh$'
    [[ "$(calls)" == *"apt-mark unhold docker-ce"*'apt-get -y'*"apt-mark hold docker-ce"* ]]
    [ "$(cat "$HU_ROOT/holds")" = docker-ce ]
    [ ! -e "$state/pending-holds" ]
}

@test "加回 hold 失敗保留 pending-holds，繼續 audit、版本與模組檢查" {
    docker_update
    gpu
    export FAIL_HOLD=1 AUDIT=broken
    touch "$HU_ROOT/run/reboot-required"
    run s apply --yes
    failed_result hold
    grep -qx docker-ce "$state/pending-holds"
    grep -q '^NG .*dpkg --audit' "$state"/????????-??????/result
    grep -qx 'docker-ce 1.0' "$state"/????????-??????/after.versions
    [[ "$(calls)" == *"apt-mark hold docker-ce"*"modinfo -k $old"* ]]
}

@test "還原 hold 包含 iU iF iW it iH，排除 n 和 c" {
    local status_name
    mkdir -p "$state"
    for status_name in unpacked half-configured triggers-awaited triggers-pending half-installed not-installed config-files; do
        pkg "test-$status_name" 1 install "$status_name"
        echo "test-$status_name" >> "$state/pending-holds"
    done
    sed -i '/^Status: .* triggers-awaited$/a Triggers-Awaited: test-triggers-pending
            /^Status: .* triggers-pending$/a Triggers-Pending: test-trigger' "$HU_ROOT/var/lib/dpkg/status"
    run s apply --yes
    [ "$status" -eq 0 ]
    diff -u <(printf 'test-%s\n' half-configured half-installed triggers-awaited triggers-pending unpacked) <(sort "$HU_ROOT/holds")
    [ ! -e "$state/pending-holds" ]
}

@test "前景沿用 systemd-run 的結束碼並顯示 result" {
    docker_update
    stub systemd-run 'echo "NG test" > "${!#}/result"; exit 42'
    run s apply --yes
    [ "$status" -eq 42 ]
    [[ "$output" == *"NG test"* ]]
}

@test "中斷留下 pending-holds，加回失敗時保留，下次先恢復仍安裝的套件" {
    pkg docker-ce 1
    mkdir -p "$state"
    printf 'docker-ce\nremoved-app\n' > "$state/pending-holds"
    export FAIL_HOLD=1
    run s apply --yes
    [ "$status" -ne 0 ]
    grep -qx docker-ce "$state/pending-holds"
    no_call "^apt-get "
    unset FAIL_HOLD
    : > "$T/log/calls"
    run s apply --yes
    [ "$status" -eq 0 ]
    [[ "$(calls)" == *"apt-mark hold docker-ce"*'apt-get '*update* ]]
    [ "$(cat "$HU_ROOT/holds")" = docker-ce ]
    [ ! -e "$state/pending-holds" ]
    no_call '^systemd-run'
}

@test "apply 與模擬都納入分階段更新，沒有 snap 也成功，記錄結果且不重開機" {
    docker_update
    [ -z "$(command -v snap || true)" ]
    stub mv 'exec /usr/bin/mv "$@"'
    umask 077
    touch "$HU_ROOT/run/reboot-required"
    echo docker-ce > "$HU_ROOT/run/reboot-required.pkgs"
    run s apply --yes
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$state")" = 755 ]
    [[ "$(calls)" == *systemd-run*"apt-mark unhold docker-ce"*"apt-get -y"*"apt-mark hold docker-ce"* ]]
    local opt='APT::Get::Always-Include-Phased-Updates=true' dir f
    grep '^apt-get .*dist-upgrade' "$T/log/calls" | grep ' -s ' | grep -F -- "-o $opt"
    grep '^apt-get -y .*dist-upgrade' "$T/log/calls" | grep -F -- "-o $opt" |
        grep -F -- '-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold'
    no_call '^(reboot|shutdown|systemctl .*reboot|snap )'
    for dir in "$state"/????????-??????; do
        for f in before.versions after.versions holds preview apt.log result; do [ -s "$dir/$f" ]; done
        cmp "$script" "$dir/host-update.sh"
        grep -Fx "systemd-run --quiet --wait --collect --unit=onboard-host-update \
-p StandardOutput=append:$dir/apt.log -p StandardError=append:$dir/apt.log \
--setenv=DEBIAN_FRONTEND=noninteractive --setenv=NEEDRESTART_MODE=l \
--setenv=HU_ROOT=$HU_ROOT bash $dir/host-update.sh run $dir" "$T/log/calls"
        grep -qx 'noninteractive l' "$dir/apt.log"
        grep -qx upgrade-stderr "$dir/apt.log"
        grep '^mv ' "$T/log/calls" | grep -F "$dir/result.tmp $dir/result"
        [ ! -e "$dir/result.tmp" ]
        grep -q '^OK .*dpkg --audit' "$dir/result"
        grep -q '請手動重開' "$dir/result"
        grep -qx docker-ce "$dir/holds"
        grep -q docker-ce "$dir/preview"
        [[ "$output" == *"$dir/apt.log"*unit-start*"$(cat "$dir/result")"* ]]
        [[ "$output" == *"SSH 中斷或 Ctrl-C 不會停止更新，重連後看 $dir/result"*unit-start* ]]
    done
}

@test "沒有 hold 且不需重開時完成更新，不提示手動重開" {
    echo 'Inst example-app (1 Test [amd64])' > "$plan"
    run s apply --yes
    [ "$status" -eq 0 ]
    grep -q '^OK ' "$state"/????????-??????/result
    [[ "$output" != *請手動重開* ]]
    no_call '^apt-mark (unhold|hold)'
    [ ! -e "$state/pending-holds" ]
}

@test "apply 後最新核心仍缺模組時不可重開機" {
    gpu
    pkg nvidia-driver-580 580.1
    touch "$HU_ROOT/boot/vmlinuz-$next"
    echo "Inst linux-modules-nvidia-580-$next (2 Test [amd64])" > "$plan"
    run s apply --yes
    [ "$status" -eq 1 ]
    grep -q '^systemd-run ' "$T/log/calls"
    failed_result NVIDIA
}

@test "一般帳號可以 preview、check、collect" {
    docker_update
    gpu
    touch "$T/log/calls"
    chmod -R a+rX "$T"
    chown 65534 "$T/log/calls"
    local cmd
    for cmd in preview check collect; do
        run setpriv --reuid=65534 --regid=65534 --clear-groups bash "$script" "$cmd"
        [ "$status" -eq 0 ]
        [ -n "$output" ]
    done
    [[ "$output" == *HU:pending=1* ]]
    [ ! -e "$state" ]
    no_call '^sudo '
}

@test "check 偵測載入版本不同、待重開與未恢復的 hold" {
    gpu
    echo 580.2 > "$HU_ROOT/lib/modules/$old/version"
    run s check
    [ "$status" -eq 1 ]
    [[ "$output" == *NG* ]]
    echo 580.1 > "$HU_ROOT/lib/modules/$old/version"
    touch "$HU_ROOT/run/reboot-required"
    run s check
    [ "$status" -eq 1 ]
    rm "$HU_ROOT/run/reboot-required"
    mkdir -p "$state"
    echo example-app > "$state/pending-holds"
    run s check
    [ "$status" -eq 1 ]
    [[ "$output" == *pending-holds* ]]
}

@test "多架構版本保留架構，專用欄位仍依套件名比對，排序使用 C.UTF-8" {
    pkg test-lib 1 install installed amd64 same
    pkg test-lib 2 install installed i386 same
    pkg docker-ce 3 install installed amd64 same
    pkg containerd.io 4 install installed amd64 same
    pkg nvidia-container-toolkit 5 install installed amd64 same
    stub sort '[ "$LC_ALL" = C.UTF-8 ] || exit 1; exec /usr/bin/sort "$@"'
    export LC_ALL=C
    run s collect
    [ "$status" -eq 0 ]
    local field
    for field in 'pkg=test-lib:amd64 1' 'pkg=test-lib:i386 2' docker=3 containerd=4 toolkit=5; do
        grep -Fx "HU:$field" <<< "$output"
    done
    grep -Fx "HU:kernel_next=$old" <<< "$output"
}

@test "collect 收錄 hi、空 docker 群組、缺模組、排序去重的重開原因" {
    docker_update
    pkg nvidia-driver-580 580.1 hold
    echo 'docker:x:1234:' > "$HU_ROOT/group"
    printf 'Test Board\0' > "$HU_ROOT/proc/device-tree/model"
    touch "$HU_ROOT/run/reboot-required"
    printf 'pkg-b\npkg-a\npkg-b\n' > "$HU_ROOT/run/reboot-required.pkgs"
    run s collect
    [ "$status" -eq 0 ]
    local field
    for field in 'os=Test OS' 'model=Test Board' "kernel_next=$old" 'docker_group=<空>' \
        'gpu_next=missing' 'pkg=nvidia-driver-580 580.1' 'docker=1.0' 'pending=1' \
        'holds=docker-ce,nvidia-driver-580' 'autoupdate=off'; do
        grep -Fx "HU:$field" <<< "$output"
    done
    grep -E '^HU:reboot=pkg-a, ?pkg-b$' <<< "$output"
    [ "${lines[-1]}" = HU:end=1 ]
}

@test "collect 分辨無 docker 群組與有成員的群組" {
    run s collect
    [ "$status" -eq 0 ]
    grep -Fx 'HU:docker_group=<無>' <<< "$output"
    echo 'docker:x:1234:user-b,user-a' > "$HU_ROOT/group"
    run s collect
    [ "$status" -eq 0 ]
    grep -E '^HU:docker_group=user-a, ?user-b$' <<< "$output"
}

@test "align 忽略 pending 差異，依群組、登入名與 SSH 選項收集" {
    cp -a "$HU_ROOT" "$T/node-02"
    echo 'Inst example-app (1 Test [amd64])' > "$T/node-02/plan"
    printf '\n# test\nGROUP_other=node-03,node-04\n' >> "$T/config"
    run align --login tester --ssh-opt -4 --group lab
    [ "$status" -eq 0 ]
    grep '^ssh .*-- tester@node-02 bash -s$' "$T/log/calls" | grep -F -- '-4' | grep -F BatchMode=yes | grep -F ConnectTimeout=10
    no_call '^ssh .*node-03|^sudo '
}

@test "align 粗體標示型號與 BIOS 差異，套件預設只統計，--all 列出數字核心" {
    local d=sys/class/dmi/id
    echo Test-A > "$HU_ROOT/$d/product_name"
    echo A01 > "$HU_ROOT/$d/bios_version"
    pkg example-app 1 hold
    pkg "linux-headers-$old" 1
    cp -a "$HU_ROOT" "$T/node-02"
    echo Test-B > "$T/node-02/$d/product_name"
    echo B02 > "$T/node-02/$d/bios_version"
    sed -i "/^Package: example-app$/,/^$/s/^Version: 1$/Version: 2/;s/linux-headers-$old/linux-headers-$next/" "$T/node-02/var/lib/dpkg/status"
    run align
    [ "$status" -eq 2 ]
    [[ "$output" == *'**Test-B**'* && "$output" == *'**B02**'* ]]
    [[ "$output" == *"是 Test-B，基準是 Test-A"* ]]
    [[ "$output" == *"是 B02，基準是 A01"* ]]
    [[ "$output" == *"版本不同 1 個、只在基準有 1 個、只在這台有 1 個"* ]]
    [[ "$output" != *linux-headers-* ]]
    run align --all
    [ "$status" -eq 2 ]
    [[ "$output" == *"linux-headers-$old"* && "$output" == *"linux-headers-$next"* ]]
}

@test "align 列出缺模組不可重開機與待重開的主機" {
    gpu
    cp -a "$HU_ROOT" "$T/node-02"
    rm "$T/node-02/lib/modules/$old/version"
    touch "$T/node-02/run/reboot-required"
    echo libc6 > "$T/node-02/run/reboot-required.pkgs"
    run align
    [ "$status" -eq 2 ]
    [[ "$output" == *missing* ]]
    [[ "$output" == *不可重開機*node-02* ]]
    [[ "$output" == *待重開*node-02* ]]
}

@test "align 連不上仍繼續比對其餘主機，結束碼 3 優先" {
    echo GROUP_lab=node-01,node-02,node-03 > "$T/config"
    cp -a "$HU_ROOT" "$T/node-03"
    echo Test-C > "$T/node-03/sys/class/dmi/id/product_name"
    run align
    [ "$status" -eq 3 ]
    [[ "$output" == *node-02* && "$output" == *Test-C* ]]
}

@test "align 遠端模擬失敗回傳 3" {
    cp -a "$HU_ROOT" "$T/node-02"
    export FAIL_SIM=1
    run align
    [ "$status" -eq 3 ]
    grep -q '^ssh .*node-02 ' "$T/log/calls"
}

@test "align 拒絕格式錯誤與單台群組並指出行號" {
    local bad
    for bad in 'lab=node-01,node-02' 'GROUP_lab=node-01'; do
        printf '# test\n\n%s\n' "$bad" > "$T/config"
        run align
        [[ "$status" != 0 && "$status" != 2 && "$status" != 3 ]]
        [[ "$output" =~ 行[^0-9]*3|3[[:space:]]*行 ]]
        no_call '^ssh '
    done
}

@test "snap 清單查不到只警告，實際 refresh 失敗回傳 1" {
    docker_update
    stub snap 'exit 1'
    run s preview
    [ "$status" -eq 0 ]
    [[ "$output" == *查不到* ]]
    run s apply --yes
    [ "$status" -eq 1 ]
    failed_result snap
    grep -qx 'snap refresh' "$T/log/calls"
    [ "$(cat "$HU_ROOT/holds")" = docker-ce ]
}

@test "核心已固定時以固定的版本判斷下次開機，預覽提醒更新後要取消固定" {
    gpu
    touch "$HU_ROOT/boot/vmlinuz-$next"
    mkdir -p "$HU_ROOT/etc/default/grub.d"
    echo "GRUB_DEFAULT=\"gnulinux-advanced-uuid>gnulinux-$old-advanced-uuid\"" > "$HU_ROOT/etc/default/grub.d/zz-lab-kernel-pin.cfg"
    run s check
    [ "$status" -eq 0 ]
    run s collect
    grep -Fx "HU:kernel_next=$old" <<< "$output"
    grep -Fx "HU:gpu_next=580.1" <<< "$output"
    run s preview
    [[ "$output" != *更新前不可重開機* ]]
    [[ "$output" == *kernel-pin.sh\ remove* ]]
}

pin() {
    mkdir -p "$HU_ROOT/etc/default/grub.d"
    echo "GRUB_DEFAULT=\"gnulinux-advanced-uuid>gnulinux-$old-advanced-uuid\"" > "$HU_ROOT/etc/default/grub.d/zz-lab-kernel-pin.cfg"
}

new_module() {
    touch "$HU_ROOT/boot/vmlinuz-$next"
    mkdir -p "$HU_ROOT/lib/modules/$next"
    echo "$1" > "$HU_ROOT/lib/modules/$next/version"
}

@test "目標核心已開機可用，但計畫移除模組或只換驅動分支時 NG" {
    gpu
    pkg nvidia-driver-580 580.1
    pkg "linux-modules-nvidia-580-$old" 1
    echo "Remv linux-modules-nvidia-580-$old [1]" > "$plan"
    blocked "$old 沒有對應的 NVIDIA 模組"
    echo 'Inst nvidia-driver-590 (590.1-0ubuntu1 Test [amd64])' > "$plan"
    blocked "$old 沒有對應的 NVIDIA 模組"
}

@test "更新後模組與已安裝驅動版本不同時 NG，相同時通過" {
    gpu
    pkg nvidia-driver-580 580.2-0ubuntu1
    echo 'Inst example-app (1 Test [amd64])' > "$plan"
    run s apply --yes
    [ "$status" -eq 1 ]
    failed_result NVIDIA
    echo 580.2 > "$HU_ROOT/lib/modules/$old/version"
    rm -rf "$state"/2*
    run s apply --yes
    [ "$status" -eq 0 ]
}

@test "核心已固定時 result 提示先取消固定，固定的核心缺模組也寫明" {
    gpu
    pin
    new_module 580.1
    touch "$HU_ROOT/run/reboot-required"
    echo 'Inst example-app (1 Test [amd64])' > "$plan"
    run s apply --yes
    [ "$status" -eq 0 ]
    result=$(cat "$state"/2*/result)
    [[ "$result" == *"kernel-pin.sh remove"* ]]
    [[ "$result" != *請手動重開* ]]
    [[ "$result" != *"$old 缺 NVIDIA 模組"* ]]
    rm -rf "$state"/2* "$HU_ROOT/lib/modules/$old"
    run s apply --yes
    [ "$status" -eq 0 ]
    grep -F "$old 缺 NVIDIA 模組" "$state"/2*/result
}
