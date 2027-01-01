#!/usr/bin/env bats

load helper

setup() { common_setup; }
teardown() { common_teardown; }

@test "腳本存在而且通過 shellcheck" {
    [ -x "$SCRIPT" ]
    shellcheck "$SCRIPT"
}

@test "沒有 GPU 的機器:here 什麼都不做、正常結束" {
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    [[ "$output" == *"沒有 NVIDIA GPU"* ]]
    refute_calls '^(systemctl|nvidia-ctk cdi generate)'
}

@test "here 不改全域的 nvidia-container-runtime config.toml 與 /etc/docker/daemon.json" {
    x86_gpu; with_refresh_unit; snapshot_globals
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    globals_unchanged
    [ -z "$(grep 'no-cgroups = true' "$R/etc/nvidia-container-runtime/config.toml")" ]
}

@test "here 不建立替代的 nvidia-container-runtime 設定檔" {
    x86_gpu; with_refresh_unit
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    [ -z "$(find "$R" -path "$R/etc/nvidia-container-runtime" -prune -o -name config.toml -print)" ]
}

@test "x86:沒有 CDI spec、有 nvidia-cdi-refresh 時，啟用 refresh 產生 spec" {
    x86_gpu; with_refresh_unit
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    calls | grep -qx 'systemctl enable nvidia-cdi-refresh.path'
    calls | grep -qx 'systemctl start nvidia-cdi-refresh.service'
}

@test "已經有 nvidia.com/gpu 的 CDI spec 時，不重新產生" {
    x86_gpu; with_refresh_unit; with_cdi_spec
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    refute_calls '^systemctl (enable|start)'
    refute_calls 'nvidia-ctk cdi generate'
}

@test "here:cdi list 第一行是 nvidia.com/gpu=all、後面還有大量輸出時，不重新產生 spec" {
    x86_gpu; with_refresh_unit
    echo nvidia.com/gpu=all > "$T/cdi-list"
    seq -f 'nvidia.com/gpu=%.0f' 20000 >> "$T/cdi-list"
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    refute_calls '^systemctl (enable|start)'
    refute_calls 'nvidia-ctk cdi generate'
}

@test "沒有 nvidia-cdi-refresh 的 toolkit:nvidia-ctk cdi generate 到 /etc/cdi(重開機後還在)" {
    x86_gpu
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    calls | grep -q "nvidia-ctk cdi generate --output=$R/etc/cdi/nvidia.yaml"
    refute_calls "--output=$R/var/run/cdi"
}

@test "remove 還原 here 產生 spec 前原有的 /etc/cdi/nvidia.yaml" {
    x86_gpu
    printf 'cdiVersion: 0.7.0\nkind: custom.com/gpu\n' > "$R/etc/cdi/nvidia.yaml"
    sha256sum "$R/etc/cdi/nvidia.yaml" > "$T/spec.sha"
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    grep -qx generated "$R/etc/cdi/nvidia.yaml"
    run "$SCRIPT" remove
    [ "$status" -eq 0 ]
    sha256sum -c --quiet "$T/spec.sha"
}

@test "remove 拿掉 here 新建的 /etc/cdi/nvidia.yaml" {
    x86_gpu
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    [ -s "$R/etc/cdi/nvidia.yaml" ]
    run "$SCRIPT" remove
    [ "$status" -eq 0 ]
    [ ! -e "$R/etc/cdi/nvidia.yaml" ]
}

@test "here 不重啟、不 reload docker、containerd、k3s" {
    x86_gpu; with_refresh_unit
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    refute_calls '^systemctl (restart|reload|try-restart|reload-or-restart|stop|kill) .*(docker|containerd|k3s)'
}

@test "沒有 nvidia-ctk 時報錯，不改任何東西" {
    x86_gpu; snapshot_globals
    rm -f "$T/bin/nvidia-ctk"
    run "$SCRIPT" here
    [ "$status" -ne 0 ]
    [[ "$output" == *"nvidia-container-toolkit"* ]]
    globals_unchanged
}

