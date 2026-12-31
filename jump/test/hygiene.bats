#!/usr/bin/env bats

setup() { cd /repo/jump; }

@test "hygiene:jump/ 與 gateway/ 檢查註解、範例位址與測試遮罩" {
    run bash /repo/jump/test/hygiene.sh /repo
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "hygiene:jump/ 的 shell 腳本通過 shellcheck" {
    shellcheck -S warning split-routing.sh mdns-lab.sh test/hygiene.sh
}

@test "hygiene:不進 repo 的站點設定檔不會被掃,也不會把位址印出來" {
    d="$(mktemp -d)"
    cp -r /repo/jump "$d/jump"
    printf 'jump/split-routing.conf\n' > "$d/.gitignore"
    ip="$(printf '%s.%s.%s.%s' 10 9 8 7)"
    printf 'CORP_GW=%s\n' "$ip" > "$d/jump/split-routing.conf"
    run bash /repo/jump/test/hygiene.sh "$d"
    [ "$status" -eq 0 ]
    [[ "$output" != *"$ip"* ]]
    printf 'X=%s\n' "$ip" > "$d/jump/leak.sh"
    run bash /repo/jump/test/hygiene.sh "$d"
    [ "$status" -ne 0 ]
    [[ "$output" == *"leak.sh"* ]]
    [[ "$output" != *"$ip"* ]]
    rm -rf "$d"
}

@test "gateway 只排除站點設定，範例與程式仍受檢查" {
    d="$BATS_TEST_TMPDIR"
    mkdir "$d/jump" "$d/gateway"
    cp /repo/.gitignore "$d/"
    printf 'X=%s.%s.%s.%s\n' 10 9 8 7 > "$d/gateway/site.conf"
    cp "$d/gateway/site.conf" "$d/jump/jump-gateway.conf"
    bash /repo/jump/test/hygiene.sh "$d"
    cp "$d/gateway/site.conf" "$d/gateway/site.conf.example"
    run bash /repo/jump/test/hygiene.sh "$d"
    [ "$status" -ne 0 ]
    [[ "$output" == *site.conf.example* ]]
}

@test "網路命名空間測試不得使用會重新掛載的指令" {
    run grep -rEn --include='*.bats' --include='*.bash' 'ip[[:space:]]+(netns[[:space:]]+exec|-n[[:space:]]|--?netns[[:space:]])' test
    echo "$output"
    [ "$status" -eq 1 ]
}

@test "hygiene:mDNS 群組位址 224.0.0.251 可以出現，其他非範例位址仍擋" {
    d="$BATS_TEST_TMPDIR"
    mkdir "$d/jump"
    printf 'G=224.0.0.251\n' > "$d/jump/ok.sh"
    run bash /repo/jump/test/hygiene.sh "$d"
    echo "$output"
    [ "$status" -eq 0 ]
    printf 'G=%s.%s.%s.%s\n' 224 0 0 252 > "$d/jump/bad.sh"
    run bash /repo/jump/test/hygiene.sh "$d"
    [ "$status" -ne 0 ]
    [[ "$output" == *bad.sh* ]]
}
