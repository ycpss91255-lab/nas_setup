#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] && [ "$EUID" = 0 ] || skip "只在測試容器以 root 執行"
    T=$(mktemp -d)
    export T
    mkdir "$T/bin" "$T/conf"
    cd "$T"
    tool nsenter 'ns=$(readlink "${1#--net=}") || ns=$(cat "${1#--net=}") || exit 1; shift; [ ! -e "$VPN_SCAN_ROOT/deny/$ns" ] || exit 1; NS=$ns exec "$@"'
    tool ip 'case "$*" in *state*) cat "$VPN_SCAN_ROOT/net/$NS.xfrm" 2>/dev/null || echo "SAD count 0" ;; *) cat "$VPN_SCAN_ROOT/net/$NS.link" 2>/dev/null || echo "1: lo: <UP> mtu 1" ;; esac'
    tool ss 'cat "$VPN_SCAN_ROOT/net/$NS.ss" 2>/dev/null || true'
    tool systemctl 'cat "$VPN_SCAN_ROOT/$1" 2>/dev/null || true'
    tool dpkg-query 'cat "$VPN_SCAN_ROOT/pkgs" 2>/dev/null || true'
    tool snap 'true'
    tool findmnt 'cat "$VPN_SCAN_ROOT/mounts" 2>/dev/null || echo "/ ext4"'
    tool docker 's=${2#unix://}; [ ! -s "$s.bad" ] || exit 1; cat "$s.list"'
    tool sudo 'asked=; while [ $# -gt 0 ]; do case $1 in -S|-k) shift ;; -p) asked=$2; shift 2 ;; *) break ;; esac; done; IFS= read -r pw; printf %s "$asked" >&2; [ "$pw" = secret ] || exit 1; exec "$@"'
    tool ssh 'while [ $# -gt 2 ]; do shift; done; echo "$1" >> "$T/ssh.log"; [ "$1" != down ] || exit 255; VPN_SCAN_ROOT=$T/$1 exec bash -c "$2"'
    export PATH="$T/bin:$PATH"
    machine a
    machine b
    printf 'host-a a\nhost-b b\n' > conf/hosts.list
    echo 'host-down down' > conf/more.list
    printf 'secret\n' > conf/pw
    chmod 600 conf/pw
    printf 'HOSTS_FILE=hosts.list\nHOSTS_FILE=more.list\nADMIN_USER=admin\nPASSWORD_FILE=pw\n' > conf/check.conf
}

teardown() {
    [ -n "${T:-}" ] || return 0
    cd /
    rm -rf "$T"
}

tool() {
    printf '#!/bin/bash\n%s\n' "$2" > "$T/bin/$1"
    chmod 755 "$T/bin/$1"
}

machine() {
    mkdir -p "$T/$1"/{net,deny,etc,run/user,home/user-a}
    process "$1" 1 systemd /usr/lib/systemd/systemd host
}

process() {
    local d=$T/$1/proc/$2
    mkdir -p "$d/ns" "$d/fd" "$d/fdinfo"
    echo "$3" > "$d/comm"
    printf '%s\0' "$4" > "$d/cmdline"
    ln -s "$4" "$d/exe"
    ln -s "net:$5" "$d/ns/net"
    ln -s "mnt:$2" "$d/ns/mnt"
    : > "$d/mountinfo"
}

tun() {
    ln -s /dev/net/tun "$T/$1/proc/$2/fd/5"
    printf 'pos:\t0\niff:\t%s\n' "$3" > "$T/$1/proc/$2/fdinfo/5"
}

scan() {
    run env VPN_SCAN_ROOT="$T/$1" bash /repo/security/vpn-scan.sh
    printf '%s\n' "$output"
    [ "$status" = 0 ]
    [ "${lines[-1]}" = $'VPN\tEND\t-\t-\t-\t-' ]
}

check() {
    run timeout 60 bash /repo/security/vpn-check.sh --config "$T/conf/check.conf" "$@"
    printf '%s\n' "$output"
}

has() { [[ $output == *"$1"* ]]; }

@test "乾淨的主機沒有任何發現" {
    process a 2 kthreadd /missing host
    : > a/proc/2/cmdline
    scan a
    [ "${#lines[@]}" = 1 ]
}