@test "Jetson:用同一套 CDI(refresh 在 Tegra 上自動選 csv),不碰 host-files-for-container.d" {
    jetson_gpu; with_refresh_unit
    mkdir -p "$R/etc/nvidia-container-runtime/host-files-for-container.d"
    echo 'dev, /dev/nvmap' > "$R/etc/nvidia-container-runtime/host-files-for-container.d/devices.csv"
    sha256sum "$R/etc/nvidia-container-runtime/host-files-for-container.d/devices.csv" > "$T/csv.sha"
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    calls | grep -qx 'systemctl enable nvidia-cdi-refresh.path'
    sha256sum -c --quiet "$T/csv.sha"
}

@test "here 記下自己做過的事，remove 只還原這些" {
    x86_gpu; with_refresh_unit
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    [ -s "$R/var/lib/rootless-gpu/state" ]
    echo generated > "$R/var/run/cdi/nvidia.yaml"
    : > "$T/log/calls"
    run "$SCRIPT" remove
    [ "$status" -eq 0 ]
    calls | grep -qx 'systemctl disable --now nvidia-cdi-refresh.path'
    [ ! -e "$R/var/run/cdi/nvidia.yaml" ]
}

@test "remove 不刪原本就有的 CDI spec、不停原本就開的 refresh" {
    x86_gpu; with_refresh_unit; with_cdi_spec
    run "$SCRIPT" here
    : > "$T/log/calls"
    run "$SCRIPT" remove
    [ "$status" -eq 0 ]
    [ -f "$R/var/run/cdi/nvidia.yaml" ]
    refute_calls 'systemctl disable'
}

@test "check:用使用者的 rootless docker 跑 --device nvidia.com/gpu=all" {
    x86_gpu; with_cdi_spec
    stub docker 'case "$*" in *info*) echo "cdi: nvidia.com/gpu=all" ;; *) echo "GPU 0: NVIDIA RTX 2000 Ada Generation" ;; esac'
    run "$SCRIPT" check --user alice
    [ "$status" -eq 0 ]
    calls | grep -q -- '--device nvidia.com/gpu=all'
    refute_calls ' --runtime( |=)'
    [[ "$output" == *"OK"* ]]
}

@test "check:docker info 第一行是 nvidia.com/gpu=all、後面還有大量輸出時，不誤報 NG" {
    x86_gpu; with_cdi_spec
    stub docker 'case "$*" in *info*) echo nvidia.com/gpu=all; seq -f "nvidia.com/gpu=%.0f" 20000 ;; *) echo "GPU 0: NVIDIA RTX 2000 Ada Generation" ;; esac'
    run "$SCRIPT" check --user alice
    [[ "$output" != *"看不到 nvidia.com/gpu=all"* ]]
    [ "$status" -eq 0 ]
    calls | grep -q -- '--device nvidia.com/gpu=all'
}

@test "check --user 沒給帳號時顯示用法並以 2 結束" {
    run "$SCRIPT" check --user
    [ "$status" -eq 2 ]
    [[ "$output" == *"用法"* ]]
}

@test "check:沒有 CDI spec 時回報 NG" {
    x86_gpu
    stub docker 'case "$*" in *info*) echo "cdi: nvidia.com/gpu=all" ;; *) exit 125 ;; esac'
    run "$SCRIPT" check --user alice
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"* ]]
}

@test "Jetson here:寫 udev 規則讓所有人都能用 GPU,不改 99-tegra-devices.rules" {
    jetson_gpu; with_refresh_unit
    mkdir -p "$R/etc/udev/rules.d"
    echo 'KERNEL=="nvmap" OWNER="root" GROUP="video" MODE="0440"' > "$R/etc/udev/rules.d/99-tegra-devices.rules"
    sha256sum "$R/etc/udev/rules.d/99-tegra-devices.rules" > "$T/tegra.sha"
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    f="$R/etc/udev/rules.d/99-zz-nas-gpu-all-users.rules"
    grep -q 'KERNEL=="nvmap", MODE="0444"' "$f"
    grep -q 'nvhost-gpu' "$f"
    grep -q 'SUBSYSTEM=="nvidia-gpu-v2"' "$f"
    [ -z "$(grep -E 'prof|dbg|ctxsw|nvdla|pva' "$f")" ]
    sha256sum -c --quiet "$T/tegra.sha"
    calls | grep -qx 'udevadm control --reload'
    calls | grep -q '^udevadm trigger --settle --action=change'
}

