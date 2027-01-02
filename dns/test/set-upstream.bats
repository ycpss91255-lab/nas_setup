#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"
    mkdir -p "$T/bin"
    printf '#!/bin/sh\necho "docker $*" >> "%s/calls"\ncase "$1" in inspect) echo "${FAKE_STATE:-running false 0}" ;; esac\n' "$T" > "$T/bin/docker"
    chmod +x "$T/bin/docker"
    export PATH="$T/bin:$PATH"
    C="$T/Corefile"
    cp /repo/dns/Corefile.example "$C"
    chmod 0644 "$C"
}
teardown() { rm -rf "$T"; }
u() { sh /repo/dns/set-upstream.sh --corefile "$C" "$@"; }
root_forward() { awk '/^\. \{/{r=1} r && /^[[:space:]]*forward /{print; exit}' "$C"; }

@test "set-upstream:只換根區塊的 forward,公司網域與實驗室區塊不動" {
    cp "$C" "$T/before"
    run u --upstream 198.51.100.53
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(root_forward)" = "    forward . 198.51.100.53 {" ]
    diff <(grep -v '^    forward \. 192\.0\.2\.1 192\.0\.2\.3 {$' "$T/before") <(grep -v '^    forward \. 198\.51\.100\.53 {$' "$C")
    grep -qx '    forward . 192.0.2.1' "$C"
}

@test "set-upstream:可以給多個上游" {
    run u --upstream "198.51.100.53 203.0.113.53"
    [ "$status" -eq 0 ]
    [ "$(root_forward)" = "    forward . 198.51.100.53 203.0.113.53 {" ]
}

@test "set-upstream:位址格式不對時停下,檔案不變" {
    cp "$C" "$T/before"
    for bad in "" "198.51.100" "198.51.100.300" "dns.example" "198.51.100.53;reboot" "198.51.100.053" "010.0.0.1" "*"; do
        run u --upstream "$bad"
        [ "$status" -ne 0 ]
        cmp "$T/before" "$C"
    done
    [ ! -e "$T/calls" ]
}

@test "set-upstream:改之前留備份,權限不變" {
    cp "$C" "$T/before"
    run u --upstream 198.51.100.53
    [ "$status" -eq 0 ]
    b="$(ls "$T"/Corefile.bak-*)"
    cmp "$T/before" "$b"
    [ "$(stat -c %a "$C")" = 644 ]
}

@test "set-upstream:改完重新啟動 dns 容器並確認在跑" {
    run u --upstream 198.51.100.53
    [ "$status" -eq 0 ]
    grep -qx 'docker restart dns' "$T/calls"
    grep -q '^docker inspect' "$T/calls"
}

@test "set-upstream:--dry-run 只顯示差異,不改檔也不重啟" {
    cp "$C" "$T/before"
    run u --upstream 198.51.100.53 --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"198.51.100.53"* ]]
    cmp "$T/before" "$C"
    [ ! -e "$T/calls" ]
    run ls "$T"/Corefile.bak-* 2>/dev/null
    [ "$status" -ne 0 ]
}

@test "set-upstream:根區塊沒有 forward 或有兩行時停下" {
    sed -i '/^\. {/,/^}/{/forward \./d}' "$C"
    cp "$C" "$T/before"
    run u --upstream 198.51.100.53
    [ "$status" -ne 0 ]
    cmp "$T/before" "$C"
    printf '. {\n    forward . 192.0.2.1\n    forward . 192.0.2.3\n}\n' > "$C"
    run u --upstream 198.51.100.53
    [ "$status" -ne 0 ]
}

@test "set-upstream:上游已經是這個值時不改也不重啟" {
    u --upstream 198.51.100.53
    rm -f "$T/calls" "$T"/Corefile.bak-*
    run u --upstream 198.51.100.53
    [ "$status" -eq 0 ]
    [ ! -e "$T/calls" ]
}

