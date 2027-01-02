#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"
    chmod 755 "$T"
    export T
    H="$T/helper"
    mkdir -p "$T/bin" "$T/log" "$T/nas" "$T/cache" "$H/requests" "$H/results" "$H/work"
    chmod 755 "$H" "$H/results"; chmod 700 "$H/work" "$H/requests"
    : > "$T/log/qs"
    mkfake
    mkconf
    cat > "$H/helper.conf" <<EOF
DIR=$H
IFACE=eth0
NET=192.0.2
MIN=4
MAX=149
PROTECT=3,46
REQ_UID=$(id -u)
SYSLOG_HOST=
LOOP_SECONDS=0
INTERVAL=1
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
    install -m 644 /repo/network/nas-dhcp-helper-root.sh "$H/nas-dhcp-helper-root.sh"
}

teardown() {
    [ -n "${LPID:-}" ] && kill "$LPID" 2>/dev/null
    rm -rf "$T"
}

mkfake() {
    cat > "$T/bin/qs_util" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$T/log/qs"
[ -f "$T/qs-fail" ] && exit 3
[ -f "$T/qs-noop" ] && exit 0
exec python3 /repo/network/test/fake-qs-util.py "$@"
EOF
    cat > "$T/bin/fake-dhcpd" <<'EOF'
#!/bin/bash
[ "$1" = -t ] && [ "$2" = -cf ] || exit 2
grep -q "^}$" "$3"
EOF
    cat > "$T/bin/ps" <<'EOF'
#!/bin/bash
[ -f "$T/dhcpd-down" ] && exit 0
echo "17845 admin 14504 S N /usr/local/sbin/dhcpd -cf $T/nas/dhcpd_eth0.conf -lf /var/state/dhcp/dhcpd_eth0.leases"
EOF
    chmod 755 "$T/bin/"*
}

mkconf() {
    cat > "$T/nas/nm_dhcpd.conf" <<'EOF'
[global]
dbversion = 0.0.3

[docker0]
reserved_ip =
ifname = docker0

[interface0]
option_routers = 192.0.2.4
DNS_primary = 192.0.2.2
dhcp_ip_range_s = 192.0.2.150
dhcp_ip_range_e = 192.0.2.249
dhcp_mask = 255.255.255.0
dhcp_status = enable
reserved_ip = [{"Device_name":"node-01","IP_address":"192.0.2.21","MAC_address":"02:00:00:00:01:01","ifname":"eth0"},{"Device_name":"box-01","IP_address":"192.0.2.45","MAC_address":"02:00:00:00:01:45","ifname":"eth0"}]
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
host 192.0.2.45 {
#dev_name "box-01";
hardware ethernet 02:00:00:00:01:45;
fixed-address 192.0.2.45;
}
}
EOF
    chmod 644 "$T/nas/nm_dhcpd.conf" "$T/nas/dhcpd_eth0.conf"
    echo 100 > "$T/nas/eth0.pid"
}

req() { printf '%s\n' "$2" > "$H/requests/.$1.tmp"; mv "$H/requests/.$1.tmp" "$H/requests/$1.req"; }
runh() { bash "$H/nas-dhcp-helper-root.sh" --conf "$H/helper.conf" run; }
res() { cat "$H/results/$1.res"; }

@test "dhcp-helper:--help 顯示中文說明" {
    run bash /repo/network/nas-dhcp-helper-root.sh --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"add|del"* ]]
    [[ "$output" == *"保留"* ]]
}

@test "dhcp-helper:合法的 add 呼叫 qs_util、讀回確認、確認檔案權限" {
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.47"
    runh
    [[ "$(cat "$T/log/qs")" =~ ^"-M dhcp -A set_reserved_ips -I eth0 --file_path $T/cache/"[0-9]+_dhcp_set_reserved_ips_temp\.json$ ]]
    python3 -c 'import json,sys; assert json.load(open(sys.argv[1])) == {"POST": [{"Device_name": "new-01", "IP_address": "192.0.2.47", "MAC_address": "02:00:00:00:02:01", "ifname": "eth0"}]}' "$T/log/setfile"
    [ -z "$(ls -A "$T/cache")" ]
    grep -q '"Device_name":"node-01"' "$T/nas/nm_dhcpd.conf"
    run res r1
    [[ "$output" == *"status=ok"* ]]
    [[ "$output" == *"rc=0"* ]]
    [[ "$output" == *"restarted=yes"* ]]
    [ "$(stat -c %a "$T/nas/nm_dhcpd.conf")" = 644 ]
    [ "$(stat -c %a "$T/nas/dhcpd_eth0.conf")" = 644 ]
    [ ! -e "$H/requests/r1.req" ]
    [ -z "$(ls -A "$H/work")" ]
    [ "$(stat -c '%u %a' "$H/results/r1.res")" = "0 644" ]
}

