#!/usr/bin/env bats

load helper

setup() {
    common_setup
    stub dpkg-query 'grep -qx -- "${@: -1}" "$T/pkgs" 2>/dev/null && printf "install ok installed" || exit 1'
    stub apt-get '[ ! -e "$T/apt-fail" ] || exit 100; case " $* " in *" install "*) if [ -e "$T/masked.avahi-daemon.service" ] && [ -e "$T/masked.avahi-daemon.socket" ] && [ ! -e "$T/active" ]; then echo safe; else echo unsafe; fi > "$T/install-state"; for a; do case "$a" in -*|install|*=*) ;; *) echo "$a" >> "$T/pkgs" ;; esac; done; [ -e "$R/etc/avahi/avahi-daemon.conf" ] || avahi_default ;; esac'
    stub systemctl '
units=(); now=0
for a in "$@"; do case "$a" in *.service|*.socket) units+=("$a") ;; --now) now=1 ;; esac; done
case "$1" in
  is-enabled) u="${units[0]}"; if [ -e "$T/masked.$u" ]; then echo masked; exit 1; elif [ -e "$T/mrt.$u" ]; then echo masked-runtime; exit 1; elif [ -e "$T/enabled" ]; then echo enabled; exit 0; else echo disabled; exit 1; fi ;;
  is-active) [ -e "$T/active" ]; exit ;;
  mask) for u in "${units[@]}"; do touch "$T/masked.$u"; done; [ "$now" = 0 ] || rm -f "$T/active" ;;
  unmask) for u in "${units[@]}"; do if [ "$2" = --runtime ]; then rm -f "$T/mrt.$u"; else rm -f "$T/masked.$u"; fi; done; allow > "$T/unmask-allow" ;;
  enable) for u in avahi-daemon.service avahi-daemon.socket; do [ ! -e "$T/masked.$u" ] && [ ! -e "$T/mrt.$u" ] || exit 1; done; [ "$now" = 0 ] || [ ! -e "$T/start-fail" ] || exit 1; touch "$T/enabled"; [ "$now" = 0 ] || touch "$T/active" ;;
  restart|try-restart) [ "$1" = restart ] || [ -e "$T/active" ] || exit 0; [ ! -e "$T/masked.avahi-daemon.service" ] && [ ! -e "$T/mrt.avahi-daemon.service" ] || exit 1; if [ -e "$T/restart-fail" ]; then rm -f "$T/active"; exit 1; fi; touch "$T/active"; echo restart >> "$T/restarts" ;;
esac
exit 0'
    real_ip="$(command -v ip)"
    stub ip "if [ \"\$*\" = \"maddr show dev corp0\" ] && [ -e \"\$T/maddr-fail\" ]; then exit 2; fi; if [ \"\$*\" = \"-o -4 addr show dev labx0\" ] && [ -e \"\$T/ip4-fail\" ]; then exit 2; fi; if [ \"\$*\" = \"-o addr show\" ] && [ -e \"\$T/ip-addr-fail\" ]; then exit 2; fi; exec $real_ip \"\$@\""
    stub python3 'cat > /dev/null; [ ! -e "$T/probe-fail" ] || exit 2; cat "$T/probe" 2>/dev/null; exit 0'
    export -f avahi_default allow
}
teardown() { common_teardown; }
avahi_default() {
    mkdir -p "$R/etc/avahi"
    printf '[server]\nuse-ipv4=yes\nuse-ipv6=yes\n#allow-interfaces=eth0\n#deny-interfaces=eth1\n\n[wide-area]\nallow-interfaces=keep0\n\n[publish]\npublish-addresses=yes\n' > "$R/etc/avahi/avahi-daemon.conf"
}
installed() { printf 'avahi-daemon\nlibnss-mdns\n' > "$T/pkgs"; avahi_default; touch "$T/enabled" "$T/active"; }
limited() { sed -i 's/^\[server\]$/[server]\nallow-interfaces=labx0/' "$R/etc/avahi/avahi-daemon.conf"; }
m() { bash /repo/jump/mdns-lab.sh "$@"; }
allow() { sed -n '/^\[server\]/,/^\[wide-area\]/p' "$R/etc/avahi/avahi-daemon.conf" 2>/dev/null | grep '^allow-interfaces=' || true; }
anymasked() { compgen -G "$T/masked.*" >/dev/null || compgen -G "$T/mrt.*" >/dev/null; }
pending() { echo "$R/var/lib/mdns-lab/restart-pending"; }
restarts() { wc -l < "$T/restarts" 2>/dev/null || echo 0; }
others() { grep -x 'allow-interfaces=keep0' "$R/etc/avahi/avahi-daemon.conf" && grep -qx 'publish-addresses=yes' "$R/etc/avahi/avahi-daemon.conf" && grep -qx '#allow-interfaces=eth0' "$R/etc/avahi/avahi-daemon.conf"; }
line() { calls | grep -n -- "$1" | head -1 | cut -d: -f1; }
lab_mdns() { ip maddr add 01:00:5e:00:00:fb dev labx0; }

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

