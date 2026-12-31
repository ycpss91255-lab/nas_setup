#!/usr/bin/env bats

load helper

setup() {
    common_setup
    R="$T/root"
    export R MDNS_ROOT="$T/root"
    : > "$T/pkgs"
    mkdir -p "$R/sys/class/net/eth0" "$R/sys/class/net/docker0" "$R/sys/class/net/veth1a" "$R/sys/class/net/lo"
    touch "$R/sys/class/net/eth0/device"
    echo "default via 192.0.2.1 dev eth0 proto dhcp" > "$T/route"
    printf '1: lo    inet 127.0.0.1/8 scope host lo\n2: eth0    inet 192.0.2.10/24 brd 192.0.2.255 scope global eth0\n3: docker0    inet 198.51.100.1/24 scope global docker0\n2: eth0    inet6 fe80::10/64 scope link\n' > "$T/addrs"
    stub ip 'case "$*" in "route show default") cat "$T/route" ;; "-6 route show default") [ ! -e "$T/route6-fail" ] || exit 2; cat "$T/route6" 2>/dev/null || true ;; "-o -4 addr show dev "*) [ ! -e "$T/ip-fail.${*: -1}" ] || exit 2; grep -E "^[0-9]+: ${*: -1} +inet " "$T/addrs" || true ;; "-o addr show") [ ! -e "$T/ip-addr-fail" ] || exit 2; cat "$T/addrs" ;; *) exit 1 ;; esac'
    stub python3 'cat > /dev/null; [ ! -e "$T/probe-fail" ] || exit 2; cat "$T/probe" 2>/dev/null; exit 0'
    export -f avahi_default allow
    hostname > "$T/avahi-name"
    stub dpkg-query 'grep -qx -- "${@: -1}" "$T/pkgs" && printf "install ok installed" || exit 1'
    stub apt-get '[ ! -e "$T/apt-fail" ] || exit 100; case " $* " in *" install "*) for a; do case "$a" in -*|install|*=*) ;; *) echo "$a" >> "$T/pkgs" ;; esac; done; [ -e "$R/etc/avahi/avahi-daemon.conf" ] || avahi_default; if [ -e "$T/masked.avahi-daemon" ] && [ -e "$T/masked.avahi-daemon.socket" ] && [ ! -e "$T/active" ]; then echo safe; else echo unsafe; touch "$T/active"; fi > "$T/install-state" ;; esac'
    stub systemctl 'units=(); for a in "$@"; do case "$a" in avahi-daemon|*.service|*.socket) units+=("${a%.service}") ;; esac; done
case " $* " in
  *" is-enabled "*) if [ -e "$T/masked.${units[0]}" ]; then echo masked; exit 1; fi; [ -e "$T/enabled" ] ;;
  *" is-active "*) [ -e "$T/active" ] ;;
  *" unmask "*) for u in "${units[@]}"; do rm -f "$T/masked.$u"; done; allow > "$T/unmask-allow" ;;
  *" mask "*) for u in "${units[@]}"; do touch "$T/masked.$u"; done; case " $* " in *" --now "*) rm -f "$T/active" ;; esac ;;
  *" enable "*) [ ! -e "$T/masked.avahi-daemon" ] || exit 1; [ ! -e "$T/enable-fail" ] || exit 1; touch "$T/enabled" "$T/active" ;;
  *" restart "*) [ ! -e "$T/masked.avahi-daemon" ] || exit 1; [ ! -e "$T/restart-fail" ] || { rm -f "$T/active"; exit 1; }; echo restart >> "$T/restarts"; touch "$T/active"; echo 1 > "$T/avahi-state"; [ -e "$T/sticky-name" ] || hostname > "$T/avahi-name" ;;