@test "dhcp-helper:已經一模一樣就回 ok,不呼叫 qs_util" {
    req r1 "add box-01 02:00:00:00:01:45 192.0.2.45"
    runh
    [ ! -s "$T/log/qs" ]
    run res r1
    [[ "$output" == *"status=ok"* ]]
}

@test "dhcp-helper:del 要名稱、MAC、IP 完全符合才呼叫" {
    req r1 "del box-01 02:00:00:00:01:45 192.0.2.45"
    runh
    [[ "$(cat "$T/log/qs")" =~ ^"-M dhcp -A set_reserved_ips -I eth0 --file_path $T/cache/"[0-9]+_dhcp_set_reserved_ips_temp\.json$ ]]
    python3 -c 'import json,sys; assert json.load(open(sys.argv[1])) == {"DELETE": [{"Device_name": "box-01", "IP_address": "192.0.2.45", "MAC_address": "02:00:00:00:01:45", "ifname": "eth0"}]}' "$T/log/setfile"
    [[ "$(res r1)" == *"status=ok"* ]]
    ! grep -q box-01 "$T/nas/dhcpd_eth0.conf" || false
    : > "$T/log/qs"
    req r2 "del node-01 02:00:00:00:01:01 192.0.2.22"
    runh
    [ ! -s "$T/log/qs" ]
    [[ "$(res r2)" == *"status=error"* ]]
}

@test "dhcp-helper:惡意或不合規則的請求一律拒絕，什麼都不執行" {
    local bad=(
        'add a;touch$IFS$T/pwned 02:00:00:00:02:01 192.0.2.47'
        'add $(touch${IFS}/tmp/pwned) 02:00:00:00:02:01 192.0.2.47'
        "add a'b 02:00:00:00:02:01 192.0.2.47"
        'add -x 02:00:00:00:02:01 192.0.2.47'
        'add new- 02:00:00:00:02:01 192.0.2.47'
        'add New-01 02:00:00:00:02:01 192.0.2.47'
        'add aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa 02:00:00:00:02:01 192.0.2.47'
        'add new-01 02:00:00:00:02 192.0.2.47'
        'add new-01 02-00-00-00-02-01 192.0.2.47'
        'add new-01 01:00:00:00:02:01 192.0.2.47'
        'add new-01 00:00:00:00:00:00 192.0.2.47'
        'add new-01 02:00:00:00:02:01 198.51.100.47'
        'add new-01 02:00:00:00:02:01 192.0.2.150'
        'add new-01 02:00:00:00:02:01 192.0.2.200'
        'add new-01 02:00:00:00:02:01 192.0.2.3'
        'add new-01 02:00:00:00:02:01 192.0.2.46'
        'add new-01 02:00:00:00:02:01 192.0.2.2'
        'add new-01 02:00:00:00:02:01 192.0.2.4'
        'add new-01 02:00:00:00:02:01 192.0.2.1'
        'add new-01 02:00:00:00:02:01 192.0.2.0'
        'add new-01 02:00:00:00:02:01 192.0.2.047'
        'add new-01 02:00:00:00:02:01 192.0.2.47 extra'
        'add  new-01 02:00:00:00:02:01 192.0.2.47'
        'rm new-01 02:00:00:00:02:01 192.0.2.47'
        'add node-01 02:00:00:00:02:01 192.0.2.47'
        'add new-01 02:00:00:00:01:01 192.0.2.47'
        'add new-01 02:00:00:00:02:01 192.0.2.21'
    )
    local i=0 b
    for b in "${bad[@]}"; do
        i=$((i+1))
        req "b$i" "$b"
    done
    printf 'add new-01 02:00:00:00:02:01\n192.0.2.47\n' > "$H/requests/nl.req"
    printf 'add new-01 02:00:00:00:02:01 192.0.2.47\r\n' > "$H/requests/cr.req"
    runh
    [ ! -s "$T/log/qs" ]
    [ ! -e "$T/pwned" ] && [ ! -e /tmp/pwned ]
    for ((j=1; j<=i; j++)); do
        [[ "$(res "b$j")" == *"status=error"* ]] || { echo "b$j 沒被拒絕:${bad[j-1]}"; false; }
    done
    [[ "$(res nl)" == *"status=error"* ]]
    [[ "$(res cr)" == *"status=error"* ]]
    [ -z "$(ls -A "$H/requests")" ]
    ! grep -rq 'touch\|IFS' "$H/results"
}

