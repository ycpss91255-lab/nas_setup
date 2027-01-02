#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"
    mkdir -p "$T/bin" "$T/log" "$T/nas" "$T/home/.ssh/config.d" "$T/home/hosts.d" "$T/backup"
    export T HOME="$T/home" PATH="$T/bin:$PATH"
    : > "$T/up"
    mkstubs
    mkfixtures
    printf 'secret\n' > "$T/pw"; chmod 600 "$T/pw"
}

teardown() {
    if [ -n "${LPID:-}" ]; then
        kill "$LPID" 2>/dev/null || true
        wait "$LPID" 2>/dev/null || true
    fi
    rm -rf "$T"
}

mkstubs() {
    cat > "$T/bin/ssh" <<'EOF'
#!/bin/bash
echo "ssh $*" >> "$T/log/calls"
if [ "$1" = -G ]; then exec /usr/bin/ssh -F "$HOME/.ssh/config" "$@"; fi
while [[ "${1:-}" == -* ]]; do case "$1" in -o) shift 2 ;; *) shift ;; esac; done
host="${1#*@}"; shift
[ "$host" = nas-test ] || [ "$host" = "${SSH_ALT:-nas-test}" ] || { echo "ssh: unknown host $host" >&2; exit 255; }
if tr '\0' '\n' < /proc/$PPID/environ 2>/dev/null | grep -q '^ADD_HOST_SID='; then touch "$T/sid-in-env"; fi
if [ -f "$T/ssh-down" ] && [[ "$*" == *"$T/helper/re"* ]] && [[ "$*" != *"cat >"* ]]; then exit 255; fi
if [[ "$*" == *"$T/helper/results/"*"sleep 1"* ]]; then
    H="$T/helper"
    for req in "$H"/requests/*.req; do
        [ -f "$req" ] || continue
        if [ -n "${TERM_GROUP:-}" ]; then
            touch "$T/interrupted"
            kill -TERM -- "-$TERM_GROUP"
            exit 1
        fi
        [ -f "$H/nas-dhcp-helper-root.sh" ] || continue
        bash "$H/nas-dhcp-helper-root.sh" --conf "$H/helper.conf" run >> "$T/log/helper" 2>&1 || exit 1
        if [ -f "$T/release-at" ]; then
            id=${req##*/}
            mv "$H/results/${id%.req}.res" "$T/" || exit 1
        fi
    done
    sleep() {
        [ "$1" = 1 ] || exit 1
        local tick=$(( $(cat "$T/poll-count") + 1 ))
        echo "$tick" > "$T/poll-count"
        if [ -f "$T/release-at" ] && [ "$tick" -eq "$(cat "$T/release-at")" ]; then
            mv "$T"/*.res "$T/helper/results/" || exit 1
        fi
    }
    export -f sleep
fi
exec bash -c "$*"
EOF
    cat > "$T/bin/curl" <<'EOF'
#!/bin/bash
echo "curl $*" >> "$T/log/calls"
exec python3 /repo/network/test/fake-qts.py "$@"
EOF
    cat > "$T/bin/dig" <<'EOF'
#!/bin/bash
echo "dig $*" >> "$T/log/calls"
all=" $* "
rev=""; name=""
while [ $# -gt 0 ]; do
    case "$1" in
        -x) rev="$2"; shift 2 ;;
        @*|+*|A|PTR) shift ;;
        *) name="$1"; shift ;;
    esac
done
if [ -z "$rev" ] && [ -s "$T/fqdn-delay" ]; then
    n="$(cat "$T/fqdn-delay")"
    if [[ "$name" == ip.lab.* ]]; then touch "$T/alias-early"; fi
    if [ "$n" -gt 1 ]; then echo $((n-1)) > "$T/fqdn-delay"; else rm -f "$T/fqdn-delay"; fi
    out=""
elif [ -z "$rev" ] && [ -f "$T/nodig-alias" ] && [[ "$name" == ip.lab.* ]]; then
    out=""
elif [ -z "$rev" ] && [ -f "$T/dig-stale" ] && [[ "$name" == ip.lab.* ]]; then
    out=192.0.2.45
elif [ -z "$rev" ] && [ -f "$T/dig-other" ] && [[ "$name" == ip.lab.* ]]; then
    out="$(cat "$T/dig-other")"
elif [ -n "$rev" ] && { [ -f "$T/ptr-servfail" ] || [ -f "$T/ptr-late" ]; }; then
    out=""
elif [ -z "$rev" ] && [ -f "$T/dig-stale-fqdn" ]; then
    out=192.0.2.45
elif [ -z "$rev" ] && [ -f "$T/dig-extra" ] && [[ "$name" == ip.lab.* ]]; then
    out="$(awk -v n="$name" '{for(i=2;i<=NF;i++) if($i==n) print $1}' "$T/nas/lab.hosts"; echo 192.0.2.251)"
elif [ -n "$rev" ]; then
    out="$(awk -v ip="$rev" '$1==ip{for(i=2;i<=NF;i++) if($i !~ /^#/) print $i"."}' "$T/nas/lab.hosts")"
else
    out="$(awk -v n="$name" '{for(i=2;i<=NF;i++) if($i==n) print $1}' "$T/nas/lab.hosts")"
fi
if [[ "$all" == *" +short "* ]]; then
    [ -z "$out" ] || echo "$out"
elif [ -n "$rev" ] && [ -f "$T/ptr-servfail" ]; then
    echo ";; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 1"
elif [ -n "$rev" ] && [ -f "$T/ptr-late" ]; then
    printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\n45.2.0.192.in-addr.arpa. 60 IN PTR box-01.lab.example.\n'
elif [ -f "$T/dig-late" ] && [[ "$name" == ip.lab.* ]]; then
    printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\n;; flags: qr rd ra; QUERY: 1, ANSWER: 1, AUTHORITY: 0, ADDITIONAL: 1\n%s. 60 IN A 192.0.2.251\n' "$name"
elif [ -f "$T/dig-servfail" ] && [[ "$name" == ip.lab.* ]]; then
    echo ";; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 1"
elif [ -n "$out" ]; then
    echo ";; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1"
else
    echo ";; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 1"
fi
EOF
    cat > "$T/bin/ping" <<'EOF'
#!/bin/bash
echo "ping $*" >> "$T/log/calls"
ip="${!#}"
grep -qx "$ip" "$T/up"
EOF
    cat > "$T/bin/ip" <<'EOF'
#!/bin/bash
args="$*"
case "$args" in
    "-4 route get "*)
        a="${args#-4 route get }"
        if [ -f "$T/offnet" ]; then echo "$a via 198.51.100.1 dev wlan0 src 198.51.100.9 uid 1000"
        elif [ -f "$T/tunnel" ]; then echo "$a dev tun9 table 52 src 100.64.0.5 uid 1000"
        else echo "$a dev lab0 src 192.0.2.163 uid 1000"; fi ;;
    "-o link show dev lab0") echo "3: lab0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc fq state UP mode DEFAULT group default qlen 1000\    link/ether 02:aa:00:00:00:99 brd ff:ff:ff:ff:ff:ff" ;;
    "-o link show dev tun9") echo "9: tun9: <POINTOPOINT,NOARP,UP,LOWER_UP> mtu 1280 qdisc fq state UNKNOWN mode DEFAULT group default qlen 500\    link/none" ;;
    "neigh show "*)
        a="${args#neigh show }"
        if grep -qx "$a" "$T/up"; then echo "$a dev lab0 lladdr 02:aa:00:00:00:01 REACHABLE"; else echo "$a dev lab0 FAILED"; fi ;;
    *) exit 1 ;;
esac
EOF
    cat > "$T/bin/getent" <<'EOF'
#!/bin/bash
[ "$1" = hosts ] || exit 2
[ -f "$T/nogetent" ] && exit 2
[ -f "$T/getent-wrong" ] && { echo "192.0.2.250 $2"; exit 0; }
src="$T/nas/lab.hosts"
awk -v n="$2" '{for(i=2;i<=NF;i++) if($i==n){print $1" "n; found=1}} END{exit found?0:2}' "$src"
EOF
    cat > "$T/bin/ps" <<'EOF'
#!/bin/bash
if [ -f "$T/ps-trunc" ]; then echo "17845 admin 14504 S N /usr/local/sbin/dhcpd -cf /etc/dh"; exit 0; fi
echo "17845 admin 14504 S N /usr/local/sbin/dhcpd -cf $T/nas/dhcpd_eth0.conf -lf /var/state/dhcp/dhcpd_eth0.leases"
EOF
    cat > "$T/bin/fake-dhcpd" <<'EOF'
#!/bin/bash
echo "dhcpd $*" >> "$T/log/calls"
[ "$1" = -t ] && [ "$2" = -cf ] || exit 2
grep -q BROKEN "$3" && exit 1
grep -q "^}$" "$3"
EOF
    chmod +x "$T/bin/"*
}

mkfixtures() {
    cat > "$T/nas/nm_dhcpd.conf" <<'EOF'
[global]
dbversion = 0.0.3

[docker0]
max_lease_time = 43200
reserved_ip =
ifname = docker0

[interface0]
option_routers = 192.0.2.1
domain_name = lab.example
DNS_primary = 192.0.2.2
max_lease_time = 86400
dhcp_ip_range_s = 192.0.2.150
dhcp_ip_range_e = 192.0.2.249
dhcp_mask = 255.255.255.0
dhcp_status = enable
reserved_ip = [{"Device_name":"node-01","IP_address":"192.0.2.21","MAC_address":"02:00:00:00:01:01","ifname":"eth0"},{"Device_name":"node-02","IP_address":"192.0.2.22","MAC_address":"02:00:00:00:01:02","ifname":"eth0"},{"Device_name":"box-01","IP_address":"192.0.2.45","MAC_address":"02:00:00:00:01:45","ifname":"eth0"}]
ifname = eth0

EOF
    cat > "$T/nas/dhcpd_eth0.conf" <<'EOF'
subnet 192.0.2.0 netmask 255.255.255.0{
interface "eth0";
range 192.0.2.150 192.0.2.249;
host 192.0.2.21 {
#dev_name "node-01";
hardware ethernet 02:00:00:00:01:01;
fixed-address 192.0.2.21;
}
host 192.0.2.22 {
#dev_name "node-02";
hardware ethernet 02:00:00:00:01:02;
fixed-address 192.0.2.22;
}
host 192.0.2.45 {
#dev_name "box-01";
hardware ethernet 02:00:00:00:01:45;
fixed-address 192.0.2.45;
}
}
EOF
    cat > "$T/nas/lab.hosts" <<'EOF'
192.0.2.1      gw.lab.example          jump.lab.example
192.0.2.2      nas.lab.example  ip.lab.nas
192.0.2.21     node-01.lab.example  ip.lab.node-01
192.0.2.22     node-02.lab.example  ip.lab.node-02
192.0.2.45     box-01.lab.example  ip.lab.box-01
192.0.2.250    router.lab.example
EOF
    chmod 644 "$T/nas/lab.hosts"
    printf 'IP address       HW type     Flags       HW address            Mask     Device\n' > "$T/nas/arp"
    printf 'Include %s/home/.ssh/config.d/*.conf\n' "$T" > "$T/home/.ssh/config"
    cat > "$T/home/.ssh/config.d/02-lab.conf" <<'EOF'
# Named hosts
Host lab.nas
Host lab.node-01
Host lab.node-02
Host lab.box-01

# Host options
Host lab.nas
    User admin1

Host lab.*
    User lab-admin
    IdentityFile ~/.ssh/key/lab-admin
    IdentitiesOnly yes

Host node-01
    HostKeyAlias ip.lab.node-01
Host node-02
    HostKeyAlias ip.lab.node-02
Host box-01
    HostKeyAlias ip.lab.box-01

Host other-01
    HostKeyAlias 198.51.100.7

Host node-0? box-01
    User lab-admin
    IdentityFile ~/.ssh/key/lab-admin
    IdentitiesOnly yes
EOF
    printf '# lab\n192.0.2.2 ip.lab.nas\n192.0.2.21 ip.lab.node-01\n192.0.2.22 ip.lab.node-02\n192.0.2.45\tip.lab.box-01\n' > "$T/home/hosts.d/02-lab.hosts"
    cat > "$T/add-host.conf" <<EOF
# test
NAS_SSH=nas-test
NAS_WEB=nas.example.test
NAS_USER=admin1
DHCP_IF=eth0
DHCP_CONF=$T/nas/nm_dhcpd.conf
DHCPD_CONF=$T/nas/dhcpd_eth0.conf
DHCPD_BIN=$T/bin/fake-dhcpd
NAS_ARP=$T/nas/arp
DNS_HOSTS=$T/nas/lab.hosts
DNS_SERVER=192.0.2.2
DOMAIN=lab.example
POOLS=node-*=21-29 rpi-*=30-44 *=45-139
EXCLUDE=3,46
HOSTS_FILE=$T/home/hosts.d/02-lab.hosts
HOSTS_PREFIX=ip.lab
SSH_CONF=$T/home/.ssh/config.d/02-lab.conf
SSH_PREFIX=lab
BACKUP_DIR=$T/backup
SYSLOG_HOST=
WAIT_SECONDS=2
DHCP_MODE=api
EOF
}

snapshot() {
    cat "$T/nas/nm_dhcpd.conf" "$T/nas/dhcpd_eth0.conf" "$T/nas/lab.hosts" "$T/home/hosts.d/02-lab.hosts" "$T/home/.ssh/config.d/02-lab.conf" | sha256sum
}

ah() { bash /repo/network/add-host.sh "$@" --config "$T/add-host.conf" --password-file "$T/pw" --yes; }

@test "add-host:--help 顯示中文說明" {
    run bash /repo/network/add-host.sh --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"用法"* ]]
    [[ "$output" == *"--dry-run"* ]]
    [[ "$output" == *"remove"* ]]
}

@test "add-host:名稱或 MAC 不合規則就停" {
    run ah add Bad_Name 02:00:00:00:00:01
    [ "$status" -ne 0 ]
    [[ "$output" == *"名稱"* ]]
    run ah add box-02 02:00:00:00:00
    [ "$status" -ne 0 ]
    [[ "$output" == *"MAC"* ]]
    run ah add box-02 01:00:00:00:00:01
    [ "$status" -ne 0 ]
    [[ "$output" == *"MAC"* ]]
}

@test "add-host:--dry-run 只列出計畫，什麼都不改" {
    before="$(snapshot)"
    run ah add box-02 02-00-00-00-00-01 --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"192.0.2.47"* ]]
    [[ "$output" == *"02:00:00:00:00:01"* ]]
    [ "$(snapshot)" = "$before" ]
    ! grep -q '^curl' "$T/log/calls" || false
    [ -z "$(ls -A "$T/backup")" ]
}

@test "add-host:新增一台，每個地方都寫好並驗證" {
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '"Device_name": *"box-02", *"IP_address": *"192.0.2.47", *"MAC_address": *"02:00:00:00:00:01"' "$T/nas/nm_dhcpd.conf"
    grep -qx 'combo POST eth0 box-02 02:00:00:00:00:01 192.0.2.47' "$T/log/qts"
    ! grep -q 'combo-unexpected' "$T/log/qts" || false
    grep -qx 'logout' "$T/log/qts"
    [ "$(sed -n 6p "$T/nas/lab.hosts")" = "192.0.2.47     box-02.lab.example  ip.lab.box-02" ]
    [ "$(stat -c %a "$T/nas/lab.hosts")" = 644 ]
    ! grep -q "$(printf '\t')" "$T/nas/lab.hosts" || false
    ! grep -q box-02 "$T/home/hosts.d/02-lab.hosts" || false
    grep -A1 -x 'Host lab.box-01' "$T/home/.ssh/config.d/02-lab.conf" | grep -qx 'Host lab.box-02'
    grep -A1 -x 'Host box-02' "$T/home/.ssh/config.d/02-lab.conf" | grep -qx '    HostKeyAlias ip.lab.box-02'
    grep -qx 'Host node-0? box-01 box-02' "$T/home/.ssh/config.d/02-lab.conf"
    ssh -G box-02 | grep -qx 'hostkeyalias ip.lab.box-02'
    ssh -G box-02 | grep -qx 'user lab-admin'
    grep -q 'dhcpd -t -cf' "$T/log/calls"
    [ "$(find "$T/backup" -type f | wc -l)" -ge 5 ]
    [[ "$output" == *"完成"* ]]
}

@test "add-host:同名同 MAC 再跑一次不改任何東西" {
    run ah add box-02 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    before="$(snapshot)"
    : > "$T/log/qts"
    rm -rf "$T/backup"/*
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"沒有變更"* ]]
    [ "$(snapshot)" = "$before" ]
    [ ! -s "$T/log/qts" ]
    [ -z "$(ls "$T/backup")" ]
}

@test "add-host:名稱已經有別的 MAC 就停" {
    before="$(snapshot)"
    run ah add box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"box-01"* ]]
    [[ "$output" == *"02:00:00:00:01:45"* ]]
    [ "$(snapshot)" = "$before" ]
}

@test "add-host:MAC 已經給別的名稱就停" {
    before="$(snapshot)"
    run ah add box-02 02:00:00:00:01:45
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"box-01"* ]]
    [ "$(snapshot)" = "$before" ]
}

@test "add-host:--ip 在動態範圍、已被使用或不在網段就停" {
    before="$(snapshot)"
    run ah add box-02 02:00:00:00:00:01 --ip 192.0.2.160
    [ "$status" -ne 0 ]
    [[ "$output" == *"動態"* ]]
    run ah add box-02 02:00:00:00:00:01 --ip 192.0.2.22
    [ "$status" -ne 0 ]
    [[ "$output" == *"node-02"* ]]
    run ah add box-02 02:00:00:00:00:01 --ip 192.0.2.250
    [ "$status" -ne 0 ]
    [[ "$output" == *"router"* ]]
    run ah add box-02 02:00:00:00:00:01 --ip 198.51.100.5
    [ "$status" -ne 0 ]
    [[ "$output" == *"網段"* ]]
    [ "$(snapshot)" = "$before" ]
}

@test "add-host:--ip 指定可用的位址就用它" {
    run ah add box-02 02:00:00:00:00:01 --ip 192.0.2.100
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'combo POST eth0 box-02 02:00:00:00:00:01 192.0.2.100' "$T/log/qts"
}

@test "add-host:自動選號跳過有回應的、ARP 看得到的、排除的位址" {
    printf '192.0.2.47\n' > "$T/up"
    printf '192.0.2.48       0x1         0x2         02:aa:00:00:00:48     *        eth0\n' >> "$T/nas/arp"
    run ah add box-02 02:00:00:00:00:01 --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"192.0.2.49"* ]]
    [[ "$output" == *"192.0.2.47"* ]]
}

@test "add-host:依名稱選範圍" {
    run ah add node-03 02:00:00:00:00:03 --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"192.0.2.23"* ]]
}

@test "add-host:名稱已被 ssh 萬用字元涵蓋就不加到那一行" {
    run ah add node-03 02:00:00:00:00:03
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'Host node-0? box-01' "$T/home/.ssh/config.d/02-lab.conf"
    grep -qx 'Host node-03' "$T/home/.ssh/config.d/02-lab.conf"
}

@test "add-host:這台電腦不在實驗室網段就停，不當成沒人用" {
    touch "$T/offnet"
    before="$(snapshot)"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"網段"* ]]
    [ "$(snapshot)" = "$before" ]
}

@test "add-host:DHCP 已經有，只補 DNS、ssh,沿用原本的 IP" {
    sed -i 's/^192.0.2.45 .*$//' "$T/nas/lab.hosts"
    run ah add box-01 02:00:00:00:01:45
    echo "$output"
    [ "$status" -eq 0 ]
    ! grep -q '^combo' "$T/log/qts" 2>/dev/null || false
    grep -qx '192.0.2.45     box-01.lab.example  ip.lab.box-01' "$T/nas/lab.hosts"
}

@test "add-host:dhcpd 設定檢查沒過就不送出" {
    sed -i 's/^interface "eth0";/BROKEN/' "$T/nas/dhcpd_eth0.conf"
    before="$(snapshot)"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"dhcpd"* ]]
    ! grep -q '^combo' "$T/log/qts" 2>/dev/null || false
    [ "$(snapshot)" = "$before" ]
}

@test "add-host:NAS 改到別的 DHCP 設定就報錯" {
    export FAKE_QTS_MISBEHAVE=1
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"max_lease_time"* ]]
}

@test "add-host:NAS 沒有寫入保留就報錯" {
    export FAKE_QTS_IGNORE=1
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"保留"* ]]
    ! grep -q 'box-02' "$T/nas/lab.hosts"
}

@test "add-host:密碼錯誤就停" {
    export FAKE_QTS_PW=other
    before="$(snapshot)"
    run ah add box-02 02:00:00:00:00:01
    [ "$status" -ne 0 ]
    [[ "$output" == *"登入"* ]]
    [ "$(snapshot)" = "$before" ]
    [ -z "$(ls "$T/backup")" ]
}

@test "add-host:密碼檔權限不是 600 就停" {
    chmod 644 "$T/pw"
    run ah add box-02 02:00:00:00:00:01
    [ "$status" -ne 0 ]
    [[ "$output" == *"600"* ]]
}

@test "add-host:remove 拿掉每個地方，再跑一次沒有變更" {
    run ah add box-02 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    run ah remove box-02
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'combo DELETE eth0 box-02 02:00:00:00:00:01 192.0.2.47' "$T/log/qts"
    ! grep -q 'box-02' "$T/nas/nm_dhcpd.conf" "$T/nas/dhcpd_eth0.conf" "$T/nas/lab.hosts" "$T/home/hosts.d/02-lab.hosts" "$T/home/.ssh/config.d/02-lab.conf" || false
    grep -qx 'Host node-0? box-01' "$T/home/.ssh/config.d/02-lab.conf"
    run ah remove box-02
    [ "$status" -eq 0 ]
    [[ "$output" == *"沒有變更"* ]]
}

@test "add-host:remove 後內容和新增前完全相同" {
    before="$(snapshot)"
    run ah add box-02 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    run ah remove box-02
    [ "$status" -eq 0 ]
    [ "$(snapshot)" = "$before" ]
}

@test "add-host:remove 遇到 DNS 那行還有別名就停" {
    printf '192.0.2.60     box-05.lab.example      alias-05.lab.example\n' >> "$T/nas/lab.hosts"
    before="$(snapshot)"
    run ah remove box-05
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"alias-05.lab.example"* ]]
    [ "$(snapshot)" = "$before" ]
}

@test "add-host:remove --dry-run 不改任何東西" {
    before="$(snapshot)"
    run ah remove box-01 --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"192.0.2.45"* ]]
    [ "$(snapshot)" = "$before" ]
    ! grep -q '^curl' "$T/log/calls"
}

@test "add-host:結果用 TCP 送到 syslog" {
    export -f ah
    python3 - "$T" <<'PYTHON'
import pathlib, re, socket, subprocess, sys

root = pathlib.Path(sys.argv[1])
with socket.socket() as listener:
    listener.bind(("127.0.0.1", 0))
    listener.listen()
    port = listener.getsockname()[1]
    config = root / "add-host.conf"
    settings = re.sub(r"(?m)^SYSLOG_(?:HOST|PORT)=.*\n?", "", config.read_text())
    config.write_text(settings + f"\nSYSLOG_HOST=127.0.0.1\nSYSLOG_PORT={port}\n")
    subprocess.run(["bash", "-c", "ah add box-02 02:00:00:00:00:01"], check=True)
    listener.setblocking(False)
    conn, _ = listener.accept()
    conn.setblocking(True)
    with conn, conn.makefile("rb") as stream:
        (root / "log/syslog").write_bytes(stream.read())
PYTHON
    grep -q 'add-host: .*box-02.*02:00:00:00:00:01.*192.0.2.47' "$T/log/syslog"
}

@test "add-host:設定檔缺必要項目就停" {
    sed -i '/^DNS_HOSTS=/d' "$T/add-host.conf"
    run ah add box-02 02:00:00:00:00:01 --dry-run
    [ "$status" -ne 0 ]
    [[ "$output" == *"DNS_HOSTS"* ]]
}

@test "add-host:上次 DHCP 沒產生 host 區塊，重跑要報錯不能說完成" {
    run ah add box-02 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    python3 - "$T/nas/dhcpd_eth0.conf" <<'PY'
import sys
p = sys.argv[1]
l = open(p).read().splitlines()
i = l.index("host 192.0.2.47 {")
del l[i:i + 5]
open(p, "w").write("\n".join(l) + "\n")
PY
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"host 區塊"* ]]
}

@test "add-host:這台電腦還查不到 <前綴>.<名稱> 時只警告 DNS 快取,不算失敗" {
    run ah add box-02 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    touch "$T/nogetent"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"警告"*"ip.lab.box-02"*"快取"* ]]
}

@test "add-host:remove 拒絕移除 NAS、閘道這類基礎設施" {
    before="$(snapshot)"
    run ah remove nas
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"基礎設施"* ]]
    [ "$(snapshot)" = "$before" ]
}

@test "add-host:remove 不接受 --ip" {
    run ah remove box-01 --ip 192.0.2.45
    [ "$status" -ne 0 ]
    [[ "$output" == *"--ip"* ]]
}

@test "add-host:另一個 add-host 正在執行時，讀設定前就停" {
    exec {lock_fd}>"$T/backup/.lock"
    flock "$lock_fd"
    : > "$T/log/calls"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"正在執行"* ]]
    ! grep -q 'nm_dhcpd' "$T/log/calls" || false
    exec {lock_fd}>&-
}

@test "add-host:NAS 立刻回錯誤時馬上停，不送出其他設定" {
    export FAKE_QTS_COMBO='[{"data":"","err_code":"-2","desc":{},"status_code":"200"}]'
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"-2"* ]]
    ! grep -q 'box-02' "$T/nas/lab.hosts" || false
    ! grep -q '^asd' "$T/log/qts"
}

@test "add-host:NAS 還在處理時會等它做完" {
    export FAKE_QTS_ASD_PENDING=2
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^asd' "$T/log/qts")" -eq 3 ]
}

@test "add-host:經 VPN 這類沒有 ARP 的介面連到實驗室時停下" {
    touch "$T/tunnel"
    before="$(snapshot)"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"網段"* ]]
    [ "$(snapshot)" = "$before" ]
}

@test "add-host:ssh 區塊中間有空行時 remove 不能把設定接到別台" {
    python3 - "$T/home/.ssh/config.d/02-lab.conf" <<'PY'
import sys
p = sys.argv[1]
t = open(p).read().replace("Host box-01\n    HostKeyAlias ip.lab.box-01\n", "Host box-01\n    HostKeyAlias ip.lab.box-01\n\n    Port 2222\n")
open(p, "w").write(t)
PY
    before="$(snapshot)"
    run ah remove box-01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"其他設定"* ]]
    [ "$(snapshot)" = "$before" ]
}

@test "add-host:共用 Host 行只剩萬用字元後還能再新增" {
    run ah remove box-01
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'Host node-0?' "$T/home/.ssh/config.d/02-lab.conf"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'Host node-0? box-02' "$T/home/.ssh/config.d/02-lab.conf"
}

@test "add-host:沿用 NAS DNS 裡 <前綴>.<名稱> 的 IP 時，那個 IP 有別的裝置在用就停" {
    printf '192.0.2.60     ip.lab.box-03\n' >> "$T/nas/lab.hosts"
    printf '192.0.2.60\n' > "$T/up"
    before="$(snapshot)"
    run ah add box-03 02:00:00:00:00:03
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"192.0.2.60"* ]]
    [ "$(snapshot)" = "$before" ]
}

@test "add-host:DNS 那行有行尾註解，重跑不會重複加" {
    sed -i 's/^192.0.2.45 .*$/& # gpu/' "$T/nas/lab.hosts"
    grep -q ' # gpu$' "$T/nas/lab.hosts"
    before="$(snapshot)"
    run ah add box-01 02:00:00:00:01:45
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"沒有變更"* ]]
    [ "$(snapshot)" = "$before" ]
}

@test "add-host:設定檔的 SYSLOG_HOST 或 POOLS 範圍不對就停" {
    sed -i 's/^SYSLOG_HOST=.*/SYSLOG_HOST=-oProxyCommand/' "$T/add-host.conf"
    run ah add box-02 02:00:00:00:00:01 --dry-run
    [ "$status" -ne 0 ]
    [[ "$output" == *"SYSLOG_HOST"* ]]
    sed -i 's/^SYSLOG_HOST=.*/SYSLOG_HOST=/; s/^POOLS=.*/POOLS=*=200-300/' "$T/add-host.conf"
    run ah add box-02 02:00:00:00:00:01 --dry-run
    [ "$status" -ne 0 ]
    [[ "$output" == *"POOLS"* ]]
}