esac'
    stub busctl '[ -e "$T/active" ] && [ ! -e "$T/busctl-fail" ] || exit 1; case " $* " in *" GetState "*) st="$(cat "$T/avahi-state" 2>/dev/null || echo 2)"; if [ "$st" = 1 ]; then [ ! -e "$T/late-collide" ] || echo "$(hostname)-2" > "$T/avahi-name"; echo 2 > "$T/avahi-state"; fi; printf "i %s\n" "$st" ;; *) printf "s \"%s\"\n" "$(cat "$T/avahi-name")" ;; esac'
    stub sleep
    setup_done
}
teardown() { common_teardown; }
m() { bash /repo/onboard/mdns.sh "$@"; }
avahi_default() {
    mkdir -p "$R/etc/avahi"
    printf '[server]\nuse-ipv4=yes\n#allow-interfaces=eth0\n\n[wide-area]\nenable-wide-area=yes\n' > "$R/etc/avahi/avahi-daemon.conf"
}
installed() { printf 'avahi-daemon\nlibnss-mdns\n' > "$T/pkgs"; avahi_default; touch "$T/enabled" "$T/active"; }
set_allow() { sed -i "s/^\\[server\\]\$/[server]\\nallow-interfaces=$1/" "$R/etc/avahi/avahi-daemon.conf"; }
ready() { installed; set_allow eth0; }
allow() { sed -n '/^\[server\]/,/^\[wide-area\]/p' "$R/etc/avahi/avahi-daemon.conf" 2>/dev/null | grep '^allow-interfaces=' || true; }
restarts() { wc -l < "$T/restarts" 2>/dev/null || echo 0; }
changed() { calls | grep -Eq '^(apt-get|systemctl (enable|restart|start|stop|mask|unmask)) '; }

@test "mdns:全新主機安裝 avahi-daemon 與 libnss-mdns 並啟用" {
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep 'apt-get .*install' | grep -q 'avahi-daemon'
    calls | grep 'apt-get .*install' | grep -q 'libnss-mdns'
    calls | grep -q 'systemctl .*enable --now avahi-daemon'
}

@test "mdns:已安裝並啟用時跳過，不呼叫 apt 也不重啟" {
    ready
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    if calls | grep -q 'apt-get'; then false; fi
    if calls | grep -Eq 'systemctl (.* )?(enable|restart|start|stop) '; then false; fi
}

@test "mdns:已安裝但沒有啟用時只啟用" {
    ready
    rm -f "$T/enabled" "$T/active"
    run m here
    [ "$status" -eq 0 ]
    if calls | grep -q 'apt-get'; then false; fi
    calls | grep -q 'systemctl .*enable --now avahi-daemon'
}

@test "mdns:只缺 libnss-mdns 時只裝它" {
    ready
    printf 'avahi-daemon\n' > "$T/pkgs"
    run m here
    [ "$status" -eq 0 ]
    calls | grep 'apt-get .*install' | grep -q 'libnss-mdns'
    if calls | grep 'apt-get .*install' | grep -q 'avahi-daemon'; then false; fi
}

@test "mdns:apt 失敗時回傳失敗，不啟用" {
    touch "$T/apt-fail"
    run m here
    [ "$status" -ne 0 ]
    [[ "$output" == *"apt-get update 失敗"* ]]
    if calls | grep -q 'systemctl .*enable'; then false; fi
}

@test "mdns:廣播的名稱不是目前的 hostname 時重啟 avahi-daemon" {
    ready
    echo old-name > "$T/avahi-name"
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    if calls | grep -q 'apt-get'; then false; fi
    if calls | grep -q 'systemctl .*enable --now'; then false; fi
    calls | grep -q 'systemctl .*restart avahi-daemon'
    [[ "$output" == *"$(hostname).local"* ]]
}

@test "mdns:check 廣播舊名稱時失敗，不重啟" {
    ready
    echo old-name > "$T/avahi-name"
    run m check
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"old-name"* ]]
    if calls | grep -q 'systemctl .*restart'; then false; fi
}