@test "Jetson here:開放 host1x 的 render node(CUDA 要用),display 的 render node 不動" {
    jetson_gpu; with_refresh_unit
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    f="$R/etc/udev/rules.d/99-zz-nas-gpu-all-users.rules"
    grep -qx 'SUBSYSTEM=="drm", KERNEL=="renderD\*", SUBSYSTEMS=="host1x", MODE="0666"' "$f"
    [ "$(grep -c 'SUBSYSTEM=="drm"' "$f")" -eq 1 ]
    [ -z "$(grep -E 'card|controlD' "$f")" ]
    calls | grep -qx 'udevadm trigger --settle --action=change --subsystem-match=drm --sysname-match=renderD\*'
}

@test "Jetson here:不寫比對不到的 power 規則(power 節點的 subsystem 不同)" {
    jetson_gpu; with_refresh_unit
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    [ -z "$(grep power "$R/etc/udev/rules.d/99-zz-nas-gpu-all-users.rules")" ]
}

@test "Jetson remove:拿掉規則後也重新套用 render node 的權限" {
    jetson_gpu; with_refresh_unit
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    : > "$T/log/calls"
    run "$SCRIPT" remove
    [ "$status" -eq 0 ]
    calls | grep -qx 'udevadm trigger --settle --action=add --subsystem-match=drm --sysname-match=renderD\*'
    [ "$(calls | grep -n 'udevadm control --reload' | cut -d: -f1)" -lt "$(calls | grep -n 'sysname-match=renderD' | cut -d: -f1)" ]
}

@test "Jetson here/remove:每個 trigger 都只等自己的事件(--settle),不等全系統" {
    jetson_gpu; with_refresh_unit
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    run "$SCRIPT" remove
    [ "$status" -eq 0 ]
    calls | grep -q '^udevadm trigger'
    [ -z "$(calls | grep '^udevadm trigger' | grep -v -- ' --settle ')" ]
    refute_calls ' --name-match'
    refute_calls '^udevadm settle'
}

@test "Jetson check:host1x 不是第一個 render node 時也找得到" {
    jetson_gpu; with_cdi_spec
    mkdir -p "$R/sys/bus/host1x" "$R/sys/bus/platform" "$R/sys/class/drm/renderD128/device" "$R/sys/class/drm/renderD129/device"
    ln -s "$R/sys/bus/platform" "$R/sys/class/drm/renderD128/device/subsystem"
    ln -s "$R/sys/bus/host1x" "$R/sys/class/drm/renderD129/device/subsystem"
    stub docker 'case "$*" in *info*) echo "cdi: nvidia.com/gpu=all" ;; *) echo "GPU 0: Orin (nvgpu)" ;; esac'
    run "$SCRIPT" check --user alice
    [ "$status" -eq 0 ]
    calls | grep -q -- ' /dev/dri/renderD129$'
    refute_calls 'renderD128'
}

@test "Jetson check:容器裡沒有 render node 時不會建出普通檔案而誤報 OK" {
    jetson_gpu; jetson_render_nodes; with_cdi_spec
    mkdir -p "$R/dev/dri"
    stub docker 'case "$*" in *info*) echo "cdi: nvidia.com/gpu=all" ;; *"<>"*) exec sh -c "${@: -3:1}" _ "'"$R"'${!#}" ;; *) echo "GPU 0: Orin (nvgpu)" ;; esac'
    run "$SCRIPT" check --user alice
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"* ]]
    [ ! -e "$R/dev/dri/renderD128" ]
}

@test "here 重跑時 state 不重複記錄" {
    jetson_gpu; with_refresh_unit
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    rm -f "$R/etc/udev/rules.d/99-zz-nas-gpu-all-users.rules"
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    [ "$(grep -cx udev "$R/var/lib/rootless-gpu/state")" -eq 1 ]
}