@test "add-host:POOLS 的數字有前導零也照十進位算" {
    sed -i 's/^POOLS=.*/POOLS=*=045-139/' "$T/add-host.conf"
    run ah add box-02 02:00:00:00:00:01 --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"192.0.2.47"* ]]
}

tty_ah() { python3 /repo/network/test/tty-drive.py "$@" -- bash /repo/network/add-host.sh add box-02 02:00:00:00:00:01 --config "$T/add-host.conf" --yes; }

@test "add-host:先問帳號並顯示設定檔預設值，直接 Enter 就用預設" {
    run tty_ah 'NAS 帳號 [admin1]: ' '\r' '密碼' 'secret\r'
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'login user=admin1 ok' "$T/log/qts"
    [[ "$output" != *secret* ]]
}

@test "add-host:帳號提示可以改輸入別的帳號" {
    run tty_ah 'NAS 帳號 [admin1]: ' 'admin2\r' '密碼' 'secret\r'
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'login user=admin2 ok' "$T/log/qts"
}

@test "add-host:兩步驟驗證碼輸入時看得到，密碼看不到" {
    export FAKE_QTS_2SV=246810
    run tty_ah 'NAS 帳號 [admin1]: ' '\r' '密碼' 'secret\r' '驗證碼' '246810\r'
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"驗證碼"*"246810"* ]]
    [[ "$output" != *secret* ]]
    grep -qx 'login user=admin1 ok' "$T/log/qts"
}