@test "抓到 WireGuard 網卡、TUN 程式、已知程序、IPsec 與預設 port" {
    printf '1: lo: <UP> mtu 1\n2: wgx: <UP> mtu 1420 \\    link/none  \\    wireguard addrgenmode none\n3: tailscale0: <UP> mtu 1 \\    link/none \\    tun type tun pi off\n' > 'a/net/net:host.link'
    echo 'SAD count 2' > 'a/net/net:host.xfrm'
    printf 'udp UNCONN 0 0 0.0.0.0:51820 0.0.0.0:*\nudp UNCONN 0 0 [::]:51820 [::]:*\nudp UNCONN 0 0 127.0.0.11:41641 0.0.0.0:* users:(("dockerd",pid=1,fd=3))\ntcp LISTEN 0 1 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=1,fd=3))\n' > 'a/net/net:host.ss'
    process a 20 renamed /opt/renamed host
    tun a 20 tailscale0
    process a 21 tailscaled /usr/sbin/tailscaled host
    scan a
    has $'RUN\t網卡\t-\twgx\twireguard'
    has $'RUN\tIPsec\t-\txfrm\t2 條連線'
    has $'RUN\t虛擬網卡\troot\trenamed\t使用 tailscale0'
    has $'RUN\t程序\troot\ttailscaled'
    [ "$(grep -c 51820/udp <<< "$output")" = 1 ]
    [ "$(grep -c RUN <<< "$output")" = 5 ]
}

@test "個人 Docker 的虛擬網卡不算，同名但來源不明的要列出" {
    process a 30 slirp4netns /usr/bin/slirp4netns host
    tun a 30 tap0
    tool stat 'case "$*" in "-Lc %u "*slirp*|"-Lc %u "*/30/exe) echo 0 ;; *) exec /usr/bin/stat "$@" ;; esac'
    process a 31 exe /usr/bin/exe inner
    printf '2: tap0: <UP> mtu 1 \\    link/ether 1 \\    tun type tap pi off\n' > 'a/net/net:inner.link'
    scan a
    [ "${#lines[@]}" = 1 ]
    cp 'a/net/net:inner.link' 'a/net/net:host.link'
    scan a
    has $'RUN\t虛擬網卡\t-\ttap0\t找不到使用它的程序'
}

@test "沒有程序的容器網路從掛載點讀，讀不到就列出" {
    mkdir -p a/proc/1/root/run/x
    echo net:bound > a/proc/1/root/run/x/netns
    echo '40 30 0:4 net:bound /run/x/netns rw - nsfs nsfs rw' > a/proc/1/mountinfo
    printf '2: wg0: <UP> mtu 1 \\    link/none \\    wireguard \n' > 'a/net/net:bound.link'
    scan a
    has $'RUN\t網卡\t-\twg0'
    touch 'a/deny/net:bound'
    scan a
    has $'GAP\t網路\t-\t-\tnet:bound 讀不到'
}

@test "個人 Docker 網路整個沒看到時列為沒讀到" {
    process a 30 slirp4netns /usr/bin/slirp4netns host
    tun a 30 tap0
    tool stat 'case "$*" in "-Lc %u "*/30/exe) echo 0 ;; *) exec /usr/bin/stat "$@" ;; esac'
    scan a
    has $'GAP\t網路'
}

@test "沒有設定的 openvpn 空服務不算，啟用的連線與套件要列出" {
    echo 'openvpn.service loaded active exited OpenVPN service' > a/list-units
    printf 'openvpn.service enabled enabled\nopenvpn-client@.service disabled enabled\n' > a/list-unit-files
    scan a
    [ "${#lines[@]}" = 1 ]
    echo 'openvpn-client@work.service loaded active running x' >> a/list-units
    echo 'wg-quick@wg0.service enabled enabled' >> a/list-unit-files
    printf 'installed tailscale\nconfig-files zerotier-one\ninstalled vim\n' > a/pkgs
    scan a
    has $'RUN\t服務\troot\topenvpn-client@work.service'
    has $'INST\t服務\troot\twg-quick@wg0.service'
    has $'INST\t套件\troot\ttailscale'
    [ "${#lines[@]}" = 4 ]
}

@test "列出停止的個人容器，沒有執行的 Docker 與沒有回應的 Docker 算沒讀到" {
    mkdir -p a/run/user/1000
    touch a/run/user/1000/docker.sock
    printf 'exited\tmyvpn\ttailscale/tailscale:stable\nrunning\twg\tlinuxserver/wireguard\nrunning\tweb\tnginx\n' > a/run/user/1000/docker.sock.list
    mkdir -p a/var/lib/rootless-docker/2000/containers/{c1,c2}
    scan a
    has $'INST\t容器\troot\tmyvpn'
    has $'RUN\t容器\troot\twg'
    has $'GAP\t容器\t-\t-\t2000 的 Docker 沒在執行，2 個容器沒檢查'
    [ "${#lines[@]}" = 4 ]
    echo x > a/run/user/1000/docker.sock.bad
    scan a
    has '的 Docker 沒有回應'
}