@test "dhcp-helper:符號連結、硬連結、別人的檔案、太大的檔案、資料夾都拒絕" {
    echo 'add new-01 02:00:00:00:02:01 192.0.2.47' > "$T/target"
    ln -s "$T/target" "$H/requests/sl.req"
    ln "$T/target" "$H/requests/hl.req"
    echo 'add new-02 02:00:00:00:02:02 192.0.2.48' > "$H/requests/own.req"; chown 12345 "$H/requests/own.req"
    { printf 'add new-03 02:00:00:00:02:03 192.0.2.49'; head -c 200 /dev/zero | tr '\0' ' '; } > "$H/requests/big.req"
    mkdir "$H/requests/dir.req"
    runh
    [ ! -s "$T/log/qs" ]
    for r in sl hl own big dir; do [[ "$(res "$r")" == *"status=error"* ]]; done
    [ "$(cat "$T/target")" = 'add new-01 02:00:00:00:02:01 192.0.2.47' ]
    [ -z "$(ls -A "$H/requests")" ]
}

@test "dhcp-helper:檔名不合規則的請求刪掉、不處理、不寫結果" {
    req 'bad name' "add new-01 02:00:00:00:02:01 192.0.2.47"
    runh
    [ ! -s "$T/log/qs" ]
    [ -z "$(ls -A "$H/results" | grep -v '^\.last-run$')" ]
    [ ! -e "$H/requests/bad name.req" ]
}

@test "dhcp-helper:qs_util 失敗就回 error 和結束碼" {
    touch "$T/qs-fail"
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.47"
    runh
    run res r1
    [[ "$output" == *"status=error"* ]]
    [[ "$output" == *"rc=3"* ]]
}

@test "dhcp-helper:qs_util 回 0 但設定沒寫入就回 error" {
    touch "$T/qs-noop"
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.47"
    runh
    run res r1
    [[ "$output" == *"status=error"* ]]
    [[ "$output" == *"rc=0"* ]]
}

@test "dhcp-helper:dhcpd 沒在跑就回 error" {
    touch "$T/dhcpd-down"
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.47"
    runh
    [[ "$(res r1)" == *"status=error"* ]]
}

@test "dhcp-helper:另一個在跑時不處理;殘留的鎖會清掉" {
    bash -c 'exec -a /x/nas-dhcp-helper-root.sh sleep 30' & LPID=$!
    sleep 0.3
    mkdir "$H/work/lock"; echo "$LPID" > "$H/work/lock/pid"
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.47"
    runh
    [ -e "$H/requests/r1.req" ]
    [ ! -s "$T/log/qs" ]
    kill "$LPID"; wait "$LPID" 2>/dev/null || true; LPID=""
    runh
    [[ "$(res r1)" == *"status=ok"* ]]
    [ ! -e "$H/work/lock" ]
}

@test "dhcp-helper:資料夾或設定檔別人可寫就拒絕執行" {
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.47"
    chmod o+w "$H/helper.conf"
    run runh
    [ "$status" -ne 0 ]
    chmod 644 "$H/helper.conf"; chmod 777 "$H/results"
    run runh
    [ "$status" -ne 0 ]
    chmod 755 "$H/results"; chown 12345 "$H/work"
    run runh
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/qs" ]
}