@test "add-host:沒有終端機時用設定檔的帳號，需要驗證碼就提示加 --otp-stdin" {
    export FAKE_QTS_2SV=246810
    run ah add box-02 02:00:00:00:00:01
    [ "$status" -ne 0 ]
    [[ "$output" == *"--otp-stdin"* ]]
    run ah add box-02 02:00:00:00:00:01 --otp-stdin <<< 246810
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'login user=admin1 ok' "$T/log/qts"
}

@test "add-host:一次加多台，只登入一次，IP 依序分配並逐台驗證" {
    run ah add box-02 02:00:00:00:00:01 box-03 02:00:00:00:00:02
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '"Device_name": *"box-02", *"IP_address": *"192.0.2.47"' "$T/nas/nm_dhcpd.conf"
    grep -q '"Device_name": *"box-03", *"IP_address": *"192.0.2.48"' "$T/nas/nm_dhcpd.conf"
    [ "$(grep -c '^login ' "$T/log/qts")" -eq 1 ]
    [ "$(grep -cx 'logout' "$T/log/qts")" -eq 1 ]
    grep -q 'box-03.lab.example' "$T/nas/lab.hosts"
    ssh -G box-03 | grep -qx 'hostkeyalias ip.lab.box-03'
}

@test "add-host:--hosts 用逗號分隔 名稱=MAC,和其他腳本一樣" {
    run ah add --hosts box-02=02:00:00:00:00:01,box-03=02:00:00:00:00:02
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '"Device_name": *"box-03", *"IP_address": *"192.0.2.48"' "$T/nas/nm_dhcpd.conf"
    [ "$(grep -c '^login ' "$T/log/qts")" -eq 1 ]
}

