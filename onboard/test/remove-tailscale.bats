#!/usr/bin/env bats

load helper

setup() {
    common_setup
    stub systemctl
    stub apt-get
    stub dpkg-query 'exit 1'
    rm -rf /etc/apt/sources.list.d/tailscale.list* /var/lib/tailscale*
    setup_done
}
teardown() { setup_ok || return 0; rm -rf /etc/apt/sources.list.d/tailscale.list* /var/lib/tailscale*; common_teardown; }
s() { bash /repo/onboard/remove-tailscale.sh "$@"; }
installed() {
    stub dpkg-query 'echo "install ok installed"'
    stub tailscale
    printf 'deb https://pkgs.example.org/ubuntu noble main\n' > /etc/apt/sources.list.d/tailscale.list
    mkdir -p /var/lib/tailscale; : > /var/lib/tailscale/tailscaled.state
}

@test "remove-tailscale:沒有安裝時只處理套件來源" {
    printf 'deb https://pkgs.example.org/ubuntu noble main\n' > /etc/apt/sources.list.d/tailscale.list
    run s here
    [ "$status" -eq 0 ]
    [[ "$output" == *"沒有安裝"* ]]
    [ ! -e /etc/apt/sources.list.d/tailscale.list ]
    ls /etc/apt/sources.list.d/tailscale.list.bak-* >/dev/null
    ! calls | grep -q apt-get || false
}

@test "remove-tailscale:移除套件,套件來源留備份,節點金鑰刪除" {
    installed
    run s here
    [ "$status" -eq 0 ]
    calls | grep -q 'tailscale down'
    calls | grep -q 'systemctl disable --now tailscaled'
    [ ! -e /etc/apt/sources.list.d/tailscale.list ]
    ls /etc/apt/sources.list.d/tailscale.list.bak-* >/dev/null
    [ ! -e /var/lib/tailscale ]
    ! ls -d /var/lib/tailscale.bak-* 2>/dev/null || false
    calls | grep -q 'DPkg::Lock::Timeout=120'
    calls | grep -q 'apt-get .*purge -y tailscale' 
}

@test "remove-tailscale:--dry-run 不改任何東西" {
    installed
    run s here --dry-run
    [ "$status" -eq 0 ]
    ! calls | grep -q apt-get || false
    [ -e /etc/apt/sources.list.d/tailscale.list ]
}

@test "remove-tailscale:check 裝著時失敗" {
    installed
    run s check
    [ "$status" -ne 0 ]
}