@test "dhcp-helper:每筆請求用 local0.notice 送到 syslog,拒絕也不會是 err" {
    python3 -c '
import socket, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", 5514)); s.listen(5)
open(sys.argv[1] + "/log/ready", "w").close()
s.settimeout(20)
with open(sys.argv[1] + "/log/syslog", "ab") as f:
    while True:
        try:
            c, _ = s.accept()
        except Exception:
            break
        f.write(c.recv(4096)); f.flush(); c.close()
' "$T" & LPID=$!
    for _ in $(seq 50); do [ -e "$T/log/ready" ] && break; sleep 0.1; done
    sed -i 's/^SYSLOG_HOST=.*/SYSLOG_HOST=127.0.0.1\nSYSLOG_PORT=5514/' "$H/helper.conf"
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.47"
    req r2 'add a;b 02:00:00:00:02:01 192.0.2.47'
    runh
    sleep 0.5
    grep -q '<133>.*nas-dhcp-helper.*add new-01 02:00:00:00:02:01 192.0.2.47.*ok' "$T/log/syslog"
    grep -q '<133>.*nas-dhcp-helper.*r2.*拒絕' "$T/log/syslog"
    ! grep -q '<1[0-9]>\|<12[0-9]>\|<13[0-2]>' "$T/log/syslog" || false
    ! grep -q 'a;b' "$T/log/syslog"
}

@test "dhcp-helper:run 會在 LOOP_SECONDS 內持續處理新請求，並更新 .last-run" {
    sed -i 's/^LOOP_SECONDS=.*/LOOP_SECONDS=4/' "$H/helper.conf"
    runh & LPID=$!
    sleep 1.5
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.47"
    for _ in $(seq 40); do [ -e "$H/results/r1.res" ] && break; sleep 0.1; done
    [[ "$(res r1)" == *"status=ok"* ]]
    [ -e "$H/results/.last-run" ]
    wait "$LPID"; LPID=""
}

@test "dhcp-helper:NAS 的 bash 是 3.2,root 端腳本不能用 bash 4 才有的語法" {
    for f in /repo/network/nas-dhcp-helper-root.sh /repo/network/nas-dhcp-helper-install.sh; do
        [ -f "$f" ] || continue
        run grep -nE 'declare -A|local -A|typeset -A|mapfile|readarray|\$\{[A-Za-z_]+(,,|\^\^)|\|&|coproc|< <\(' "$f"
        echo "$output"
        [ "$status" -eq 1 ]
    done
}

@test "dhcp-helper:不在動態範圍的 IP 不能用 add_reserved_ip(QTS 會擋但回 0),要走 set_reserved_ips" {
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.47"
    runh
    ! grep -q add_reserved_ip "$T/log/qs" || false
    grep -q '"Device_name":"new-01","IP_address":"192.0.2.47"' "$T/nas/nm_dhcpd.conf"
}

@test "dhcp-helper:其他保留項目被改到就回 error,仍會確認檔案權限" {
    touch "$T/qs-clobber"
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.47"
    runh
    run res r1
    echo "$output"
    [[ "$output" == *"status=error"* ]]
    [[ "$output" == *"其他"* ]]
    [ "$(stat -c %a "$T/nas/nm_dhcpd.conf")" = 644 ]
    [ "$(stat -c %a "$T/nas/dhcpd_eth0.conf")" = 644 ]
    [ -z "$(ls -A "$T/cache")" ]
}

@test "dhcp-helper:暫存檔位置已經有東西(例如符號連結)就不寫" {
    ln -s /etc/passwd "$T/cache/x"
    sed -i "s#^CACHE_DIR=.*#CACHE_DIR=$T/cache/x#" "$H/helper.conf"
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.47"
    run runh
    [ ! -s "$T/log/qs" ]
    ! grep -q new-01 /etc/passwd
}

@test "dhcp-helper:鎖裡的 PID 被別的程式重用(例如停電重開)也當成殘留的鎖" {
    sleep 30 & LPID=$!
    mkdir "$H/work/lock"; echo "$LPID" > "$H/work/lock/pid"
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.47"
    runh
    [[ "$(res r1)" == *"status=ok"* ]]
    [ ! -e "$H/work/lock" ]
}

setres() { sed -i "s|^reserved_ip = \[{\"Device_name\":\"node-01\".*|reserved_ip = $1|" "$T/nas/nm_dhcpd.conf"; }

