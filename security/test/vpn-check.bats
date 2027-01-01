#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] && [ "$EUID" = 0 ] || skip "只在測試容器以 root 執行"
    T=$(mktemp -d)
    export T
    chmod 755 "$T"
    mkdir "$T/bin" "$T/conf"
    cd "$T"
    tool nsenter 'ns=$(timeout 5 cat "${1#--net=}") || exit 1; shift; [ ! -e "$VPN_SCAN_ROOT/deny/$ns" ] || exit 1; NS=$ns exec "$@"'
    tool ip 'case "$*" in *state*) cat "$VPN_SCAN_ROOT/net/$NS.xfrm" 2>/dev/null || echo "SAD count 0" ;; *) cat "$VPN_SCAN_ROOT/net/$NS.link" 2>/dev/null || echo "1: lo: <UP> mtu 1" ;; esac'
    tool stat 'case "$1 $2" in "-Lfc %T") cat "$T/fstype" 2>/dev/null || echo nsfs ;; "-Lc %i") [ -f "$3" ] && n=$(cat "$3"); echo "${n//[^0-9]/}" ;; *) exec /usr/bin/stat "$@" ;; esac'
    tool ss 'cat "$VPN_SCAN_ROOT/net/$NS.ss" 2>/dev/null || true'
    tool systemctl 'case $1 in is-active) echo inactive; exit 3 ;; esac; cat "$VPN_SCAN_ROOT/$1" 2>/dev/null || true'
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
    process "$1" 1 systemd /usr/lib/systemd/systemd [1]
}

process() {
    local d=$T/$1/proc/$2
    mkdir -p "$d/ns" "$d/fd" "$d/fdinfo"
    echo "$3" > "$d/comm"
    printf '%s\0' "$4" > "$d/cmdline"
    ln -s "$4" "$d/exe"
    echo "net:$5" > "$d/ns/net:$5"
    ln -s "net:$5" "$d/ns/net"
    ln -s "mnt:$2" "$d/ns/mnt"
    : > "$d/mountinfo"
    printf 'State:\tS (sleeping)\nUid:\t%s\t0\t0\t0\n' "${6:-0}" > "$d/status"
}

slirp() {
    touch /usr/bin/slirp4netns
    mkdir -p "$T/$1/usr/bin"
    ln -sf /usr/bin/slirp4netns "$T/$1/usr/bin/slirp4netns"
    process "$1" "$2" slirp4netns /usr/bin/slirp4netns "[1]"
    tun "$1" "$2" tap0
}

socket() {
    mkdir -p "${1%/*}"
    perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Local=>$ARGV[0],Listen=>1) or die' "$1"
    chown "$2" "$1"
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
    process a 2 kthreadd /missing [1]
    : > a/proc/2/cmdline
    scan a
    [ "${#lines[@]}" = 1 ]
}

@test "抓到 WireGuard 網卡、TUN 程式、已知程序、IPsec 與預設 port" {
    printf '1: lo: <UP> mtu 1\n2: wgx: <UP> mtu 1420 \\    link/none  \\    wireguard addrgenmode none\n3: tailscale0: <UP> mtu 1 \\    link/none \\    tun type tun pi off\n' > 'a/net/net:[1].link'
    echo 'SAD count 2' > 'a/net/net:[1].xfrm'
    printf 'udp UNCONN 0 0 0.0.0.0:51820 0.0.0.0:*\nudp UNCONN 0 0 [::]:51820 [::]:*\nudp UNCONN 0 0 127.0.0.11:41641 0.0.0.0:* users:(("dockerd",pid=1,fd=3))\ntcp LISTEN 0 1 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=1,fd=3))\n' > 'a/net/net:[1].ss'
    process a 20 renamed /opt/renamed [1]
    tun a 20 tailscale0
    process a 21 tailscaled /usr/sbin/tailscaled [1]
    scan a
    has $'RUN\t網卡\t-\twgx\twireguard'
    has $'RUN\tIPsec\t-\txfrm\t2 條連線'
    has $'RUN\t虛擬網卡\troot\trenamed\t使用 tailscale0'
    has $'RUN\t程序\troot\ttailscaled'
    [ "$(grep -c 51820/udp <<< "$output")" = 1 ]
    [ "$(grep -c RUN <<< "$output")" = 5 ]
}