@test "家目錄只比對檔名，不讀內容，逾時或掛載網路資料夾要列出" {
    mkdir -p a/home/user-a/{bin,src,.git}
    echo SECRET-CONTENT > a/home/user-a/office.ovpn
    printf x > a/home/user-a/bin/tailscale
    chmod 755 a/home/user-a/bin/tailscale
    printf x > a/home/user-a/src/remove-tailscale.sh
    printf x > a/home/user-a/src/openvpn.vim
    printf x > a/home/user-a/.git/old.ovpn
    printf x > "a/home/user-a/src/$(printf 'two\nline').ovpn"
    scan a
    has office.ovpn
    has $'檔名\troot\ttailscale\t/home/user-a/bin/tailscale'
    [[ $output != *SECRET-CONTENT* ]]
    [ "${#lines[@]}" = 4 ]
    printf '/ ext4\n/home/user-b nfs4\n' > a/mounts
    scan a
    has '網路資料夾 /home/user-b 沒檢查'
    tool find 'case "$1" in */home) sleep 5 ;; *) exec /usr/bin/find "$@" ;; esac'
    export VPN_SCAN_TIMEOUT=1
    scan a
    has '/home 逾時，沒有找完'
}

@test "讀不到套件、服務或程序時列為沒讀到" {
    tool dpkg-query 'exit 1'
    tool systemctl 'exit 1'
    scan a
    has $'GAP\t套件'
    has $'GAP\t服務'
}

@test "檢查多台並分類，連不上的主機是例外，不算通過" {
    process a 21 tailscaled /usr/sbin/tailscaled host
    echo 'installed openvpn' > b/pkgs
    check
    [ "$status" = 1 ]
    has 'host-a  程序  root  tailscaled'
    has 'host-b  套件  root  openvpn'
    has 'host-down  整台  沒檢查完：連不上'
    has '總共 3 台，通過 1 台，例外 2 台'
    [[ $output != *secret* ]]
}

@test "允許清單只移走符合的項目，仍會列出，沒讀到的不能被允許" {
    process a 21 tailscaled /usr/sbin/tailscaled host
    process b 21 tailscaled /usr/sbin/tailscaled host
    echo 'ALLOW=host-a,root,tail*' >> conf/check.conf
    check --hosts host-a,host-b
    [ "$status" = 1 ]
    has '通過 1 台，例外 1 台'
    [[ ${output#*已允許} == *host-a*tailscaled* ]]
    report=${output#*## 執行中的 VPN}
    [[ ${report%%只有安裝*} != *host-a* ]]
    echo 'ALLOW=*,*,*' >> conf/check.conf
    tool dpkg-query 'exit 1'
    check --hosts host-a
    [ "$status" = 1 ]
    has 'host-a  套件  讀不到套件清單'
}

@test "掃描中途停掉不算通過" {
    tool findmnt 'kill -KILL 0'
    check --hosts host-a
    [ "$status" = 1 ]
    has '沒檢查完'
    has '通過 0 台，例外 1 台'
}

@test "跳過的主機列為例外而且不連線，全部乾淨時回傳 0" {
    echo 'SKIP=host-down' >> conf/check.conf
    check
    [ "$status" = 1 ]
    has '總共 3 台，通過 2 台，例外 1 台'
    run grep -c down ssh.log
    [ "$output" = 0 ]
    check --hosts host-a,host-b
    [ "$status" = 0 ]
    has '總共 2 台，通過 2 台，例外 0 台'
}

@test "設定或參數錯誤時不連線" {
    check --hosts nobody
    [ "$status" = 2 ]
    echo 'ALLOW=host-a' >> conf/check.conf
    check
    [ "$status" = 2 ]
    printf 'ADMIN_USER=admin\n' > conf/check.conf
    check
    [ "$status" = 2 ]
    printf 'BAD=1\n' > conf/check.conf
    check
    [ "$status" = 2 ]
    rm conf/check.conf
    check
    [ "$status" = 2 ]
    [ ! -e ssh.log ]
}

@test "不在主機留下檔案" {
    export TMPDIR=$T/tmp
    mkdir tmp
    find a b | sort > before
    check --hosts host-a,host-b
    [ "$status" = 0 ]
    find a b | sort | diff before -
    [ -z "$(ls -A tmp)" ]
}

@test "檢查腳本通過 shellcheck" {
    LC_ALL=C.UTF-8 shellcheck -S warning -x -e SC1091,SC2053 /repo/security/vpn-check.sh /repo/security/vpn-scan.sh
}