@test "dhcp-helper:reserved_ip 欄位順序不同、有空白也看得懂，衝突照樣擋" {
    setres '[ {"IP_address" : "192.0.2.21", "MAC_address": "02:00:00:00:01:01", "ifname": "eth0", "Device_name": "node-01"} , {"Device_name": "box-01", "IP_address": "192.0.2.45", "MAC_address": "02:00:00:00:01:45"} ]'
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.21"
    req r2 "add new-02 02:00:00:00:01:45 192.0.2.48"
    req r3 "add box-01 02:00:00:00:02:03 192.0.2.49"
    runh
    [ ! -s "$T/log/qs" ]
    for r in r1 r2 r3; do [[ "$(res $r)" == *"status=error"* ]]; done
    req r4 "del node-01 02:00:00:00:01:01 192.0.2.21"
    runh
    [ -s "$T/log/qs" ]
    [[ "$(res r4)" == *"status=ok"* ]]
    ! grep -q node-01 "$T/nas/nm_dhcpd.conf" || false
}

@test "dhcp-helper:reserved_ip 看不懂(跳脫字元、巢狀、名稱含特殊字元、缺欄位)就整筆拒絕" {
    local bad=(
        '[{"Device_name":"a\\u0041","IP_address":"192.0.2.21","MAC_address":"02:00:00:00:01:01","ifname":"eth0"}]'
        '[{"Device_name":"node-01","IP_address":"192.0.2.21","MAC_address":"02:00:00:00:01:01","x":{"y":1}}]'
        '[{"Device_name":"x}y","IP_address":"192.0.2.21","MAC_address":"02:00:00:00:01:01","ifname":"eth0"}]'
        '[{"Device_name":"node-01","MAC_address":"02:00:00:00:01:01","ifname":"eth0"}]'
        '[{"Device_name":"node-01","IP_address":"192.0.2.21","MAC_address":"02:00:00:00:01:01"'
        'xx'
    )
    local i=0 b
    for b in "${bad[@]}"; do
        i=$((i+1))
        mkconf
        setres "$b"
        req "b$i" "add new-01 02:00:00:00:02:01 192.0.2.47"
        runh
        [ ! -s "$T/log/qs" ] || { echo "b$i 呼叫了 qs_util:$b"; false; }
        [[ "$(res "b$i")" == *"status=error"* ]] || { echo "b$i 沒被拒絕:$b"; false; }
    done
}

@test "dhcp-helper:DHCP 沒啟用、不是 /24、動態範圍缺少或不在網段、介面設定不只一份都拒絕" {
    local cases=(
        's/^dhcp_status = .*/dhcp_status = disable/'
        's/^dhcp_mask = .*/dhcp_mask = 255.255.0.0/'
        '/^dhcp_ip_range_s/d'
        's/^dhcp_ip_range_e = .*/dhcp_ip_range_e = /'
        's/^dhcp_ip_range_s = .*/dhcp_ip_range_s = 198.51.100.150/; s/^dhcp_ip_range_e = .*/dhcp_ip_range_e = 198.51.100.249/'
        's/^dhcp_ip_range_s = .*/dhcp_ip_range_s = 192.0.2.249/; s/^dhcp_ip_range_e = .*/dhcp_ip_range_e = 192.0.2.150/'
        '$a [interface9]\ndhcp_ip_range_s = 192.0.2.10\ndhcp_ip_range_e = 192.0.2.20\nifname = eth0'
    )
    local i=0 c
    for c in "${cases[@]}"; do
        i=$((i+1))
        mkconf
        sed -i "$c" "$T/nas/nm_dhcpd.conf"
        req "c$i" "add new-01 02:00:00:00:02:01 192.0.2.47"
        runh
        [ ! -s "$T/log/qs" ] || { echo "c$i 呼叫了 qs_util:$c"; false; }
        [[ "$(res "c$i")" == *"status=error"* ]] || { echo "c$i 沒被拒絕:$c"; false; }
    done
}

@test "dhcp-helper:寫入後的權限回到呼叫前的樣子(去掉別人可寫),不會放寬" {
    chmod 600 "$T/nas/nm_dhcpd.conf"; chmod 640 "$T/nas/dhcpd_eth0.conf"
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.47"
    runh
    [[ "$(res r1)" == *"status=ok"* ]]
    [ "$(stat -c %a "$T/nas/nm_dhcpd.conf")" = 600 ]
    [ "$(stat -c %a "$T/nas/dhcpd_eth0.conf")" = 640 ]
    mkconf; chmod 666 "$T/nas/nm_dhcpd.conf" "$T/nas/dhcpd_eth0.conf"
    req r2 "add new-02 02:00:00:00:02:02 192.0.2.48"
    runh
    [[ "$(res r2)" == *"status=ok"* ]]
    [ "$(stat -c %a "$T/nas/nm_dhcpd.conf")" = 644 ]
    [ "$(stat -c %a "$T/nas/dhcpd_eth0.conf")" = 644 ]
}