@test "個人 Docker 的虛擬網卡不算，同名但來源不明的要列出" {
    slirp a 30
    process a 31 exe /usr/bin/exe [2]
    printf '2: tap0: <UP> mtu 1 \\    link/ether 1 \\    tun type tap pi off\n' > 'a/net/net:[2].link'
    scan a
    [ "${#lines[@]}" = 1 ]
    cp 'a/net/net:[2].link' 'a/net/net:[1].link'
    scan a
    has $'RUN\t虛擬網卡\t-\ttap0\t找不到使用它的程序'
}

@test "沒有程序的容器網路從掛載點讀，讀不到就列出" {
    mkdir -p a/proc/1/root/run/x
    echo net:[3] > a/proc/1/root/run/x/netns
    echo '40 30 0:4 net:[3] /run/x/netns rw - nsfs nsfs rw' > a/proc/1/mountinfo
    printf '2: wg0: <UP> mtu 1 \\    link/none \\    wireguard \n' > 'a/net/net:[3].link'
    scan a
    has $'RUN\t網卡\t-\twg0'
    touch 'a/deny/net:[3]'
    scan a
    has $'GAP\t網路\t-\t-\tnet:[3] 讀不到'
}

@test "個人 Docker 網路整個沒看到時列為沒讀到" {
    slirp a 30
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
    socket a/run/user/4321/docker.sock 4321
    printf 'exited\tmyvpn\ttailscale/tailscale:stable\nrunning\twg\tlinuxserver/wireguard\nrunning\tweb\tnginx\n' > a/run/user/4321/docker.sock.list
    mkdir -p a/var/lib/rootless-docker/2000/containers/{c1,c2}
    scan a
    has $'INST\t容器\t4321\tmyvpn'
    has $'RUN\t容器\t4321\twg'
    has $'GAP\t容器\t-\t-\t2000 的 Docker 沒在執行，2 個容器沒檢查'
    [ "${#lines[@]}" = 4 ]
    echo x > a/run/user/4321/docker.sock.bad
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
    has '/home 沒有找完，逾時'
}

@test "讀不到套件、服務或程序時列為沒讀到" {
    tool dpkg-query 'exit 1'
    tool systemctl 'exit 1'
    scan a
    has $'GAP\t套件'
    has $'GAP\t服務'
}

@test "惡意的網卡名稱不會被執行，也不會漏掉" {
    printf '2: $(touch${IFS}pwned): <UP> mtu 1 \\    link/none \\    tun type tun\n3: @: <UP> mtu 1 \\    link/none \\    tun type tun\n4: a]b: <UP> mtu 1 \\    link/none \\    tun type tun\n' > 'a/net/net:[1].link'
    scan a
    [ ! -e pwned ]
    [ "$(grep -c $'RUN\t虛擬網卡' <<< "$output")" = 3 ]
}

@test "沒帶參數的 shell 不會讓掃描中止" {
    process a 40 bash /usr/bin/bash [1]
    process a 41 python3 /usr/bin/python3 [1]
    scan a
    [ "${#lines[@]}" = 1 ]
    printf 'python3\0/opt/sshuttle\0' > a/proc/41/cmdline
    scan a
    has $'RUN\t程序\troot\tsshuttle'
}

@test "找檔案的程式被中斷或無法執行時列為沒讀到" {
    for code in 137 127; do
        tool find "case \"\$1\" in */home) echo 'No such file or directory' >&2; exit $code ;; *) exec /usr/bin/find \"\$@\" ;; esac"
        scan a
        has $'GAP\t檔名\t-\t-\t/home 沒有找完'
    done
}

@test "IPsec 狀態讀不到要列出，核心不支援才算沒有" {
    tool ip 'case "$*" in *state*) cat "$T/xfrm.err" >&2; exit 1 ;; *) echo "1: lo: <UP> mtu 1" ;; esac'
    echo 'Cannot send dump request' > xfrm.err
    scan a
    has 'net:[1] 讀不到'
    echo 'RTNETLINK answers: Protocol not supported' > xfrm.err
    scan a
    [ "${#lines[@]}" = 1 ]
}

@test "程序、命名空間與虛擬網卡的使用者讀不到時列出，已結束的不算" {
    process a 50 worker /opt/worker [1]
    rm a/proc/50/comm a/proc/50/mountinfo
    tun a 50 tun0
    rm a/proc/50/fdinfo/5
    scan a
    has $'GAP\t程序'
    has $'GAP\t網路\t-\t-\t1 個程序的掛載清單讀不到'
    has $'GAP\t網路\t-\t-\t1 個程序的虛擬網卡讀不到'
    printf 'State:\tZ (zombie)\nUid:\t0\t0\t0\t0\n' > a/proc/50/status
    rm a/proc/50/fd/5
    scan a
    [ "${#lines[@]}" = 1 ]
}

