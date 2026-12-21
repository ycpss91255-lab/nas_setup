#!/usr/bin/env bats

setup() {
    unset INVENTORY
    TMP="$(mktemp -d)"
    INV=/repo/inventory/inventory.py
    F="$TMP/machines"
    OLD="$TMP/old"
    cp /repo/inventory/machines.example "$F"
    cp "$F" "$OLD"
}

teardown() {
    rm -rf "$TMP"
}

inv() {
    python3 "$INV" -f "$F" "$@"
}

unchanged() {
    cmp "$F" "$OLD"
    [ "$(ls -A "$TMP" | grep -c inventory)" -eq 0 ]
}

@test "add:加在同類型最後一台後面，其他行不變" {
    run inv add node-03 --ip 192.0.2.24 --mac 02:00:00:00:00:2A --set gpu=nvidia --set alias=gpu-3 -y
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(diff "$OLD" "$F")" = "13a14
> node-03     192.0.2.24       02:00:00:00:00:2a  node     dhcp    gpu=nvidia alias=gpu-3" ]
    inv check
}

@test "add:指定類型和固定 IP,可以沒有 MAC" {
    inv add ap-2 --type router --ip 192.0.2.11 --static -y
    grep -E '^ap-2 +192.0.2.11 +- +router +static$' "$F"
    [ "$(grep -A1 '^wifi' "$F" | tail -1 | cut -d' ' -f1)" = ap-2 ]
}

@test "add:空清單、檔尾沒有換行也能加" {
    printf 'domain = lab.internal\nsubnet = 192.0.2.0/24\npool = 192.0.2.200-192.0.2.249' > "$F"
    inv add node-01 --ip 192.0.2.21 --mac 02:00:00:00:00:21 -y
    [ "$(wc -l < "$F")" -eq 4 ]
    inv check
}

@test "add:沿用 CRLF 換行" {
    sed -i 's/$/\r/' "$F"
    inv add node-03 --ip 192.0.2.24 --mac 02:00:00:00:00:24 -y
    [ "$(grep -c $'\r$' "$F")" -eq "$(wc -l < "$F")" ]
}

@test "add:沒有 IP 時建議同類型之後的下一個空位，確認後才寫入" {
    run bash -c 'echo y | python3 "$1" -f "$2" add node-03 --mac 02:00:00:00:00:24' _ "$INV" "$F"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"建議 IP:192.0.2.24"* ]]
    grep -E '^node-03 +192.0.2.24 ' "$F"
}

@test "add:建議的 IP 跳過用過的和動態範圍" {
    sed -i 's/192.0.2.23 /192.0.2.198/; s/192.0.2.50 /192.0.2.199/' "$F"
    run inv add node-03 --mac 02:00:00:00:00:24 --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"建議 IP:192.0.2.250"* ]]
}

@test "add:後面沒有空位就從頭找，全滿就報錯" {
    printf '%s\n' 'domain = lab.internal' 'subnet = 192.0.2.0/29' 'pool = 192.0.2.5-192.0.2.6' \
        'a 192.0.2.1 - gateway static' 'b 192.0.2.4 02:00:00:00:00:04 node dhcp' > "$F"
    run inv add c --mac 02:00:00:00:00:05 --dry-run
    [[ "$output" == *"建議 IP:192.0.2.2"* ]]
    printf '%s\n' 'd 192.0.2.2 - other static' 'e 192.0.2.3 - other static' >> "$F"
    run inv add c --mac 02:00:00:00:00:05 --dry-run
    [ "$status" -eq 1 ]
    [[ "$output" == *"沒有空的 IP"* ]]
}

@test "add:沒有 IP 又加 -y 時不寫入，要把建議的 IP 明確寫出來" {
    run inv add node-03 --mac 02:00:00:00:00:24 -y
    [ "$status" -eq 1 ]
    [[ "$output" == *"--ip 192.0.2.24"* ]]
    unchanged
}

@test "回答不是 y 或沒有輸入時不寫入，結束碼非零" {
    for answer in n ''; do
        run bash -c 'printf "%s" "$3" | python3 "$1" -f "$2" remove node-02' _ "$INV" "$F" "$answer"
        [ "$status" -eq 1 ]
        [[ "$output" == *"沒有寫入"* ]]
        [[ "$output" != *Traceback* ]]
        unchanged
    done
}

