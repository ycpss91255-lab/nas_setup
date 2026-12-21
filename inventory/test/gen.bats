#!/usr/bin/env bats

setup() {
    unset INVENTORY
    TMP="$(mktemp -d)"
    INV=/repo/inventory/inventory.py
    F="$TMP/machines"
    OUT="$TMP/out"
    cat > "$F" <<'LIST'
domain = lab.internal
subnet = 192.0.2.0/24
pool = 192.0.2.200-192.0.2.249
gateway = gw
dns = NAS
lease = 30d
gw 192.0.2.1 - gateway static
nas 192.0.2.2 02:00:00:00:00:02 nas static alias=storage,files
wifi 192.0.2.10 02:00:00:00:00:10 router dhcp
node-1 192.0.2.21 02:00:00:00:00:AA node dhcp
node-2 192.0.2.22 02:00:00:00:00:22 node dhcp gpu=nvidia nfs=no
jetson-1 192.0.2.23 02:00:00:00:00:23 node dhcp gpu=jetson
LIST
}

teardown() {
    rm -rf "$TMP"
}

gen() {
    python3 "$INV" -f "$F" gen "$@"
}

@test "dns:每台一行，別名接在後面" {
    diff <(gen dns) - <<'WANT'
192.0.2.1   gw.lab.internal
192.0.2.2   nas.lab.internal storage.lab.internal files.lab.internal
192.0.2.10  wifi.lab.internal
192.0.2.21  node-1.lab.internal
192.0.2.22  node-2.lab.internal
192.0.2.23  jetson-1.lab.internal
WANT
}

@test "dhcp:網頁要填的值和保留清單，不含固定 IP 的機器" {
    diff <(gen dhcp) - <<'WANT'
| 欄位 | 值 |
|---|---|
| 起始 IP | `192.0.2.200` |
| 結束 IP | `192.0.2.249` |
| 子網路遮罩 | `255.255.255.0` |
| 租用時間 | 30 天 |
| 預設閘道 | 選手動，填 `192.0.2.1` |
| 主要 DNS | `192.0.2.2` |
| 次要 DNS | 空白 |
| DNS 尾碼 | `lab.internal` |

預設閘道不能用網頁的預設選項，那是 NAS 自己的 IP。

| 名稱 | MAC | IP |
|---|---|---|
| wifi | `02:00:00:00:00:10` | `192.0.2.10` |
| node-1 | `02:00:00:00:00:aa` | `192.0.2.21` |
| node-2 | `02:00:00:00:00:22` | `192.0.2.22` |
| jetson-1 | `02:00:00:00:00:23` | `192.0.2.23` |
WANT
}

@test "zabbix:和 nodes.yml.example 完全相同" {
    diff <(gen zabbix) /repo/monitor/zabbix/nodes.yml.example
}

@test "zabbix:monitor 和 gpu_port 選項" {
    sed -i -e 's/^node-1 .*/& monitor=9200/' -e 's/nfs=no/gpu_port=9935/' -e 's/gpu=jetson/monitor=no/' -e 's/^wifi .*/& monitor=yes/' "$F"
    diff <(gen zabbix) - <<'WANT'
- targets: ['192.0.2.10:9100']
  labels: {host: wifi}
- targets: ['192.0.2.21:9200']
  labels: {host: node-1}
- targets: ['192.0.2.22:9100']
  labels: {host: node-2, gpu: nvidia, gpu_port: '9935'}
WANT
}

@test "ssh:只有節點、NAS、閘道，HostName 用網域名稱" {
    diff <(gen ssh) - <<'WANT'
Host gw
    HostName gw.lab.internal

Host nas storage files
    HostName nas.lab.internal

Host node-1
    HostName node-1.lab.internal

Host node-2
    HostName node-2.lab.internal

Host jetson-1
    HostName jetson-1.lab.internal
WANT
}

@test "nfs:只有需要掛載的節點" {
    diff <(gen nfs) - <<'WANT'
192.0.2.21
192.0.2.23
WANT
}

@test "nfs:其他類型寫 nfs=yes 才算" {
    echo "desk 192.0.2.50 02:00:00:00:00:50 other dhcp nfs=yes" >> "$F"
    echo "printer 192.0.2.51 02:00:00:00:00:51 other dhcp" >> "$F"
    [ "$(gen nfs | tail -1)" = 192.0.2.50 ]
}

@test "--out:寫進資料夾，其他人可讀" {
    umask 077
    gen all --out "$OUT"
    [ "$(ls -A "$OUT" | xargs)" = "dhcp.md lab.hosts nfs-hosts.txt nodes.yml ssh_config" ]
    diff <(gen dns) "$OUT/lab.hosts"
    diff <(gen ssh) "$OUT/ssh_config"
    [ "$(stat -c %a "$OUT/lab.hosts")" = 644 ]
}

@test "--out 可以只產生一種，且保留既有檔案的權限" {
    mkdir "$OUT"
    echo old > "$OUT/lab.hosts"
    chmod 640 "$OUT/lab.hosts"
    gen dns --out "$OUT"
    [ "$(ls -A "$OUT")" = lab.hosts ]
    diff <(gen dns) "$OUT/lab.hosts"
    [ "$(stat -c %a "$OUT/lab.hosts")" = 640 ]
}