@test "dhcp-helper:鎖剛建立、還沒寫 PID 時當成有人在用;很久以前的空鎖才清掉" {
    mkdir "$H/work/lock"
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.47"
    runh
    [ -e "$H/requests/r1.req" ]
    [ ! -s "$T/log/qs" ]
    touch -d '10 minutes ago' "$H/work/lock"
    runh
    [[ "$(res r1)" == *"status=ok"* ]]
    [ ! -e "$H/work/lock" ]
}

@test "dhcp-helper:ps 沒加寬輸出會截斷時仍認得 dhcpd" {
    cat > "$T/bin/ps" <<'EOF'
#!/bin/bash
l="17845 admin 14504 S N /usr/local/sbin/dhcpd -cf $T/nas/dhcpd_eth0.conf -lf /var/state/dhcp/dhcpd_eth0.leases"
case "$1" in w|ww) echo "$l" ;; *) echo "${l:0:60}" ;; esac
EOF
    chmod 755 "$T/bin/ps"
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.47"
    runh
    [[ "$(res r1)" == *"status=ok"* ]]
}

@test "dhcp-helper:用 PID 檔與 /proc 的完整命令列確認 dhcpd" {
    printf '#!/bin/bash\nexit 0\n' > "$T/bin/ps"
    for p in 100 101 102; do mkdir -p "$T/proc/$p"; printf '/usr/local/sbin/dhcpd\0-cf\0%s\0-lf\0/x\0' "$T/nas/dhcpd_eth0.conf" > "$T/proc/$p/cmdline"; done
    echo "PROC_DIR=$T/proc" >> "$H/helper.conf"
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.47"
    runh
    [[ "$(res r1)" == *"status=ok"* ]]
}

@test "dhcp-helper:已經有一樣的保留也要確認 dhcpd 設定與狀態才回 ok" {
    touch "$T/dhcpd-down"
    req r1 "add box-01 02:00:00:00:01:45 192.0.2.45"
    runh
    [[ "$(res r1)" == *"status=error"* ]]
    rm "$T/dhcpd-down"
    sed -i '/#dev_name "box-01"/,/^}/d; /^host 192.0.2.45 {/d' "$T/nas/dhcpd_eth0.conf"
    req r2 "add box-01 02:00:00:00:01:45 192.0.2.45"
    runh
    [[ "$(res r2)" == *"status=error"* ]]
    mkconf; touch "$T/dhcpd-down"
    req r3 "del gone-01 02:00:00:00:09:09 192.0.2.99"
    runh
    [[ "$(res r3)" == *"status=error"* ]]
    [ ! -s "$T/log/qs" ]
}

@test "dhcp-helper:同時有完全相同與部分衝突的保留時要拒絕，不能當成已存在" {
    setres '[{"Device_name":"box-01","IP_address":"192.0.2.45","MAC_address":"02:00:00:00:01:45","ifname":"eth0"},{"Device_name":"dup-01","IP_address":"192.0.2.45","MAC_address":"02:00:00:00:03:45","ifname":"eth0"}]'
    req r1 "add box-01 02:00:00:00:01:45 192.0.2.45"
    req r2 "del box-01 02:00:00:00:01:45 192.0.2.45"
    runh
    [[ "$(res r1)" == *"status=error"* ]]
    [[ "$(res r2)" == *"status=error"* ]]
    [ ! -s "$T/log/qs" ]
}

@test "dhcp-helper:寫入前沒有 dhcpd 設定檔、QTS 寫成 666 時也修正成 644 並確認" {
    rm -f "$T/nas/dhcpd_eth0.conf"
    echo 666 > "$T/qs-mode"
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.47"
    runh
    [[ "$(res r1)" == *"perm=checked"* ]]
    [ "$(stat -c %a "$T/nas/dhcpd_eth0.conf")" = 644 ]
    [ "$(stat -c %a "$T/nas/nm_dhcpd.conf")" = 644 ]
}

