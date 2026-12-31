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
teardown() {
    setup_ok || return 0
    rm -rf "$STATE" /etc/apt/sources.list.d/tailscale.list* /var/lib/tailscale*
    rm -f /etc/default/tailscaled /etc/default/tailscaled.dpkg-dist
    common_teardown
}
s() { bash /repo/onboard/remove-tailscale.sh "$@"; }
installed() {
    stub dpkg-query 'echo "install ok installed"'
    stub tailscale
    printf 'deb https://pkgs.example.org/ubuntu noble main\n' > /etc/apt/sources.list.d/tailscale.list
    mkdir -p /var/lib/tailscale; : > /var/lib/tailscale/tailscaled.state
}

@test "remove-tailscale:沒有安裝也沒有套件來源時不建立記錄" {
    run s here
    [ "$status" -eq 0 ]
    [[ "$output" == *"沒有安裝"* ]]
    ! calls | grep -q apt-get || false
    [ ! -e "$STATE" ]
    run s restore
    [ "$status" -ne 0 ]
}

@test "remove-tailscale:沒有安裝時只處理套件來源" {
    printf 'deb https://pkgs.example.org/ubuntu noble main\n' > /etc/apt/sources.list.d/tailscale.list
    run s here
    [ "$status" -eq 0 ]
    [[ "$output" == *"沒有安裝"* ]]
    [ ! -e /etc/apt/sources.list.d/tailscale.list ]
    [ -f "$STATE/files/etc/apt/sources.list.d/tailscale.list" ]
    ! calls | grep -q apt-get || false
}

@test "remove-tailscale:移除套件,直接刪除套件來源,節點金鑰刪除" {
    installed
    run s here
    [ "$status" -eq 0 ]
    calls | grep -q 'tailscale down'
    calls | grep -q 'systemctl disable --now tailscaled'
    [ ! -e /etc/apt/sources.list.d/tailscale.list ]
    ! compgen -G '/etc/apt/sources.list.d/tailscale.list*.bak-*' || false
    [ ! -e /var/lib/tailscale ]
    ! ls -d /var/lib/tailscale.bak-* 2>/dev/null || false
    calls | grep -q 'DPkg::Lock::Timeout=120'
    calls | grep -q 'apt-get .*purge -y tailscale' 
}

@test "remove-tailscale:--dry-run 不改任何東西" {
    installed
    run s here --dry-run
    [ "$status" -eq 0 ]
    [ ! -e "$STATE" ]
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
    [[ "$output" =~ (沒有|找不到|尚無|無可用|未找到).*(備份|記錄|紀錄)|(備份|記錄|紀錄).*不存在 ]]
}

@test "remove-tailscale:here 建立 restore 備份但不保存節點金鑰" {
    installed
    echo fake-node-key > /var/lib/tailscale/tailscaled.state
    s here
    [ "$(stat -c %a "$STATE")" = 700 ]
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
    calls | grep -qx 'systemctl enable tailscaled'
    calls | grep -qx 'systemctl start tailscaled'
}

@test "remove-tailscale:restore 還原停用且停止的 tailscaled" {
    installed
    stub systemctl 'case "$1" in is-enabled|is-active) exit 1 ;; esac'
    s here
    : > "$T/log/calls"
    s restore
    calls | grep -qx 'systemctl disable tailscaled'
    calls | grep -qx 'systemctl stop tailscaled'
}

@test "remove-tailscale:restore 還原啟用但停止的 tailscaled" {
    installed
    stub systemctl 'if [ "$1" = is-active ]; then exit 3; fi'
    s here
    : > "$T/log/calls"
    s restore
    calls | grep -qx 'systemctl enable tailscaled'
    calls | grep -qx 'systemctl stop tailscaled'
}

@test "remove-tailscale:沒安裝時只處理套件來源，restore 不安裝" {
    list=/etc/apt/sources.list.d/tailscale.list
    echo old > "$list"
    echo saved > "$list.save"
    s here
    [ ! -e "$list" ]
    [ ! -e "$list.save" ]
    ! compgen -G "$list*.bak-*" || false
    run s restore
    [ "$status" -eq 0 ]
    [ "$(cat "$list")" = old ]
    [ "$(cat "$list.save")" = saved ]
    ! calls | grep -Eq '^(apt-get|systemctl) ' || false
    [ ! -e "$STATE" ]
}

@test "remove-tailscale:非 root 執行 restore 要求 root" {
    stub id 'echo 1000'
    run s restore
    [ "$status" -ne 0 ]
    [[ "$output" == *root* ]]
}

@test "remove-tailscale:來源是相對路徑符號連結時 restore 還原連結" {
    installed
    list=/etc/apt/sources.list.d/tailscale.list
    cp "$list" "$T/before"
    chmod 640 "$list"
    mv "$list" "$list.real"
    ln -s tailscale.list.real /etc/apt/sources.list.d/tailscale.list
    s here
    [ ! -L "$list" ]
    echo changed > "$list.real"
    chmod 600 "$list.real"
    run s restore
    [ "$status" -eq 0 ]
    [ -L /etc/apt/sources.list.d/tailscale.list ]
    [ "$(readlink /etc/apt/sources.list.d/tailscale.list)" = tailscale.list.real ]
    cmp "$T/before" "$list"
    [ "$(stat -Lc %a "$list")" = 640 ]
    [ ! -e "$STATE" ]
}

@test "remove-tailscale:restore 還原使用者改過的 /etc/default/tailscaled,重裝時不覆蓋" {
    installed
    conf=/etc/default/tailscaled
    printf 'PORT="41641"\nFLAGS="--tun=userspace-networking"\n' > "$conf"
    cp "$conf" "$T/before"
    stub apt-get 'case "$*" in *purge*) rm -f /etc/default/tailscaled ;; *install*) : > /etc/default/tailscaled.dpkg-dist ;; esac'
    s here
    [ ! -e "$conf" ]
    s restore
    cmp "$T/before" "$conf"
    [ ! -e "$conf.dpkg-dist" ]
    calls | grep -q '^apt-get .*--force-confold install -y tailscale$'
}