@test "沒有 spec 但 refresh 原本就開著時，不記成 here 開的(remove 不會關掉它)" {
    x86_gpu; with_refresh_unit
    stub systemctl 'case "$*" in is-enabled*) echo enabled ;; "start nvidia-cdi-refresh.service") echo nvidia.com/gpu=all > "'"$T"'/cdi-list" ;; esac'
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    refute_calls '^systemctl enable'
    calls | grep -qx 'systemctl start nvidia-cdi-refresh.path'
    ! grep -qx refresh "$R/var/lib/rootless-gpu/state" || false
    echo generated > "$R/var/run/cdi/nvidia.yaml"
    : > "$T/log/calls"
    run "$SCRIPT" remove
    [ "$status" -eq 0 ]
    refute_calls 'systemctl disable'
    [ -f "$R/var/run/cdi/nvidia.yaml" ]
}

@test "refresh 只是 enabled-runtime 時當成沒開，永久啟用並記錄" {
    x86_gpu; with_refresh_unit
    stub systemctl 'case "$*" in "is-enabled nvidia-cdi-refresh.path") echo enabled-runtime ;; "start nvidia-cdi-refresh.service") echo nvidia.com/gpu=all > "'"$T"'/cdi-list" ;; esac'
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    calls | grep -qx 'systemctl enable nvidia-cdi-refresh.path'
    grep -qx refresh "$R/var/lib/rootless-gpu/state"
}

@test "enable 成功但產生 spec 失敗時也記下 refresh,重跑成功後 remove 會關掉它" {
    x86_gpu; with_refresh_unit
    stub systemctl 'case "$*" in is-enabled*) [ -e "'"$T"'/enabled-${!#}" ] && echo enabled; exit 0 ;; enable*) : > "'"$T"'/enabled-${!#}" ;; "start nvidia-cdi-refresh.service") [ -e "'"$T"'/svc-ok" ] || exit 1; echo nvidia.com/gpu=all > "'"$T"'/cdi-list" ;; esac'
    run "$SCRIPT" here
    [ "$status" -ne 0 ]
    : > "$T/svc-ok"
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    [ "$(grep -cx refresh "$R/var/lib/rootless-gpu/state")" -eq 1 ]
    : > "$T/log/calls"
    run "$SCRIPT" remove
    [ "$status" -eq 0 ]
    calls | grep -qx 'systemctl disable --now nvidia-cdi-refresh.path'
}

@test "Jetson check:nvidia-smi 成功但容器裡打不開 host1x render node 時回報 NG" {
    jetson_gpu; jetson_render_nodes; with_cdi_spec
    stub docker 'case "$*" in *info*) echo "cdi: nvidia.com/gpu=all" ;; *"<>"*) echo "sh: 1: cannot open /dev/dri/renderD128: Permission denied"; exit 2 ;; *) echo "GPU 0: Orin (nvgpu)" ;; esac'
    run "$SCRIPT" check --user alice
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"* ]]
    [[ "$output" == *"/dev/dri/renderD128"* ]]
}

@test "Jetson check:在使用者的 rootless 容器裡以讀寫開啟 host1x render node" {
    jetson_gpu; jetson_render_nodes; with_cdi_spec
    stub docker 'case "$*" in *info*) echo "cdi: nvidia.com/gpu=all" ;; *) echo "GPU 0: Orin (nvgpu)" ;; esac'
    run "$SCRIPT" check --user alice
    [ "$status" -eq 0 ]
    calls | grep -qF -- '--device nvidia.com/gpu=all ubuntu:24.04 sh -c [ -c "$1" ] && : <> "$1" _ /dev/dri/renderD128'
    refute_calls 'renderD129'
    [[ "$output" == *"OK"* ]]
}

@test "Jetson check:找不到 host1x render node 時回報 NG" {
    jetson_gpu; with_cdi_spec
    stub docker 'case "$*" in *info*) echo "cdi: nvidia.com/gpu=all" ;; *) echo "GPU 0: Orin (nvgpu)" ;; esac'
    run "$SCRIPT" check --user alice
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"* ]]
}

@test "x86 here 不寫 udev 規則(/dev/nvidia* 本來就是 0666)" {
    x86_gpu; with_refresh_unit
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    [ ! -e "$R/etc/udev/rules.d/99-zz-nas-gpu-all-users.rules" ]
    refute_calls '^udevadm'
}