@test "命名空間掛載點被換掉時不進去，直接列為沒讀到" {
    mkdir -p a/proc/1/root/x
    echo '40 30 0:4 net:[3] /x/ns rw - nsfs nsfs rw' > a/proc/1/mountinfo
    echo 'net:[4]' > a/proc/1/root/x/ns
    scan a
    has 'net:[3] 讀不到'
    rm a/proc/1/root/x/ns
    mkfifo a/proc/1/root/x/ns
    scan a
    has 'net:[3] 讀不到'
}

@test "檢查後才換掉的命名空間不會算成原本的" {
    mkdir -p a/proc/1/root/x
    echo '40 30 0:4 net:[3] /x/ns rw - nsfs nsfs rw' > a/proc/1/mountinfo
    echo 'net:[3]' > a/proc/1/root/x/ns
    echo nsfs > fstype
    mv bin/stat bin/stat-real
    tool stat '"$T/bin/stat-real" "$@"; rc=$?; [[ $1 != -Lc || $2 != %i || $3 != */x/ns ]] || echo "net:[4]" > "$3"; exit $rc'
    scan a
    has 'net:[3] 讀不到'
}

@test "重新收集時才出現的命名空間也要檢查" {
    process a 80 late /opt/late [6]
    mv a/proc/80/ns/net a/hidden
    process a 81 flaky /opt/flaky [7]
    printf '2: wg9: <UP> mtu 1 \\    link/none \\    wireguard \n' > 'a/net/net:[6].link'
    tool nsenter 'ns=$(cat "${1#--net=}"); if [[ $ns == "net:[7]" && ! -e $T/once ]]; then touch "$T/once"; mv "$T/a/hidden" "$T/a/proc/80/ns/net"; exit 1; fi; shift; NS=$ns exec "$@"'
    scan a
    has $'RUN\t網卡\t-\twg9'
}

@test "一張虛擬網卡開多個檔案只算一次" {
    slirp a 30
    ln -s /dev/net/tun a/proc/30/fd/6
    cp a/proc/30/fdinfo/5 a/proc/30/fdinfo/6
    process a 31 exe /usr/bin/exe [2]
    printf '2: tap0: <UP> mtu 1 \\    link/ether 1 \\    tun type tap\n' | tee 'a/net/net:[1].link' > 'a/net/net:[2].link'
    scan a
    has $'RUN\t虛擬網卡\t-\ttap0\t找不到使用它的程序'
}

@test "容器清單太長、Docker 路徑是連結時列為沒讀到，不進入網路家目錄" {
    socket a/run/user/4321/docker.sock 4321
    head -c 1000300 /dev/zero | tr '\0' x > a/run/user/4321/docker.sock.list
    mkdir -p a/home/user-a/.local/share elsewhere/containers/c1
    ln -s "$T/elsewhere" a/home/user-a/.local/share/docker
    scan a
    has '清單太長'
    has '/home/user-a/.local/share/docker 是連結，沒檢查'
    printf '/ ext4\n/home/user-a nfs4\n' > a/mounts
    scan a
    [[ $output != *是連結* ]]
}

@test "錯誤訊息裡的檔名不能蓋掉真正的錯誤" {
    tool find 'case "$1" in */home) echo "find: x No such file or directory: Input/output error" >&2; exit 1 ;; *) exec /usr/bin/find "$@" ;; esac'
    scan a
    has '/home 有 1 個位置讀不到'
}

@test "一直有容器結束時，已經不在的命名空間不列" {
    process a 90 churn /opt/churn [10]
    tool nsenter 'ns=$(cat "${1#--net=}"); if [[ $ns == "net:[1]" ]]; then shift; NS=$ns exec "$@"; fi; n=${ns//[^0-9]/}; rm -rf "$T/a/proc/90"; d=$T/a/proc/90/ns; [ "$n" -ge 12 ] || { mkdir -p "$d"; echo churn > "$d/../comm"; echo "State: S" > "$d/../status"; : > "$d/../cmdline"; : > "$d/../mountinfo"; ln -s mnt:90 "$d/mnt"; echo "net:[$((n+1))]" > "$d/net:[$((n+1))]"; ln -s "net:[$((n+1))]" "$d/net"; }; exit 1'
    scan a
    [ "${#lines[@]}" = 1 ]
}

