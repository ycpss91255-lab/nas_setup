#!/usr/bin/env bats

setup() { cd /repo/jump; }

@test "hygiene:jump/ 的腳本與設定沒有註解行(shebang 除外)" {
    run bash -c "grep -rnE '^[[:space:]]*#([^!]|\$)' --include='*.sh' --include='*.bash' --include='*.bats' --include='*.example' --include='*.nft' --include='*.service' --include='*.yaml' --include='Dockerfile' . | grep -vE '^[^:]+:1:#!'"
    echo "$output"
    [ -z "$output" ]
}

@test "hygiene:jump/ 只用 RFC5737、loopback 與 0.0.0.0 的 IPv4" {
    run bash -c "grep -rnoE '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' . | grep -vE ':(192\.0\.2|198\.51\.100|203\.0\.113)\.[0-9]+\$|:127\.[0-9.]+\$|:0\.0\.0\.0\$'"
    echo "$output"
    [ -z "$output" ]
}

@test "hygiene:jump/ 的 shell 腳本通過 shellcheck" {
    shellcheck -S warning split-routing.sh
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