@test "mdns-lab:here 全新安裝：先遮蔽 service 與 socket,設定寫好才解除遮蔽並啟用" {
    dummy_ifaces
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(allow)" = "allow-interfaces=labx0" ]
    others
    calls | grep 'apt-get .*install' | grep -q avahi-daemon
    calls | grep 'apt-get .*install' | grep -q libnss-mdns
    calls | grep 'systemctl mask --now' | grep -q avahi-daemon.service
    calls | grep 'systemctl mask --now' | grep -q avahi-daemon.socket
    [ "$(cat "$T/unmask-allow")" = "allow-interfaces=labx0" ]
    [ "$(cat "$T/install-state")" = safe ]
    mk="$(line 'systemctl mask --now avahi-daemon')"; ap="$(line 'apt-get .*install')"
    um="$(line 'systemctl unmask avahi-daemon')"; en="$(line 'systemctl enable --now avahi-daemon')"
    [[ "$mk" =~ ^[0-9]+$ ]]
    [[ "$ap" =~ ^[0-9]+$ ]]
    [[ "$um" =~ ^[0-9]+$ ]]
    [[ "$en" =~ ^[0-9]+$ ]]
    [ "$mk" -lt "$ap" ]
    [ "$ap" -lt "$um" ]
    [ "$um" -lt "$en" ]
    if anymasked; then false; fi
    [ -e "$T/enabled" ]
    [ -e "$T/active" ]
    [ ! -e "$(pending)" ]
}

@test "mdns-lab:here 已裝且設定正確時不改檔、不呼叫 apt、不重啟" {
    dummy_ifaces; installed; limited
    before="$(sha256sum "$R/etc/avahi/avahi-daemon.conf")"
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(sha256sum "$R/etc/avahi/avahi-daemon.conf")" = "$before" ]
    if calls | grep -q apt-get; then false; fi
    if calls | grep -qE 'systemctl (restart|try-restart|enable|mask|unmask) '; then false; fi
}

@test "mdns-lab:here 已裝但在所有網卡廣播時，改成只在實驗室網卡並重啟一次，重跑不再重啟" {
    dummy_ifaces; installed
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(allow)" = "allow-interfaces=labx0" ]
    others
    [ "$(restarts)" -eq 1 ]
    if calls | grep -q apt-get; then false; fi
    run m here --config "$CONF"
    [ "$status" -eq 0 ]
    [ "$(restarts)" -eq 1 ]
}

@test "mdns-lab:here avahi-daemon 已在執行、只缺 libnss-mdns 時，先停止，設定寫好才重新啟動" {
    dummy_ifaces; installed
    echo avahi-daemon > "$T/pkgs"
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep 'apt-get .*install' | grep -q libnss-mdns
    calls | grep 'systemctl mask --now' | grep -q avahi-daemon.service
    [ "$(allow)" = "allow-interfaces=labx0" ]
    [ "$(cat "$T/unmask-allow")" = "allow-interfaces=labx0" ]
    calls | grep -q 'systemctl enable --now avahi-daemon'
    [ -e "$T/active" ]
    if anymasked; then false; fi
}

@test "mdns-lab:here avahi-daemon 已在執行、只缺 libnss-mdns、安裝失敗時，avahi 已停止並保持遮蔽" {
    dummy_ifaces; installed
    echo avahi-daemon > "$T/pkgs"
    touch "$T/apt-fail"
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    anymasked
    [ ! -e "$T/active" ]
    [[ "$output" == *"重跑"* ]]
}

@test "mdns-lab:here 設定已改但重啟失敗時 avahi 停止，修好後重跑會啟動" {
    dummy_ifaces; installed
    touch "$T/restart-fail"
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(allow)" = "allow-interfaces=labx0" ]
    [ ! -e "$T/active" ]
    [ -e "$(pending)" ]
    rm -f "$T/restart-fail"
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    [ -e "$T/active" ]
    [ ! -e "$(pending)" ]
}

@test "mdns-lab:here 上次寫好設定後中斷、avahi 仍在執行時，重跑會補重啟" {
    dummy_ifaces; installed; limited
    mkdir -p "$(dirname "$(pending)")"; : > "$(pending)"
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(restarts)" -eq 1 ]
    [ ! -e "$(pending)" ]
    run m here --config "$CONF"
    [ "$status" -eq 0 ]
    [ "$(restarts)" -eq 1 ]
}