@test "--dry-run 只顯示差異" {
    run inv add node-03 --ip 192.0.2.24 --mac 02:00:00:00:00:24 --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"+node-03"* ]]
    unchanged
    run inv replace node-01 --mac 02:00:00:00:00:99 --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"-node-01"*"+node-01"*"02:00:00:00:00:99"* ]]
    unchanged
    run inv remove node-01 --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"-node-01"* ]]
    unchanged
}

@test "變更後不合格就不寫入" {
    run inv add node-01 --ip 192.0.2.24 --mac 02:00:00:00:00:24 -y
    [ "$status" -eq 1 ]
    [[ "$output" == *"沒有寫入"*"名稱 node-01 重複"* ]]
    unchanged
    run inv add node-03 --ip 192.0.2.210 --mac 02:00:00:00:00:24 -y
    [ "$status" -eq 1 ]
    unchanged
    run inv add node-03 --ip 192.0.2.24 -y
    [ "$status" -eq 1 ]
    [[ "$output" == *"缺 MAC"* ]]
    unchanged
    run inv replace node-01 --mac 02:00:00:00:00:22 -y
    [ "$status" -eq 1 ]
    unchanged
}

@test "值含空白或 # 就拒絕，不會寫出別的內容" {
    for name in '#node' 'a b' $'a\nb'; do
        run inv add "$name" --ip 192.0.2.24 --mac 02:00:00:00:00:24 -y
        [ "$status" -eq 1 ]
        unchanged
    done
    run inv replace node-01 --mac '02:00:00:00:00:99 #' -y
    [ "$status" -eq 1 ]
    unchanged
    run inv add node-03 --ip 192.0.2.24 --mac 02:00:00:00:00:24 --set 'alias=a b' -y
    [ "$status" -eq 1 ]
    unchanged
}

@test "清單原本就有錯時不編輯" {
    echo "broken" >> "$F"
    cp "$F" "$OLD"
    run inv remove node-01 -y
    [ "$status" -eq 1 ]
    [[ "$output" == *"欄位不足"* ]]
    unchanged
}

@test "replace:只換 MAC,名稱、IP、選項、行尾說明不變" {
    sed -i 's/^node-02.*/& # 機房 A/' "$F"
    cp "$F" "$OLD"
    inv replace node-02 --mac 02:00:00:00:00:9F -y
    [ "$(diff "$OLD" "$F" | grep -c '^>')" -eq 1 ]
    grep -x 'node-02     192.0.2.22       02:00:00:00:00:9f  node     dhcp    gpu=nvidia # 機房 A' "$F"
}

@test "replace:MAC 相同時沒有變更，結束碼 0" {
    run inv replace node-01 --mac 02:00:00:00:00:21
    [ "$status" -eq 0 ]
    [[ "$output" == *"沒有變更"* ]]
    unchanged
}

@test "remove:只刪那一行" {
    inv remove node-02 -y
    [ "$(diff "$OLD" "$F" | grep -c '^[<>]')" -eq 1 ]
    ! grep -q '^node-02' "$F"
}

@test "replace、remove、show 找不到名稱時報錯" {
    for args in "replace none --mac 02:00:00:00:00:99 -y" "remove none -y" "show none"; do
        run inv $args
        [ "$status" -eq 1 ]
        [[ "$output" == *"沒有 none"* ]]
        unchanged
    done
}

@test "清單是符號連結時改到真正的檔案，權限不變" {
    mv "$F" "$TMP/real"
    chmod 600 "$TMP/real"
    ln -s real "$F"
    inv remove node-02 -y
    [ -L "$F" ]
    ! grep -q '^node-02' "$TMP/real"
    [ "$(stat -c %a "$TMP/real")" = 600 ]
}

@test "等待確認時清單被別人改過就不寫入" {
    run bash -c '(sleep 2; echo "# 新的一行" >> "$2"; echo y) | python3 "$1" -f "$2" remove node-02' _ "$INV" "$F"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"被改過"* ]]
    grep -q '^node-02' "$F"
    grep -q '新的一行' "$F"
}

@test "show:列出全部或一台，別名也查得到" {
    run inv show
    [ "$status" -eq 0 ]
    [ "${#lines[@]}" -eq 7 ]
    [[ "${lines[3]}" == "node-01"*"192.0.2.21"*"02:00:00:00:00:21"* ]]
    run inv show storage
    [ "$status" -eq 0 ]
    [[ "$output" == *"nas.lab.internal"*"192.0.2.2"* ]]
    [[ "$output" != *"node-01"* ]]
}