@test "add-host:多台時有一台不合規則，全部都不做" {
    before="$(snapshot)"
    run ah add box-02 02:00:00:00:00:01 Bad_Name 02:00:00:00:00:02
    [ "$status" -ne 0 ]
    [ "$(snapshot)" = "$before" ]
    ! grep -q '^login' "$T/log/qts" 2>/dev/null
}

@test "add-host:多台時中途失敗就停，後面的不做" {
    run ah add box-02 02:00:00:00:00:01 box-01 02:00:00:00:00:09 box-04 02:00:00:00:00:04
    echo "$output"
    [ "$status" -ne 0 ]
    grep -q '"Device_name": *"box-02"' "$T/nas/nm_dhcpd.conf"
    ! grep -q 'box-04' "$T/nas/nm_dhcpd.conf" || false
    [ "$(grep -cx 'logout' "$T/log/qts")" -eq 1 ]
}

@test "add-host:DHCP 保留用 JSON 送出(和 cutover 一樣的 Content-Type)" {
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    ! grep -q 'combo-bad-content-type' "$T/log/qts" || false
    grep -qx 'combo POST eth0 box-02 02:00:00:00:00:01 192.0.2.47' "$T/log/qts"
}

@test "add-host:NAS 回 400 就直接說被拒絕，不等讀回" {
    export FAKE_QTS_COMBO='<h1>Bad Request (400)</h1>'
    before="$(snapshot)"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"400"* ]]
    [[ "$output" != *"改用讀回"* ]]
    [ "$(snapshot)" = "$before" ]
}

