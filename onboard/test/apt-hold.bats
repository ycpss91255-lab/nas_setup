#!/usr/bin/env bats

load helper

setup() {
    common_setup
    dir=/etc/apt/apt.conf.d
    f="$dir/99zz-lab-auto-upgrades"
    state=/var/lib/onboard/apt-hold
    orig="$state/99zz-lab-auto-upgrades.orig"
    absent="$state/99zz-lab-auto-upgrades.absent"
    mkdir -p "$dir"
    rm -rf "$state"
    rm -f "$f"
    cp /repo/onboard/test/fixtures/99zz-lab-auto-upgrades "$T/expected"
    setup_done
}
teardown() {
    setup_ok || return 0
    rm -rf "$state"
    rm -f "$f" "$dir"/.99zz-lab-auto-upgrades.* "$dir/10lab-test-other" "$dir/50lab-test-target"
    common_teardown
}
s() { bash /repo/onboard/apt-hold.sh "$@"; }

@test "apt-hold:新建設定檔並留下空白標記" {
    s here
    cmp "$T/expected" "$f"
    [ -f "$absent" ]
    [ ! -s "$absent" ]
    [ ! -e "$orig" ]
}

@test "apt-hold:新建設定檔權限 644,一般使用者 check 通過" {
    s here
    [ "$(stat -c %a "$f")" = 644 ]
    run setpriv --reuid=65534 --regid=65534 --clear-groups bash /repo/onboard/apt-hold.sh check
    [ "$status" -eq 0 ]
}

@test "apt-hold:重跑時不改檔也不備份" {
    s here
    touch -d @1000000000 "$f"
    s here
    [ "$(stat -c %Y "$f")" = 1000000000 ]
    [ ! -e "$orig" ]
    [ -f "$absent" ]
}

@test "apt-hold:check 確認內容,多一個換行就失敗" {
    s here
    run s check
    [ "$status" -eq 0 ]
    [ -n "$output" ]
    printf '\n' >> "$f"
    run s check
    [ "$status" -eq 1 ]
    [ -n "$output" ]
}

@test "apt-hold:check 找不到設定檔時失敗" {
    run s check
    [ "$status" -eq 1 ]
    [ -n "$output" ]
}

@test "apt-hold:remove 刪除新建的設定檔與標記,可重跑" {
    s here
    s remove
    [ ! -e "$f" ]
    [ ! -e "$absent" ]
    s remove
}

@test "apt-hold:只備份一次,remove 完整還原原檔" {
    printf 'APT::Periodic::Unattended-Upgrade "0";' > "$T/before"
    cp "$T/before" "$f"
    s here
    cmp "$T/expected" "$f"
    cmp "$T/before" "$orig"
    [ ! -e "$absent" ]
    printf '\n' >> "$f"
    s here
    s remove
    cmp "$T/before" "$f"
    [ ! -e "$orig" ]
}

@test "apt-hold:原檔內容相同時不留紀錄,remove 保留原檔" {
    cp "$T/expected" "$f"
    s here
    [ ! -e "$orig" ]
    [ ! -e "$absent" ]
    s remove
    cmp "$T/expected" "$f"
}

@test "apt-hold:原檔不同時 apt.conf.d 只多出設定檔,其他檔案不變" {
    printf 'other\n' > "$dir/10lab-test-other"
    before="$(ls -A "$dir")"
    find -L "$dir" -maxdepth 1 -type f -exec sha256sum {} + > "$T/checksums"
    printf 'APT::Periodic::Unattended-Upgrade "0";' > "$f"
    s here
    [ "$(ls -A "$dir")" = "$(printf '%s\n' "$before" 99zz-lab-auto-upgrades | sort)" ]
    sha256sum -c "$T/checksums"
}

@test "apt-hold:寫入中被強制中止時 apt.conf.d 不留暫存檔" {
    printf 'APT::Periodic::Unattended-Upgrade "0";' > "$f"
    before="$(ls -A "$dir")"
    stub chmod 'kill -9 $PPID'
    run s here
    [ "$status" -ne 0 ]
    [ "$(ls -A "$dir")" = "$before" ]
}

@test "apt-hold:原檔是相對符號連結時 remove 還原連結" {
    printf 'APT::Periodic::Unattended-Upgrade "0";' > "$dir/50lab-test-target"
    cp "$dir/50lab-test-target" "$T/target"
    ln -s 50lab-test-target "$f"
    s here
    cmp "$T/expected" "$f"
    printf '\n' >> "$f"
    s here
    s remove
    [ -L "$f" ]
    [ "$(readlink "$f")" = 50lab-test-target ]
    cmp "$T/target" "$dir/50lab-test-target"
    [ ! -e "$orig" ] && [ ! -L "$orig" ]
}

@test "apt-hold:原檔是失效符號連結時 remove 還原連結" {
    ln -s 50lab-test-missing "$f"
    s here
    cmp "$T/expected" "$f"
    [ ! -e "$absent" ]
    s remove
    [ -L "$f" ]
    [ "$(readlink "$f")" = 50lab-test-missing ]
    [ ! -e "$orig" ] && [ ! -L "$orig" ]
}

@test "apt-hold:備份中斷時不留下殘缺備份" {
    printf 'APT::Periodic::Unattended-Upgrade "0";' > "$T/before"
    cp "$T/before" "$f"
    mkdir -p "$T/failcp"
    printf '#!/bin/sh\nfor a; do d=$a; done\nprintf x > "$d"\nexit 1\n' > "$T/failcp/cp"
    chmod +x "$T/failcp/cp"
    run env PATH="$T/failcp:$PATH" bash /repo/onboard/apt-hold.sh here
    [ "$status" -ne 0 ]
    [ ! -e "$orig" ]
    cmp "$T/before" "$f"
    s here
    cmp "$T/before" "$orig"
}
