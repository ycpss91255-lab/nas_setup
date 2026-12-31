#!/usr/bin/env bats

setup() { cd /repo/jump; }

@test "modules:共用函式與模組通過 shellcheck" {
    shellcheck -s bash -S warning -e SC2034 lib/common.sh
    shellcheck -S warning -x -e SC2034 split-routing.sh egress.sh guard.sh split.sh corp-route.sh uplink.sh corp-dns.sh admin-sshd.sh setup.sh
}
