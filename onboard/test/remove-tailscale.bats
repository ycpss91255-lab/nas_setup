#!/usr/bin/env bats

load helper

STATE=/var/lib/onboard/restore/remove-tailscale

setup() {
    common_setup
    rm -rf "$STATE"
    stub systemctl
    stub apt-get
    stub dpkg-query 'exit 1'
    rm -rf /etc/apt/sources.list.d/tailscale.list* /var/lib/tailscale*
    setup_done
}
teardown() { setup_ok || return 0; rm -rf "$STATE"; rm -rf /etc/apt/sources.list.d/tailscale.list* /var/lib/tailscale*; common_teardown; }
s() { bash /repo/onboard/remove-tailscale.sh "$@"; }
installed() {
    stub dpkg-query 'echo "install ok installed"'
    stub tailscale
    printf 'deb https://pkgs.example.org/ubuntu noble main\n' > /etc/apt/sources.list.d/tailscale.list
    mkdir -p /var/lib/tailscale; : > /var/lib/tailscale/tailscaled.state
}

@test "remove-tailscale:沒有安裝時什麼都不做" {
    run s here
    [ "$status" -eq 0 ]
    [[ "$output" == *"沒有安裝"* ]]
    ! calls | grep -q apt-get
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

@test "remove-tailscale:restore 沒有備份時失敗並說明原因" {
    run s restore
    [ "$status" -ne 0 ]
    [[ "$output" =~ (沒有|找不到|尚無|無可用|未找到).*備份|備份.*不存在 ]]
}

@test "remove-tailscale:here 建立 restore 備份但不保存節點金鑰" {
    installed
    echo fake-node-key > /var/lib/tailscale/tailscaled.state
    s here
    [ -n "$(find "$STATE" -type f -print -quit)" ]
    ! grep -rq fake-node-key "$STATE" || false
}

@test "remove-tailscale:restore 重裝並提示用 tailscale up 重新加入" {
    installed
    s here
    stub dpkg-query 'exit 1'
    : > "$T/log/calls"
    run s restore --dry-run
    [ "$status" -ne 0 ]
    [ ! -e /etc/apt/sources.list.d/tailscale.list ]
    ! calls | grep -q '^apt-get ' || false
    run s restore
    [ "$status" -eq 0 ]
    calls | grep -Eq '^apt-get (.* )?install (.* )?tailscale( |$)'
    [[ "$output" == *"tailscale up"* ]]
    [[ "$output" =~ 重新(加入|登入|認證|授權|驗證) ]]
    ! calls | grep -q '^tailscale up' || false
}

@test "remove-tailscale:restore 還原來源、先 update 再安裝並啟動,重跑 here 不覆蓋首次備份" {
    installed
    cp /etc/apt/sources.list.d/tailscale.list "$T/list"
    s here
    stub dpkg-query 'exit 1'
    s here
    : > "$T/log/calls"
    run s restore
    [ "$status" -eq 0 ]
    cmp "$T/list" /etc/apt/sources.list.d/tailscale.list
    u="$(calls | grep -n '^apt-get .*update' | head -1 | cut -d: -f1)"
    i="$(calls | grep -n '^apt-get .*install .*tailscale' | head -1 | cut -d: -f1)"
    [ -n "$u" ] && [ -n "$i" ] && [ "$u" -lt "$i" ]
    calls | grep -q '^systemctl enable --now tailscaled'
}

@test "remove-tailscale:原本沒安裝時 restore 不安裝" {
    s here
    : > "$T/log/calls"
    run s restore
    [ "$status" -eq 0 ]
    ! calls | grep -q '^apt-get ' || false
}

@test "remove-tailscale:非 root 執行 restore 要求 root" {
    stub id 'echo 1000'
    run s restore
    [ "$status" -ne 0 ]
    [[ "$output" == *root* ]]
}

@test "remove-tailscale:來源是相對路徑符號連結時 restore 還原連結" {
    installed
    mv /etc/apt/sources.list.d/tailscale.list /etc/apt/sources.list.d/tailscale.list.real
    ln -s tailscale.list.real /etc/apt/sources.list.d/tailscale.list
    s here
    mv /etc/apt/sources.list.d/tailscale.list.bak-* "$T/" 2>/dev/null || true
    run s restore
    [ "$status" -eq 0 ]
    [ -L /etc/apt/sources.list.d/tailscale.list ]
    [ "$(readlink /etc/apt/sources.list.d/tailscale.list)" = tailscale.list.real ]
}
