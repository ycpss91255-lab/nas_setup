#!/usr/bin/env bats

setup() {
    T=$(mktemp -d)
    export T HOME=$T VPN_PROBE_CONTROL=40001,40002 VPN_PROBE_WAIT=0.3
    unset LC_ALL LC_MESSAGES LANGUAGE XDG_CONFIG_HOME
    export LANG=zh_TW.UTF-8
    pids=()
}

teardown() {
    local pid
    for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
    rm -rf "$T"
}

listen() {
    local ready=$T/ready.$1.$2.$3
    python3 -c '
import socket, sys, time
proto, host, port, mode, ready = sys.argv[1:]
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM if proto == "udp" else socket.SOCK_STREAM)
s.bind((host, int(port)))
if proto == "tcp":
    s.listen(16)
open(ready, "w").close()
if proto == "tcp":
    time.sleep(120)
while True:
    data, peer = s.recvfrom(100)
    if mode == "once":
        s.close()
        break
    if mode == "reply":
        s.sendto(b"x", peer)
' "$1" "$2" "$3" "${4:-silent}" "$ready" > /dev/null 2>&1 3>&- &
    pids+=($!)
    for _ in $(seq 100); do [ -e "$ready" ] && return 0; sleep 0.05; done
    return 1
}

probe() {
    run timeout 60 python3 /repo/security/vpn-probe.py "$@"
    printf '%s\n' "$output"
}

has() { [[ $output == *"$1"* ]]; }

simulate() {
    run timeout 60 python3 -c '
import importlib.util, subprocess, sys
spec = importlib.util.spec_from_file_location("probe", "/repo/security/vpn-probe.py")
probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(probe)
route, neighbour, udp, tcp = sys.argv[1:5]
probe.udp = lambda address, port: "closed" if port in (40001, 40002) and udp == "closed" else udp
probe.tcp = lambda address, port: tcp if port == 1723 or udp == "silent" else "closed"
probe.subprocess.run = lambda command, **options: subprocess.CompletedProcess(
    command, 0, route if "route" in command else neighbour, "")
sys.exit(probe.main(sys.argv[5:]))
' "$@"
    printf '%s\n' "$output"
}

@test "port 全部關閉是沒看到，結束碼 0" {
    probe --targets 127.0.0.2
    [ "$status" = 0 ]
    has '127.0.0.2  沒看到  -  -  探測的 port 都關閉'
    has '總共 1 台，有 0 台，可疑 0 台，沒看到 1 台（其中無法判斷 0 台）'
}

@test "對照 port 關閉而 VPN port 沒有回應是有，多台各一列" {
    listen udp 127.0.0.2 41641
    listen udp 127.0.0.3 51820
    probe --targets 127.0.0.2,127.0.0.3,127.0.0.4
    [ "$status" = 1 ]
    has '127.0.0.2  有  tailscale  -'
    has '127.0.0.3  有  wireguard/netbird  -'
    has '127.0.0.4  沒看到'
    has '總共 3 台，有 2 台，可疑 0 台，沒看到 1 台'
}

@test "有回應的 VPN port 也是有，TCP 的 VPN port 連得上也是有" {
    listen udp 127.0.0.2 9993 reply
    listen tcp 127.0.0.3 1723
    probe --targets 127.0.0.2,127.0.0.3
    has '127.0.0.2  有  zerotier'
    has '127.0.0.3  有  pptp'
}

@test "連對照 port 都沒有回應是沒看到且無法判斷，不算通過" {
    for port in 40001 40002 41641 9993 51820 1194 500 4500 1701; do listen udp 127.0.0.2 "$port"; done
    probe --targets 127.0.0.2
    [ "$status" = 1 ]
    has '127.0.0.2  沒看到  -  -  無法判斷'
    has '沒看到 1 台（其中無法判斷 1 台）'
}

@test "對照 port 一個沒回應，VPN port 沒回應只算可疑" {
    listen udp 127.0.0.2 40002
    listen udp 127.0.0.2 41641
    probe --targets 127.0.0.2
    [ "$status" = 1 ]
    has '127.0.0.2  可疑  tailscale'
}

@test "只有第一次沒回應、重試時關閉，不算有" {
    listen udp 127.0.0.2 41641 once
    probe --targets 127.0.0.2
    [ "$status" = 0 ]
    has '127.0.0.2  沒看到'
}

@test "遠端桌面另列一欄，不算例外" {
    listen tcp 127.0.0.2 7070
    listen tcp 127.0.0.2 21118
    probe --targets 127.0.0.2
    [ "$status" = 0 ]
    has '127.0.0.2  沒看到  -  anydesk,rustdesk'
}

@test "系統語言不是 zh 就用英文，--lang 可以指定" {
    listen udp 127.0.0.2 41641
    LANG=en_US.UTF-8 probe --targets 127.0.0.2
    has '127.0.0.2  found  tailscale  -'
    has '1 devices: 1 found, 0 suspicious, 0 not seen (0 undetermined)'
    [[ $output != *台* ]]
    LANG=C probe --targets 127.0.0.2
    has found
    LANG=en_US.UTF-8 LANGUAGE=zh_TW probe --targets 127.0.0.2
    has '有  tailscale'
    LANG=en_US.UTF-8 probe --lang zh --targets 127.0.0.2
    has '有  tailscale'
    probe --lang en --targets 127.0.0.2
    has found
}

