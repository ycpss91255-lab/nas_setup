#!/usr/bin/env bats

setup() {
    unset INVENTORY
    TMP="$(mktemp -d)"
    INV=/repo/inventory/inventory.py
    F="$TMP/machines"
    HEAD='domain = lab.internal
subnet = 192.0.2.0/24
pool = 192.0.2.200-192.0.2.249'
    TAIL='gateway = gw
dns = gw
gw 192.0.2.1 - gateway static'
    NODE='node-01 192.0.2.21 02:00:00:00:00:21 node dhcp'
}

teardown() {
    rm -rf "$TMP"
}

list() {
    printf '%s\n' "$HEAD" "$@" "$TAIL" > "$F"
}

rejects() {
    local line="$1" text="$2"
    run python3 "$INV" -f "$F" check
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"第 $line 行"*"$text"* ]]
    [[ "$output" != *Traceback* ]]
}

@test "範例檔通過檢查" {
    run python3 "$INV" -f /repo/inventory/machines.example check
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "清單路徑可以用環境變數 INVENTORY 給" {
    list "$NODE"
    INVENTORY="$F" run python3 "$INV" check
    [ "$status" -eq 0 ]
}

@test "沒給清單路徑、檔案不存在、不是 UTF-8:中文訊息、結束碼非零" {
    run python3 "$INV" check
    [ "$status" -ne 0 ]
    [[ "$output" == *"沒有指定清單"* ]]
    run python3 "$INV" -f "$TMP/none" check
    [ "$status" -ne 0 ]
    [[ "$output" == *"讀不到清單"* ]]
    printf '\xff\xfe' > "$F"
    run python3 "$INV" -f "$F" check
    [ "$status" -ne 0 ]
    [[ "$output" == *"讀不到清單"* ]]
}

@test "接受行尾說明、空行、CRLF、BOM、固定 IP 沒有 MAC" {
    printf '\xef\xbb\xbf# 說明\r\ndomain = lab.internal\r\nsubnet = 192.0.2.0/24\r\npool = 192.0.2.200-192.0.2.249\r\ngateway = gw\r\ndns = gw\r\n\r\ngw 192.0.2.1 - gateway static # 路由器\r\n' > "$F"
    run python3 "$INV" -f "$F" check
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "名稱重複，不分大小寫，並指出先出現的那一行" {
    list "$NODE" "NODE-01 192.0.2.22 02:00:00:00:00:22 node dhcp"
    rejects 5 "名稱 node-01 重複，第 4 行"
}

@test "別名和別台的名稱重複" {
    list "$NODE" "node-02 192.0.2.22 02:00:00:00:00:22 node dhcp alias=node-01"
    rejects 5 "名稱 node-01 重複"
}

@test "IP 重複" {
    list "$NODE" "node-02 192.0.2.21 02:00:00:00:00:22 node dhcp"
    rejects 5 "IP 192.0.2.21 重複，第 4 行"
}

@test "MAC 重複，不分大小寫" {
    list "a 192.0.2.21 02:00:00:00:00:AA node dhcp" "b 192.0.2.22 02:00:00:00:00:aa node dhcp"
    rejects 5 "MAC 02:00:00:00:00:aa 重複，第 4 行"
}

@test "IP 格式錯" {
    list "node-01 192.0.2.256 02:00:00:00:00:21 node dhcp"
    rejects 4 "IP 格式錯誤"
}

@test "IP 不在網段" {
    list "node-01 198.51.100.21 02:00:00:00:00:21 node dhcp"
    rejects 4 "不在網段"
}

@test "IP 是網段位址或廣播位址" {
    list "node-01 192.0.2.0 02:00:00:00:00:21 node dhcp"
    rejects 4 "不能給機器用"
    list "node-01 192.0.2.255 02:00:00:00:00:21 node dhcp"
    rejects 4 "不能給機器用"
}

@test "保留 IP 和固定 IP 都不能落在動態範圍，含頭尾" {
    list "node-01 192.0.2.200 02:00:00:00:00:21 node dhcp"
    rejects 4 "動態範圍"
    list "node-01 192.0.2.249 02:00:00:00:00:21 node static"
    rejects 4 "動態範圍"
    list "node-01 192.0.2.199 02:00:00:00:00:21 node dhcp" "node-02 192.0.2.250 02:00:00:00:00:22 node dhcp"
    run python3 "$INV" -f "$F" check
    [ "$status" -eq 0 ]
}

@test "DHCP 保留缺 MAC" {
    list "node-01 192.0.2.21 - node dhcp"
    rejects 4 "缺 MAC"
}

@test "MAC 格式錯、群播或全零的 MAC" {
    for mac in 02-00:00-00-00-21 02:00:00:00:21 02:00:00:00:00:0g 01:00:00:00:00:21 00:00:00:00:00:00; do
        list "node-01 192.0.2.21 $mac node dhcp"
        rejects 4 "MAC 格式錯誤"
    done
}

@test "名稱不是合法 DNS 名稱" {
    for name in node_01 -node node- node.01 節點 123 "$(printf 'a%.0s' {1..64})"; do
        list "$name 192.0.2.21 02:00:00:00:00:21 node dhcp"
        rejects 4 "不是合法的 DNS 名稱"
    done
}

@test "別名不是合法 DNS 名稱" {
    list "$NODE alias=ok,bad_one"
    rejects 4 "bad_one 不是合法的 DNS 名稱"
}

@test "類型、位址來源、選項、欄位數錯誤" {
    list "node-01 192.0.2.21 02:00:00:00:00:21 server dhcp"
    rejects 4 "類型"
    list "node-01 192.0.2.21 02:00:00:00:00:21 node auto"
    rejects 4 "static 或 dhcp"
    list "$NODE color=red"
    rejects 4 "選項 color"
    list "$NODE gpu=nvidia gpu=jetson"
    rejects 4 "gpu 重複"
    list "node-01 192.0.2.21"
    rejects 4 "欄位不足"
}

@test "監控與 NFS 選項錯誤" {
    list "$NODE gpu=amd"
    rejects 4 "gpu"
    list "$NODE gpu_port=9835"
    rejects 4 "gpu_port 要和 gpu 一起"
    list "$NODE gpu=nvidia gpu_port=70000"
    rejects 4 "gpu_port"
    list "$NODE monitor=maybe"
    rejects 4 "monitor"
    list "$NODE monitor=no gpu=nvidia"
    rejects 4 "monitor=no"
    list "$NODE nfs=maybe"
    rejects 4 "nfs"
    list "ap 192.0.2.10 02:00:00:00:00:10 router dhcp nfs=yes"
    rejects 4 "nfs=yes"
}

@test "一次列出所有錯誤" {
    list "bad_name 192.0.2.21 02:00:00:00:00:21 node dhcp" "node-02 192.0.2.999 - node dhcp"
    run python3 "$INV" -f "$F" check
    [ "$status" -eq 1 ]
    [[ "$output" == *"第 4 行"*"第 5 行"*"IP 格式錯誤"* ]]
    [[ "$output" == *"缺 MAC"* ]]
}

@test "整體設定缺少、重複、不認得、格式錯" {
    printf '%s\n' "domain = lab.internal" > "$F"
    run python3 "$INV" -f "$F" check
    [ "$status" -eq 1 ]
    [[ "$output" == *"缺少設定 subnet"*"缺少設定 pool"*"缺少設定 gateway"*"缺少設定 dns"* ]]
    list "domain = other.internal"
    rejects 4 "設定 domain 重複"
    list "color = red"
    rejects 4 "不認得的設定 color"
    HEAD='domain = lab_1.internal
subnet = 192.0.2.1/24
pool = 192.0.2.200'
    list
    rejects 1 "domain"
    rejects 2 "subnet"
    rejects 3 "pool"
}

@test "動態範圍顛倒或超出網段" {
    HEAD='domain = lab.internal
subnet = 192.0.2.0/24
pool = 192.0.2.249-192.0.2.200'
    list
    rejects 3 "pool"
    HEAD='domain = lab.internal
subnet = 192.0.2.0/25
pool = 192.0.2.100-192.0.2.200'
    list
    rejects 3 "pool"
}

@test "gateway 和 dns 要指到清單裡的機器，gateway 要是閘道" {
    TAIL='gateway = none
dns = 192.0.2.1'
    list "$NODE"
    rejects 5 "清單裡沒有 none"
    rejects 6 "要寫清單裡的名稱"
    TAIL='gateway = node-01
dns = node-01'
    list "$NODE"
    rejects 5 "類型要是 gateway"
    [[ "$output" != *"第 6 行"* ]]
}

@test "lease 可以不寫，寫了要是天數或小時" {
    for lease in 30d 24h; do
        list "lease = $lease" "$NODE"
        run python3 "$INV" -f "$F" check
        echo "$output"
        [ "$status" -eq 0 ]
    done
    for lease in 30 0d 1w d; do
        list "lease = $lease" "$NODE"
        rejects 4 "lease 格式錯誤"
    done
}

@test "閘道同時是節點:可以用 nfs、monitor、gpu" {
    TAIL='gateway = gw
dns = gw
gw 192.0.2.1 - gateway static nfs=yes monitor=yes gpu=nvidia'
    list "$NODE"
    run python3 "$INV" -f "$F" check
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "node 以外的類型寫 gpu 卻沒寫 monitor=yes" {
    list "desk 192.0.2.50 02:00:00:00:00:50 other dhcp gpu=nvidia"
    rejects 4 "monitor=yes"
}

@test "NAS 不能用 DHCP" {
    list "nas 192.0.2.2 02:00:00:00:00:02 nas dhcp"
    rejects 4 "nas 要用 static"
}

@test "空的別名、同一行重複的別名" {
    for alias in "" "a," ",a"; do
        list "$NODE alias=$alias"
        rejects 4 "別名是空的"
    done
    list "$NODE alias=a,A"
    rejects 4 "a 在同一行重複"
    list "$NODE alias=node-01"
    rejects 4 "node-01 在同一行重複"
}

@test "接受用 - 隔開的 MAC,和 : 的寫法算同一個" {
    list "a 192.0.2.21 02-00-00-00-00-AA node dhcp"
    run python3 "$INV" -f "$F" check
    echo "$output"
    [ "$status" -eq 0 ]
    list "a 192.0.2.21 02-00-00-00-00-AA node dhcp" "b 192.0.2.22 02:00:00:00:00:aa node dhcp"
    rejects 5 "MAC 02:00:00:00:00:aa 重複"
}