@test "不啟動已停止的 Docker，清單剛好在上限換行也算沒讀完" {
    touch a/run/docker.sock
    { head -c 999999 /dev/zero | tr '\0' x; printf 'x\nrunning\tvpn\ttailscale/tailscale\n'; } > a/run/docker.sock.list
    scan a
    has '清單太長'
    tool docker 'touch "$T/called"'
    tool systemctl 'case "$*" in "is-active docker.socket") echo active ;; "is-active docker.service") echo inactive; exit 3 ;; esac'
    scan a
    has 'root 的 Docker 已停止'
    [ ! -e called ]
}

@test "掛載點是單一檔案時照常檢查" {
    mkdir a/data
    touch a/data/one
    printf '/ ext4\n/data/one ext4\n' > a/mounts
    scan a
    [ "${#lines[@]}" = 1 ]
}

@test "主執行緒結束但還在跑的程序、冒用別人編號的 port 都要列出" {
    slirp a 30
    process a 95 half /opt/half [1]
    rm a/proc/95/ns/net
    printf 'State:\tZ (zombie)\nUid:\t0\t0\t0\t0\nThreads:\t2\n' > a/proc/95/status
    printf 'udp UNCONN 0 0 0.0.0.0:51820 0.0.0.0:* users:(("x",pid=30",pid=95,fd=3))\nudp UNCONN 0 0 0.0.0.0:1194 0.0.0.0:* users:(("slirp4netns",pid=30,fd=3))\n' > 'a/net/net:[1].ss'
    scan a
    has '1 個程序的網路命名空間讀不到'
    has $'RUN\tport\t-\t51820/udp'
    [[ $output != *1194/udp* ]]
}

@test "抓到打洞與內網穿透程式" {
    n=100
    for name in zerotier-one netbird frpc ngrok cloudflared autossh bore npc gost cpolar natapp localxpose playit zrok ziti-edge-tunnel tmate code-tunnel openp2p; do
        process a "$n" "$name" "/opt/$name" [1]
        n=$((n+1))
    done
    echo 'installed autossh' > a/pkgs
    scan a
    [ "$(grep -c $'RUN\t程序' <<< "$output")" = 18 ]
    has $'INST\t套件\troot\tautossh'
}

@test "反向 SSH 要列出，一般 SSH 不列，也不寫出連到哪裡" {
    local n=100 want line
    while IFS='|' read -r want line; do
        process a "$n" ssh /usr/bin/ssh [1]
        printf '%s,' "$line" | tr ',' '\0' > "a/proc/$n/cmdline"
        scan a
        if [ "$want" = 1 ]; then
            [[ $output == *$'RUN\t反向 SSH\troot\tssh\t'* ]] || { echo "漏報 $line"; return 1; }
        else
            [[ $output != *'反向 SSH'* ]] || { echo "誤報 $line"; return 1; }
        fi
        [[ $output != *secret-host* ]]
        rm -r "a/proc/$n"
        n=$((n+1))
    done <<'LINES'
1|ssh,-R,8080:localhost:80,secret-host
1|ssh,-fNR,8080:localhost:80,secret-host
1|ssh,-p,22,secret-host,-R,1:localhost:2
1|ssh,-o,RemoteForward 8080 localhost:80,secret-host
1|ssh,-o, RemoteForward=8080 localhost:80,secret-host
1|ssh,-oremoteforward=8080 localhost:80,secret-host
1|ssh,-w,0:0,secret-host
1|ssh,-o,Tunnel=yes,secret-host
0|ssh,-w,0:0,-o,ClearAllForwardings=yes,secret-host
1|ssh,-R,1:localhost:2,-o,ClearAllForwardings=no,secret-host
0|ssh,-R,1:localhost:2,-o,ClearAllForwardings=yes,secret-host
0|ssh,-oclearallforwardings yes,secret-host,-R,1:localhost:2
0|ssh,-o,Tunnel=no,secret-host
0|ssh,-oTunnel=no,-oTunnel=yes,secret-host
1|ssh,-oTunnel="yes",secret-host
0|ssh,-oClearAllForwardings="yes",-R,1:localhost:2,secret-host
1|ssh,-oClearAllForwardings=no,-oClearAllForwardings=yes,-R,1:localhost:2,secret-host
0|ssh,-W,localhost:22,-R,1:localhost:2,secret-host
1|ssh,-W,localhost:22,-oClearAllForwardings=no,-R,1:localhost:2,secret-host
0|ssh,secret-host,ls,-R,/tmp
0|ssh,-L,80:localhost:80,secret-host
0|ssh,-i,-R,secret-host
0|ssh,-J,jump,-l,-w,secret-host
0|ssh,--,secret-host,-R
LINES
}

