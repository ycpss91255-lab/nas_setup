#!/usr/bin/env bats

load ../../onboard/test/helper

setup() {
    common_setup
    SCRIPT=/repo/monitor/client/install-gpu-exporter.sh
    stub docker 'case "$*" in
        *inspect*nas-jetson-stats*) echo true ;;
        *ps*) echo nas-jetson-stats ;;
        *) exit 1 ;;
    esac'
    stub systemctl 'exit 1'
    stub python3 '[[ "$*" == *127.0.0.1:9101/metrics* ]] || exit 1; cat "$T/metrics"'
    stub curl '[[ "$*" == *127.0.0.1:9101/metrics* ]] || exit 1; cat "$T/metrics"'
    stub sleep
    touch "$T/tegra"
    setup_done
    ln -s "$T/tegra" /etc/nv_tegra_release
}
teardown() {
    setup_ok || return 0
    if [ "$(readlink /etc/nv_tegra_release)" = "$T/tegra" ]; then rm /etc/nv_tegra_release; fi
    common_teardown
}

@test "Jetson 容器提供 GPU 資料時驗證 9101，不建立 systemd 服務" {
    echo 'jetson_gpu_usage_percent 0' > "$T/metrics"
    echo 'jetson_cpu_freq_hertz{cpu="0"} 1200000' >> "$T/metrics"
    run bash "$SCRIPT" here
    [ "$status" -eq 0 ]
    [[ "$output" == *"GPU 資料由 nas-jetson-stats 容器提供"* ]]
    calls | grep -F 'http://127.0.0.1:9101/metrics'
    ! calls | grep -E '^systemctl (enable|start|restart|daemon-reload)' || false
    [ ! -e /etc/systemd/system/nas-gpu-exporter.service ]
}

@test "Jetson 容器在跑但缺 GPU 指標時安裝失敗" {
    echo 'other_metric 1' > "$T/metrics"
    run bash "$SCRIPT" here
    [ "$status" -ne 0 ]
    calls | grep -F 'http://127.0.0.1:9101/metrics'
    [ ! -e /etc/systemd/system/nas-gpu-exporter.service ]
}

@test "Jetson 容器只有 GPU 指標時安裝失敗" {
    echo 'jetson_gpu_usage_percent 0' > "$T/metrics"
    run bash "$SCRIPT" here
    [ "$status" -ne 0 ]
    [[ "$output" == *9101* ]]
}