@test "清單有錯:不輸出，也不動既有檔案" {
    mkdir "$OUT"
    echo old > "$OUT/lab.hosts"
    echo "node-1 192.0.2.60 02:00:00:00:00:60 node dhcp" >> "$F"
    run gen dns
    [ "$status" -eq 1 ]
    [ -z "$(gen dns 2>/dev/null)" ]
    run gen all --out "$OUT"
    [ "$status" -eq 1 ]
    [ "$(ls -A "$OUT")" = lab.hosts ]
    [ "$(cat "$OUT/lab.hosts")" = old ]
}

@test "有一個檔案寫不進去:全部不動，不留暫存檔" {
    mkdir -p "$OUT/ssh_config"
    echo old > "$OUT/lab.hosts"
    run gen all --out "$OUT"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"寫不進"* ]]
    [[ "$output" != *Traceback* ]]
    [ "$(ls -A "$OUT" | xargs)" = "lab.hosts ssh_config" ]
    [ "$(cat "$OUT/lab.hosts")" = old ]
}

@test "寫到一半空間不足:既有檔案不變，不留暫存檔" {
    mkdir "$OUT"
    echo old > "$OUT/lab.hosts"
    for i in $(seq 30 190); do
        printf 'n%s 192.0.2.%s 02:00:00:00:01:%02x node dhcp\n' "$i" "$i" "$i"
    done >> "$F"
    run bash -c 'trap "" XFSZ; ulimit -f 2; python3 "$1" -f "$2" gen all --out "$3"' _ "$INV" "$F" "$OUT"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"寫不進"* ]]
    [ "$(ls -A "$OUT")" = lab.hosts ]
    [ "$(cat "$OUT/lab.hosts")" = old ]
}

@test "--check 資料夾:最新時結束碼 0" {
    gen all --out "$OUT"
    run gen all --check "$OUT"
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "--check 資料夾:過時或缺檔時列出差異、結束碼 1、不改檔案" {
    gen all --out "$OUT"
    rm "$OUT/dhcp.md"
    sed -i 's/192.0.2.21/192.0.2.99/' "$OUT/lab.hosts"
    cp "$OUT/lab.hosts" "$TMP/before"
    run gen all --check "$OUT"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"-192.0.2.99  node-1.lab.internal"* ]]
    [[ "$output" == *"+192.0.2.21  node-1.lab.internal"* ]]
    [[ "$output" == *"dhcp.md"* ]]
    [[ "$output" != *"nodes.yml"* ]]
    cmp "$OUT/lab.hosts" "$TMP/before"
    [ ! -e "$OUT/dhcp.md" ]
}

@test "--check 單一檔案，檔名不拘" {
    gen zabbix > "$TMP/my-nodes"
    run gen zabbix --check "$TMP/my-nodes"
    [ "$status" -eq 0 ]
    echo "# x" >> "$TMP/my-nodes"
    run gen zabbix --check "$TMP/my-nodes"
    [ "$status" -eq 1 ]
}

@test "all 要給 --out 或 --check" {
    run gen all
    [ "$status" -ne 0 ]
    [[ "$output" == *"--out"* ]]
}

@test "dhcp:租期用小時，或沒寫時提醒" {
    sed -i 's/^lease.*/lease = 24h/' "$F"
    gen dhcp | grep -x '| 租用時間 | 24 小時 |'
    sed -i '/^lease/d' "$F"
    gen dhcp | grep -x '| 租用時間 | 清單沒有寫 lease |'
}

@test "dhcp:換閘道的 IP,預設閘道跟著變" {
    sed -i 's/^gw 192.0.2.1 /gw 192.0.2.254 /' "$F"
    gen dhcp | grep -F '填 `192.0.2.254`'
}

@test "ssh:一律小寫，因為 ssh 會先把輸入的名稱轉小寫" {
    sed -i 's/^node-1 /Node-1 /; s/alias=storage/alias=Storage/' "$F"
    gen ssh | grep -x 'Host node-1'
    gen ssh | grep -x 'Host nas storage files'
    gen ssh | grep -x '    HostName node-1.lab.internal'
}

@test "閘道同時是節點:NFS 和監控都有它" {
    sed -i 's/^gw .*/& nfs=yes monitor=yes/' "$F"
    gen nfs | grep -x 192.0.2.1
    gen zabbix | grep -F '192.0.2.1:9100'
}

@test "沒有要監控的機器:zabbix 不產生空檔" {
    gen zabbix > "$TMP/old-nodes"
    sed -i 's/^\(node\|jetson\).*/#/' "$F"
    run gen zabbix
    [ "$status" -eq 1 ]
    [[ "$output" == *"沒有要監控的機器"* ]]
    run gen zabbix --out "$OUT"
    [ "$status" -eq 1 ]
    [ ! -e "$OUT/nodes.yml" ]
    run gen all --out "$OUT"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"沒有要監控的機器"* ]]
    [ "$(ls -A "$OUT" | xargs)" = "dhcp.md lab.hosts nfs-hosts.txt ssh_config" ]
    run gen all --check "$OUT"
    [ "$status" -eq 0 ]
    cp "$TMP/old-nodes" "$OUT/nodes.yml"
    run gen all --check "$OUT"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"nodes.yml"* ]]
    run gen all --out "$OUT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"nodes.yml"* ]]
    cmp "$TMP/old-nodes" "$OUT/nodes.yml"
}

@test "dhcp:用 - 隔開的 MAC 轉成標準寫法" {
    sed -i 's/02:00:00:00:00:AA/02-00-00-00-00-AA/' "$F"
    gen dhcp | grep -F '`02:00:00:00:00:aa`'
}
