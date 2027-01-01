#!/usr/bin/env bats

load helper

setup() {
    common_setup
    SCRIPT=/repo/gpu/jetson-stats.sh
    export GPU_ROOT="$R"
    jetson_gpu
    mkdir -p "$T/src"
    echo 'print("測試")' > "$T/src/jetson_exporter.py"
    echo 'jetson_gpu_usage_percent 12' > "$T/metrics"
    echo 'jetson_cpu_freq_hertz{cpu="0"} 1200000' >> "$T/metrics"
    stub systemctl '[[ "$*" == *is-active*jtop.service* && -e "$T/jtop" ]]'
    stub sleep
    stub pip 'exit 1'
    stub pip3 'exit 1'
    stub curl 'case "$*" in
        *127.0.0.1:9101/metrics*) cat "$T/metrics" ;;
        *) while [ "$#" -gt 0 ]; do
            if [ "$1" = -o ]; then echo bad > "$2"; exit; fi
            shift
        done; echo bad ;;
    esac'
    stub python3 '[[ "$*" == *127.0.0.1:9101/metrics* ]] || exit 1; cat "$T/metrics"'
    stub docker 'case "$1" in
        build)
            mkdir -p "$T/context"
            cp -a "${!#}/." "$T/context/" ;;
        run)
            printf "%s\n" "$@" > "$T/run"
            [ -f "$T/exited" ] || touch "$T/running" ;;
        inspect|container)
            [ -f "$T/running" ] || exit 1
            case "$*" in
                *State.Running*) echo true ;;
                *Config.Image*) echo local/jetson-stats:7.3.0 ;;
                *Labels*) sed -n "s/^.*=\\([0-9a-f]\\{64\\}\\)$/\\1/p" "$T/run" ;;
            esac ;;
        ps) [ ! -f "$T/running" ] || echo nas-jetson-stats ;;
        logs) echo 容器啟動失敗 ;;
    esac'
}
teardown() { common_teardown; }
start_stats() { bash "$SCRIPT" here --src "$T/src"; }

@test "非 Jetson 略過 jetson-stats" {
    rm "$R/etc/nv_tegra_release"
    for action in here check remove; do
        run bash "$SCRIPT" "$action"
        [ "$status" -eq 0 ]
        [ "${#lines[@]}" -eq 1 ]
    done
    refute_calls '^(systemctl|docker|curl|python3) '
}

@test "主機 jtop 在跑時不建容器，檢查仍要求 9101 有 GPU 資料" {
    touch "$T/jtop"
    run bash "$SCRIPT" here
    [ "$status" -eq 0 ]
    [[ "$output" == *"使用主機的 jtop"* ]]
    refute_calls '^(docker (build|run)|pip3? |curl|python3)'
    echo 'jetson_gpu_usage_percent 12' > "$T/metrics"
    run bash "$SCRIPT" check
    [ "$status" -eq 0 ]
    echo 'other_metric 1' > "$T/metrics"
    run bash "$SCRIPT" check
    [ "$status" -eq 1 ]
}

