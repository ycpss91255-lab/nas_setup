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

lacks() {
    if grep "$@"; then
        return 1
    fi
}

unchanged() {
    cmp "$F" "$OLD"
    [ "$(ls -A "$TMP" | grep -c inventory)" -eq 0 ]
}

@test "add:加在同類型最後一台後面，其他行不變" {
    run inv add node-03 --ip 192.0.2.24 --mac 02:00:00:00:00:2A --set gpu=nvidia --set alias=gpu-3 -y
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(diff "$OLD" "$F")" = "16a17
> node-03     192.0.2.24       02:00:00:00:00:2a  node     dhcp    gpu=nvidia alias=gpu-3" ]
    inv check
}

@test "add:指定類型和固定 IP,可以沒有 MAC" {
    inv add ap-2 --type router --ip 192.0.2.11 --static -y
    grep -E '^ap-2 +192.0.2.11 +- +router +static$' "$F"
    [ "$(grep -A1 '^wifi' "$F" | tail -1 | cut -d' ' -f1)" = ap-2 ]
}

@test "add:沒有同類型的機器、檔尾沒有換行也能加" {
    printf 'domain = lab.internal\nsubnet = 192.0.2.0/24\npool = 192.0.2.200-192.0.2.249\ngateway = gw\ndns = gw\ngw 192.0.2.1 - gateway static' > "$F"
    inv add node-01 --ip 192.0.2.21 --mac 02:00:00:00:00:21 -y
    [ "$(wc -l < "$F")" -eq 7 ]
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
        'gateway = a' 'dns = a' 'a 192.0.2.1 - gateway static' 'b 192.0.2.4 02:00:00:00:00:04 node dhcp' > "$F"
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
    [[ "$output" == *"請加 --mac"* ]]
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
    lacks -q '^node-02' "$F"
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
    lacks -q '^node-02' "$TMP/real"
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

@test "兩個 -y 同時執行:後寫的不會蓋掉先寫的，也不會假裝成功" {
    cat > "$TMP/slow.py" <<'PY'
import os, runpy, sys, time
replace = os.replace
flag = sys.argv[1]
os.replace = lambda a, b: (open(flag, "w").close(), time.sleep(3), replace(a, b))
sys.argv = sys.argv[2:]
runpy.run_path(sys.argv[0], run_name="__main__")
PY
    python3 "$TMP/slow.py" "$TMP/writing" "$INV" -f "$F" add node-03 --ip 192.0.2.24 --mac 02:00:00:00:00:24 -y &
    until [ -e "$TMP/writing" ]; do sleep 0.1; done
    run inv add node-04 --ip 192.0.2.25 --mac 02:00:00:00:00:25 -y
    echo "$output"
    wait $!
    grep -q '^node-03' "$F"
    if [ "$status" -eq 0 ]; then
        grep -q '^node-04' "$F"
    else
        [[ "$output" == *"被改過"* ]]
    fi
}

@test "很多個 -y 同時執行:回報成功的每一筆都在清單裡" {
    for i in $(seq 60 75); do
        (inv add "n$i" --ip "192.0.2.$i" --mac "02:00:00:00:01:$i" -y > /dev/null 2>&1 && touch "$TMP/ok-n$i") &
    done
    wait
    [ "$(ls "$TMP" | grep -c '^ok-')" -ge 1 ]
    diff <(ls "$TMP" | sed -n 's/^ok-//p' | sort) <(grep -oE '^n[0-9]+' "$F" | sort)
    inv check
    [ -z "$(ls -A "$TMP" | grep lock)" ]
}

@test "換檔前先 fsync" {
    run python3 - "$INV" "$TMP/x" <<'PY'
import os, runpy, sys
calls = []
fsync, replace = os.fsync, os.replace
os.fsync = lambda f: (calls.append("fsync"), fsync(f))
os.replace = lambda a, b: (calls.append("replace"), replace(a, b))
runpy.run_path(sys.argv[1])["write_files"]({sys.argv[2]: "x"})
print(calls)
PY
    echo "$output"
    [ "$output" = "['fsync', 'replace']" ]
}

@test "root 執行時保留檔案原本的擁有者" {
    chown 1234:2345 "$F"
    inv remove node-02 -y
    [ "$(stat -c %u:%g "$F")" = 1234:2345 ]
}

@test "等待確認時按 Ctrl-C:不印 Traceback,不寫入" {
    python3 - "$INV" "$F" > "$TMP/log" 2>&1 <<'PY' || true
import signal, subprocess, sys, time
p = subprocess.Popen(["python3", sys.argv[1], "-f", sys.argv[2], "remove", "node-02"],
                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                     preexec_fn=lambda: signal.signal(signal.SIGINT, signal.default_int_handler))
seen = b""
while b"[y/N]" not in seen:
    seen += p.stdout.read1()
p.send_signal(signal.SIGINT)
print(p.communicate()[0].decode(), "rc", p.returncode)
PY
    cat "$TMP/log"
    grep -q '已中斷' "$TMP/log"
    grep -q 'rc 130' "$TMP/log"
    lacks -q Traceback "$TMP/log"
    unchanged
}

@test "replace、remove 收到別名時不動主機器，並說出正式名稱" {
    for args in "remove storage -y" "replace STORAGE --mac 02:00:00:00:00:99 -y"; do
        run inv $args
        echo "$output"
        [ "$status" -eq 1 ]
        [[ "$output" == *"是 nas 的別名，請用 nas"* ]]
        unchanged
    done
}

@test "add、replace:用 - 隔開的 MAC 寫成標準寫法" {
    inv add node-03 --ip 192.0.2.24 --mac 02-00-00-00-00-2A -y
    grep -q '^node-03 .* 02:00:00:00:00:2a ' "$F"
    inv replace node-03 --mac 02-00-00-00-00-2B -y
    grep -q '^node-03 .* 02:00:00:00:00:2b ' "$F"
}

@test "add:忘了 --mac 時直接說，不先建議 IP" {
    run inv add node-03
    [ "$status" -eq 1 ]
    [[ "$output" == *"請加 --mac"* ]]
    [[ "$output" != *"建議 IP"* ]]
    unchanged
}

@test "--help 的說明都是中文" {
    for command in "" check gen show add replace remove; do
        run python3 "$INV" $command --help
        echo "$output"
        [ "$status" -eq 0 ]
        [[ "$output" == *"顯示這個說明"* ]]
        lacks -qE 'show this help|positional arguments|optional arguments|options:|^  name|FILE|MAC MAC|--ip IP ' <<< "$output"
    done
    run python3 "$INV" add --help
    [[ "$output" == *"名稱"*"--mac"*"DHCP 保留一定要有"* ]]
}