helper_mode() {
    H="$T/helper"
    mkdir -p "$H/requests" "$H/results" "$H/work" "$T/cache"
    chmod 755 "$T" "$H" "$H/results"; chmod 700 "$H/work" "$H/requests"
    : > "$T/log/qs"
    cat > "$T/bin/qs_util" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$T/log/qs"
[ ! -f "$T/qs-hook" ] || bash "$T/qs-hook"
exec python3 /repo/network/test/fake-qs-util.py "$@"
EOF
    chmod 755 "$T/bin/qs_util"
    cat > "$H/helper.conf" <<EOF
DIR=$H
IFACE=eth0
NET=192.0.2
MIN=4
MAX=${HMAX:-149}
PROTECT=3,46
REQ_UID=$(id -u)
LOOP_SECONDS=0
INTERVAL=0.2
WAIT_SECONDS=2
QS_UTIL=$T/bin/qs_util
NM_CONF=$T/nas/nm_dhcpd.conf
DHCPD_CONF=$T/nas/dhcpd_eth0.conf
DHCPD_BIN=$T/bin/fake-dhcpd
DHCPD_PID=$T/nas/eth0.pid
PS_CMD=$T/bin/ps
CACHE_DIR=$T/cache
EOF
    chmod 644 "$H/helper.conf"
    sed -i 's/^DHCP_MODE=.*/DHCP_MODE=helper/' "$T/add-host.conf"
    printf 'HELPER_DIR=%s\nHELPER_WAIT=%s\n' "$H" "${HWAIT:-20}" >> "$T/add-host.conf"
    if [ "${NOHELPER:-0}" = 0 ]; then
        install -m 644 /repo/network/nas-dhcp-helper-root.sh "$H/nas-dhcp-helper-root.sh"
    fi
    echo 0 > "$T/poll-count"
}

delayed_helper() {
    HWAIT=3 helper_mode
    echo "$1" > "$T/release-at"
}

ahh() { bash /repo/network/add-host.sh "$@" --config "$T/add-host.conf" --yes; }

@test "add-host:helper 模式新增一台，不登入、不用密碼，經小幫手寫入並驗證" {
    helper_mode
    run ahh add new-01 02:00:00:00:02:01
    echo "$output"
    [ "$status" -eq 0 ]
    ! grep -q '^curl' "$T/log/calls" || false
    [[ "$(cat "$T/log/qs")" =~ ^"-M dhcp -A set_reserved_ips -I eth0 --file_path $T/cache/"[0-9]+_dhcp_set_reserved_ips_temp\.json$ ]]
    grep -q '"Device_name":"new-01","IP_address":"192.0.2.47"' "$T/nas/nm_dhcpd.conf"
    grep -q '#dev_name "new-01"' "$T/nas/dhcpd_eth0.conf"
    grep -qx '192.0.2.47     new-01.lab.example  ip.lab.new-01' "$T/nas/lab.hosts"
    [ -z "$(ls -A "$T/helper/requests")" ]
}

@test "add-host:helper 模式 remove 經小幫手刪除保留" {
    helper_mode
    run ahh remove box-01
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$(cat "$T/log/qs")" =~ ^"-M dhcp -A set_reserved_ips -I eth0 --file_path $T/cache/"[0-9]+_dhcp_set_reserved_ips_temp\.json$ ]]
    ! grep -q box-01 "$T/nas/nm_dhcpd.conf" "$T/nas/lab.hosts" || false
    ! grep -q '^curl' "$T/log/calls"
}

@test "add-host:helper 模式一次加多台，IP 依序分配，不登入" {
    helper_mode
    run ahh add --hosts new-01=02:00:00:00:02:01,new-02=02:00:00:00:02:02
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '"Device_name":"new-01","IP_address":"192.0.2.47"' "$T/nas/nm_dhcpd.conf"
    grep -q '"Device_name":"new-02","IP_address":"192.0.2.48"' "$T/nas/nm_dhcpd.conf"
    ! grep -q '^curl' "$T/log/calls"
}

@test "add-host:小幫手拒絕時停下，DNS 和這台電腦的設定都不改" {
    HMAX=46 helper_mode
    before=$(cat "$T/nas/lab.hosts" "$T/home/hosts.d/02-lab.hosts" "$T/home/.ssh/config.d/02-lab.conf" | sha256sum)
    run ahh add new-01 02:00:00:00:02:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"小幫手"* ]]
    [[ "$output" == *"保留範圍"* ]]
    [ "$before" = "$(cat "$T/nas/lab.hosts" "$T/home/hosts.d/02-lab.hosts" "$T/home/.ssh/config.d/02-lab.conf" | sha256sum)" ]
    [ ! -s "$T/log/qs" ]
}

@test "add-host:小幫手沒在跑，等完收回請求並報錯，不改其他設定" {
    NOHELPER=1 HWAIT=2 helper_mode
    before=$(cat "$T/nas/lab.hosts" "$T/home/hosts.d/02-lab.hosts" | sha256sum)
    run ahh add new-01 02:00:00:00:02:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"收回"* ]]
    [ -z "$(ls -A "$T/helper/requests")" ]
    [ "$before" = "$(cat "$T/nas/lab.hosts" "$T/home/hosts.d/02-lab.hosts" | sha256sum)" ]
}

@test "add-host:helper 模式名稱超過 32 字先停，不送請求" {
    NOHELPER=1 helper_mode
    run ahh add aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa 02:00:00:00:02:01
    [ "$status" -ne 0 ]
    [[ "$output" == *"32"* ]]
    [ -z "$(ls -A "$T/helper/requests")" ]
}

@test "add-host:DHCP_MODE 不是 helper 或 api 就停;helper 沒有 HELPER_DIR 也停" {
    sed -i 's/^DHCP_MODE=.*/DHCP_MODE=web/' "$T/add-host.conf"
    run ahh add new-01 02:00:00:00:02:01
    [ "$status" -ne 0 ]
    [[ "$output" == *"DHCP_MODE"* ]]
    sed -i 's/^DHCP_MODE=.*/DHCP_MODE=helper/' "$T/add-host.conf"
    run ahh add new-01 02:00:00:00:02:01
    [ "$status" -ne 0 ]
    [[ "$output" == *"HELPER_DIR"* ]]
}

withlist() {
    printf 'node-01 lab.node-01\nnode-02 lab.node-02\n' > "$T/hosts.list"
    chmod 600 "$T/hosts.list"
    echo "HOSTS_LIST=$T/hosts.list" >> "$T/add-host.conf"
}

@test "add-host:有 HOSTS_LIST 時 add 也加進主機清單，再跑一次不重複" {
    withlist
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(tail -n1 "$T/hosts.list")" = "box-02 lab.box-02" ]
    [ "$(stat -c %a "$T/hosts.list")" = 600 ]
    find "$T/backup" -type f -name hosts.list | grep -q .
    before="$(sha256sum < "$T/hosts.list")"
    run ah add box-02 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    [[ "$output" == *"沒有變更"* ]]
    [ "$(sha256sum < "$T/hosts.list")" = "$before" ]
    [ "$(grep -c '^box-02 ' "$T/hosts.list")" -eq 1 ]
}

@test "add-host:其他地方都有、只缺主機清單時只補清單" {
    withlist
    run ah add box-01 02:00:00:00:01:45
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"主機清單"* ]]
    ! grep -q '^combo' "$T/log/qts" 2>/dev/null || false
    grep -qx 'box-01 lab.box-01' "$T/hosts.list"
}

@test "add-host:remove 也從主機清單拿掉，其他行不動" {
    withlist
    run ah add box-02 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    run ah remove box-02
    echo "$output"
    [ "$status" -eq 0 ]
    ! grep -q box-02 "$T/hosts.list" || false
    [ "$(cat "$T/hosts.list")" = "$(printf 'node-01 lab.node-01\nnode-02 lab.node-02')" ]
}

@test "add-host:主機清單裡同名但 ssh 目標不同就停，什麼都不改" {
    withlist
    echo 'box-02 other.box-02' >> "$T/hosts.list"
    before="$(snapshot)$(sha256sum < "$T/hosts.list")"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"other.box-02"* ]]
    [ "$(snapshot)$(sha256sum < "$T/hosts.list")" = "$before" ]
}

@test "add-host:--dry-run 列出主機清單的變更但不改" {
    withlist
    before="$(sha256sum < "$T/hosts.list")"
    run ah add box-02 02:00:00:00:00:01 --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"主機清單"*"box-02 lab.box-02"* ]]
    [ "$(sha256sum < "$T/hosts.list")" = "$before" ]
}

@test "add-host:HOSTS_LIST 指到不存在的檔案就停" {
    echo "HOSTS_LIST=$T/missing.list" >> "$T/add-host.conf"
    run ah add box-02 02:00:00:00:00:01
    [ "$status" -ne 0 ]
    [[ "$output" == *"missing.list"* ]]
}

@test "add-host:remove 不改沒有被這個工具管理的名稱所在的共用 Host 行" {
    c="$T/home/.ssh/config.d/02-lab.conf"
    printf '\nHost foo-01 other-x\n    User someone\n' >> "$c"
    run python3 /repo/network/hostcfg.py ssh-remove "$c" lab ip.lab other-x
    [ "$status" -eq 0 ]
    [ "$output" = "$(cat "$c")" ]
}