@test "mdns-lab:here 寫不了 restart-pending 時不改設定，修好後重跑會套用" {
    dummy_ifaces; installed
    before="$(sha256sum "$R/etc/avahi/avahi-daemon.conf")"
    mkdir -p "$R/var/lib"; : > "$R/var/lib/mdns-lab"
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(sha256sum "$R/etc/avahi/avahi-daemon.conf")" = "$before" ]
    rm -f "$R/var/lib/mdns-lab"
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(allow)" = "allow-interfaces=labx0" ]
    [ "$(restarts)" -eq 1 ]
}

@test "mdns-lab:here 解除 service 與 socket 的 runtime 遮蔽" {
    dummy_ifaces; installed; limited
    rm -f "$T/active"
    touch "$T/mrt.avahi-daemon.service" "$T/mrt.avahi-daemon.socket"
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    if anymasked; then false; fi
    [ -e "$T/active" ]
}

@test "mdns-lab:here 已裝但服務沒有執行時啟用" {
    dummy_ifaces; installed; limited
    rm -f "$T/enabled" "$T/active"
    run m here --config "$CONF"
    [ "$status" -eq 0 ]
    [ -e "$T/enabled" ]
    [ -e "$T/active" ]
}

@test "mdns-lab:here 換掉舊的 allow-interfaces,只動 [server]" {
    dummy_ifaces; installed
    sed -i 's/^#allow-interfaces=eth0$/allow-interfaces=corp0\n#allow-interfaces=eth0/' "$R/etc/avahi/avahi-daemon.conf"
    run m here --config "$CONF"
    [ "$status" -eq 0 ]
    [ "$(allow)" = "allow-interfaces=labx0" ]
    others
}

@test "mdns-lab:here 找不到 LAB_MAC 的網卡時停止，不安裝" {
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"02:00:00:00:00:01"* ]]
    if calls | grep -qE 'apt-get|systemctl'; then false; fi
}

@test "mdns-lab:here LAB_MAC 對到兩張網卡時停止，不安裝" {
    dummy_ifaces
    ip link add laby0 address 02:00:00:00:00:01 type dummy
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"labx0"* && "$output" == *"laby0"* ]]
    if calls | grep -qE 'apt-get|systemctl'; then false; fi
}

@test "mdns-lab:here 安裝失敗時保持遮蔽，修好後重跑可以完成" {
    dummy_ifaces
    touch "$T/apt-fail"
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    anymasked
    [[ "$output" == *"重跑"* ]]
    if calls | grep -q 'systemctl enable'; then false; fi
    rm -f "$T/apt-fail"
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    if anymasked; then false; fi
    [ -e "$T/active" ]
    [ "$(allow)" = "allow-interfaces=labx0" ]
}

@test "mdns-lab:here 設定檔沒有 [server] 時停止，保持遮蔽，修好後重跑可以完成" {
    dummy_ifaces
    mkdir -p "$R/etc/avahi"; printf '[publish]\npublish-addresses=yes\n' > "$R/etc/avahi/avahi-daemon.conf"
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"[server]"* ]]
    anymasked
    if calls | grep -q 'systemctl enable'; then false; fi
    avahi_default
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    if anymasked; then false; fi
    [ -e "$T/active" ]
}

@test "mdns-lab:here 寫不了暫存檔時停止，不改設定、不重啟" {
    dummy_ifaces; installed
    before="$(sha256sum "$R/etc/avahi/avahi-daemon.conf")"
    stub mktemp 'exit 1'
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(sha256sum "$R/etc/avahi/avahi-daemon.conf")" = "$before" ]
    [ "$(restarts)" -eq 0 ]
}

@test "mdns-lab:check 設定正確、只有實驗室網卡加入 mDNS 群組時 OK" {
    dummy_ifaces; installed; limited; lab_mdns
    before="$(sha256sum "$R/etc/avahi/avahi-daemon.conf")"
    run m check --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    if [[ "$output" == *"NG"* ]]; then false; fi
    [[ "$output" == *"OK"*"labx0"*"mDNS"* ]]
    [[ "$output" == *"OK"*"corp0"*"mDNS"* ]]
    [ "$(sha256sum "$R/etc/avahi/avahi-daemon.conf")" = "$before" ]
}

@test "mdns-lab:check allow-interfaces 不是實驗室網卡時 NG" {
    dummy_ifaces; installed; lab_mdns
    run m check --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"allow-interfaces"* ]]
}

@test "mdns-lab:check 公司網卡加入 IPv4 mDNS 群組時 NG" {
    dummy_ifaces; installed; limited; lab_mdns
    ip maddr add 01:00:5e:00:00:fb dev corp0
    run m check --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"corp0"*"mDNS"* ]]
}