@test "用暫存 exporter 建置固定版本映像並以唯讀掛載啟動" {
    paths=(/etc/nv_tegra_release /usr/sbin/nvpmodel /usr/bin/jetson_clocks /etc/nvpmodel /etc/nvpmodel.conf /usr/lib/aarch64-linux-gnu/nvidia /var/lib/nvpmodel)
    mkdir -p "$R"/{usr/sbin,usr/bin,etc/nvpmodel,usr/lib/aarch64-linux-gnu/nvidia,var/lib/nvpmodel}
    touch "$R"/{usr/sbin/nvpmodel,usr/bin/jetson_clocks,etc/nvpmodel.conf}
    run start_stats
    [ "$status" -eq 0 ]
    refute_calls '^pip3? |^curl .*https://'
    calls | grep '^docker build ' | grep -E -- '--network[= ]host' | grep -F local/jetson-stats:7.3.0
    cmp "$T/src/jetson_exporter.py" "$T/context/jetson_exporter.py"
    recipe="$(cat "$T/context/Dockerfile")"
    for part in 'FROM ubuntu:24.04' python3 python3-pip procps 'pip3 install' --no-cache-dir --break-system-packages jetson-stats==7.3.0 prometheus_client==0.26.0 'groupadd -f jtop'; do
        [[ "$recipe" == *"$part"* ]]
    done
    grep -rFq /opt/jetson_exporter.py "$T/context"
    args="$(tr '\n' ' ' < "$T/run")"
    for part in nas-jetson-stats '--restart unless-stopped' --privileged --pid=host '--network host' '--log-opt max-size=10m' '--log-opt max-file=2' local/jetson-stats:7.3.0; do
        [[ "$args" == *"$part"* ]]
    done
    for path in "${paths[@]}"; do
        [[ "$args" == *"$path:$path:ro"* ]]
    done
    for part in /etc/ld.so.conf.d/nvidia.conf ldconfig JTOP_SERVICE=True 'jtop --force' /run/jtop.sock; do
        grep -rFq -- "$part" "$T/context" "$T/run"
    done
    calls | grep -F 'http://127.0.0.1:9101/metrics'
    : > "$T/log/calls"
    run start_stats
    [ "$status" -eq 0 ]
    refute_calls '^docker (build|run|rm) '
    calls | grep -F 'http://127.0.0.1:9101/metrics'
}

@test "未給來源時沿用 exporter 網址，雜湊不合就停止" {
    run bash "$SCRIPT" here
    [ "$status" -eq 1 ]
    url="$(bash -c 'source <(sed "/^MODE=remote/,\$d" /repo/monitor/client/install-gpu-exporter.sh); echo "$JETSON_URL"')"
    [ -n "$url" ]
    calls | grep -F "$url"
    [[ "$output" == *sha256* ]]
    refute_calls '^docker (build|run) '
}

@test "容器啟動後一直沒有 GPU 指標就印出日誌並失敗" {
    echo 'other_metric 1' > "$T/metrics"
    run start_stats
    [ "$status" -eq 1 ]
    [[ "$output" == *容器啟動失敗* ]]
    calls | grep '^docker logs .*nas-jetson-stats'
    calls | grep -F 'http://127.0.0.1:9101/metrics'
    [ "$(calls | grep -c 'http://127.0.0.1:9101/metrics')" -gt 1 ]
    [ "$(calls | awk '/^sleep / {s+=$2} END {print s+0}')" -le 60 ]
}

@test "容器檢查要求服務和指標，移除只清容器與映像" {
    run bash "$SCRIPT" check
    [ "$status" -eq 1 ]
    touch "$T/running"
    run bash "$SCRIPT" check
    [ "$status" -eq 0 ]
    : > "$T/metrics"
    run bash "$SCRIPT" check
    [ "$status" -eq 1 ]
    run bash "$SCRIPT" remove
    [ "$status" -eq 0 ]
    calls | grep -E '^docker (container )?rm .*nas-jetson-stats'
    calls | grep -E '^docker (rmi|image rm) .*local/jetson-stats:7.3.0'
    refute_calls '^systemctl (stop|disable|restart)'
}

@test "容器已結束時即使 9101 有資料也啟動失敗" {
    touch "$T/exited"
    run start_stats
    [ "$status" -eq 1 ]
    [[ "$output" == *容器啟動失敗* ]]
}

@test "start.sh 啟動 jtop 前清除舊 socket" {
    run start_stats
    [ "$status" -eq 0 ]
    awk '/^rm -f \/run\/jtop\.sock$/ {clean=1} /jtop --force/ {ready=clean} END {exit !ready}' "$T/context/start.sh"
}

@test "Jetson 容器只有 GPU 指標時啟動與檢查都失敗" {
    echo 'jetson_gpu_usage_percent 0' > "$T/metrics"
    run start_stats
    [ "$status" -eq 1 ]
    run bash "$SCRIPT" check
    [ "$status" -eq 1 ]
}