@test "add-host:remove 時同一個名稱出現在多行共用 Host 就停下" {
    c="$T/home/.ssh/config.d/02-lab.conf"
    printf '\nHost box-01 bar-01\n    User someone\n' >> "$c"
    run python3 /repo/network/hostcfg.py ssh-remove "$c" lab ip.lab box-01
    [ "$status" -ne 0 ]
}

@test "add-host:等小幫手期間 NAS DNS 被別人改了就不覆蓋" {
    helper_mode
    printf 'echo "192.0.2.99     other.lab.example" >> "$T/nas/lab.hosts"\n' > "$T/qs-hook"
    run ahh add new-01 02:00:00:00:02:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"重跑"* ]]
    grep -q other.lab.example "$T/nas/lab.hosts"
    ! grep -q new-01 "$T/nas/lab.hosts" || false
}

@test "add-host:本機設定檔是符號連結時寫到真正的檔案，連結保留" {
    mv "$T/home/.ssh/config.d/02-lab.conf" "$T/home/real.conf"
    ln -s "$T/home/real.conf" "$T/home/.ssh/config.d/02-lab.conf"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    [ -L "$T/home/.ssh/config.d/02-lab.conf" ]
    grep -qx 'Host lab.box-02' "$T/home/real.conf"
}

@test "add-host:NAS DNS 的暫存檔名稱固定時被搶先放了符號連結也不會寫到別處" {
    echo keep > "$T/victim"
    ln -s "$T/victim" "$T/nas/lab.hosts.add-host.tmp"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$(cat "$T/victim")" = keep ]
    [ ! -L "$T/nas/lab.hosts" ]
    grep -q box-02.lab.example "$T/nas/lab.hosts"
}

@test "add-host:api 模式預設驗證憑證;只設 NAS_PIN 才用 -k 加公鑰指紋;有 CA 用 --cacert" {
    run ah add box-02 02:00:00:00:00:01 --dry-run
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    grep '^curl' "$T/log/calls" | grep -q .
    ! grep '^curl' "$T/log/calls" | grep -qE '(^| )-k( |$)' || false
    run ah remove box-02
    : > "$T/log/calls"
    echo 'NAS_PIN=sha256//AAAA' >> "$T/add-host.conf"
    run ah add box-03 02:00:00:00:00:03
    echo "$output"
    grep '^curl' "$T/log/calls" | grep -qE ' -k --pinnedpubkey sha256//AAAA'
    : > "$T/log/calls"
    sed -i '/^NAS_PIN=/d' "$T/add-host.conf"
    : > "$T/ca.pem"; echo "NAS_CACERT=$T/ca.pem" >> "$T/add-host.conf"
    run ah remove box-03
    grep '^curl' "$T/log/calls" | grep -q -- "--cacert $T/ca.pem"
    ! grep '^curl' "$T/log/calls" | grep -qE '(^| )-k( |$)' || false
}

@test "add-host:curl 不讀 ~/.curlrc、不走 proxy" {
    run ah add box-02 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    ! grep '^curl' "$T/log/calls" | grep -v '^curl -q ' | grep -q . || false
    ! grep '^curl' "$T/log/calls" | grep -v -- "--noproxy \*" | grep -q . || false
}

@test "add-host:--otp 不接受命令列上的驗證碼" {
    run ah add box-02 02:00:00:00:00:01 --otp 246810
    [ "$status" -ne 0 ]
    [[ "$output" == *"--otp-stdin"* ]]
    ! grep -q '^curl' "$T/log/calls" || false
}

@test "add-host:API 錯誤只顯示錯誤碼，不原樣轉出回應內容" {
    export FAKE_QTS_COMBO='[{"data":"sid=SECRETSID","err_code":"-2","desc":{"url":"/x?sid=SECRETSID"},"status_code":"200"}]'
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"-2"* ]]
    [[ "$output" != *SECRETSID* ]]
}

@test "add-host:syslog 訊息不放在指令參數裡" {
    cat > "$T/bin/timeout" <<'EOF'
#!/bin/bash
echo "timeout $*" >> "$T/log/timeout"
exec /usr/bin/timeout "$@"
EOF
    chmod 755 "$T/bin/timeout"
    sed -i 's/^SYSLOG_HOST=.*/SYSLOG_HOST=127.0.0.1\nSYSLOG_PORT=9/' "$T/add-host.conf"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    [ -s "$T/log/timeout" ]
    ! grep -q box-02 "$T/log/timeout" || false
}

@test "add-host:一次加多台時 NAS session 不放在環境變數傳給子程序" {
    run ah add box-02 02:00:00:00:00:01 box-03 02:00:00:00:00:02
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$T/sid-in-env" ]
    [ "$(grep -c '^login ' "$T/log/qts")" -eq 1 ]
}

@test "add-host:helper 模式 --ip 在 EXCLUDE 或超出 HELPER_RANGE 就先停(--dry-run 也一樣)" {
    NOHELPER=1 helper_mode
    run ahh add new-01 02:00:00:00:02:01 --ip 192.0.2.46 --dry-run
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"EXCLUDE"* ]]
    printf 'HELPER_NET=192.0.2\nHELPER_RANGE=4-60\n' >> "$T/add-host.conf"
    run ahh add new-01 02:00:00:00:02:01 --ip 192.0.2.100 --dry-run
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"HELPER_RANGE"* ]]
    run ahh add new-01 02:00:00:00:02:01 --ip 192.0.2.100
    [ "$status" -ne 0 ]
    [ -z "$(ls -A "$T/helper/requests")" ]
    [ -z "$(ls "$T/backup")" ]
}

@test "add-host:helper 模式一次加多台，後面有名稱超過 32 字也全部不做" {
    NOHELPER=1 helper_mode
    before=$(snapshot)
    run ahh add new-01 02:00:00:00:02:01 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa 02:00:00:00:02:02
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"32"* ]]
    [ "$(snapshot)" = "$before" ]
    [ -z "$(ls -A "$T/helper/requests")" ]
}

@test "add-host:等小幫手時被中斷(TERM)會收回還沒處理的請求" {
    NOHELPER=1 helper_mode
    run setsid --wait bash -c 'export TERM_GROUP=$$; exec bash /repo/network/add-host.sh add new-01 02:00:00:00:02:01 --config "$T/add-host.conf" --yes'
    echo "$output"
    [ "$status" -eq 143 ]
    [ -f "$T/interrupted" ]
    [ -z "$(ls -A "$T/helper/requests")" ]
}

@test "add-host:等小幫手時連線中斷、確認不了狀態就明講請求可能還在，不繼續做" {
    NOHELPER=1 HWAIT=2 helper_mode
    touch "$T/ssh-down"
    run ahh add new-01 02:00:00:00:02:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"可能還在"* ]]
    [[ "$output" != *"改用讀回"* ]]
}

@test "add-host:共用 Host 行沒有金鑰、也沒有 Match 規則時，寫入前停下" {
    sed -i '/^Host node-0? box-01$/,$ { /IdentityFile/d }' "$T/home/.ssh/config.d/02-lab.conf"
    before="$(snapshot)"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Match"* ]]
    [ "$(snapshot)" = "$before" ]
}

@test "add-host:帳號與金鑰都一樣時不警告" {
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" != *"不同"* ]]
}

@test "add-host:ps 輸出被截斷時用 PID 檔與 /proc 的命令列確認 dhcpd" {
    mkfifo "$T/dhcpd-ready" "$T/dhcpd-stop"
    bash -c 'echo ready > "$T/dhcpd-ready"; read -r _ < "$T/dhcpd-stop"' dhcpd -cf "$T/nas/dhcpd_eth0.conf" 3>&- &
    LPID=$!
    read -r _ < "$T/dhcpd-ready"
    echo "$LPID" > "$T/nas/eth0.pid"
    echo "DHCPD_PID=$T/nas/eth0.pid" >> "$T/add-host.conf"
    touch "$T/ps-trunc"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" != *"沒有在跑"* ]]
}

@test "add-host:remove 時 NAS_SSH 帶帳號、NAS_WEB 帶連接埠也認得是 NAS 的名稱" {
    sed -i 's/^NAS_WEB=.*/NAS_WEB=node-02.lab.example:8443/' "$T/add-host.conf"
    before="$(snapshot)"
    run ah remove node-02
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"基礎設施名稱"* ]]
    [ "$(snapshot)" = "$before" ]
    sed -i 's/^NAS_WEB=.*/NAS_WEB=/; s/^NAS_SSH=.*/NAS_SSH=admin1@node-01/' "$T/add-host.conf"
    export SSH_ALT=node-01
    run ah remove node-01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"基礎設施名稱"* ]]
    [ "$(snapshot)" = "$before" ]
}

