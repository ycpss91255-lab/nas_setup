#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"; export S
    export PATH="$S:$PATH"
    printf '#!/bin/bash\necho "ssh $1 $2" >> "$S/calls"\n' > "$S/ssh"; chmod +x "$S/ssh"
    touch "$S/calls"
}

teardown() { rm -rf "$S"; }

remove() { run bash "/repo/monitor/client/$1" --host "$2"; echo "$output"; cat "$S/calls"; }

rejects_bad_hosts() {
    for h in "-oProxyCommand=id" "a b" "u@-x" "node1,-oProxyCommand=id"; do
        echo "$h"; remove "$1" "$h"
        [ "$status" -ne 0 ]
        [ ! -s "$S/calls" ]
    done
}

accepts_good_hosts() {
    remove "$1" "admin@192.0.2.21,node-2"
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$S/calls")" -eq 2 ]
    grep -q "admin@192.0.2.21" "$S/calls"
}

@test "remove-node-exporter:--host 格式不對時不連線" { rejects_bad_hosts remove-node-exporter.sh; }
@test "remove-gpu-exporter:--host 格式不對時不連線" { rejects_bad_hosts remove-gpu-exporter.sh; }
@test "remove-node-exporter:正常的 --host 照常連線" { accepts_good_hosts remove-node-exporter.sh; }
@test "remove-gpu-exporter:正常的 --host 照常連線" { accepts_good_hosts remove-gpu-exporter.sh; }
@test "remove-node-exporter:docker 連不上時失敗,不當成沒有容器" {
    printf '#!/bin/bash\nexit 1\n' > "$S/docker"; chmod +x "$S/docker"
    printf '#!/bin/bash\nexec "$@"\n' > "$S/sudo"; chmod +x "$S/sudo"
    run bash /repo/monitor/client/remove-node-exporter.sh here
    [ "$status" -ne 0 ]
    [[ "$output" == *無法使用*docker* ]]
}
@test "remove-node-exporter:讀不到腳本內容時失敗,不連線" {
    printf '#!/bin/bash\nexit 1\n' > "$S/base64"; chmod +x "$S/base64"
    remove remove-node-exporter.sh node-2
    [ "$status" -ne 0 ]
    [ ! -s "$S/calls" ]
}