@test "mdns:avahi 設定只改 [server] 的 allow-interfaces,不寫別名" {
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(allow)" = "allow-interfaces=eth0" ]
    grep -qx '#allow-interfaces=eth0' "$R/etc/avahi/avahi-daemon.conf"
    grep -qx 'enable-wide-area=yes' "$R/etc/avahi/avahi-daemon.conf"
    [ ! -e "$R/etc/avahi/hosts" ]
    [ ! -e /etc/avahi/hosts ]
}

@test "mdns:check 已就緒時成功並列出 mDNS 名稱" {
    ready
    run m check
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"$(hostname).local"* ]]
}

@test "mdns:check 沒有安裝或沒有啟用時失敗" {
    run m check
    [ "$status" -ne 0 ]
    [[ "$output" == *"未安裝"* ]]
    ready
    rm -f "$T/active"
    run m check
    [ "$status" -ne 0 ]
    [[ "$output" == *"未啟用或未執行"* ]]
}

@test "mdns:不認得的子指令顯示用法並失敗" {
    run m bogus
    [ "$status" -ne 0 ]
    [[ "$output" == *"用法"* ]]
}

@test "mdns:在執行但沒有 enabled、廣播舊名稱時也重啟" {
    ready
    rm -f "$T/enabled"
    echo old-name > "$T/avahi-name"
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep -q 'systemctl .*restart avahi-daemon'
}

@test "mdns:重啟後廣播名稱仍不符時失敗，不顯示已就緒" {
    ready
    echo other-name > "$T/avahi-name"
    touch "$T/sticky-name"
    run m here
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" != *"已就緒"* ]]
    [[ "$output" == *"other-name"* ]]
}

@test "mdns:重啟後等 Avahi 註冊完成再比對，名稱衝突變成 -2 時失敗" {
    ready
    echo old-name > "$T/avahi-name"
    touch "$T/late-collide"
    run m here
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" != *"已就緒"* ]]
    [[ "$output" == *"$(hostname)-2"* ]]
}

@test "mdns:取不到 Avahi 廣播名稱時失敗" {
    ready
    touch "$T/busctl-fail"
    run m here
    [ "$status" -ne 0 ]
    [[ "$output" == *"無法取得 Avahi 廣播名稱"* ]]
}

@test "mdns:systemctl enable 失敗時回傳失敗" {
    ready
    rm -f "$T/enabled" "$T/active"
    touch "$T/enable-fail"
    run m here
    [ "$status" -ne 0 ]
    [[ "$output" == *"啟用 avahi-daemon 失敗"* ]]
    [[ "$output" != *"已就緒"* ]]
}

@test "mdns:全新主機只在實體網卡廣播，不含 docker0、veth,啟用後不另外重啟" {
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(allow)" = "allow-interfaces=eth0" ]
    [ "$(restarts)" -eq 0 ]
    calls | grep -q 'systemctl .*enable --now avahi-daemon'
}

@test "mdns:已在所有網卡廣播時改成實體網卡並重啟一次，重跑不再重啟" {
    installed
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(allow)" = "allow-interfaces=eth0" ]
    [ "$(restarts)" -eq 1 ]
    if calls | grep -q apt-get; then false; fi
    run m here
    [ "$status" -eq 0 ]
    [ "$(restarts)" -eq 1 ]
}

@test "mdns:改名加上改設定時只重啟一次" {
    installed
    echo old-name > "$T/avahi-name"
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(restarts)" -eq 1 ]
    [[ "$output" == *"$(hostname).local"* ]]
}

@test "mdns:多張實體網卡依名稱排序全部列入，逐張用 IPv4 查名稱" {
    mkdir -p "$R/sys/class/net/eth1"; touch "$R/sys/class/net/eth1/device"
    printf '4: eth1    inet 192.0.2.20/24 scope global eth1\n' >> "$T/addrs"
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(allow)" = "allow-interfaces=eth0,eth1" ]
    calls | grep '^python3 ' | grep -q '192.0.2.10'
    calls | grep '^python3 ' | grep -q '192.0.2.20'
    if calls | grep '^python3 ' | grep -q '198.51.100.1'; then false; fi
}

