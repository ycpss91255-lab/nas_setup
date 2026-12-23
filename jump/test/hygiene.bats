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