@test "add-host:小幫手已拿走請求但逾時沒回報時，繼續等最後結果，不會只寫一半" {
    delayed_helper 4
    run ahh add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$(cat "$T/poll-count")" -eq 4 ]
    [[ "$output" == *"再等它回報結果"* ]]
    [ "$status" -eq 0 ]
    [[ "$output" == *"DHCP 小幫手:add box-02"*"完成"* ]]
    grep -q '^192.0.2.47 *box-02.lab.example' "$T/nas/lab.hosts"
}

@test "add-host:小幫手已拿走請求、等到最後結果是失敗時就停" {
    delayed_helper 4
    touch "$T/qs-clobber"
    run ahh add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$(cat "$T/poll-count")" -eq 4 ]
    [[ "$output" == *"再等它回報結果"* ]]
    [ "$status" -ne 0 ]
    [[ "$output" == *"其他保留"* ]]
    ! grep -q 'box-02' "$T/nas/lab.hosts" || false
}

match_style() {
    sed -i '/^Host node-0? box-01$/,$ { /IdentityFile/d }' "$T/home/.ssh/config.d/02-lab.conf"
    cat >> "$T/home/.ssh/config.d/02-lab.conf" <<'EOF'

Match originalhost lab.*,node-0?,box-01 user lab-admin,admin1
    IdentityFile ~/.ssh/key/lab-admin

Match originalhost lab.*,node-0?,box-01 user *,!lab-admin
    IdentityFile ~/.ssh/key/other
EOF
}

@test "add-host:新增時把短名稱加進給 lab-admin 金鑰的 Match 清單，先備份;重跑不重複加" {
    match_style
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'Match originalhost lab.\*,node-0?,box-01,box-02 user lab-admin,admin1' "$T/home/.ssh/config.d/02-lab.conf"
    grep -qx 'Match originalhost lab.\*,node-0?,box-01 user \*,!lab-admin' "$T/home/.ssh/config.d/02-lab.conf"
    ssh -G box-02 | grep -qx 'identityfile ~/.ssh/key/lab-admin'
    [[ "$output" != *"不同"* ]]
    bk="$(find "$T/backup" -name 02-lab.conf | head -n1)"
    [ -n "$bk" ]
    grep -qx 'Match originalhost lab.\*,node-0?,box-01 user lab-admin,admin1' "$bk"
    run ah add box-02 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    [ "$(grep -o 'box-02' <<< "$(grep '^Match' "$T/home/.ssh/config.d/02-lab.conf")" | wc -l)" = 1 ]
}

@test "add-host:已被 Match 清單的萬用字元涵蓋就不加" {
    match_style
    run ah add node-03 02:00:00:00:00:03
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'Match originalhost lab.\*,node-0?,box-01 user lab-admin,admin1' "$T/home/.ssh/config.d/02-lab.conf"
}

@test "add-host:移除時把短名稱從 Match 清單拿掉;再移除一次不報錯" {
    match_style
    run ah add box-02 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    run ah remove box-02
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'Match originalhost lab.\*,node-0?,box-01 user lab-admin,admin1' "$T/home/.ssh/config.d/02-lab.conf"
    ! grep -q 'box-02' "$T/home/.ssh/config.d/02-lab.conf" || false
    run ah remove box-02
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "add-host:有兩條給 lab-admin 金鑰的 Match 規則時不猜，寫入前停下" {
    match_style
    printf '\nMatch originalhost node-0? user lab-admin\n    IdentityFile ~/.ssh/key/lab-admin2\n' >> "$T/home/.ssh/config.d/02-lab.conf"
    before="$(snapshot)"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Match"* ]]
    [ "$(snapshot)" = "$before" ]
}

@test "add-host:寫入後 ssh -G 的金鑰和前綴名稱不同就驗證沒過" {
    match_style
    f="$T/home/.ssh/config.d/02-lab.conf"
    { sed -n '/^Match originalhost lab.\*,node-0?,box-01 user lab-admin/,+1p' "$f"; sed '/^Match originalhost lab.\*,node-0?,box-01 user lab-admin/,+1d' "$f"; } > "$f.x" && mv "$f.x" "$f"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"金鑰不同"*"~/.ssh/key/lab-admin"* ]]
}

@test "add-host:EXCLUDE 有前導零時自動挑號與 --dry-run 都跳過被排除的號碼" {
    sed -i 's/^EXCLUDE=.*/EXCLUDE=003, 046/' "$T/add-host.conf"
    run ah add box-02 02:00:00:00:00:01 --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"192.0.2.47"* ]]
    [[ "$output" != *"192.0.2.46"* ]]
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '"IP_address": *"192.0.2.47"' "$T/nas/nm_dhcpd.conf"
}

@test "add-host:EXCLUDE 有超出 1~254 的號碼就停" {
    sed -i 's/^EXCLUDE=.*/EXCLUDE=3,300/' "$T/add-host.conf"
    run ah add box-02 02:00:00:00:00:01 --dry-run
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"EXCLUDE"* ]]
}

@test "add-host:第二輪等待的最後一秒才出現的結果也收得到" {
    delayed_helper 6
    run ahh add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat "$T/poll-count")" -eq 6 ]
    [[ "$output" == *"再等它回報結果"* ]]
    [[ "$output" == *"DHCP 小幫手:add box-02"*"完成"* ]]
}

@test "add-host:設定檔沒有 HOSTS_FILE、這台電腦也沒有 hosts 檔時照常新增，不建立 hosts 檔" {
    sed -i '/^HOSTS_FILE=/d' "$T/add-host.conf"
    rm -f "$T/home/hosts.d/02-lab.hosts"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx '192.0.2.47     box-02.lab.example  ip.lab.box-02' "$T/nas/lab.hosts"
    [ ! -e "$T/home/hosts.d/02-lab.hosts" ]
    [[ "$output" != *"02-lab.hosts"* ]]
}

@test "add-host:設定檔還有 HOSTS_FILE 時也不寫那個檔案" {
    before="$(sha256sum < "$T/home/hosts.d/02-lab.hosts")"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(sha256sum < "$T/home/hosts.d/02-lab.hosts")" = "$before" ]
    [[ "$output" != *"02-lab.hosts"* ]]
}

@test "add-host:NAS DNS 已有這台的名稱但缺 <前綴>.<名稱> 時，補在同一行" {
    sed -i 's/^192.0.2.45 .*$/192.0.2.45     box-01.lab.example/' "$T/nas/lab.hosts"
    run ah add box-01 02:00:00:00:01:45
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx '192.0.2.45     box-01.lab.example  ip.lab.box-01' "$T/nas/lab.hosts"
    [ "$(grep -c '^192.0.2.45 ' "$T/nas/lab.hosts")" -eq 1 ]
}

@test "add-host:remove 拿掉名稱和 <前綴>.<名稱> 的那一行;那一行還有別的名稱時停下" {
    run ah remove box-01
    echo "$output"
    [ "$status" -eq 0 ]
    ! grep -q box-01 "$T/nas/lab.hosts" || false
    sed -i 's/^192.0.2.21 .*$/192.0.2.21     node-01.lab.example  ip.lab.node-01  extra.lab.example/' "$T/nas/lab.hosts"
    before="$(snapshot)"
    run ah remove node-01
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(snapshot)" = "$before" ]
}

@test "add-host:NAS DNS 還回查不到 <前綴>.<名稱>(快取)、但 lab.hosts 已有這一筆時只警告" {
    touch "$T/nodig-alias"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"警告"*"ip.lab.box-02"*"快取"* ]]
    grep -q 'box-02.lab.example  ip.lab.box-02' "$T/nas/lab.hosts"
}

@test "add-host:這台電腦查到別的 IP 時算失敗,不當成快取" {
    run ah add box-02 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    touch "$T/getent-wrong"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"192.0.2.250"* ]]
}

@test "add-host:補 <前綴>.<名稱> 時原本用 tab 分隔的那一行改成空白" {
    sed -i 's/^192.0.2.45 .*$/192.0.2.45\tbox-01.lab.example/' "$T/nas/lab.hosts"
    run ah add box-01 02:00:00:00:01:45
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx '192.0.2.45     box-01.lab.example  ip.lab.box-01' "$T/nas/lab.hosts"
}

@test "add-host:NAS DNS 對 <前綴>.<名稱> 回了多個 IP 時算失敗" {
    run ah add box-02 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    touch "$T/dig-extra"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"192.0.2.251"* ]]
}