@test "mdns:已設定的限制都是實體網卡且含預設路由網卡時保留" {
    mkdir -p "$R/sys/class/net/eth1"; touch "$R/sys/class/net/eth1/device"
    ready
    before="$(sha256sum "$R/etc/avahi/avahi-daemon.conf")"
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(sha256sum "$R/etc/avahi/avahi-daemon.conf")" = "$before" ]
    [ "$(restarts)" -eq 0 ]
}

@test "mdns:已設定的限制含虛擬網卡時改成實體網卡" {
    installed; set_allow eth0,docker0
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(allow)" = "allow-interfaces=eth0" ]
    [ "$(restarts)" -eq 1 ]
}

@test "mdns:預設路由不在實體網卡上時失敗，不做任何變更" {
    echo "default via 192.0.2.1 dev br0" > "$T/route"
    run m here
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"br0"* ]]
    if changed; then false; fi
    [ ! -e "$R/etc/avahi/avahi-daemon.conf" ]
}

@test "mdns:沒有實體網卡時失敗，不做任何變更" {
    rm -f "$R/sys/class/net/eth0/device"
    echo "default via 192.0.2.1 dev docker0" > "$T/route"
    run m here
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"實體網卡"* ]]
    if changed; then false; fi
}

@test "mdns:名稱已被別台使用時失敗，不安裝也不改設定" {
    echo 192.0.2.99 > "$T/probe"
    run m here
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$(hostname).local"* ]]
    [[ "$output" == *"192.0.2.99"* ]]
    if changed; then false; fi
    [ ! -e "$R/etc/avahi/avahi-daemon.conf" ]
}

@test "mdns:已安裝的主機改名後新名稱被別台使用時失敗，不重啟也不改設定" {
    installed
    echo old-name > "$T/avahi-name"
    before="$(sha256sum "$R/etc/avahi/avahi-daemon.conf")"
    printf '192.0.2.99\nfe80::99\n' > "$T/probe"
    run m here
    echo "$output"
    [ "$status" -ne 0 ]
    if changed; then false; fi
    [ "$(sha256sum "$R/etc/avahi/avahi-daemon.conf")" = "$before" ]
}

@test "mdns:回應名稱的只有本機位址時不算被使用" {
    ready
    printf '192.0.2.10\nfe80::10\n' > "$T/probe"
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"已就緒"* ]]
}

@test "mdns:無法查詢名稱時失敗，不做任何變更" {
    touch "$T/probe-fail"
    run m here
    echo "$output"
    [ "$status" -ne 0 ]
    if changed; then false; fi
}

@test "mdns:查名稱時帶上主機名" {
    ready
    run m here
    [ "$status" -eq 0 ]
    calls | grep '^python3 ' | grep -q -- "$(hostname).local"
}

@test "mdns:設定已改但重啟失敗，修好後重跑會補重啟" {
    installed
    touch "$T/restart-fail"
    run m here
    [ "$status" -ne 0 ]
    [ "$(allow)" = "allow-interfaces=eth0" ]
    rm -f "$T/restart-fail"
    touch "$T/active"
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(restarts)" -eq 1 ]
}

@test "mdns:check 沒有限制在實體網卡時失敗，不重啟也不改設定" {
    installed
    before="$(sha256sum "$R/etc/avahi/avahi-daemon.conf")"
    run m check
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"allow-interfaces"* ]]
    if changed; then false; fi
    [ "$(sha256sum "$R/etc/avahi/avahi-daemon.conf")" = "$before" ]
}

@test "mdns:check 不查名稱" {
    ready
    run m check
    [ "$status" -eq 0 ]
    if calls | grep -q '^python3 '; then false; fi
}