@test "set-upstream:根區塊的右括號有縮排、forward 有多個空白時,只改根區塊" {
    printf '. {\n    bind 192.0.2.2\n    forward  .  192.0.2.1 {\n        max_concurrent 1000\n    }\n  }\n\ncorp.example {\n    forward . 192.0.2.7\n}\n' > "$C"
    run u --upstream 198.51.100.53
    echo "$output"; cat "$C"
    [ "$status" -eq 0 ]
    grep -qx '    forward . 198.51.100.53 {' "$C"
    grep -qx '    forward . 192.0.2.7' "$C"
    grep -qx '        max_concurrent 1000' "$C"
}

@test "set-upstream:forward 行的 { 後面有其他內容時保留" {
    sed -i 's/^    forward \. 192\.0\.2\.1 192\.0\.2\.3 {$/    forward . 192.0.2.1 192.0.2.3 { # keep/' "$C"
    run u --upstream 198.51.100.53
    [ "$status" -eq 0 ]
    grep -qx '    forward . 198.51.100.53 { # keep' "$C"
}

@test "set-upstream:同一秒改兩次,備份不會被蓋掉" {
    printf '#!/bin/sh\nif [ -e "%s/tick" ]; then echo 20260101-000001; else echo 20260101-000000; fi\n' "$T" > "$T/bin/date"
    printf '#!/bin/sh\ntouch "%s/tick"\n' "$T" > "$T/bin/sleep"
    chmod +x "$T/bin/date" "$T/bin/sleep"
    cp "$C" "$T/first"
    u --upstream 198.51.100.53 --no-restart
    cp "$C" "$T/second"
    u --upstream 203.0.113.53 --no-restart
    cmp "$T/first" "$C".bak-20260101-000000-*
    cmp "$T/second" "$C".bak-20260101-000001-*
}

@test "set-upstream:備份寫入失敗時不暴露半份備份也不留暫存檔" {
    cp "$C" "$T/before"
    printf '#!/bin/sh\necho partial > "$3"\nls "%s"/Corefile.bak-* > "%s/visible"\nexit 1\n' "$T" "$T" > "$T/bin/cp"
    chmod +x "$T/bin/cp"
    run u --upstream 198.51.100.53 --no-restart
    [ "$status" -ne 0 ]
    cmp "$T/before" "$C"
    [ -f "$T/visible" ] && [ ! -s "$T/visible" ]
    [ -z "$(ls "$C".* 2>/dev/null)" ]
}

@test "set-upstream:重新啟動後容器一直重啟時回報失敗" {
    FAKE_STATE="restarting true 3" run u --upstream 198.51.100.53
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Corefile.bak-"* ]]
}

@test "dns 的設定檔、compose 和腳本沒有註解" {
    cd /repo/dns
    found="$(grep -nE '^[[:space:]]*#' Corefile.example compose.yaml set-upstream.sh test/compose.test.yaml | grep -v ':1:#!' || true)"
    [ -z "$found" ] || { echo "$found"; false; }
}

restore_corefile() { sh /repo/dns/set-upstream.sh restore --corefile "$C" "$@"; }

@test "set-upstream:用法列出 restore" {
    run u --help
    [[ "$output" == *"set-upstream.sh restore"* ]]
}

@test "set-upstream:restore 依檔名從最後一份逐次還原,保留目前權限" {
    first="$C.bak-20260101-000000-aaaaaa"
    last="$C.bak-20260101-000000-zzzzzz"
    cp "$C" "$T/original"
    u --upstream 198.51.100.53 --no-restart
    mv "$C".bak-* "$first"
    cp "$C" "$last"
    cp "$C" "$T/second"
    touch -t 202001010000 "$last"
    sed -i 's/198\.51\.100\.53/203.0.113.53/' "$C"
    chmod 0600 "$C"
    run restore_corefile --container test-dns
    [ "$status" -eq 0 ]
    [ "$(root_forward)" = "    forward . 198.51.100.53 {" ]
    cmp "$C" "$T/second"
    [ "$(stat -c %a "$C")" = 600 ]
    [ ! -e "$last" ]
    cmp "$first" "$T/original"
    grep -qx 'docker restart test-dns' "$T/calls"
    grep -q '^docker inspect .* test-dns$' "$T/calls"
    rm "$T/calls"
    run restore_corefile --no-restart
    [ "$status" -eq 0 ]
    cmp "$C" "$T/original"
    [ ! -e "$T/calls" ]
    [ -z "$(ls "$C".bak-* 2>/dev/null)" ]
}