@test "here 使用相容於 Ubuntu 22.04 的 tmpfiles.d 規則，開機建立 /run/cdi" {
    x86_gpu; with_refresh_unit
    rmdir "$R/var/run/cdi"
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    grep -qx 'd /run/cdi 0755 root root -' "$R/etc/tmpfiles.d/nas-rootless-gpu.conf"
    [ -d "$R/var/run/cdi" ]
}

@test "check:rootless docker 看不到 nvidia.com/gpu=all 時提示重啟該使用者的 dockerd" {
    x86_gpu; with_cdi_spec
    stub docker 'case "$*" in *info*) echo "" ;; *) exit 125 ;; esac'
    run "$SCRIPT" check --user alice
    [ "$status" -ne 0 ]
    [[ "$output" == *"systemctl --user restart docker"* ]]
}

@test "remove 拿掉 here 寫的 udev 規則與 tmpfiles.d" {
    jetson_gpu; with_refresh_unit
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    run "$SCRIPT" remove
    [ "$status" -eq 0 ]
    [ ! -e "$R/etc/udev/rules.d/99-zz-nas-gpu-all-users.rules" ]
    [ ! -e "$R/etc/tmpfiles.d/nas-rootless-gpu.conf" ]
}

@test "非 root 執行 here 時拒絕" {
    x86_gpu
    stub id 'case "$*" in -u) echo 1000 ;; *) /usr/bin/id "$@" ;; esac'
    run "$SCRIPT" here
    [ "$status" -ne 0 ]
    [[ "$output" == *"要用 root 執行"* ]]
}

@test "refresh enable 成功但 start 失敗時也已記錄,remove 會關掉它" {
    x86_gpu; with_refresh_unit
    stub systemctl 'case "$*" in is-enabled*) [ -e "'"$T"'/enabled-${!#}" ] && echo enabled; exit 0 ;; enable*) : > "'"$T"'/enabled-${!#}" ;; "start nvidia-cdi-refresh.path") exit 1 ;; esac'
    run "$SCRIPT" here
    [ "$status" -ne 0 ]
    grep -qx refresh "$R/var/lib/rootless-gpu/state"
    : > "$T/log/calls"
    run "$SCRIPT" remove
    [ "$status" -eq 0 ]
    calls | grep -qx 'systemctl disable --now nvidia-cdi-refresh.path'
}

@test "refresh 的 .service 也要 enable(開機才會重新產生 /run/cdi 的 spec),remove 時一併 disable" {
    x86_gpu; with_refresh_unit
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    calls | grep -qx 'systemctl enable nvidia-cdi-refresh.service'
    grep -qx refresh-service "$R/var/lib/rootless-gpu/state"
    : > "$T/log/calls"
    run "$SCRIPT" remove
    [ "$status" -eq 0 ]
    calls | grep -qx 'systemctl disable nvidia-cdi-refresh.service'
}

@test "refresh 跑完還是沒有 spec 時報錯(service 的 Condition 不成立會靜默跳過)" {
    x86_gpu; with_refresh_unit
    stub systemctl 'case "$*" in is-enabled*) exit 1 ;; esac'
    run "$SCRIPT" here
    [ "$status" -ne 0 ]
    [[ "$output" == *"沒有產生"* ]]
}

@test "Jetson:nvmap 用 sysname 比對 trigger(節點不存在時不會讓 remove 中斷)" {
    jetson_gpu; with_refresh_unit
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    run "$SCRIPT" remove
    [ "$status" -eq 0 ]
    [ "$(calls | grep -cx 'udevadm trigger --settle --action=change --sysname-match=nvmap')" -eq 2 ]
}

@test "check:帳號不存在時指出找不到的帳號" {
    x86_gpu; with_cdi_spec
    run "$SCRIPT" check --user nosuch
    [ "$status" -eq 1 ]
    [[ "$output" == *"找不到帳號 nosuch"* ]]
}

@test "check:使用 RG_DOCKER 指定的執行檔與乾淨的 rootless 環境" {
    x86_gpu; with_cdi_spec
    stub docker '
        echo "${DOCKER_CONTEXT+set}|${DOCKER_HOST-}|${HOME-}" >> "'"$T"'/log/docker-env"
        case "$*" in
            *info*) echo nvidia.com/gpu=all ;;
            *) echo "GPU 0: NVIDIA RTX 2000 Ada Generation" ;;
        esac'
    mv "$T/bin/docker" "$T/docker"
    export RG_DOCKER="$T/docker" DOCKER_CONTEXT=foo HOME=/root
    stub docker 'exit 125'
    run "$SCRIPT" check --user alice
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$T/log/docker-env")" -ge 2 ]
    while IFS='|' read -r context host home; do
        [ -z "$context" ]
        [ "$host" = unix:///run/user/5001/docker.sock ]
        [ -n "$home" ]
        [ "$home" != /root ]
    done < "$T/log/docker-env"
}

