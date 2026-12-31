#!/usr/bin/env bats

load helper

setup() {
    common_setup
    stub dpkg-query 'grep -qx -- "${@: -1}" "$T/pkgs" 2>/dev/null && printf "install ok installed" || exit 1'
    stub apt-get '[ ! -e "$T/apt-fail" ] || exit 100; case " $* " in *" install "*) for a; do case "$a" in -*|install|*=*) ;; *) echo "$a" >> "$T/pkgs" ;; esac; done; [ -e "$R/etc/avahi/avahi-daemon.conf" ] || avahi_default ;; esac'
    stub systemctl 'case " $* " in *" is-active "*) [ -e "$T/active" ] ;; *" enable --now "*) touch "$T/active" ;; esac'
    export -f avahi_default
}
teardown() { common_teardown; }
avahi_default() {
    mkdir -p "$R/etc/avahi"
    printf '[server]\nuse-ipv4=yes\n#allow-interfaces=eth0\n#deny-interfaces=eth1\n\n[publish]\npublish-addresses=yes\n' > "$R/etc/avahi/avahi-daemon.conf"
}
installed() { printf 'avahi-daemon\nlibnss-mdns\n' > "$T/pkgs"; avahi_default; touch "$T/active"; }
m() { bash /repo/jump/mdns-lab.sh "$@"; }
allow() { sed -n '/^\[server\]/,/^\[publish\]/p' "$R/etc/avahi/avahi-daemon.conf" | grep '^allow-interfaces=' || true; }
line() { calls | grep -n -- "$1" | head -1 | cut -d: -f1; }

@test "mdns-lab:--help 列出 here、check、remove" {
    run m --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"here"* && "$output" == *"check"* && "$output" == *"remove"* ]]
}

@test "mdns-lab:沒有 --config 時停止" {
    run m check
    [ "$status" -ne 0 ]
    [[ "$output" == *"--config"* ]]
}

@test "mdns-lab:here 全新安裝：先遮蔽 avahi,設定只在實驗室網卡廣播後才啟用" {
    dummy_ifaces
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(allow)" = "allow-interfaces=labx0" ]
    grep -qx 'publish-addresses=yes' "$R/etc/avahi/avahi-daemon.conf"
    calls | grep 'apt-get .*install' | grep -q avahi-daemon
    calls | grep 'apt-get .*install' | grep -q libnss-mdns
    mk="$(line 'systemctl mask avahi-daemon')"; ap="$(line 'apt-get .*install')"
    um="$(line 'systemctl unmask avahi-daemon')"; en="$(line 'systemctl enable --now avahi-daemon')"
    [ -n "$mk" ] && [ -n "$ap" ] && [ -n "$um" ] && [ -n "$en" ]
    [ "$mk" -lt "$ap" ] && [ "$ap" -lt "$um" ] && [ "$um" -lt "$en" ]
}

@test "mdns-lab:here 已裝且設定正確時不改檔、不呼叫 apt、不重啟" {
    dummy_ifaces; installed
    sed -i 's/^\[server\]$/[server]\nallow-interfaces=labx0/' "$R/etc/avahi/avahi-daemon.conf"
    before="$(sha256sum "$R/etc/avahi/avahi-daemon.conf")"
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(sha256sum "$R/etc/avahi/avahi-daemon.conf")" = "$before" ]
    if calls | grep -q apt-get; then false; fi
    if calls | grep -qE 'systemctl .*(restart|enable|mask)'; then false; fi
}

@test "mdns-lab:here 已裝但在所有網卡廣播時，改成只在實驗室網卡並重啟一次" {
    dummy_ifaces; installed
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(allow)" = "allow-interfaces=labx0" ]
    [ "$(calls | grep -cE 'systemctl .*restart avahi-daemon')" -eq 1 ]
    if calls | grep -q apt-get; then false; fi
    run m here --config "$CONF"
    [ "$(calls | grep -cE 'systemctl .*restart avahi-daemon')" -eq 1 ]
}

@test "mdns-lab:here 換掉舊的 allow-interfaces,只留一行" {
    dummy_ifaces; installed
    sed -i 's/^#allow-interfaces=eth0$/allow-interfaces=corp0/' "$R/etc/avahi/avahi-daemon.conf"
    run m here --config "$CONF"
    [ "$status" -eq 0 ]
    [ "$(allow)" = "allow-interfaces=labx0" ]
    [ "$(grep -c '^allow-interfaces=' "$R/etc/avahi/avahi-daemon.conf")" -eq 1 ]
}

@test "mdns-lab:here 找不到 LAB_MAC 的網卡時停止，不安裝" {
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"02:00:00:00:00:01"* ]]
    if calls | grep -qE 'apt-get|systemctl'; then false; fi
}

@test "mdns-lab:here 安裝失敗時解除遮蔽並停止" {
    dummy_ifaces
    touch "$T/apt-fail"
    run m here --config "$CONF"
    [ "$status" -ne 0 ]
    calls | grep -q 'systemctl unmask avahi-daemon'
    if calls | grep -q 'systemctl enable --now avahi-daemon'; then false; fi
}

@test "mdns-lab:check 設定正確、公司網卡沒有加入 mDNS 群組時 OK" {
    dummy_ifaces; installed
    sed -i 's/^\[server\]$/[server]\nallow-interfaces=labx0/' "$R/etc/avahi/avahi-daemon.conf"
    before="$(sha256sum "$R/etc/avahi/avahi-daemon.conf")"
    run m check --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"NG"* ]]; then false; fi
    [[ "$output" == *"OK"*"corp0"*"5353"* ]]
    [ "$(sha256sum "$R/etc/avahi/avahi-daemon.conf")" = "$before" ]
}

@test "mdns-lab:check allow-interfaces 不是實驗室網卡時 NG" {
    dummy_ifaces; installed
    run m check --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"allow-interfaces"* ]]
}

@test "mdns-lab:check 公司網卡加入 mDNS 群組時 NG" {
    dummy_ifaces; installed
    sed -i 's/^\[server\]$/[server]\nallow-interfaces=labx0/' "$R/etc/avahi/avahi-daemon.conf"
    ip maddr add 01:00:5e:00:00:fb dev corp0
    run m check --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"corp0"*"5353"* ]]
}

@test "mdns-lab:check avahi-daemon 沒有執行時 NG" {
    dummy_ifaces; installed
    sed -i 's/^\[server\]$/[server]\nallow-interfaces=labx0/' "$R/etc/avahi/avahi-daemon.conf"
    rm -f "$T/active"
    run m check --config "$CONF"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"avahi-daemon"* ]]
}

@test "mdns-lab:remove 移除 allow-interfaces 並重啟，其他設定不動，再跑不重啟" {
    dummy_ifaces; installed
    sed -i 's/^\[server\]$/[server]\nallow-interfaces=labx0/' "$R/etc/avahi/avahi-daemon.conf"
    run m remove --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    [ -z "$(allow)" ]
    grep -qx '#allow-interfaces=eth0' "$R/etc/avahi/avahi-daemon.conf"
    grep -qx 'publish-addresses=yes' "$R/etc/avahi/avahi-daemon.conf"
    [ "$(calls | grep -cE 'systemctl .*restart avahi-daemon')" -eq 1 ]
    run m remove --config "$CONF"
    [ "$status" -eq 0 ]
    [ "$(calls | grep -cE 'systemctl .*restart avahi-daemon')" -eq 1 ]
}
