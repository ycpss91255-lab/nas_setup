#!/usr/bin/env bats

setup() { S="$(mktemp -d)"; export NODES_FILE="$S/nodes.yml"; }
teardown() { rm -rf "$S"; }

parse() {
    cat > "$NODES_FILE"
    run python3 -B -c '
import importlib.util
spec = importlib.util.spec_from_file_location("s", "/repo/monitor/zabbix/zabbix-setup.py")
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
for n in m.parse_nodes():
    print("NODE", n["host"], n["addr"], n["port"], n["gpu"], n["gpu_port"])
'
    echo "$output"
}

nodes() { grep '^NODE' <<< "$output" || true; }

TWO="NODE node-1 192.0.2.21 9100 None None
NODE node-2 192.0.2.22 9200 nvidia 9835"

@test "範例檔的寫法" {
    parse < /repo/monitor/zabbix/nodes.yml.example
    [ "$status" -eq 0 ]
    [ "$(nodes)" = "NODE node-1 192.0.2.21 9100 None None
NODE node-2 192.0.2.22 9100 nvidia 9835
NODE jetson-1 192.0.2.23 9100 jetson 9101
NODE big-1 192.0.2.24 9100 nvidia 9835
NODE spark-1 192.0.2.25 9100 nvidia-unified 9835" ]
}

@test "多行寫法、註解與引號" {
    parse <<'Y'
# lab
- targets:
    - "192.0.2.21:9100"
  labels:
    host: node-1

- targets: ["192.0.2.22:9200"]  # second
  labels:
    gpu: nvidia
    host: "node-2"
Y
    [ "$status" -eq 0 ]
    [ "$(nodes)" = "$TWO" ]
}

@test "labels 寫在 targets 前面時,名稱仍配到自己的位址" {
    parse <<'Y'
- labels: {host: node-1}
  targets: ['192.0.2.21:9100']
- labels: {host: node-2, gpu: nvidia}
  targets: ['192.0.2.22:9200']
Y
    [ "$status" -eq 0 ]
    [ "$(nodes)" = "$TWO" ]
}

@test "一行寫完一筆也要讀到" {
    parse <<'Y'
- {targets: ['192.0.2.21:9100'], labels: {host: node-1}}
- {labels: {host: node-2, gpu: nvidia}, targets: ['192.0.2.22:9200']}
Y
    [ "$status" -eq 0 ]
    [ "$(nodes)" = "$TWO" ]
}

@test "兩筆用同一個 host 時停止並指出名稱" {
    parse <<'Y'
- targets: ['192.0.2.21:9100']
  labels: {host: node-1}
- targets: ['192.0.2.22:9100']
  labels: {host: node-1}
Y
    [ "$status" -ne 0 ]
    [[ "$output" == *"node-1"*"duplicated"* ]]
}

@test "沒有 host 的那筆略過,但要有警告" {
    parse <<'Y'
- targets: ['192.0.2.20:9100']
- targets: ['192.0.2.21:9100']
  labels: {host: node-1}
Y
    [ "$status" -eq 0 ]
    [ "$(nodes)" = "NODE node-1 192.0.2.21 9100 None None" ]
    [[ "$output" == *warning*192.0.2.20* ]]
}