@test "add-host:NAS DNS 查 <前綴>.<名稱> 回 SERVFAIL 時算失敗,不當成快取" {
    touch "$T/nodig-alias" "$T/dig-servfail"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"ip.lab.box-02"* ]]
}

@test "add-host:最後再查一次 <前綴>.<名稱> 有答案時不當成快取" {
    touch "$T/nodig-alias" "$T/dig-late"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
}

@test "add-host:設定檔還有 HOSTS_FILE、檔案已經刪掉時照常新增" {
    rm -f "$T/home/hosts.d/02-lab.hosts"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$T/home/hosts.d/02-lab.hosts" ]
}

@test "add-host:NAS DNS 只有 <前綴>.<名稱> 或分成兩行時，合併成一行" {
    sed -i 's/^192.0.2.45 .*$/192.0.2.45     ip.lab.box-01 # gpu/' "$T/nas/lab.hosts"
    run ah add box-01 02:00:00:00:01:45
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx '192.0.2.45     box-01.lab.example  ip.lab.box-01 # gpu' "$T/nas/lab.hosts"
    [ "$(grep -c '^192.0.2.45 ' "$T/nas/lab.hosts")" -eq 1 ]
    sed -i 's/^192.0.2.45 .*$/192.0.2.45     box-01.lab.example\n192.0.2.45     ip.lab.box-01/' "$T/nas/lab.hosts"
    run ah add box-01 02:00:00:00:01:45
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx '192.0.2.45     box-01.lab.example  ip.lab.box-01' "$T/nas/lab.hosts"
    [ "$(grep -c '^192.0.2.45 ' "$T/nas/lab.hosts")" -eq 1 ]
}

@test "add-host:remove 後 <前綴>.<名稱> 還回舊 IP(快取)、但 lab.hosts 已拿掉時只警告" {
    touch "$T/dig-stale"
    run ah remove box-01
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"警告"*"ip.lab.box-01"*"快取"* ]]
    ! grep -q box-01 "$T/nas/lab.hosts" || false
}

@test "add-host:remove 後 <名稱>.<網域> 還查得到時算失敗" {
    touch "$T/dig-stale-fqdn"
    run ah remove box-01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"box-01.lab.example"*"192.0.2.45"* ]]
}

@test "add-host:remove 後查 <前綴>.<名稱> 回 SERVFAIL 時算失敗" {
    touch "$T/nodig-alias" "$T/dig-servfail"
    run ah remove box-01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"SERVFAIL"* ]]
}

@test "add-host:<名稱>.<網域> 生效之前不查 <前綴>.<名稱>,避免把查不到存進快取" {
    sed -i 's/^WAIT_SECONDS=.*/WAIT_SECONDS=3/' "$T/add-host.conf"
    echo 2 > "$T/fqdn-delay"
    run ah add box-02 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$T/alias-early" ]
    [[ "$output" == *"DNS 已確認:box-02.lab.example、ip.lab.box-02"* ]]
}

@test "add-host:remove 後別名回別的 IP、多個 IP 或查詢逾時都算失敗,不當成快取" {
    for a in 192.0.2.251 $'192.0.2.45\n192.0.2.251' ';; communications error to 192.0.2.2#53: timed out'; do
        cp "$T/nas/lab.hosts" "$T/keep.hosts"
        printf '%s\n' "$a" > "$T/dig-other"
        run ah remove box-01
        echo "$output"
        [ "$status" -ne 0 ]
        rm "$T/dig-other"
        cp "$T/keep.hosts" "$T/nas/lab.hosts"
    done
}

@test "add-host:remove 後反查回 SERVFAIL 時算失敗" {
    touch "$T/ptr-servfail"
    run ah remove box-01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"SERVFAIL"* ]]
}

@test "add-host:remove 時反查第二次才回原本的名稱，也算失敗" {
    touch "$T/ptr-late"
    run ah remove box-01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"反查 192.0.2.45 得到「box-01.lab.example.」"* ]]
}

nossh() {
    withlist
    sed -i '/^SSH_CONF=/d' "$T/add-host.conf"
}

local_snapshot() { sha256sum "$T/home/.ssh/config.d/02-lab.conf" "$T/hosts.list"; }

@test "add-host:--help 列出 --no-ssh" {
    run bash /repo/network/add-host.sh --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"--no-ssh"* ]]
}

@test "add-host:--no-ssh 不需要 SSH_CONF,ssh 設定和主機清單不變，送出成功紀錄" {
    nossh
    python3 - "$T/add-host.conf" "$T/syslog" <<'PY' &
import pathlib, re, socket, sys
config = pathlib.Path(sys.argv[1])
with socket.socket() as listener:
    listener.bind(("127.0.0.1", 0))
    listener.listen()
    listener.settimeout(60)
    settings = re.sub(r"(?m)^SYSLOG_(?:HOST|PORT)=.*\n?", "", config.read_text())
    config.write_text(settings + f"\nSYSLOG_HOST=127.0.0.1\nSYSLOG_PORT={listener.getsockname()[1]}\n")
    pathlib.Path(sys.argv[2] + ".ready").touch()
    conn, _ = listener.accept()
    with conn:
        pathlib.Path(sys.argv[2]).write_bytes(conn.makefile("rb").read())
PY
    LPID=$!
    for ((i=0; i<100; i++)); do [ ! -e "$T/syslog.ready" ] || break; sleep .1; done
    before="$(local_snapshot)"
    run ah add switch-01 02:00:00:00:00:01 --no-ssh
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(local_snapshot)" = "$before" ]
    grep -q 'switch-01' "$T/nas/lab.hosts"
    grep -q 'switch-01' "$T/nas/dhcpd_eth0.conf"
    wait "$LPID"
    LPID=""
    grep -q 'add switch-01 .*完成' "$T/syslog"
    run ah add switch-01 02:00:00:00:00:01 --no-ssh
    [ "$status" -eq 0 ]
    [[ "$output" == *"沒有變更"* ]]
    [ "$(local_snapshot)" = "$before" ]
}

@test "add-host:--no-ssh 一次加多台時每台都不碰 ssh 設定" {
    nossh
    before="$(local_snapshot)"
    run ah add --hosts switch-01=02:00:00:00:00:01,switch-02=02:00:00:00:00:02 --no-ssh
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(local_snapshot)" = "$before" ]
    grep -q 'switch-02' "$T/nas/lab.hosts"
}

@test "add-host:--no-ssh 時 DNS 驗證沒過仍然失敗" {
    nossh
    echo 192.0.2.200 > "$T/dig-other"
    run ah add switch-01 02:00:00:00:00:01 --no-ssh
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"驗證沒過"* ]]
}

@test "add-host:--no-ssh 加的設備用 remove 移除不算失敗" {
    withlist
    before="$(local_snapshot)"
    run ah add switch-01 02:00:00:00:00:01 --no-ssh
    [ "$status" -eq 0 ]
    run ah remove switch-01
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(local_snapshot)" = "$before" ]
    ! grep -q 'switch-01' "$T/nas/lab.hosts" || false
}

@test "add-host:remove --no-ssh 不需要 SSH_CONF" {
    run ah add switch-01 02:00:00:00:00:01 --no-ssh
    [ "$status" -eq 0 ]
    nossh
    before="$(local_snapshot)"
    run ah remove switch-01 --no-ssh
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(local_snapshot)" = "$before" ]
    ! grep -q 'switch-01' "$T/nas/lab.hosts" || false
}

@test "add-host:有 SSH_CONF 時 add --no-ssh 也不寫 ssh 設定和主機清單" {
    withlist
    before="$(local_snapshot)"
    run ah add switch-01 02:00:00:00:00:01 --no-ssh
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(local_snapshot)" = "$before" ]
}

@test "add-host:remove --no-ssh 保留原本就有的 ssh 設定和主機清單" {
    withlist
    run ah add box-02 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    before="$(local_snapshot)"
    run ah remove box-02 --no-ssh
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(local_snapshot)" = "$before" ]
    ! grep -q 'box-02' "$T/nas/lab.hosts" || false
}

@test "add-host:SSH_CONF 唯讀時 add 和 remove 的 --dry-run 照常預覽" {
    chmod 400 "$T/home/.ssh/config.d/02-lab.conf"
    run setpriv --bounding-set=-dac_override,-dac_read_search bash /repo/network/add-host.sh add box-02 02:00:00:00:00:01 --config "$T/add-host.conf" --password-file "$T/pw" --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    run setpriv --bounding-set=-dac_override,-dac_read_search bash /repo/network/add-host.sh remove box-01 --config "$T/add-host.conf" --password-file "$T/pw" --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
}