@test "check:docker.sock 是普通檔案時回報 NG 且不呼叫 docker" {
    x86_gpu; with_cdi_spec
    rm "$R/run/user/5001/docker.sock"
    : > "$R/run/user/5001/docker.sock"
    stub docker
    run "$SCRIPT" check --user alice
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG"*"rootless dockerd 沒有在跑"* ]]
    refute_calls '^docker '
}

@test "x86:只有 /proc/driver/nvidia/version 也會設定 GPU" {
    mkdir -p "$R/proc/driver/nvidia"
    : > "$R/proc/driver/nvidia/version"
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    [[ "$output" != *"沒有 NVIDIA GPU"* ]]
    [ -s "$R/etc/cdi/nvidia.yaml" ]
    refute_calls '^udevadm'
}

@test "Jetson:同時有 nv_tegra_release 和 nvidiactl 仍寫入 udev 規則" {
    jetson_gpu; x86_gpu; with_refresh_unit
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    [ -s "$R/etc/udev/rules.d/99-zz-nas-gpu-all-users.rules" ]
}

@test "沒有 refresh 時 cdi generate 成功但 cdi list 仍為空就報錯" {
    x86_gpu
    export FAKE_EMPTY_LIST=1
    : > "$T/cdi-list"
    run "$SCRIPT" here
    [ "$status" -ne 0 ]
    [[ "$output" == *"CDI spec"* ]]
    calls | awk '/^nvidia-ctk cdi generate / { generated=1 }
                 /^nvidia-ctk cdi list$/ && generated { checked=1 }
                 END { exit !checked }'
}

@test "refresh:只有 .path 原本啟用，remove 刪除新產生的 spec" {
    x86_gpu; with_refresh_unit
    export FAKE_ENABLED_UNIT=path
    [ ! -e "$R/var/run/cdi/nvidia.yaml" ]
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    [ -s "$R/var/run/cdi/nvidia.yaml" ]
    run "$SCRIPT" remove
    [ "$status" -eq 0 ]
    [ ! -e "$R/var/run/cdi/nvidia.yaml" ]
}

@test "refresh:只有 .service 原本啟用，remove 保留新產生的 spec" {
    x86_gpu; with_refresh_unit
    export FAKE_ENABLED_UNIT=service
    [ ! -e "$R/var/run/cdi/nvidia.yaml" ]
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    [ -s "$R/var/run/cdi/nvidia.yaml" ]
    run "$SCRIPT" remove
    [ "$status" -eq 0 ]
    [ -s "$R/var/run/cdi/nvidia.yaml" ]
}

@test "Jetson remove:systemctl disable 失敗仍清除 udev、tmpfiles 和 state" {
    jetson_gpu; with_refresh_unit
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    rule="$R/etc/udev/rules.d/99-zz-nas-gpu-all-users.rules"
    tmpfiles="$R/etc/tmpfiles.d/nas-rootless-gpu.conf"
    state="$R/var/lib/rootless-gpu/state"
    [ -s "$rule" ]
    [ -s "$tmpfiles" ]
    [ -s "$state" ]
    stub systemctl 'case "$1" in disable) exit 1 ;; esac'
    run "$SCRIPT" remove
    [ "$status" -eq 0 ]
    calls | grep -q '^systemctl disable '
    [ ! -e "$rule" ]
    [ ! -e "$tmpfiles" ]
    [ ! -e "$state" ]
}

@test "x86:umask 077 下 here 建立的 CDI 目錄為 755，spec 和 tmpfiles 為 644" {
    x86_gpu
    rmdir "$R/var/run/cdi" "$R/etc/cdi"
    umask 077
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$R/var/run/cdi")" = 755 ]
    [ "$(stat -c %a "$R/etc/cdi")" = 755 ]
    [ "$(stat -c %a "$R/etc/cdi/nvidia.yaml")" = 644 ]
    [ "$(stat -c %a "$R/etc/tmpfiles.d/nas-rootless-gpu.conf")" = 644 ]
}