@test "mdns:全新安裝時先遮蔽 avahi,設定寫好才解除遮蔽並啟用" {
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat "$T/install-state")" = safe ]
    [ "$(cat "$T/unmask-allow")" = "allow-interfaces=eth0" ]
    [ ! -e "$T/masked.avahi-daemon" ]
    [ ! -e "$T/masked.avahi-daemon.socket" ]
    [ -e "$T/active" ]
    [ -e "$T/enabled" ]
}

@test "mdns:安裝失敗時 avahi 保持遮蔽，修好後重跑會解除遮蔽並啟用" {
    touch "$T/apt-fail"
    run m here
    [ "$status" -ne 0 ]
    [ -e "$T/masked.avahi-daemon" ]
    [ ! -e "$T/active" ]
    rm -f "$T/apt-fail"
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$T/masked.avahi-daemon" ]
    [ -e "$T/active" ]
    [ "$(allow)" = "allow-interfaces=eth0" ]
}

@test "mdns:讀某張實體網卡的 IPv4 失敗時停止，不做任何變更" {
    mkdir -p "$R/sys/class/net/eth1"; touch "$R/sys/class/net/eth1/device"
    printf '4: eth1    inet 192.0.2.20/24 scope global eth1\n' >> "$T/addrs"
    touch "$T/ip-fail.eth1"
    run m here
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"eth1"* ]]
    if changed; then false; fi
}

@test "mdns:實體網卡沒有 IPv4 時不從它查名稱，仍列入 allow-interfaces" {
    mkdir -p "$R/sys/class/net/wlan0"; touch "$R/sys/class/net/wlan0/device"
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(allow)" = "allow-interfaces=eth0,wlan0" ]
    [ "$(calls | grep -c '^python3 ')" -eq 1 ]
    calls | grep '^python3 ' | grep -q '192.0.2.10'
}

@test "mdns:合規的限制在 [server] 其他位置或等號旁有空白時不改檔、不重啟" {
    installed
    sed -i 's/^use-ipv4=yes$/use-ipv4=yes\nallow-interfaces = eth0/' "$R/etc/avahi/avahi-daemon.conf"
    before="$(sha256sum "$R/etc/avahi/avahi-daemon.conf")"
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(sha256sum "$R/etc/avahi/avahi-daemon.conf")" = "$before" ]
    [ "$(restarts)" -eq 0 ]
    run m check
    [ "$status" -eq 0 ]
}

@test "mdns:[server] 有多筆 allow-interfaces 時 check 失敗,here 改成單一筆" {
    installed
    sed -i 's/^use-ipv4=yes$/use-ipv4=yes\nallow-interfaces=eth0\nallow-interfaces=docker0,eth0/' "$R/etc/avahi/avahi-daemon.conf"
    run m check
    echo "$output"
    [ "$status" -ne 0 ]
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(allow)" = "allow-interfaces=eth0" ]
    [ "$(restarts)" -eq 1 ]
}

@test "mdns:check 有 restart-pending 時失敗，不重啟" {
    ready
    mkdir -p "$R/var/lib/onboard-mdns"; : > "$R/var/lib/onboard-mdns/restart-pending"
    run m check
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"here"* ]]
    if changed; then false; fi
}

@test "mdns:[server] 最後一筆 allow-interfaces 是空的也算多筆，check 失敗" {
    installed
    sed -i 's/^use-ipv4=yes$/use-ipv4=yes\nallow-interfaces=eth0\nallow-interfaces=/' "$R/etc/avahi/avahi-daemon.conf"
    run m check
    echo "$output"
    [ "$status" -ne 0 ]
    run m here
    [ "$status" -eq 0 ]
    [ "$(allow)" = "allow-interfaces=eth0" ]
}

@test "mdns:讀不到本機位址清單時停止，不做任何變更" {
    touch "$T/ip-addr-fail"
    run m here
    echo "$output"
    [ "$status" -ne 0 ]
    if changed; then false; fi
}

@test "mdns:查名稱時同時指定網卡名稱與位址" {
    run m here
    [ "$status" -eq 0 ]
    calls | grep '^python3 ' | grep -q 'eth0 192.0.2.10'
}