@test "看不出轉送設定的 SSH 列為沒讀到" {
    process a 30 ssh /usr/bin/ssh [1]
    printf 'ssh: /home/user-a/secret-host [mux]\0\0\0' > a/proc/30/cmdline
    process a 31 ssh /usr/bin/ssh [1]
    printf 'ssh\0-%s\0secret-host\0' "$(printf 'v%.0s' {1..5000})" > a/proc/31/cmdline
    check --hosts host-a
    [ "$status" = 1 ]
    [[ $output == *'反向 SSH  使用者 root，背景共用連線'* && $output == *'反向 SSH'*'參數太長'* ]]
    [[ $output != *secret-host* ]]
}

@test "autossh 服務不寫出連到哪裡" {
    tool systemctl 'case $1 in list-units) echo "autossh@secret-host.service loaded active running x";; *) echo "autossh@secret-host.service enabled enabled";; esac'
    mkdir -p a/home/user-a/.config/systemd/user
    : > a/home/user-a/.config/systemd/user/autossh@secret-host.service
    scan a
    has $'INST\t檔名\troot\tautossh@.service\t/home/user-a/.config/systemd/user/autossh@.service'
    has $'RUN\t服務\troot\tautossh@.service'
    has $'INST\t服務\troot\tautossh@.service'
    [[ $output != *secret-host* ]]
}

@test "同名的開發工具不算打洞程式" {
    process a 30 node /usr/bin/node [1]
    printf 'node\0/home/user-a/app/node_modules/.bin/nps\0build\0' > a/proc/30/cmdline
    scan a
    [[ $output != *$'RUN\t'* ]]
}

