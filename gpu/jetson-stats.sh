#!/usr/bin/env bash
set -euo pipefail

ROOT="${GPU_ROOT:-}"
DIR="$(dirname "${BASH_SOURCE[0]}")"
NAME=nas-jetson-stats
IMAGE=local/jetson-stats:7.3.0

die() { echo "錯誤：$*" >&2; exit 1; }
host_jtop() { systemctl is-active --quiet jtop.service; }
running() { [ "$(docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null)" = true ]; }
metrics() {
    curl -fsS --max-time 1 http://127.0.0.1:9101/metrics 2>/dev/null |
        awk -v source="${1:-container}" '/^jetson_gpu_usage_percent(\{|[[:space:]])/ {gpu=1}
             /^jetson_cpu_freq_hertz\{/ {cpu=1}
             END {exit !(gpu && (source == "host" || cpu))}'
}

fetch_exporter() (
    source <(sed '/^MODE=remote/,$d' "$DIR/../monitor/client/install-gpu-exporter.sh")
    get_file "$1" jetson_exporter.py "$JETSON_URL" "$JETSON_SHA"
)

here() (
    if host_jtop; then echo "使用主機的 jtop"; return; fi
    local src="$1" tmp path hash deadline attempt
    local args=(--name "$NAME" --restart unless-stopped --privileged --pid=host --network host
                --log-opt max-size=10m --log-opt max-file=2)
    for path in /etc/nv_tegra_release /usr/sbin/nvpmodel /usr/bin/jetson_clocks /etc/nvpmodel \
                /etc/nvpmodel.conf /usr/lib/aarch64-linux-gnu/nvidia /var/lib/nvpmodel; do
        [ ! -e "$ROOT$path" ] || args+=(-v "$ROOT$path:$path:ro")
    done
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    if [ -n "$src" ]; then cp "$src/jetson_exporter.py" "$tmp/"
    else fetch_exporter "$tmp"; fi
    cat > "$tmp/Dockerfile" <<'DOCKER'
FROM ubuntu:24.04
RUN apt-get update && apt-get install -y --no-install-recommends python3 python3-pip procps && rm -rf /var/lib/apt/lists/*
RUN pip3 install --no-cache-dir --break-system-packages jetson-stats==7.3.0 prometheus_client==0.26.0 && groupadd -f jtop
COPY jetson_exporter.py start.sh /opt/
CMD ["bash", "/opt/start.sh"]
DOCKER
    cat > "$tmp/start.sh" <<'START'
set -eu
echo /usr/lib/aarch64-linux-gnu/nvidia > /etc/ld.so.conf.d/nvidia.conf
ldconfig
rm -f /run/jtop.sock
JTOP_SERVICE=True jtop --force &
pid=$!
for ((i=0; i<30; i++)); do
    [ ! -S /run/jtop.sock ] || break
    kill -0 "$pid" || exit 1
    sleep 1
done
[ -S /run/jtop.sock ] || { echo "等不到 /run/jtop.sock" >&2; exit 1; }
python3 /opt/jetson_exporter.py &
wait -n
START
    hash="$(cd "$tmp" && { printf '%s\0' "${args[@]}"; sha256sum Dockerfile start.sh jetson_exporter.py; } | sha256sum | cut -d' ' -f1)"
    if running && [ "$(docker inspect -f '{{.Config.Image}}' "$NAME")" = "$IMAGE" ] &&
        [ "$(docker inspect -f '{{index .Config.Labels "nas.config"}}' "$NAME")" = "$hash" ] && metrics; then
        echo "$NAME 設定相同，9101 已有 GPU 資料"
        return
    fi
    docker build --network host -t "$IMAGE" "$tmp"
    if docker container inspect "$NAME" >/dev/null 2>&1; then docker rm -f "$NAME"; fi
    docker run -d "${args[@]}" --label "nas.config=$hash" "$IMAGE"
    deadline=$((SECONDS+60))
    for ((attempt=0; attempt<60 && SECONDS<deadline; attempt++)); do
        if metrics && running; then echo "$NAME 已在 9101 提供 GPU 資料"; return; fi
        (( SECONDS >= deadline )) || sleep 1
    done
    docker logs --tail 100 "$NAME" >&2 || true
    die "$NAME 未執行或 9101 缺少 jetson_gpu_usage_percent 或 jetson_cpu_freq_hertz"
)

if [ ! -e "$ROOT/etc/nv_tegra_release" ]; then echo "  OK   非 Jetson，略過 jetson-stats"; exit 0; fi
case "${1:-}" in
    here)
        shift
        if [ $# -eq 0 ]; then here ""
        elif [ $# -eq 2 ] && [ "$1" = --src ]; then here "$2"
        else die "用法：$0 here [--src 目錄]"; fi ;;
    check)
        if { host_jtop && metrics host; } || { running && metrics; }; then echo "  OK   jtop 執行中，9101 有 GPU 資料"
        else echo "  NG   jtop 未執行或 9101 沒有 GPU 資料"; exit 1; fi ;;
    remove)
        if docker container inspect "$NAME" >/dev/null 2>&1; then docker rm -f "$NAME"; fi
        if docker image inspect "$IMAGE" >/dev/null 2>&1; then docker image rm "$IMAGE"; fi ;;
    *) die "用法：$0 here [--src 目錄] | check | remove" ;;
esac
