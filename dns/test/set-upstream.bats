#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"
    mkdir -p "$T/bin"
    printf '#!/bin/sh\necho "docker $*" >> "%s/calls"\ncase "$1" in inspect) echo true ;; esac\n' "$T" > "$T/bin/docker"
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
    for bad in "" "198.51.100" "198.51.100.300" "dns.example" "198.51.100.53;reboot"; do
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

@test "dns 的設定檔、compose 和腳本沒有註解" {
    cd /repo/dns
    found="$(grep -nE '^[[:space:]]*#' Corefile.example compose.yaml set-upstream.sh test/compose.test.yaml | grep -v ':1:#!' || true)"
    [ -z "$found" ] || { echo "$found"; false; }
}
