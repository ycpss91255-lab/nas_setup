#!/usr/bin/env bats

@test "26.04 的測試映像檔用 sudo-rs，和主機預設相同" {
    . /etc/os-release
    [ "$VERSION_ID" = 26.04 ] || skip "只有 26.04 預設是 sudo-rs"
    sudo --version | grep -q sudo-rs
}