@test "set-upstream:restore 沒有備份時報錯,不改檔也不重啟" {
    cp "$C" "$T/before"
    run restore_corefile
    [ "$status" -eq 1 ]
    [[ "$output" == *備份* ]]
    cmp "$C" "$T/before"
    [ ! -e "$T/calls" ]
}

@test "set-upstream:restore --dry-run 只顯示差異,保留備份" {
    cp "$C" "$T/original"
    u --upstream 198.51.100.53 --no-restart
    cp "$C" "$T/before"
    run restore_corefile --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"198.51.100.53"* ]]
    [[ "$output" == *"192.0.2.1 192.0.2.3"* ]]
    cmp "$C" "$T/before"
    cmp "$T/original" "$C".bak-*
    [ ! -e "$T/calls" ]
}

@test "set-upstream:restore 重啟後容器異常時保留備份" {
    cp "$C" "$T/original"
    u --upstream 198.51.100.53 --no-restart
    FAKE_STATE="restarting true 3" run restore_corefile
    [[ "$output" == *檔案已還原*備份保留*重跑* ]]
    cmp "$C" "$T/original"
    [ "$status" -ne 0 ]
    grep -qx 'docker restart dns' "$T/calls"
    cmp "$T/original" "$C".bak-*
}

@test "set-upstream:restore 跳過手動備份、空檔與符號連結" {
    cp "$C" "$T/before"
    echo manual > "$C.bak-manual"
    echo invalid > "$C.bak-20260101-000000-abc!23"
    echo invalid > "$C.bak-20260101-00000x-abc123"
    touch "$C.bak-20260101-000001-abc123"
    ln -s "$T/before" "$C.bak-20260101-000002-abc123"
    run restore_corefile --no-restart
    [ "$status" -eq 1 ]
    cmp "$C" "$T/before"
    [ "$(ls "$C".bak-* | wc -l)" -eq 5 ]
}

@test "set-upstream:awk 沒有空函式,NAS 的 BusyBox 1.24 不支援" {
    run grep -nE 'function +[a-z_]+\([^)]*\) *\{ *\}' /repo/dns/set-upstream.sh
    echo "$output"
    [ "$status" -eq 1 ]
}

@test "set-upstream:PATH 沒有 docker 時,用 getcfg 找 Container Station 的 docker" {
    mkdir -p "$T/cs/bin"
    mv "$T/bin/docker" "$T/cs/bin/docker"
    printf '#!/bin/sh\n[ "$1 $2 $3 $4" = "container-station Install_Path -f /etc/config/qpkg.conf" ] && echo "%s/cs"\n' "$T" > "$T/bin/getcfg"
    chmod +x "$T/bin/getcfg"
    run u --upstream 198.51.100.53
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'docker restart dns' "$T/calls"
}

@test "set-upstream:容器之前重啟過幾次,不影響判斷這次成功" {
    printf '#!/bin/sh\ncase "$1" in restart) touch "%s/restarted" ;; inspect) if [ -e "%s/restarted" ]; then echo "running false 0"; else echo "restarting true 3"; fi ;; esac\n' "$T" "$T" > "$T/bin/docker"
    run u --upstream 198.51.100.53
    echo "$output"
    [ "$status" -eq 0 ]
}