@test "Jetson:umask 077 下 here 寫入的 udev 規則為 644" {
    jetson_gpu
    umask 077
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$R/etc/udev/rules.d/99-zz-nas-gpu-all-users.rules")" = 644 ]
}

@test "CDI：保留既有目錄及其權限" {
    x86_gpu
    chmod 0700 "$R/etc/cdi"
    chmod 0750 "$R/var/run/cdi"
    for action in here remove; do
        run "$SCRIPT" "$action"
        [ "$status" -eq 0 ]
        [ "$(stat -c %a "$R/etc/cdi")" = 700 ]
        [ "$(stat -c %a "$R/var/run/cdi")" = 750 ]
    done
}

@test "CDI：remove 只移除 here 新建的空目錄" {
    x86_gpu
    rmdir "$R/etc/cdi" "$R/var/run/cdi"
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    touch "$R/var/run/cdi/other.yaml"
    run "$SCRIPT" remove
    [ "$status" -eq 0 ]
    [ ! -e "$R/etc/cdi" ]
    [ -f "$R/var/run/cdi/other.yaml" ]
}

@test "CDI：備份遺失時警告並繼續清理" {
    x86_gpu
    echo original > "$R/etc/cdi/nvidia.yaml"
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    rm "$R/var/lib/rootless-gpu/nvidia.yaml"
    cp "$R/etc/cdi/nvidia.yaml" "$T/current.yaml"
    run "$SCRIPT" remove
    [ "$status" -eq 0 ]
    [[ "$output" == *"警告"*"/var/lib/rootless-gpu/nvidia.yaml"* ]]
    [ -s "$R/etc/cdi/nvidia.yaml" ]
    cmp "$T/current.yaml" "$R/etc/cdi/nvidia.yaml"
    [ ! -e "$R/etc/tmpfiles.d/nas-rootless-gpu.conf" ]
    [ ! -e "$R/var/lib/rootless-gpu/state" ]
}

host_check_ng() {
    run "$SCRIPT" check
    [ "$status" -eq 1 ]
    [[ "$output" == *"  NG   "* ]]
}

@test "不給帳號時檢查 CDI 的 all 與 tmpfiles，不呼叫 Docker" {
    x86_gpu; with_cdi_spec
    stub docker 'exit 1'
    mkdir -p "$R/etc/tmpfiles.d"
    host_check_ng
    touch "$R/etc/tmpfiles.d/nas-rootless-gpu.conf"
    run "$SCRIPT" check
    [ "$status" -eq 0 ]
    [[ "$output" == *"  OK   "* ]]
    echo nvidia.com/gpu=0 > "$T/cdi-list"
    host_check_ng
    refute_calls '^(runuser|docker) '
}

@test "動態 CDI 必須同時啟用 refresh 的 path 和 service，靜態檔免查" {
    x86_gpu; with_cdi_spec; with_refresh_unit
    mkdir -p "$R/etc/tmpfiles.d"
    touch "$R/etc/tmpfiles.d/nas-rootless-gpu.conf"
    for unit in path service; do
        export FAKE_ENABLED_UNIT="$unit"
        host_check_ng
    done
    stub systemctl 'case "$1" in is-enabled) echo enabled ;; esac'
    run "$SCRIPT" check
    [ "$status" -eq 0 ]
    mv "$R/var/run/cdi/nvidia.yaml" "$R/etc/cdi/"
    stub systemctl 'exit 1'
    : > "$T/log/calls"
    run "$SCRIPT" check
    [ "$status" -eq 0 ]
    refute_calls '^systemctl is-enabled'
}

@test "Jetson 不給帳號時仍檢查 GPU 的 udev 規則" {
    jetson_gpu; with_cdi_spec
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    run "$SCRIPT" check
    [ "$status" -eq 0 ]
    rm "$R/etc/udev/rules.d/99-zz-nas-gpu-all-users.rules"
    host_check_ng
    [[ "$output" == *udev* ]]
}