@test "遠端桌面分開列，不算例外" {
    process a 21 anydesk /usr/bin/anydesk [1]
    process a 22 rustdesk /usr/bin/RustDesk.AppImage [1]
    echo other > a/proc/22/comm
    echo 'installed teamviewer' > a/pkgs
    mkdir -p a/home/user-a
    printf x > a/home/user-a/AnyDesk
    printf x > a/home/user-a/RustDesk.AppImage
    printf x > a/home/user-a/ToDesk.exe
    chmod 755 a/home/user-a/*
    mkdir -p a/opt/teamviewer a/opt/easytier
    printf x > a/opt/teamviewer/helper
    printf x > a/opt/easytier/helper
    chmod 755 a/opt/*/helper
    check --hosts host-a
    [ "$status" = 0 ]
    report=${output#*## 遠端桌面}
    report=${report%%'## 已允許'*}
    [[ $report == *anydesk*RustDesk.AppImage*執行中*teamviewer* ]]
    [[ $output != *helper* ]]
    [[ $report == *AnyDesk* && $report == *RustDesk.AppImage* && $report == *ToDesk.exe* ]]
    report=${output#*## 執行中}
    [[ ${report%%'## 遠端桌面'*} != *desk* ]]
}

@test "整台逾時就停止，不算讀完" {
    tool systemctl 'sleep 20'
    VPN_SCAN_LIMIT=1 VPN_SCAN_ROOT=$T/a run timeout 10 bash /repo/security/vpn-scan.sh
    [ "$status" = 124 ]
    [[ $output != *END* ]]
}

@test "檢查途中結束的容器網路不算沒讀到，殭屍程序不拖慢" {
    process a 70 short /opt/short [5]
    tool nsenter 'ns=$(cat "${1#--net=}"); [[ $ns != "net:[5]" ]] || { n=$(cat "$T/tries" 2>/dev/null); echo "$((n+1))" > "$T/tries"; [ "${n:-0}" = 0 ] || rm -rf "$T/a/proc/70"; exit 1; }; shift; NS=$ns exec "$@"'
    scan a
    [ "${#lines[@]}" = 1 ]
    for n in $(seq 100 160); do
        mkdir -p "a/proc/$n"
        echo z > "a/proc/$n/comm"
        : > "a/proc/$n/cmdline"
        printf 'State:\tZ (zombie)\nUid:\t0\t0\t0\t0\n' > "a/proc/$n/status"
    done
    SECONDS=0
    scan a
    [ "$SECONDS" -lt 6 ]
}

@test "WireGuard 網卡用系統預設名稱也要列出，系統預設網卡不列" {
    printf '2: sit0: <UP> mtu 1 \\    link/none \\    wireguard \n3: tunl0@NONE: <NOARP> mtu 1 \\    link/ipip 0 \\    ipip any\n' > 'a/net/net:[1].link'
    scan a
    has $'RUN\t網卡\t-\tsit0\twireguard'
    [ "${#lines[@]}" = 2 ]
}

@test "只是同名的 slirp4netns 不當成正常程式" {
    slirp a 30
    rm a/usr/bin/slirp4netns
    touch a/usr/bin/slirp4netns
    printf 'udp UNCONN 0 0 0.0.0.0:51820 0.0.0.0:* users:(("slirp4netns",pid=30,fd=3))\n' > 'a/net/net:[1].ss'
    scan a
    has $'RUN\t虛擬網卡\troot\tslirp4netns'
    has $'RUN\tport\t-\t51820/udp'
}

@test "設定檔要列出，讀不到設定或排程時列為沒讀到" {
    mkdir -p a/etc/wireguard a/etc/cron.d a/etc/NetworkManager/system-connections
    touch a/etc/wireguard/wg0.conf
    echo '@reboot root /opt/frpc' > a/etc/cron.d/x
    printf '[connection]\ntype=vpn\n' > a/etc/NetworkManager/system-connections/office
    scan a
    has $'INST\t設定檔\troot\t/etc/wireguard/wg0.conf'
    has $'INST\t連線設定\troot\t/etc/cron.d/x'
    has $'INST\t連線設定\troot\t/etc/NetworkManager/system-connections/office'
    tool grep 'case "$*" in *-rlw*) echo "grep: x: Input/output error" >&2; exit 2 ;; *) exec /usr/bin/grep "$@" ;; esac'
    tool find 'case "$1" in */etc/wireguard) echo "find: x: Input/output error" >&2; exit 1 ;; *) exec /usr/bin/find "$@" ;; esac'
    scan a
    has $'GAP\t設定檔\t-\t-\t/etc/wireguard'
    has $'GAP\t設定檔\t-\t-\t排程'
}

@test "個人 Docker 少報容器或 socket 擁有者不符時列為沒讀到" {
    socket a/run/user/4321/docker.sock 4321
    : > a/run/user/4321/docker.sock.list
    mkdir -p a/var/lib/rootless-docker/4321/containers/{c1,c2}
    tool docker 'id -u > /tmp/vpn-docker-uid; cat "${2#unix://}.list"'
    scan a
    has $'GAP\t容器\t-\t-\t4321 的 Docker 有 2 個容器，只讀到 0 個'
    [ "$(cat /tmp/vpn-docker-uid)" = 4321 ]
    rm /tmp/vpn-docker-uid
    chown 1234 a/run/user/4321/docker.sock
    scan a
    has '擁有者不符'
    [ ! -e /tmp/vpn-docker-uid ]
}

@test "整個家目錄是網路資料夾時不掃，不認得的檔案系統要列出" {
    touch a/home/user-a/x.ovpn
    printf '/ ext4\n/home nfs4\n/home/user-c ecryptfs\n' > a/mounts
    scan a
    has '網路資料夾 /home 沒檢查'
    has '/home/user-c 是 ecryptfs，沒檢查'
    [[ $output != *x.ovpn* ]]
}

@test "空的欄位不會讓後面的欄位移位" {
    process a 60 '' /usr/sbin/tailscaled [1]
    tun a 60 tun0
    scan a
    has $'RUN\t虛擬網卡\troot\t-\t使用 tun0'
}

@test "重複指定的主機只算一次" {
    check --hosts host-a,host-a
    [ "$status" = 0 ]
    has '總共 1 台，通過 1 台'
}

@test "檢查多台並分類，連不上的主機是例外，不算通過" {
    process a 21 tailscaled /usr/sbin/tailscaled [1]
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
    process a 21 tailscaled /usr/sbin/tailscaled [1]
    process b 21 tailscaled /usr/sbin/tailscaled [1]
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
    tool findmnt 'up=$(cut -d" " -f4 "/proc/$PPID/stat"); kill -KILL -- "-$(cut -d" " -f5 "/proc/$up/stat")"'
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
