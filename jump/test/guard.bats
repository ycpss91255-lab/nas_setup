#!/usr/bin/env bats

load helper

sentinels() {
    mkdir -p /etc/netplan /etc/NetworkManager/dnsmasq-shared.d /etc/nftables.d /var/lib/lab-split
    for f in /etc/netplan/zz-sentinel.yaml /etc/NetworkManager/dnsmasq-shared.d/zz-sentinel.conf /etc/nftables.d/zz-sentinel.nft /var/lib/lab-split/zz-sentinel; do
        echo keep > "$f"
    done
    nft add table inet lab_split
    SENTINELS=1
}

check_sentinels() {
    for f in /etc/netplan/zz-sentinel.yaml /etc/NetworkManager/dnsmasq-shared.d/zz-sentinel.conf /etc/nftables.d/zz-sentinel.nft /var/lib/lab-split/zz-sentinel; do
        [ "$(cat "$f")" = keep ] || { echo "被改動:$f"; return 1; }
    done
    [ "${1:-}" = files ] || nft list table inet lab_split >/dev/null || { echo "lab_split 被刪"; return 1; }
}

teardown() {
    [ "${SENTINELS:-}" = 1 ] || return 0
    rm -f /etc/netplan/zz-sentinel.yaml /etc/NetworkManager/dnsmasq-shared.d/zz-sentinel.conf /etc/nftables.d/zz-sentinel.nft /var/lib/lab-split/zz-sentinel
    nft delete table inet lab_split 2>/dev/null || true
}

@test "guard:setup 走 skip(非容器)時,teardown 不動真實檔案與 nft" {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    sentinels
    run bash -c 'skip() { exit 0; }; load() { :; }; source /repo/jump/test/helper.bash; SR_DOCKERENV=/nonexistent; ( common_setup ); common_teardown'
    check_sentinels
}

@test "guard:teardown 只刪 setup 建立的暫存目錄" {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    sentinels
    run bash -c 'skip() { exit 0; }; source /repo/jump/test/helper.bash; common_setup; common_teardown; [ ! -e "$T" ]'
    [ "$status" -eq 0 ]
    check_sentinels files
}