@test "dhcp-helper:寫入後被中斷也會把設定檔權限修好" {
    chmod 666 "$T/nas/nm_dhcpd.conf" "$T/nas/dhcpd_eth0.conf"
    echo 666 > "$T/qs-mode"
    touch "$T/qs-term"
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.47"
    run runh
    [ "$(stat -c %a "$T/nas/nm_dhcpd.conf")" = 644 ]
    [ "$(stat -c %a "$T/nas/dhcpd_eth0.conf")" = 644 ]
}

@test "dhcp-helper:設定檔別人可寫時先停下，不讀裡面的內容" {
    echo 'BAD LINE' >> "$H/helper.conf"
    chmod 666 "$H/helper.conf"
    run runh
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"可寫"* ]]
    [[ "$output" != *"格式不對"* ]]
}

@test "dhcp-helper:上層資料夾、腳本本身、requests 別人可寫都不執行" {
    req r1 "add new-01 02:00:00:00:02:01 192.0.2.47"
    chmod 777 "$T"
    run runh
    [ "$status" -ne 0 ]
    chmod 755 "$T"
    chmod 777 "$H/requests"
    run runh
    [ "$status" -ne 0 ]
    chmod 700 "$H/requests"
    cp /repo/network/nas-dhcp-helper-root.sh "$H/nas-dhcp-helper-root.sh"
    chmod 666 "$H/nas-dhcp-helper-root.sh"
    run bash "$H/nas-dhcp-helper-root.sh" --conf "$H/helper.conf" run
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/qs" ]
    chmod 644 "$H/nas-dhcp-helper-root.sh"
    run bash "$H/nas-dhcp-helper-root.sh" --conf "$H/helper.conf" run
    [ "$status" -eq 0 ]
    [[ "$(res r1)" == *"status=ok"* ]]
}

lease_fixture() {
    mkconf
    sed -i '/^range /a option domain-name-servers 192.0.2.2,192.0.2.3;' "$T/nas/dhcpd_eth0.conf"
    cat >> "$T/nas/nm_dhcpd.conf" <<'CFG'
max_lease_time = 3600
DNS_secondary = 192.0.2.3
next_server = 192.0.2.8
file_name = boot/start_1.img
domain_name = example.net
netbios_name_servers = 192.0.2.9
CFG
}

@test "租期只改秒數，備份、恢復權限並接受上下限與單一 DNS" {
    lease_fixture
    echo 666 > "$T/qs-mode"
    req low 'lease 600'
    runh
    [[ "$(res low)" == *status=ok* ]]
    grep -Fq -- '-A edit -I eth0 --max_lease_time 600' "$T/log/qs"
    grep -Fq -- '--domain_name_servers 192.0.2.2,192.0.2.3' "$T/log/qs"
    grep -q 'max_lease_time = 3600' "$H"/work/backup-*/nm_dhcpd.conf
    [ "$(find "$H/work" -type f -perm 600 | wc -l)" = 2 ]
    [ "$(stat -c %a "$T/nas/"*.conf | xargs)" = '644 644' ]
    req same 'lease 600'
    runh
    [[ "$(res same)" == *status=ok*沒有變更* ]]
    [ "$(wc -l < "$T/log/qs")" = 1 ]
    sed -i 's/^DNS_secondary.*/DNS_secondary =/' "$T/nas/nm_dhcpd.conf"
    sed -i '/^option domain-name-servers/s/,192.0.2.3//' "$T/nas/dhcpd_eth0.conf"
    req high 'lease 604800'
    runh
    [[ "$(res high)" == *status=ok* ]]
    grep -q -- '--domain_name_servers 192.0.2.2 ' "$T/log/qs"
    [ "$(grep -Ec '^(default|max)-lease-time 604800;' "$T/nas/dhcpd_eth0.conf")" = 2 ]
}

@test "租期先寫入、host 區塊稍後才寫入仍會成功" {
    lease_fixture
    sed -i 's/^exec python3/python3/' "$T/bin/qs_util"
    cat >> "$T/bin/qs_util" <<'EOF'
conf="$T/nas/dhcpd_eth0.conf"
sed -n '/^host /,$p' "$conf" > "$T/hosts"
sed -i '/^host /,$d' "$conf"
EOF
    sleep() {
        cat "$T/hosts" >> "$T/nas/dhcpd_eth0.conf"
    }
    export -f sleep
    req delayed 'lease 600'
    runh
    [[ "$(res delayed)" == *status=ok* ]]
    grep -q '^host ' "$T/nas/dhcpd_eth0.conf"
}

