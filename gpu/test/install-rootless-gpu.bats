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
    calls | grep -qx 'systemctl enable --now nvidia-cdi-refresh.path'
    calls | grep -qx 'systemctl start nvidia-cdi-refresh.service'
}

@test "已經有 nvidia.com/gpu 的 CDI spec 時，不重新產生" {
    x86_gpu; with_refresh_unit; with_cdi_spec
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    refute_calls '^systemctl (enable|start)'
    refute_calls 'nvidia-ctk cdi generate'
}

@test "沒有 nvidia-cdi-refresh 的 toolkit:nvidia-ctk cdi generate 到 /etc/cdi(重開機後還在)" {
    x86_gpu
    FAKE_CTK_VERSION=1.17.8 run "$SCRIPT" here
    [ "$status" -eq 0 ]
    calls | grep -q "nvidia-ctk cdi generate --output=$R/etc/cdi/nvidia.yaml"
    refute_calls "--output=$R/var/run/cdi"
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
    calls | grep -qx 'systemctl enable --now nvidia-cdi-refresh.path'
    sha256sum -c --quiet "$T/csv.sha"
}

@test "here 記下自己做過的事，remove 只還原這些" {
    x86_gpu; with_refresh_unit
    run "$SCRIPT" here
    [ "$status" -eq 0 ]
    [ -s "$R/var/lib/rootless-gpu/state" ]
    : > "$T/log/calls"
    run "$SCRIPT" remove
    [ "$status" -eq 0 ]
    calls | grep -qx 'systemctl disable --now nvidia-cdi-refresh.path'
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
    stub docker 'echo "GPU 0: NVIDIA RTX 2000 Ada Generation"'
    run "$SCRIPT" check --user alice
    [ "$status" -eq 0 ]
    calls | grep -q -- '--device nvidia.com/gpu=all'
    refute_calls ' --runtime( |=)'
    [[ "$output" == *"OK"* ]]
}

@test "check:沒有 CDI spec 時回報 NG" {
    x86_gpu
    stub docker 'exit 125'
    run "$SCRIPT" check --user alice
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"* ]]
}

@test "Jetson check:使用者不在 video 群組時回報 NG 並說明原因(解法待 owner 決定，這裡只測症狀)" {
    jetson_gpu; with_cdi_spec
    stub docker 'exit 0'
    FAKE_GROUPS="users" run "$SCRIPT" check --user alice
    [ "$status" -ne 0 ]
    [[ "$output" == *"video"* ]]
}

@test "非 root 執行 here 時拒絕" {
    x86_gpu
    stub id 'case "$*" in -u) echo 1000 ;; *) /usr/bin/id "$@" ;; esac'
    run "$SCRIPT" here
    [ "$status" -ne 0 ]
    [[ "$output" == *"要用 root 執行"* ]]
}