@test "mdns-lab:check 公司網卡加入 IPv6 mDNS 群組時 NG" {
    dummy_ifaces; installed; limited; lab_mdns
    ip maddr add 33:33:00:00:00:fb dev corp0
    run m check --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"corp0"*"mDNS"* ]]
}

@test "mdns-lab:check 讀不到公司網卡的 multicast 群組時 NG" {
    dummy_ifaces; installed; limited; lab_mdns
    touch "$T/maddr-fail"
    run m check --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"corp0"* ]]
}

@test "mdns-lab:check 實驗室網卡沒有加入 mDNS 群組時 NG" {
    dummy_ifaces; installed; limited
    run m check --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"labx0"*"mDNS"* ]]
}

@test "mdns-lab:check avahi-daemon 沒有執行或沒有 enable 時 NG" {
    dummy_ifaces; installed; limited; lab_mdns
    rm -f "$T/active"
    run m check --config "$CONF"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"avahi-daemon"* ]]
    touch "$T/active"; rm -f "$T/enabled"
    run m check --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"enable"* ]]
}

@test "mdns-lab:remove 移除 allow-interfaces 並重啟，其他設定不動，再跑不重啟" {
    dummy_ifaces; installed; limited
    run m remove --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    [ -z "$(allow)" ]
    others
    [ "$(restarts)" -eq 1 ]
    run m remove --config "$CONF"
    [ "$status" -eq 0 ]
    [ "$(restarts)" -eq 1 ]
}

@test "mdns-lab:here 只從實驗室網卡的 IPv4 查名稱，不從公司網卡送" {
    dummy_ifaces
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep '^python3 ' | grep -q -- "$(hostname).local"
    calls | grep '^python3 ' | grep -q 'labx0 192.0.2.1'
    if calls | grep '^python3 ' | grep -q corp0; then false; fi
    if calls | grep '^python3 ' | grep -Eq '203\.0\.113\.(2|70)'; then false; fi
}

@test "mdns-lab:here 名稱已被別台使用時失敗，不遮蔽、不安裝、不改設定" {
    dummy_ifaces
    echo 192.0.2.99 > "$T/probe"
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$(hostname).local"* ]]
    [[ "$output" == *"192.0.2.99"* ]]
    if calls | grep -Eq '^(apt-get|systemctl (mask|unmask|enable|restart|try-restart)) '; then false; fi
    [ ! -e "$R/etc/avahi/avahi-daemon.conf" ]
}

@test "mdns-lab:here 已裝時名稱被別台使用也不改設定、不重啟" {
    dummy_ifaces; installed
    before="$(sha256sum "$R/etc/avahi/avahi-daemon.conf")"
    echo 192.0.2.99 > "$T/probe"
    run m here --config "$CONF"
    [ "$status" -ne 0 ]
    [ "$(sha256sum "$R/etc/avahi/avahi-daemon.conf")" = "$before" ]
    [ "$(restarts)" -eq 0 ]
}

@test "mdns-lab:here 回應名稱的只有本機位址時不算被使用" {
    dummy_ifaces; installed; limited
    printf '192.0.2.1\n' > "$T/probe"
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "mdns-lab:here 無法查詢名稱時失敗，不做任何變更" {
    dummy_ifaces
    touch "$T/probe-fail"
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    if calls | grep -Eq '^(apt-get|systemctl (mask|unmask|enable|restart|try-restart)) '; then false; fi
}

@test "mdns-lab:check 不查名稱" {
    dummy_ifaces; installed; limited
    run m check --config "$CONF"
    if calls | grep -q '^python3 '; then false; fi
}

@test "mdns-lab:here 讀實驗室網卡 IPv4 失敗時停止，不做任何變更" {
    dummy_ifaces
    touch "$T/ip4-fail"
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    if calls | grep -Eq '^(apt-get|systemctl (mask|unmask|enable|restart|try-restart)) '; then false; fi
}

@test "mdns-lab:here 讀不到本機位址清單時停止，不做任何變更" {
    dummy_ifaces
    touch "$T/ip-addr-fail"
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    if calls | grep -Eq '^(apt-get|systemctl (mask|unmask|enable|restart|try-restart)) '; then false; fi
}

@test "mdns-lab:大小寫不同的 allow-interfaces 鍵也會被換掉" {
    dummy_ifaces; installed
    sed -i 's/^\[server\]$/[server]\nAllow-Interfaces=corp0/' "$R/etc/avahi/avahi-daemon.conf"
    run m here --config "$CONF"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(sed -n '/^\[server\]/,/^\[wide-area\]/p' "$R/etc/avahi/avahi-daemon.conf" | grep -ic '^allow-interfaces')" -eq 1 ]
    [ "$(allow)" = "allow-interfaces=labx0" ]
}