@test "拒絕租期格式、範圍與不安全的現有設定" {
    lease_fixture
    for n in 599 604801 0600 '600 ' '600;id' '600 0' $'600\n'; do
        req bad "lease $n"
        runh
        [[ "$(res bad)" == *status=error* ]]
    done
    for field in file_name domain_name DNS_secondary next_server option_routers netbios_name_servers; do
        lease_fixture
        sed -i "s|^$field .*|$field = bad;id|" "$T/nas/nm_dhcpd.conf"
        req unsafe 'lease 600'
        runh
        [[ "$(res unsafe)" == *status=error*"$field"* ]]
    done
    [ ! -s "$T/log/qs" ]
}

@test "租期寫入失敗、讀回不符、保留遭刪或程序停止均回報錯誤" {
    for mode in qs-fail qs-noop qs-clobber dhcpd-down; do
        lease_fixture
        touch "$T/$mode"
        req fail 'lease 7200'
        runh
        [[ "$(res fail)" == *status=error* ]]
        rm "$T/$mode"
    done
    [ "$(wc -l < "$T/log/qs")" = 4 ]
}

@test "租期備份每次執行只清除超過三十天且內容合法的目錄" {
    old="$H/work/backup-20260101-123456-a1B2c3"
    new="$H/work/backup-20260101-123456-a1B2c4"
    bad="$H/work/backup-20260101-123456-a1B2c5"
    mkdir "$old" "$new" "$bad"
    cp "$T/nas/"*.conf "$old/"
    touch "$bad/.other" "$bad/nm_dhcpd.conf"
    touch -d '721 hours ago' "$old" "$bad"
    runh
    [ ! -e "$old" ]
    [ -d "$new" ]
    [ -f "$bad/nm_dhcpd.conf" ]
}

@test "租期讀回拒絕僅在 dhcpd 設定中變動的範圍、閘道、DNS 或保留內容" {
    local round=0
    for change in '/^range /s/150/151/' '/^range /a option routers 192.0.2.4;' '/^option domain-name-servers/s/2.3;/2.5;/' '/^hardware ethernet/s/01:01/01:02/'; do
        lease_fixture
        sed -i "$change" "$T/nas/dhcpd_eth0.conf"
        ((++round))
        req "drift$round" 'lease 600'
        runh
        [[ "$(res "drift$round")" == *status=error*"其他 DHCP 設定或保留被改到"* ]]
    done
}

@test "租期拒絕以連字號開頭的檔名或網域，以及只有次要 DNS 的設定" {
    for field in file_name domain_name DNS_primary; do
        lease_fixture
        value=-bad
        [ "$field" != DNS_primary ] || value=
        sed -i "s|^$field .*|$field = $value|" "$T/nas/nm_dhcpd.conf"
        req invalid 'lease 600'
        runh
        [[ "$(res invalid)" == *status=error*"$field"* ]]
    done
    [ ! -s "$T/log/qs" ]
}

@test "自訂 dhcpd 設定檔名仍以安裝和清理流程接受的檔名備份" {
    lease_fixture
    mv "$T/nas/dhcpd_eth0.conf" "$T/nas/custom.conf"
    sed -i 's/dhcpd_eth0.conf/custom.conf/' "$H/helper.conf" "$T/bin/ps"
    ln "$T/nas/custom.conf" "$T/nas/dhcpd_eth0.conf"
    cp "$T/nas/custom.conf" "$T/original"
    req custom 'lease 600'
    runh
    [[ "$(res custom)" == *status=ok* ]]
    cmp "$T/original" "$H"/work/backup-*/dhcpd_eth0.conf
    [ "$(find "$H/work" -name custom.conf | wc -l)" = 0 ]
}

@test "假 qs_util 用單引號包裝參數，未配對的單引號會使解析失敗" {
    run "$T/bin/qs_util" -M dhcp -A add_reserved_ip -I eth0 --device_name "node'01" \
        --reserved_ip 192.0.2.151 --reserved_mac 02:00:00:00:01:51
    [ "$status" -ne 0 ]
    [ "$(cat "$T/nas/eth0.pid")" = 100 ]
}