@test "mdns:有一條預設路由在虛擬網卡上時停止，不做任何變更" {
    printf 'default via 192.0.2.1 dev eth0 metric 10\ndefault via 198.51.100.1 dev br0 metric 10\n' > "$T/route"
    run m here
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"br0"* ]]
    if changed; then false; fi
}

@test "mdns:兩條預設路由都在實體網卡時兩張都要在限制裡" {
    mkdir -p "$R/sys/class/net/eth1"; touch "$R/sys/class/net/eth1/device"
    printf 'default via 192.0.2.1 dev eth0 metric 10\ndefault via 192.0.2.2 dev eth1 metric 20\n' > "$T/route"
    installed; set_allow eth0
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(allow)" = "allow-interfaces=eth0,eth1" ]
}

@test "mdns:重複的 [server] 區段收斂成只有第一段有一筆限制" {
    installed
    printf '[server]\nallow-interfaces=docker0\n' >> "$R/etc/avahi/avahi-daemon.conf"
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^allow-interfaces=' "$R/etc/avahi/avahi-daemon.conf")" -eq 1 ]
    [ "$(allow)" = "allow-interfaces=eth0" ]
    run m check
    [ "$status" -eq 0 ]
}

@test "mdns:重啟成功後即使讀名稱失敗，重跑也不會再重啟" {
    installed
    touch "$T/busctl-fail"
    run m here
    [ "$status" -ne 0 ]
    [ "$(restarts)" -eq 1 ]
    rm -f "$T/busctl-fail"
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(restarts)" -eq 1 ]
}

@test "mdns:IPv6 預設路由在虛擬網卡上時停止，不做任何變更" {
    echo "default via fe80::1 dev br0 metric 1024" > "$T/route6"
    run m here
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"br0"* ]]
    if changed; then false; fi
}

@test "mdns:讀不到 IPv6 預設路由時停止，不做任何變更" {
    touch "$T/route6-fail"
    run m here
    [ "$status" -ne 0 ]
    if changed; then false; fi
}

@test "mdns:大小寫不同的 allow-interfaces 鍵也算一筆，here 收斂成一筆小寫" {
    installed
    sed -i 's/^use-ipv4=yes$/use-ipv4=yes\nAllow-Interfaces=docker0\nallow-interfaces=eth0/' "$R/etc/avahi/avahi-daemon.conf"
    run m check
    echo "$output"
    [ "$status" -ne 0 ]
    run m here
    [ "$status" -eq 0 ]
    [ "$(grep -ic '^allow-interfaces' "$R/etc/avahi/avahi-daemon.conf")" -eq 1 ]
    [ "$(allow)" = "allow-interfaces=eth0" ]
}

probe_only() {
    stub hostname 'echo node-1'
    run m check --name node-2
    echo "$output"
    calls | grep -E '^python3 - node-2\.local( |$)'
    if calls | grep -E '^(apt-get|systemctl (.* )?(enable|disable|restart|start|stop|mask|unmask)) '; then false; fi
    [ ! -s "$T/pkgs" ]
    [ ! -e "$R/etc/avahi/avahi-daemon.conf" ]
}

@test "N15 mdns:check --name 拒絕其他 IP 廣播的新名，不安裝或啟停服務" {
    echo 192.0.2.99 > "$T/probe"
    probe_only
    [ "$status" -ne 0 ]
    [[ "$output" == *node-2.local*192.0.2.99* ]]
}

@test "N15 mdns:check --name 允許本機 IP 廣播的新名，不安裝或啟停服務" {
    echo 192.0.2.10 > "$T/probe"
    probe_only
    [ "$status" -eq 0 ]
}

@test "N15 mdns:check --name 探測失敗回非零，不安裝或啟停服務" {
    touch "$T/probe-fail"
    probe_only
    [ "$status" -ne 0 ]
    [[ "$output" == *無法*node-2.local* ]]
}