@test "允許清單的項目移到已允許，不算例外" {
    listen udp 127.0.0.2 41641
    printf 'ADMIN_USER=x\nALLOW=127.0.0.2,*,tail*\n' > "$T/check.conf"
    probe --config "$T/check.conf" --targets 127.0.0.2
    [ "$status" = 0 ]
    has '127.0.0.2  有  tailscale  -  已允許'
    [[ ${output#*## 已允許} == *'127.0.0.2  tailscale'* ]]
}

@test "網段只列出有回應的裝置" {
    probe --targets 127.0.0.8/30
    [ "$status" = 0 ]
    has '127.0.0.9  沒看到'
    has '總共 2 台'
}

@test "沒指定目標、公開位址、名稱或太大的網段都不探測" {
    probe
    [ "$status" = 2 ]
    for bad in 8.8.8.8 host-a 10.0.0.0/8 8.8.8.0/30 '127.0.0.2,' ::1 0.0.0.0 169.254.1.2 192.0.2.1 255.255.255.255 127.0.0.9/30; do
        probe --targets "$bad"
        [ "$status" = 2 ]
        [[ $output != *'##'* ]]
    done
    probe --lang fr --targets 127.0.0.2
    [ "$status" = 2 ]
    probe --config "$T/missing" --targets 127.0.0.2
    [ "$status" = 2 ]
}

@test "主機檢查和區網探測讀同一份 port 清單" {
    mkdir -p "$T/repo/security"
    cp /repo/security/vpn-probe.py /repo/security/vpn-scan.sh /repo/security/vpn-ports.conf "$T/repo/security/"
    echo 'udp 40100 vpn custom' >> "$T/repo/security/vpn-ports.conf"
    listen udp 127.0.0.2 40100
    run python3 "$T/repo/security/vpn-probe.py" --targets 127.0.0.2
    printf '%s\n' "$output"
    has '有  custom'
    [ -f /.dockerenv ] && [ "$EUID" = 0 ] || skip "主機檢查只在測試容器以 root 執行"
    mkdir -p "$T/root/proc/1/ns" "$T/bin"
    echo 'net:[1]' > "$T/root/proc/1/ns/net:[1]"
    ln -s 'net:[1]' "$T/root/proc/1/ns/net"
    ln -s 'mnt:1' "$T/root/proc/1/ns/mnt"
    : > "$T/root/proc/1/mountinfo"
    printf '#!/bin/bash\nshift; exec "$@"\n' > "$T/bin/nsenter"
    printf '#!/bin/bash\ncase "$1 $2" in "-Lfc %%T") echo nsfs ;; "-Lc %%i") echo 1 ;; *) exec /usr/bin/stat "$@" ;; esac\n' > "$T/bin/stat"
    printf '#!/bin/bash\ncase "$*" in *state*) echo "SAD count 0" ;; *) echo "1: lo: <UP> mtu 1" ;; esac\n' > "$T/bin/ip"
    printf '#!/bin/bash\necho "udp UNCONN 0 0 0.0.0.0:40100 0.0.0.0:*"\n' > "$T/bin/ss"
    chmod 755 "$T/bin/"*
    cd "$T"
    PATH="$T/bin:$PATH" VPN_SCAN_ROOT=$T/root run bash "$T/repo/security/vpn-scan.sh"
    printf '%s\n' "$output"
    has $'RUN\tport\t-\t40100/udp'
}

@test "同一區網沒回應也沒有鄰居紀錄的位址不列出，但要寫出數量" {
    simulate "dev eth0" "" silent silent --targets 10.0.0.0/30
    [ "$status" = 1 ]
    has '2 個位址沒有回應也沒有鄰居紀錄，未列出'
    has '總共 0 台'
}

@test "經過路由器的網段和單一位址沒回應時一定列出" {
    simulate "via gateway" "" silent silent --targets 10.0.0.0/30
    has '10.0.0.2  沒看到  -  ?  無法判斷'
    has '總共 2 台'
    simulate "dev eth0" "" silent silent --targets 10.0.0.1/32
    has '10.0.0.1  沒看到  -  ?  無法判斷'
}

@test "TCP 的 VPN port 沒有回應不能算全部關閉" {
    simulate "dev eth0" "" closed silent --targets 10.0.0.1
    [ "$status" = 1 ]
    has '10.0.0.1  沒看到  -  -  無法判斷'
}

@test "port 清單沒有 VPN 項目時不探測" {
    mkdir -p "$T/repo"
    cp /repo/security/vpn-probe.py "$T/repo/"
    : > "$T/repo/vpn-ports.conf"
    run python3 "$T/repo/vpn-probe.py" --targets 127.0.0.2
    [ "$status" = 2 ]
    [[ $output != *'##'* ]]
}

judge() {
    run timeout 60 python3 -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("probe", "/repo/security/vpn-probe.py")
probe = importlib.util.module_from_spec(spec)
spec.loader.exec_module(probe)
found, suspicious, unknown = sys.argv[1].split(), sys.argv[2].split(), bool(sys.argv[3])
probe.probe = lambda *_: {"found": found, "suspicious": suspicious, "unknown": unknown,
                          "desktops": [], "desktop_unknown": False, "answered": True}
sys.exit(probe.main(sys.argv[4:]))
' "$@"
    printf '%s\n' "$output"
}

@test "已允許的項目不能蓋掉其他沒回應的 port" {
    echo 'ALLOW=*,*,tailscale' > "$T/check.conf"
    judge tailscale "" yes --config "$T/check.conf" --targets 10.0.0.1
    [ "$status" = 1 ]
    has '10.0.0.1  有  tailscale  -  部分探測沒有回應'
}

@test "已允許的有不能蓋掉未允許的可疑" {
    echo 'ALLOW=*,*,tailscale' > "$T/check.conf"
    judge tailscale zerotier "" --config "$T/check.conf" --targets 10.0.0.1
    [ "$status" = 1 ]
    has '10.0.0.1  可疑  zerotier  -'
    [[ ${output#*## 已允許} == *'10.0.0.1  tailscale'* ]]
    has '有 0 台，可疑 1 台'
}
