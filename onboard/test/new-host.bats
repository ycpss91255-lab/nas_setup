#!/usr/bin/env bats

load helper

setup() {
    common_setup
    R="$T/repo"; export ONBOARD_ROOT="$R"
    export MH_LOG_DIR="$T/mh"
    mkdir -p "$R/network" "$R/ldap" "$R/onboard" "$R/syslog" "$R/desktop" "$R/monitor/client"
    ln -s /repo/multi-host "$R/multi-host"
    mkdir -p "$R/tools"; cp /repo/tools/images-common.sh "$R/tools/"
    printf '#!/bin/bash\necho "add-host $*" >> %s/log/steps\n' "$T" > "$R/network/add-host.sh"
    cat > "$R/ldap/nas-nfs-access.sh" <<'STUB'
#!/bin/bash
echo "$*" >> "$T/log/nfs"
args="$*"
args="${args// --password-file $T\/default.pw/}"
echo "nfs ${args// --user nasowner --no-user-prompt/}" >> "$T/log/steps"
STUB
    cat > "$R/onboard/onboard.sh" <<'STUB'
#!/bin/bash
if [ "$1" = info ]; then exec bash /repo/onboard/onboard.sh "$@"; fi
echo "onboard $*" >> "$T/log/steps"
if env | grep -q s3cret; then touch "$T/log/leak"; fi
args=" $* "
host=${args#* --host }
host=${host%% *}
if [ -f "$T/onboard-hook" ]; then source "$T/onboard-hook"; fi
while read -r m rc; do
    [[ "$args" == *" $m "* ]] || continue
    if [[ "$args" == *" --until monitor "* && "$rc" =~ ^[24]$ ]]; then continue; fi
    exit "$rc"
done < "$T/onboard-rc"
exit 0
STUB
    mkdir -p "$R/monitor/zabbix"
    cat > "$R/monitor/zabbix/add-node.sh" <<'STUB'
#!/bin/bash
echo "$*" >> "$T/log/zabbix"
if [ -f "$T/log/steps" ]; then
    grep -c '^onboard ' "$T/log/steps" > "$T/log/before-zabbix"
fi
exit "${ZABBIX_RC:-0}"
STUB
    : > "$T/onboard-rc"
    ssh-keygen -q -t ed25519 -N '' -f "$T/key"
    export XDG_RUNTIME_DIR="$T/runtime"
    mkdir -m 700 "$XDG_RUNTIME_DIR"
    echo sample > "$T/default.pw"
    chmod 600 "$T/default.pw"
    fp="$(ssh-keygen -lf "$T/key.pub" | awk '{print $2}')"
    for n in box-01 box-02; do echo "ip.lab.$n $(cut -d' ' -f1,2 "$T/key.pub")"; done > "$T/kh"
    stub ssh-keyscan 'echo "${!#} $(cut -d" " -f1,2 "$T/key.pub")"'
    base=(bash /repo/onboard/new-host.sh --config "$T/onboard.conf" --add-host-config "$T/add-host.conf" --renew-wait 2)
    pair=(box-01 02:00:00:00:00:01 box-02 02:00:00:00:00:02)
    one=(--class gpu box-01 02:00:00:00:00:01)
    cat > "$T/onboard.conf" <<CONF
NAS=192.0.2.10
LDAP_DOMAIN=example.org
SCAN_USER=reader
SUBNET=192.0.2.0/24
ADMIN_USER=opsadmin
ADMIN_PUBKEY=$T/key.pub
PERSONAL=homes:nas-home
SHARED=lab-share:nas-lab-share
NAS_NFS_ADMIN=nasadmin
LDAP_CHECK_USER=alice
CLASS_gpu_ALLOW=grp-a
CLASS_gpu_SUDO=grp-a
CLASS_gpu_DOCKER=skip
CLASS_gpu_SKIP=docker
CLASS_bare_ALLOW=grp-a
CLASS_bare_SUDO=grp-a
CLASS_bare_PERSONAL=none
CLASS_bare_SHARED=none
CONF
    cat > "$T/add-host.conf" <<CONF
NAS_SSH=nas.lab
DHCP_MODE=helper
DHCP_IF=eth0
DNS_SERVER=192.0.2.2
DOMAIN=lab.example
HOSTS_PREFIX=ip.lab
SSH_PREFIX=lab
NAS_USER=nasowner
CONF
    printf '192.0.2.45 ip.lab.box-01\n192.0.2.46 ip.lab.box-02\n' > "$T/hosts"
    printf '192.0.2.45 box-01.lab.example\n192.0.2.46 box-02.lab.example\n' > "$T/nas-dns"
    printf '02:00:00:00:00:01\n' > "$T/mac.192.0.2.45"
    printf '02:00:00:00:00:02\n' > "$T/mac.192.0.2.46"
    touch "$T/up.192.0.2.45" "$T/up.192.0.2.46"
    printf '"/share/D/homes" 10.0.0.9(rw)\n"/share/D/lab-share" 10.0.0.9(rw)\n' > "$T/exports"
    : > "$T/leases"
    cat > "$T/bin/ssh" <<STUB
#!/bin/bash
echo "ssh \$*" >> $T/log/calls
a="\$*"
case "\$a" in
    "-G "*) n="\${!#}"; echo "hostname \$n"; echo "hostkeyalias ip.lab.\$n"; echo "userknownhostsfile $T/kh"; exit 0 ;;
    *"/etc/exports"*) cat $T/exports; exit 0 ;;
    *".leases"*) cat $T/leases; exit 0 ;;
    *"command -v docker"*) [ -f $T/nodocker ] && exit 1; echo /usr/bin/docker; exit 0 ;;
esac
exit 0
STUB
    cat > "$T/bin/ip" <<STUB
#!/bin/bash
echo "ip \$*" >> $T/log/calls
[ "\$1" = neigh ] || exit 0
i="\${!#}"; m="\$(cat $T/mac.\$i 2>/dev/null)"; st="\$(cat $T/state.\$i 2>/dev/null || echo REACHABLE)"
if [ -n "\$m" ] && [ -f $T/up.\$i ]; then echo "\$i dev eth0 lladdr \$m \$st"; fi
exit 0
STUB
    cat > "$T/bin/ping" <<STUB
#!/bin/bash
[ ! -f $T/noping.\${!#} ] && [ -f $T/up.\${!#} ]
STUB
    cat > "$T/bin/dig" <<STUB
#!/bin/bash
[[ " \$* " == *" @192.0.2.2 "* ]] || exit 9
for n in "\$@"; do awk -v n="\$n" '\$2==n{print \$1}' $T/nas-dns; done
STUB
    cat > "$T/bin/getent" <<STUB
#!/bin/bash
awk -v n="\$2" '\$2==n{print \$1"  "\$2; f=1} END{exit !f}' $T/hosts
STUB
    chmod +x "$T/bin/"*
    setup_done
}
teardown() { common_teardown; }

nh_args() {
    cmd=("${base[@]}")
    local opt
    for opt in admin bind nas login; do
        if [ "$opt" = login ]; then
            [[ " $* " == *" --login "* ]] || continue
            [[ " $* " != *" --from "* || " $* " == *" --from admin "* ]] || continue
        fi
        [[ " $* " == *" --$opt-pw-file "* ]] || cmd+=("--$opt-pw-file" "$T/default.pw")
    done
    [[ " $* " == *" --nas-user "* ]] || cmd+=(--nas-user nasowner)
    [[ " $* " == *" --reboot "* ]] || cmd+=(--reboot manual)
    cmd+=("$@")
}
nh() { nh_args "$@"; setsid -w "${cmd[@]}"; }
two() { nh --class gpu --yes "$@" "${pair[@]}"; }
three() {
    echo "ip.lab.box-03 $(cut -d' ' -f1,2 "$T/key.pub")" >> "$T/kh"
    echo '192.0.2.47 box-03.lab.example' >> "$T/nas-dns"
    echo '192.0.2.47 ip.lab.box-03' >> "$T/hosts"
    echo '02:00:00:00:00:03' > "$T/mac.192.0.2.47"
    touch "$T/up.192.0.2.47"
    nh --class gpu --yes "$@" "${pair[@]}" box-03 02:00:00:00:00:03
}
steps() { cat "$T/log/steps" 2>/dev/null || true; }
kinds() { awk '{print $1}' "$T/log/steps" | tr '\n' ' '; }

@test "new-host:--help 是中文說明,結束碼 0" {
    run bash /repo/onboard/new-host.sh --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"新主機上線"* ]]
    [[ "$output" == *"--from"* ]]
    [[ "$output" == *"--jobs"* ]]
    [[ "$output" == *"3. onboard"*"folders engine rootless docker dockergc syslog hostaudit servermode noise sshdlog mdns monitor"*"--from STEP"*"folders engine rootless docker dockergc syslog hostaudit servermode noise sshdlog mdns monitor"* ]]
}

@test "new-host:兩台共用一次 add-host 與 NFS，第一段同時執行，自動重開依序執行" {
    cat > "$T/onboard-hook" <<'HOOK'
if [[ "$args" == *" --until monitor "* ]]; then
    touch "$T/ready.$host"
    for i in {1..100}; do
        if [[ -e "$T/ready.box-01" && -e "$T/ready.box-02" ]]; then return 0; fi
        sleep 0.05
    done
    exit 1
fi
[[ "$args" == *" --from reboot "* ]] || exit 1
echo "開始 $host" >> "$T/log/reboot"
sleep 0.3
echo "結束 $host" >> "$T/log/reboot"
HOOK
    run two --reboot auto
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(kinds)" = "add-host nfs onboard onboard onboard onboard " ]
    grep -q "^add-host add box-01 02:00:00:00:00:01 box-02 02:00:00:00:00:02 --config $T/add-host.conf --yes$" "$T/log/steps"
    for n in box-01 box-02; do
        sed -n '3,4p' "$T/log/steps" | grep -F -- "--host $n --class gpu --name $n --no-nfs-allow --one-session" | grep -q -- '--until monitor'
        sed -n '5,6p' "$T/log/steps" | grep -F -- "--host $n " | grep -q -- '--from reboot'
    done
    [ "$(cat "$T/log/reboot")" = $'開始 box-01\n結束 box-01\n開始 box-02\n結束 box-02' ]
}

@test "new-host:單台不做登入預檢，sudo 只在 onboard 的單一 session" {
    rm "$T/up.192.0.2.45"
    printf '02:00:00:00:00:01\n' > "$T/mac.192.0.2.160"; touch "$T/up.192.0.2.160"
    printf 'lease 192.0.2.160 {\n  binding state active;\n  hardware ethernet 02:00:00:00:00:01;\n}\n' > "$T/leases"
    run nh --class gpu --yes --login installer box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    ! grep -q 'sudo' "$T/log/calls" || false
    [ ! -d "$MH_LOG_DIR" ]
    ! grep -q 'ssh -t' "$T/log/calls" || false
    [ "$(grep -c '^onboard ' "$T/log/steps")" -eq 1 ]
}

@test "new-host:NFS 只登入一次,兩台的 IP 放在同一次,帳號預設用 add-host 設定檔" {
    run two
    [ "$status" -eq 0 ]
    [ "$(grep -c '^nfs ' "$T/log/steps")" -eq 1 ]
    grep -q "^nfs add --config $T/add-host.conf --share homes,lab-share --ip 192.0.2.45 --ip 192.0.2.46 --yes$" "$T/log/steps"
}

@test "new-host:onboard 一律帶 --no-nfs-allow,設定檔有 NAS_NFS_ADMIN 也不會再登入" {
    run two
    [ "$status" -eq 0 ]
    [ "$(grep -c '^onboard ' "$T/log/steps")" -eq "$(grep -c -- '--no-nfs-allow' "$T/log/steps")" ]
}

@test "new-host:NAS 的 NFS 名單已經有這些 IP 時不登入" {
    printf '"/share/D/homes" 192.0.2.45(rw) 192.0.2.46(rw)\n"/share/D/lab-share" 192.0.2.46(rw) 192.0.2.45(rw)\n' > "$T/exports"
    run two
    echo "$output"
    [ "$status" -eq 0 ]
    ! grep -q '^nfs ' "$T/log/steps" || false
    [[ "$output" == *"NFS"*"已經"* ]]
}

@test "new-host:NFS 只加缺的 IP,IP 前綴相同不算有" {
    printf '"/share/D/homes" 192.0.2.45(rw) 192.0.2.460(rw)\n"/share/D/lab-share" 192.0.2.45(rw)\n' > "$T/exports"
    run two
    [ "$status" -eq 0 ]
    grep -q -- '^nfs add .* --ip 192.0.2.46 --yes$' "$T/log/steps"
    ! grep -q -- '--ip 192.0.2.45' "$T/log/steps"
}

@test "new-host:類別不掛 NAS 資料夾時不做 NFS" {
    run nh --class bare --yes box-01 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    ! grep -q '^nfs ' "$T/log/steps"
}

@test "new-host:--merge-to-ldap 帶給 onboard" {
    run two --merge-to-ldap alice
    [ "$status" -eq 0 ]
    sed -n 3p "$T/log/steps" | grep -q -- '--merge-to-ldap alice'
}

@test "new-host:--login 帶給 onboard" {
    run two --login installer
    [ "$status" -eq 0 ]
    sed -n 3p "$T/log/steps" | grep -q -- '--login installer'
}

@test "new-host:--from 在 admin 之後時不再用安裝帳號登入" {
    run two --login installer --from ldap
    echo "$output"
    [ "$status" -eq 0 ]
    ! grep -- '--from ldap' "$T/log/steps" | grep -q -- '--login' || false
    grep -q -- '--from ldap' "$T/log/steps"
    run two --login installer --from admin
    grep -q -- '--login installer' "$T/log/steps"
}

@test "new-host:--from nfs 跳過 add-host" {
    run two --from nfs
    [ "$status" -eq 0 ]
    [ "$(kinds)" = "nfs onboard onboard onboard onboard " ]
}

@test "new-host:--from syslog 只做 onboard 的那一步之後,不做 NFS" {
    run two --from syslog
    [ "$status" -eq 0 ]
    [ "$(kinds)" = "onboard onboard onboard onboard " ]
    grep -q -- '--from syslog' "$T/log/steps"
}

@test "new-host:--from admin 從 admin 開始" {
    run two --from admin
    [ "$status" -eq 0 ]
    [ "$(kinds)" = "onboard onboard onboard onboard " ]
    sed -n 1p "$T/log/steps" | grep -q -- '--from admin'
}

@test "new-host:不認得的 --from 時停止,什麼都不做" {
    run two --from nope
    [ "$status" -ne 0 ]
    [[ "$output" == *"不認得的步驟"* ]]
    [ ! -s "$T/log/steps" ]
}

@test "new-host:第一段失敗沒有步驟記錄時從起點接續，另一台照做" {
    echo "box-01 1" > "$T/onboard-rc"
    run two
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(kinds)" = "add-host nfs onboard onboard onboard " ]
    grep -q -- '--host box-02 .*--from reboot' "$T/log/steps"
    [[ "$output" == *"--from hostname"* ]]
}

@test "new-host:多台時不建議直接用 onboard 停下的那一步接著做" {
    echo "box-02 1" > "$T/onboard-rc"
    run two
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" != *"也可以直接給 --from"* ]]
    run nh --class gpu --yes box-02 02:00:00:00:00:02
    [[ "$output" == *"也可以直接給 --from"* ]]
}

@test "new-host:驗證有 NG 時結束碼 2,不說全部完成" {
    printf 'box-01 2\nbox-02 2\n' > "$T/onboard-rc"
    run two
    echo "$output"
    [ "$status" -eq 2 ]
    [[ "$output" != *"全部完成"* ]]
    [[ "$output" == *"NG"* ]]
}

@test "new-host:類別跳過 verify 時不說驗證 0 個 NG" {
    sed -i 's/^CLASS_bare_SHARED=none$/CLASS_bare_SHARED=none\nCLASS_bare_SKIP=verify/' "$T/onboard.conf"
    run nh --class bare --yes box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" != *"0 個 NG"* ]]
}

@test "new-host:主機還沒拿到保留 IP 時,從 NAS 租約找現在的 IP,交給 onboard 在同一個 session 續租" {
    rm "$T/up.192.0.2.45"
    printf '02:00:00:00:00:01\n' > "$T/mac.192.0.2.160"; touch "$T/up.192.0.2.160"
    printf 'lease 192.0.2.160 {\n  binding state active;\n  hardware ethernet 02:00:00:00:00:01;\n}\n' > "$T/leases"
    run nh --class gpu --yes --login installer box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q -- '--connect-ip 192.0.2.160 --host-key-alias ip.lab.box-01 --renew-to 192.0.2.45 --renew-mac 02:00:00:00:00:01 --renew-wait 2' "$T/log/steps"
}

@test "new-host:已經在保留 IP 上時不續租" {
    run two
    [ "$status" -eq 0 ]
    ! grep -q -- '--renew-to' "$T/log/steps"
}

@test "new-host:ping 不通而 neighbor 只是 STALE 時不算已經在保留 IP" {
    touch "$T/noping.192.0.2.45"; echo STALE > "$T/state.192.0.2.45"
    printf '02:00:00:00:00:01\n' > "$T/mac.192.0.2.160"; touch "$T/up.192.0.2.160"
    printf 'lease 192.0.2.160 {\n  binding state active;\n  hardware ethernet 02:00:00:00:00:01;\n}\n' > "$T/leases"
    run nh --class gpu --yes box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q -- '--renew-to 192.0.2.45' "$T/log/steps"
}

@test "new-host:擋 ping 但 ARP 確認 REACHABLE 時算已經在保留 IP" {
    touch "$T/noping.192.0.2.45"
    run nh --class gpu --yes box-01 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    ! grep -q -- '--renew-to' "$T/log/steps"
}

@test "new-host:租約取每個 IP 最後一筆,已釋放的不用" {
    rm "$T/up.192.0.2.45"
    printf '02:00:00:00:00:01\n' > "$T/mac.192.0.2.160"; touch "$T/up.192.0.2.160"
    cat > "$T/leases" <<L
lease 192.0.2.160 {
  binding state active;
  hardware ethernet 02:00:00:00:00:01;
}
lease 192.0.2.161 {
  binding state active;
  hardware ethernet 02:00:00:00:00:01;
}
lease 192.0.2.161 {
  binding state free;
  hardware ethernet 02:00:00:00:00:01;
}
L
    run nh --class gpu --yes box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q -- '--connect-ip 192.0.2.160 ' "$T/log/steps"
}

@test "new-host:現在的 IP 上不是這台的 MAC 時停止,不登入主機" {
    rm "$T/up.192.0.2.45"
    printf '02:00:00:00:00:99\n' > "$T/mac.192.0.2.160"; touch "$T/up.192.0.2.160"
    printf 'lease 192.0.2.160 {\n  binding state active;\n  hardware ethernet 02:00:00:00:00:01;\n}\n' > "$T/leases"
    run nh --class gpu --yes box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -ne 0 ]
    ! grep -q '^onboard ' "$T/log/steps"
}

@test "new-host:租約找不到時用 --current-ip" {
    rm "$T/up.192.0.2.45"
    printf '02:00:00:00:00:01\n' > "$T/mac.192.0.2.170"; touch "$T/up.192.0.2.170"
    run nh --class gpu --yes --current-ip box-01=192.0.2.170 box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q -- '--connect-ip 192.0.2.170 ' "$T/log/steps"
}

@test "new-host:租約找不到也沒有 --current-ip 時停止並說明" {
    rm "$T/up.192.0.2.45"
    run nh --class gpu --yes box-01 02:00:00:00:00:01
    [ "$status" -ne 0 ]
    [[ "$output" == *"--current-ip"* ]]
    ! grep -q '^onboard ' "$T/log/steps"
}

@test "new-host:DHCP_MODE=api 會多一次 NAS 登入,停止" {
    sed -i 's/DHCP_MODE=helper/DHCP_MODE=api/' "$T/add-host.conf"
    run two
    [ "$status" -ne 0 ]
    [[ "$output" == *"DHCP_MODE"* ]]
    [ ! -s "$T/log/steps" ]
}

@test "new-host:onboard 在 rootless 前檢查 docker,沒有就結束碼 3 並說明 --from rootless" {
    echo "box-01 3" > "$T/onboard-rc"
    run nh --class gpu --yes box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 3 ]
    grep -q -- '--stop-without-docker' "$T/log/steps"
    [[ "$output" == *"--from rootless"* ]]
}

@test "new-host:類別跳過 rootless 時,收到結束碼 3 就提示 --from monitor" {
    sed -i 's/^CLASS_gpu_SKIP=docker$/CLASS_gpu_SKIP=docker,rootless/' "$T/onboard.conf"
    echo "box-01 3" > "$T/onboard-rc"
    run nh --class gpu --yes box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 3 ]
    grep -q -- '--stop-without-docker' "$T/log/steps"
    [[ "$output" == *"--from monitor"* ]]
}

@test "new-host:類別 ROOTLESS=no 時,結束碼 3 提示 --from monitor,不提示 --from rootless" {
    echo "CLASS_gpu_ROOTLESS=no" >> "$T/onboard.conf"
    echo "box-01 3" > "$T/onboard-rc"
    run nh --class gpu --yes box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$output" == *"--from monitor"* ]]
    ! grep -q -- '--from rootless' <<< "$output" || false
}

@test "new-host:類別 ROOTLESS=no 而且跳過 monitor 時,不帶 --stop-without-docker" {
    echo "CLASS_gpu_ROOTLESS=no" >> "$T/onboard.conf"
    sed -i 's/^CLASS_gpu_SKIP=docker$/CLASS_gpu_SKIP=docker,monitor/' "$T/onboard.conf"
    run nh --class gpu --yes box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^onboard ' "$T/log/steps"
    ! grep -q -- '--stop-without-docker' "$T/log/steps" || false
}

@test "new-host:類別跳過 rootless 和 monitor 時,不帶 --stop-without-docker" {
    sed -i 's/^CLASS_gpu_SKIP=docker$/CLASS_gpu_SKIP=docker,rootless,monitor/' "$T/onboard.conf"
    run nh --class gpu --yes box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^onboard ' "$T/log/steps"
    ! grep -q -- '--stop-without-docker' "$T/log/steps" || false
}

@test "new-host:類別跳過 monitor 但沒跳過 rootless 時,仍帶 --stop-without-docker,結束碼 3 提示 --from rootless" {
    sed -i 's/^CLASS_gpu_SKIP=docker$/CLASS_gpu_SKIP=docker,monitor/' "$T/onboard.conf"
    echo "box-01 3" > "$T/onboard-rc"
    run nh --class gpu --yes box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 3 ]
    grep -q -- '--stop-without-docker' "$T/log/steps"
    [[ "$output" == *"--from rootless"* ]]
}

@test "new-host:--from syslog 續跑時 rootless 不在範圍內,結束碼 3 提示 --from monitor" {
    echo "box-01 3" > "$T/onboard-rc"
    run two --from syslog
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$output" == *"--from monitor"* ]]
    ! grep -q -- '--from rootless' <<< "$output" || false
}

@test "new-host:--dry-run 不改東西、不登入 NAS、不登入主機" {
    printf '"/share/D/homes" 192.0.2.45(rw)\n"/share/D/lab-share" 192.0.2.45(rw)\n' > "$T/exports"
    run nh --class gpu --dry-run box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(kinds)" = "add-host " ]
    grep -q -- '^add-host add box-01 02:00:00:00:00:01 --config .* --dry-run$' "$T/log/steps"
    ! grep -q 'sudo' "$T/log/calls" || false
    ! grep -q 'ssh -t' "$T/log/calls" || false
    ! grep -q '^ssh .*box-01' "$T/log/calls" || false
    [[ "$output" == *"--from verify"* ]]
}

@test "new-host:--dry-run 還有要做的步驟時結束碼 1" {
    printf '"/share/D/homes" 192.0.2.45(rw)\n"/share/D/lab-share" 10.0.0.9(rw)\n' > "$T/exports"
    run nh --class gpu --dry-run box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 1 ]
    ! grep -q '^nfs ' "$T/log/steps" || false
    [[ "$output" == *"lab-share"*"192.0.2.45"* ]]
}

@test "new-host:--dry-run 的 add-host 檢查失敗時結束碼不是 0" {
    printf '"/share/D/homes" 192.0.2.45(rw)\n"/share/D/lab-share" 192.0.2.45(rw)\n' > "$T/exports"
    printf '#!/bin/bash\necho "add-host $*" >> %s/log/steps\nexit 5\n' "$T" > "$R/network/add-host.sh"
    run nh --class gpu --dry-run box-01 02:00:00:00:00:01
    [ "$status" -ne 0 ]
}

@test "new-host:密碼檔放在 repo 裡時停止" {
    printf 'x\n' > "$R/nas.secret"; chmod 600 "$R/nas.secret"
    run nh --class gpu --yes --nas-pw-file "$R/nas.secret" box-01 02:00:00:00:00:01
    [ "$status" -ne 0 ]
    [[ "$output" == *"repo"* ]]
    run nh --class gpu --yes --bind-pw-file "$R/nas.secret" box-01 02:00:00:00:00:01
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/steps" ]
}

@test "new-host:沒有 --yes 也沒有終端機時不做任何事" {
    run nh --class gpu box-01 02:00:00:00:00:01 < /dev/null
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/steps" ]
}

@test "new-host:MAC 或名稱不對時停止" {
    run nh --class gpu --yes box-01 zz:00
    [ "$status" -ne 0 ]
    run nh --class gpu --yes Box_01 02:00:00:00:00:01
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/steps" ]
}

@test "onboard:--no-nfs-allow 時不呼叫 nas-nfs-access" {
    mkdir -p "$R/ldap"
    printf '#!/bin/bash\necho "nfs-real $*" >> %s/log/steps\n' "$T" > "$R/ldap/nas-nfs-access.sh"
    stub ssh 'for a; do case "$a" in *boot_id*) echo 00000000-0000-4000-8000-000000000001 ;; *SSH_CONNECTION*) echo 192.0.2.45 ;; *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host box-01 --class gpu --name box-01 --skip verify,monitor --no-nfs-allow
    echo "$output"
    [ "$status" -eq 0 ]
    ! grep -q '^nfs-real' "$T/log/steps"
}

@test "onboard info:列出步驟、資料夾、管理帳號、跳過的步驟" {
    run bash /repo/onboard/new-host.sh --help
    [ "$status" = 0 ]
    [ "$(grep -c "timesync apthold uid" <<< "$output")" = 2 ]
    [ "$(grep -c "ldap desktop homes" <<< "$output")" = 2 ]
    [ "$(grep -c "syslog hostaudit servermode noise sshdlog mdns monitor" <<< "$output")" = 2 ]
    run bash /repo/onboard/onboard.sh info --config "$T/onboard.conf" --class gpu
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'steps hostname admin tailscale timesync apthold uid ldapca ldap desktop homes sessionkey language folders engine rootless docker dockergc syslog hostaudit servermode noise sshdlog mdns monitor reboot gpu-exporter cleanup verify' <<< "$output"
    grep -qx 'shares homes,lab-share' <<< "$output"
    grep -qx 'admin opsadmin' <<< "$output"
    grep -qx 'skip docker' <<< "$output"
    grep -qx 'rootless yes' <<< "$output"
    grep -qx 'docker skip' <<< "$output"
    run bash /repo/onboard/onboard.sh info --config "$T/onboard.conf" --class gpu --merge-to-ldap alice
    grep -q '^steps .* ldap uid desktop homes sessionkey language folders engine' <<< "$output"
}

@test "onboard info:CLASS_<類別>_ROOTLESS=no 時顯示 rootless no" {
    echo "CLASS_gpu_ROOTLESS=no" >> "$T/onboard.conf"
    run bash /repo/onboard/onboard.sh info --config "$T/onboard.conf" --class gpu
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'rootless no' <<< "$output"
}

@test "onboard info:沒設 DOCKER 的類別顯示 docker remove" {
    run bash /repo/onboard/onboard.sh info --config "$T/onboard.conf" --class bare
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'docker remove' <<< "$output"
}

@test "new-host:保留 IP 直接問 NAS DNS,不用這台電腦快取的舊 IP" {
    printf '192.0.2.45 box-01.lab.example\n192.0.2.46 box-02.lab.example\n' > "$T/nas-dns"
    printf '192.0.2.60 ip.lab.box-01\n192.0.2.60 box-01.lab.example\n' > "$T/hosts"
    run two
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(kinds)" = "add-host nfs onboard onboard onboard onboard " ]
    grep -q -- '--ip 192.0.2.45 --ip 192.0.2.46' "$T/log/steps"
    ! grep -q '192.0.2.60' "$T/log/steps" || false
}

@test "new-host:NAS DNS 沒有答案或有多個 IP 時只跳過那台,不加進 NFS 名單" {
    printf '192.0.2.45 box-01.lab.example\n' > "$T/nas-dns"
    run two --current-ip box-02=192.0.2.46
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"box-02"* ]]
    printf '192.0.2.45 box-01.lab.example\n192.0.2.46 box-02.lab.example\n192.0.2.60 box-02.lab.example\n' > "$T/nas-dns"
    run two --current-ip box-02=192.0.2.46
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"box-02"* ]]
    [ "$(grep -c '^nfs .*--ip 192.0.2.45' "$T/log/steps")" -eq 2 ]
    [[ "$(steps)" != *"--ip 192.0.2.46"* && "$(steps)" != *"--host box-02 "* ]]
}

@test "new-host:add-host 設定檔缺 DNS_SERVER 或 DOMAIN 時停下" {
    for k in DNS_SERVER DOMAIN; do
        cp "$T/add-host.conf" "$T/keep"
        sed -i "/^$k=/d" "$T/add-host.conf"
        run two --from nfs
        echo "$output"
        [ "$status" -ne 0 ]
        [[ "$output" == *"缺少 $k"* ]]
        cp "$T/keep" "$T/add-host.conf"
    done
    [ ! -s "$T/log/steps" ]
}

@test "new-host:--skip nfs,folders 不登入 NAS,folders 交給 onboard 跳過,其他步驟照做" {
    run two --skip nfs,folders
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(kinds)" = "add-host onboard onboard onboard onboard " ]
    [ "$(grep -- '--until monitor' "$T/log/steps" | grep -c -- '^onboard .* --skip folders')" -eq 2 ]
    [[ "$output" == *"跳過"*"nfs,folders"* ]]
}

@test "new-host:--skip add-host 不做 add-host,其他照做" {
    run two --skip add-host
    [ "$status" -eq 0 ]
    [ "$(kinds)" = "nfs onboard onboard onboard onboard " ]
    ! grep -q -- '--skip' "$T/log/steps" || false
}

@test "new-host:--skip 的 onboard 步驟也算進 docker 檢查" {
    run two --skip rootless,monitor
    echo "$output"
    [ "$status" -eq 0 ]
    ! grep -q -- '--stop-without-docker' "$T/log/steps" || false
    grep -q -- '--skip rootless,monitor' "$T/log/steps"
}

@test "new-host:--skip 不認得的步驟時停止,什麼都不做" {
    run two --skip nosuch
    [ "$status" -ne 0 ]
    [[ "$output" == *"nosuch"* ]]
    [ ! -s "$T/log/steps" ]
}

@test "new-host:停下時印出的接著做指令保留 --skip" {
    echo "box-01 1" > "$T/onboard-rc"
    run two --skip nfs,folders
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--skip nfs"*"folders box-01"*"--from hostname"* ]]
}

@test "new-host:--dry-run 加 --skip nfs 時不檢查 NFS 名單" {
    run nh --class gpu --dry-run --skip nfs box-01 02:00:00:00:00:01
    echo "$output"
    [[ "$output" == *"已完成 保留 IP"* ]]
    [[ "$output" != *"nfs:"* ]]
    ! grep -q 'exports' "$T/log/calls" || false
}

@test "new-host:--hostkey-fp 名稱=指紋 只交給那一台的 onboard" {
    run two --hostkey-fp "box-01=$fp"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(grep -F -- "--host box-01 " "$T/log/steps" | grep -Fc -- "--hostkey-fp $fp")" -eq 2 ]
    ! grep -q -- '--host box-02 .*--hostkey-fp' "$T/log/steps" || false
}

@test "new-host:只有一台時 --hostkey-fp 可以省略名稱;多台時要寫名稱" {
    run nh --class gpu --yes --hostkey-fp SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA box-01 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    grep -q -- '--hostkey-fp SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' "$T/log/steps"
    : > "$T/log/steps"
    run two --hostkey-fp SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/steps" ]
}

@test "new-host:--hostkey-fp 的名稱不在這次的主機裡時停止" {
    run two --hostkey-fp nosuch=SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/steps" ]
}

@test "new-host:--nas-user 交給 NFS 那一步,不再問 NAS 帳號" {
    run two --nas-user opsnas
    [ "$status" -eq 0 ]
    grep -q -- '^nfs add .*--user opsnas --no-user-prompt --yes$' "$T/log/steps"
}

@test "new-host:--login-pw-file、--admin-pw-file 交給每一台的 onboard,續跑指令也帶著" {
    printf 'x\n' > "$T/lpw"; printf 'y\n' > "$T/apw"; chmod 600 "$T/lpw" "$T/apw"
    echo "box-02 1" > "$T/onboard-rc"
    run two --login installer --login-pw-file "$T/lpw" --admin-pw-file "$T/apw"
    echo "$output"
    [ "$status" -ne 0 ]
    for n in box-01 box-02; do
        first="$(grep -F -- "--host $n " "$T/log/steps" | grep -- '--until monitor')"
        [[ "$first" == *"--login-pw-file $T/lpw"* && "$first" == *"--admin-pw-file $T/apw"* ]]
    done
    retry="$(grep 'new-host.sh .*--from hostname' <<< "$output")"
    [[ "$retry" == *"--login-pw-file $T/lpw"* && "$retry" == *"--admin-pw-file $T/apw"* ]]
}

@test "new-host:--login-pw-file 權限不是 600 時停止,什麼都不做" {
    printf 'x\n' > "$T/lpw"; chmod 644 "$T/lpw"
    run two --login installer --login-pw-file "$T/lpw"
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/steps" ]
}

@test "new-host:有 --login 時最後刪掉安裝帳號(--remove-account)" {
    run two --login installer
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(grep -- '--from reboot' "$T/log/steps" | grep -c -- '^onboard .*--remove-account installer')" -eq 2 ]
}

@test "new-host:--skip cleanup 時不刪安裝帳號" {
    run two --login installer --skip cleanup
    [ "$status" -eq 0 ]
    ! grep -q -- '--remove-account' "$T/log/steps" || false
}

@test "new-host:沒給 --login 時不刪任何帳號" {
    run two
    [ "$status" -eq 0 ]
    ! grep -q -- '--remove-account' "$T/log/steps" || false
}

@test "new-host:兩台 onboard 完才呼叫一次 add，傳入設定、群組、GPU 與密碼檔" {
    echo CLASS_gpu_GPU=yes >> "$T/onboard.conf"
    sed -i 's/^CLASS_gpu_ALLOW=.*/CLASS_gpu_ALLOW=grp-a,grp-b/' "$T/onboard.conf"
    echo sample > "$T/password"
    chmod 600 "$T/password"
    run two --nas-pw-file "$T/password"
    [ "$status" -eq 0 ]
    [ "$(cat "$T/log/before-zabbix")" = 4 ]
    [ "$(wc -l < "$T/log/zabbix")" -eq 1 ]
    args="$(cat "$T/log/zabbix") "
    [[ "$args" == "add "* ]]
    [[ "$args" == *" --config $T/add-host.conf "* ]]
    [[ "$args" == *" --host box-01 "* && "$args" == *" --host box-02 "* ]]
    [[ "$args" == *" --groups grp-a,grp-b "* ]]
    [[ "$args" == *" --gpu auto "* ]]
    [[ "$args" == *" --password-file $T/password "* ]]
}

@test "new-host:跳過 monitor 時不呼叫 Zabbix" {
    sed -i 's/^CLASS_gpu_SKIP=docker$/&,monitor/' "$T/onboard.conf"
    run two
    [ "$status" -eq 0 ]
    [ ! -e "$T/log/zabbix" ]
}

@test "new-host:跳過 gpu-exporter 時仍呼叫 add 但不探測 GPU" {
    echo CLASS_gpu_GPU=yes >> "$T/onboard.conf"
    sed -i 's/^CLASS_gpu_SKIP=docker$/&,gpu-exporter/' "$T/onboard.conf"
    run two
    [ "$status" -eq 0 ]
    grep -q '^add ' "$T/log/zabbix"
    [[ "$(cat "$T/log/zabbix")" != *--gpu* ]]
}

@test "new-host:只把不用等 docker 的主機交給 Zabbix，結束碼 3" {
    echo 'box-01 3' > "$T/onboard-rc"
    run two
    [ "$status" -eq 3 ]
    grep -q '^add .*--host box-02' "$T/log/zabbix"
    [[ "$(cat "$T/log/zabbix")" != *box-01* ]]
}

@test "new-host:全部等 docker 時不呼叫 Zabbix，結束碼 3" {
    echo '--one-session 3' > "$T/onboard-rc"
    run two
    [ "$status" -eq 3 ]
    [ ! -e "$T/log/zabbix" ]
}

@test "new-host:驗證有 NG 仍將兩台加入 Zabbix，結束碼 2" {
    echo 'box-02 2' > "$T/onboard-rc"
    run two
    [ "$status" -eq 2 ]
    grep -q '^add .*--host box-01 .*--host box-02' "$T/log/zabbix"
}

@test "new-host:只有 Zabbix 失敗時列出總表與兩台接續指令，結束碼 1" {
    export ZABBIX_RC=5
    run two
    [ "$status" -eq 1 ]
    grep -q '^add ' "$T/log/zabbix"
    grep -Ei '錯誤.*zabbix|zabbix.*失敗' <<< "$output"
    grep -Eq '^ +box-01 +192\.0\.2\.45 +' <<< "$output"
    grep -Eq '^ +box-02 +192\.0\.2\.46 +' <<< "$output"
    retry="$(grep 'new-host.sh .*--from zabbix' <<< "$output")"
    [[ "$retry" == *"box-01 02:00:00:00:00:01"* && "$retry" == *"box-02 02:00:00:00:00:02"* ]]
}

@test "new-host:一台等 docker 且另一台 Zabbix 失敗時只接續失敗那台，結束碼 3" {
    echo 'box-01 3' > "$T/onboard-rc"
    export ZABBIX_RC=5
    run two
    [ "$status" -eq 3 ]
    grep -Ei '錯誤.*zabbix|zabbix.*失敗' <<< "$output"
    grep -Eq '^ +box-01 +192\.0\.2\.45 +等 docker' <<< "$output"
    grep -Eq '^ +box-02 +192\.0\.2\.46 +' <<< "$output"
    grep -q '在 box-01 裝好 docker' <<< "$output"
    grep -Eq 'new-host.sh .*--from (rootless|monitor)' <<< "$output"
    retry="$(grep 'new-host.sh .*--from zabbix' <<< "$output")"
    [[ "$retry" == *"box-02 02:00:00:00:00:02"* ]]
    [[ "$retry" != *box-01* && "$retry" != *02:00:00:00:00:01* ]]
}

@test "new-host:驗證有 NG 且 Zabbix 失敗時結束碼 1" {
    echo 'box-02 2' > "$T/onboard-rc"
    export ZABBIX_RC=5
    run two
    [ "$status" -eq 1 ]
    grep -Eq '^ +box-02 +192\.0\.2\.46 +驗證有 NG' <<< "$output"
    grep -q 'new-host.sh .*--from zabbix' <<< "$output"
}

@test "new-host:從 zabbix 開始但類別不裝 monitor 時說明略過原因" {
    sed -i 's/^CLASS_gpu_SKIP=docker$/&,monitor/' "$T/onboard.conf"
    run two --from zabbix
    [ "$status" -eq 0 ]
    [ ! -s "$T/log/steps" ]
    [ ! -e "$T/log/zabbix" ]
    grep -i monitor <<< "$output" | grep -i zabbix | grep -E '略過|跳過'
}

@test "new-host:--from zabbix 只做 add，非 GPU 類別不探測 GPU" {
    run two --from zabbix
    [ "$status" -eq 0 ]
    [ ! -s "$T/log/steps" ]
    [[ "$(calls)" != *ssh-keyscan* ]]
    grep -q '^add .*--host box-01 .*--host box-02' "$T/log/zabbix"
    [[ "$(cat "$T/log/zabbix")" != *--gpu* ]]
}

@test "new-host:--dry-run 不呼叫 Zabbix，提示 verify 後續異動與只讀檢查" {
    sed -i 's/^CLASS_gpu_ALLOW=.*/CLASS_gpu_ALLOW=grp-a,grp-b/' "$T/onboard.conf"
    printf '"/share/D/homes" 192.0.2.45(rw)\n"/share/D/lab-share" 192.0.2.45(rw)\n' > "$T/exports"
    run nh --class gpu --dry-run box-01 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    [ ! -e "$T/log/zabbix" ]
    grep -Ei "verify.*(接著|之後|後|還會|也會|繼續|包含).*zabbix" <<< "$output"
    grep -Ei "登入.*NAS" <<< "$output" | grep -v "不登入"
    grep -F "nodes.yml" <<< "$output"
    grep -Ei "只讀.*zabbix|zabbix.*只讀" <<< "$output"
    grep -F "bash monitor/zabbix/add-node.sh check --host box-01" <<< "$output" | grep -F -- " --groups $(printf %q grp-a,grp-b)"
}

@test "new-host:--skip zabbix 不加進 Zabbix,也不交給 onboard" {
    run two --skip zabbix
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$T/log/zabbix" ]
    ! grep -q -- '--skip' "$T/log/steps" || false
}

@test "new-host:--nas-user 也交給 zabbix 那一步,不再問 NAS 帳號" {
    run two --nas-user opsnas
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$(cat "$T/log/zabbix") " == *" --user opsnas --no-user-prompt "* ]]
}

@test "new-host:Zabbix 失敗的接續指令不帶 --hostkey-fp" {
    echo 'box-01 3' > "$T/onboard-rc"
    export ZABBIX_RC=5
    run two --hostkey-fp "box-01=$fp"
    echo "$output"
    [ "$status" -eq 3 ]
    retry="$(grep 'new-host.sh .*--from zabbix' <<< "$output")"
    [[ "$retry" == *"box-02 02:00:00:00:00:02"* && "$retry" != *--hostkey-fp* ]]
}

@test "new-host:第二台失敗時,接續指令只剩沒做完的主機和它的參數,並保留 --yes" {
    echo "box-02 1" > "$T/onboard-rc"
    run two --login installer --hostkey-fp "box-01=$fp" --hostkey-fp "box-02=$fp"
    echo "$output"
    [ "$status" -eq 1 ]
    retry="$(grep 'new-host.sh .*--from hostname' <<< "$output")"
    [[ "$retry" == *"box-02 02:00:00:00:00:02 --from hostname --yes" ]]
    [[ "$retry" == *"--hostkey-fp box-02="* ]]
    [[ "$retry" != *box-01* ]]
    ! grep -q 'new-host.sh .*--from zabbix' <<< "$output" || false
    [[ "$(cat "$T/log/zabbix")" == *"--host box-01"* && "$(cat "$T/log/zabbix")" != *box-02* ]]
}

@test "new-host:第一台等 docker、第二台失敗時,兩台的接續指令都印" {
    printf 'box-01 3\nbox-02 1\n' > "$T/onboard-rc"
    run two --login installer
    echo "$output"
    [ "$status" -eq 1 ]
    grep 'new-host.sh .*--from hostname' <<< "$output" | grep -q box-02
    w="$(grep 'new-host.sh .*--from rootless' <<< "$output")"
    [[ "$w" == *box-01* && "$w" != *box-02* ]]
}

@test "new-host:沒給 --yes 時接續指令不帶 --yes" {
    echo "box-01 1" > "$T/onboard-rc"
    nh_args "${one[@]}"
    run script -qec "$(printf '%q ' "${cmd[@]}")" /dev/null <<< y
    echo "$output"
    grep -q -- '--from hostname' <<< "$output"
    [[ "$output" != *"--yes"* ]]
}

@test "new-host:安裝帳號和 LDAP_CHECK_USER 同名又沒給 --merge-to-ldap 時,開始前就停下說明" {
    run two --login alice
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--merge-to-ldap alice"* ]]
    [ ! -s "$T/log/steps" ]
    run two --login alice --merge-to-ldap alice
    [ "$status" -eq 0 ]
}

@test "new-host:要刪安裝帳號但設定檔沒有 LDAP_CHECK_USER 時,開始前就停下說明" {
    sed -i '/^LDAP_CHECK_USER=/d' "$T/onboard.conf"
    run two --login installer
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"LDAP_CHECK_USER"* ]]
    [ ! -s "$T/log/steps" ]
    run two --login installer --skip cleanup
    [ "$status" -eq 0 ]
}

@test "new-host:--help 說明不用人守著時也要給 --nas-user 和 --hostkey-fp" {
    run bash /repo/onboard/new-host.sh --help
    grep -q '不用人.*--nas-user.*--hostkey-fp' <<< "$output"
}

@test "new-host:安裝帳號要併入 LDAP 又中途失敗時,說明併入後要從 onboard 說的那一步接著做" {
    echo "box-02 1" > "$T/onboard-rc"
    run nh --class gpu --yes --login alice --merge-to-ldap alice box-02 02:00:00:00:00:02
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"alice"*"併入 LDAP"*"--from hostname"*"onboard 說的那一步"* ]]
}

@test "new-host:類別設定跳過 cleanup 時,不要求 LDAP_CHECK_USER" {
    sed -i '/^LDAP_CHECK_USER=/d; s/^CLASS_gpu_SKIP=docker$/&,cleanup/' "$T/onboard.conf"
    run two --login installer
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "new-host:一台驗證有 NG、一台等 docker 時,兩台的接續指令都印" {
    printf 'box-01 2\nbox-02 3\n' > "$T/onboard-rc"
    run two
    echo "$output"
    [ "$status" -eq 3 ]
    grep 'new-host.sh .*--from rootless' <<< "$output" | grep -q box-02
    v="$(grep 'new-host.sh .*--from verify' <<< "$output")"
    [[ "$v" == *box-01* && "$v" != *box-02* ]]
}

@test "new-host:併入帳號時兩台停在同一步，合併接續指令" {
    echo '--one-session 1' > "$T/onboard-rc"
    echo 'echo "【8/12】homes:開始"' > "$T/onboard-hook"
    run two --login alice --merge-to-ldap alice
    [ "$status" -eq 1 ]
    [ "$(grep -c 'new-host.sh .*--from homes' <<< "$output")" -eq 1 ]
    grep -q 'new-host.sh .*box-01 .*box-02 .*--from homes' <<< "$output"
}

no_tty() { setsid -w "${base[@]}" "${one[@]}" --yes "$@" < /dev/null; }
interactive() { python3 /repo/onboard/test/new-host-tty.py "${base[@]}" "${one[@]}" "$@"; }

@test "new-host:參數齊全時不讀終端機，已知別名不掃描金鑰" {
    sed -i 's/ip.lab.box-01/known.box-01/' "$T/kh"
    sed -i 's/hostkeyalias ip.lab./hostkeyalias known./' "$T/bin/ssh"
    nh_args "${one[@]}" --yes --login installer --reboot auto --reboot-wait 42
    run python3 /repo/onboard/test/new-host-tty.py "${cmd[@]}" < /dev/null
    [ "$status" -eq 0 ]
    [[ "$output" == *需要重開機時會自動重開一次，過程中連線會中斷再接回* ]]
    [[ "$(calls)" != *ssh-keyscan* ]]
    grep -Fq -- "--password-file $T/default.pw --user nasowner --no-user-prompt" "$T/log/nfs"
    grep '^onboard ' "$T/log/steps" | grep -q -- '--reboot auto'
    grep '^onboard ' "$T/log/steps" | grep -q -- '--reboot-wait 42'
}

@test "new-host:沒有終端機時一次列出所有缺少的參數，不執行任何步驟" {
    : > "$T/kh"
    run no_tty --login installer
    [ "$status" -ne 0 ]
    for opt in login-pw-file admin-pw-file bind-pw-file nas-user nas-pw-file hostkey-fp reboot; do
        [[ "$output" == *"--$opt"* ]]
    done
    [ ! -s "$T/log/steps" ]
    [ ! -s "$T/log/zabbix" ]
}

@test "new-host:從 reboot 續跑並跳過 cleanup 時仍傳安裝帳號且不要求刪除" {
    run no_tty --login installer --skip cleanup --from reboot --reboot auto --admin-pw-file "$T/default.pw" --nas-user nasowner --nas-pw-file "$T/default.pw"
    [ "$status" -eq 0 ]
    line="$(grep '^onboard ' "$T/log/steps")"
    [[ "$line" == *"--login installer"* && "$line" != *"--remove-account"* ]]
}

@test "new-host:只缺重開選項且沒有終端機時用 manual，略過範圍外的密碼" {
    run no_tty --from reboot --login installer --skip monitor --admin-pw-file "$T/default.pw"
    [ "$status" -eq 0 ]
    [[ "$output" == *需要重開機時不會自動重開，會說明怎麼接著做* ]]
    grep -q -- '--reboot manual' "$T/log/steps"
    [ ! -s "$T/log/zabbix" ]
}

@test "new-host:沒有共用資料夾且跳過 monitor、ldap 和 reboot 時只需管理密碼" {
    run setsid -w "${base[@]}" --class bare --yes --skip monitor,ldap,reboot --admin-pw-file "$T/default.pw" box-01 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    [ "$(kinds)" = "add-host onboard " ]
}

@test "new-host:只做 zabbix 時只要 NAS 帳號與密碼" {
    : > "$T/kh"
    run no_tty --from zabbix --nas-user nasowner --nas-pw-file "$T/default.pw"
    [ "$status" -eq 0 ]
    [ ! -s "$T/log/steps" ]
    [ -s "$T/log/zabbix" ]
    [[ "$(calls)" != *ssh-keyscan* ]]
}

@test "new-host:dry-run 缺密碼和金鑰也不詢問或掃描" {
    : > "$T/kh"
    run no_tty --dry-run --login installer
    [[ "$output" == *已完成*保留* ]]
    [[ "$(calls)" != *ssh-keyscan* ]]
    [ "$(kinds)" = "add-host " ]
    grep -q -- '--dry-run' "$T/log/steps"
}

@test "new-host:開始前核對管理密碼並重問，NAS 用預設帳號，成功後刪掉密碼檔" {
    run interactive --login installer <<'INPUT'
密碼=login-s3cret
密碼=wrong-s3cret
密碼=different-s3cret
密碼=admin-s3cret
密碼=admin-s3cret
密碼=bind-s3cret
nasowner=
密碼=nas-s3cret
需要重開機時自動重開嗎?[y/N]=y
開始嗎=y
INPUT
    [ "$status" -eq 0 ]
    [[ "$output" == *新主機上線*nasowner*需要重開機時自動重開嗎*需要重開機時會自動重開一次*開始嗎* ]]
    [[ "$output$(steps)$(calls)" != *s3cret* ]]
    [ "$(wc -l < "$T/log/files")" -eq 4 ]
    [ -z "$(ls -A "$XDG_RUNTIME_DIR")" ]
    for opt in login admin bind; do
        f="$(awk -v opt="--$opt-pw-file" '{for(i=1;i<NF;i++) if($i==opt)print $(i+1)}' "$T/log/steps")"
        [ "$f" = "$(cat "$T/log/$opt.path")" ]
    done
    grep -q -- '--reboot auto' "$T/log/steps"
    [ ! -e "$T/log/leak" ]
    f="$(awk '{for(i=1;i<NF;i++) if($i=="--password-file")print $(i+1)}' "$T/log/nfs")"
    [ "$f" = "$(cat "$T/log/nas.path")" ]
    for log in nfs zabbix; do
        grep -Fq -- "--password-file $f" "$T/log/$log"
        grep -q -- '--user nasowner --no-user-prompt' "$T/log/$log"
    done
}

@test "new-host:只用 sudo 時問一次，失敗後清除密碼檔且接續指令不含暫存路徑" {
    echo "box-01 1" > "$T/onboard-rc"
    run interactive --from reboot --skip monitor <<'INPUT'
密碼=admin-s3cret
需要重開機時自動重開嗎?[y/N]=
開始嗎=y
INPUT
    [ "$status" -eq 1 ]
    [ "$(wc -l < "$T/log/files")" -eq 1 ]
    grep -Fq -- "--admin-pw-file $(cat "$T/log/files")" "$T/log/steps"
    grep -q -- '--reboot manual' "$T/log/steps"
    [ -z "$(ls -A "$XDG_RUNTIME_DIR")" ]
    retry="$(grep 'new-host.sh .*--from reboot' <<< "$output")"
    [[ "$retry" != *"$XDG_RUNTIME_DIR"* && "$retry" != *--admin-pw-file* ]]
}

@test "new-host:確認時中斷也會刪掉密碼檔" {
    run interactive --from verify --skip monitor <<'INPUT'
密碼=admin-s3cret
開始嗎=中斷
INPUT
    [[ "$status" = 130 || "$status" = 1 ]]
    [ "$(wc -l < "$T/log/files")" -eq 1 ]
    [ -z "$(ls -A "$XDG_RUNTIME_DIR")" ]
    [ ! -s "$T/log/steps" ]
}

@test "new-host:NAS 沒有預設帳號時空白要重問" {
    sed -i '/^NAS_USER=/d' "$T/add-host.conf"
    run interactive --from zabbix --nas-pw-file "$T/default.pw" <<'INPUT'
NAS=
NAS=otheruser
開始嗎=y
INPUT
    [ "$status" -eq 0 ]
    grep -q -- '--user otheruser --no-user-prompt' "$T/log/zabbix"
}

scan_host() {
    interactive --from verify --skip monitor --admin-pw-file "$T/default.pw" "$@"
}

@test "new-host:用保留 IP 掃描 ed25519，確認指紋後才交給 onboard" {
    : > "$T/kh"
    fp="$(ssh-keygen -lf "$T/key.pub" | awk '{print $2}')"
    run scan_host <<'INPUT'
和主控台上的一樣嗎?[y/N]=y
開始嗎=y
INPUT
    [ "$status" -eq 0 ]
    [[ "$output" == *新主機上線*"$fp"*和主控台上的一樣嗎*開始嗎* ]]
    calls | grep -q '^ssh-keyscan .*\-t ed25519 .*192.0.2.45'
    grep -Fq -- "--hostkey-fp $fp" "$T/log/steps"
}

@test "new-host:掃描優先用 current-ip 再用租約，拒絕金鑰就停止" {
    : > "$T/kh"
    printf 'lease 192.0.2.160 {\n  binding state active;\n  hardware ethernet 02:00:00:00:00:01;\n}\n' > "$T/leases"
    run scan_host --current-ip box-01=192.0.2.161 <<< '和主控台上的一樣嗎?[y/N]=n'
    [ "$status" -eq 1 ]
    calls | grep -q '^ssh-keyscan .*192.0.2.161'
    : > "$T/log/calls"
    run scan_host <<< '和主控台上的一樣嗎?[y/N]='
    [ "$status" -eq 1 ]
    calls | grep -q '^ssh-keyscan .*192.0.2.160'
    [ ! -s "$T/log/steps" ]
    [ ! -s "$T/kh" ]
}

@test "new-host:找不到 IP 或掃不到金鑰時在 add-host 前停止" {
    : > "$T/kh"
    stub ssh-keyscan 'exit 1'
    nh_args "${one[@]}" --yes
    for reason in scan ip; do
        if [ "$reason" = ip ]; then : > "$T/nas-dns"; fi
        : > "$T/log/calls"
        run python3 /repo/onboard/test/new-host-tty.py "${cmd[@]}" < /dev/null
        [ "$status" -eq 1 ]
        [[ "$output" == *開機* && "$output" == *網路* && "$output" == *沒有* ]]
        [ ! -s "$T/log/steps" ]
        if [ "$reason" = scan ]; then
            [[ "$(calls)" == *ssh-keyscan* ]]
        else
            [[ "$(calls)" != *ssh-keyscan* ]]
        fi
    done
}

@test "new-host:首台做完、第二台等重開機時，首台照常進 Zabbix，只有待重開的主機要接續" {
    echo 'box-02 4' > "$T/onboard-rc"
    run two --reboot auto --reboot-wait 77
    [ "$status" -eq 4 ]
    [ "$(kinds)" = "add-host nfs onboard onboard onboard onboard " ]
    [[ "$output" == *box-02*等重開機* ]]
    [[ "$(cat "$T/log/zabbix")" == *"--host box-01"* && "$(cat "$T/log/zabbix")" != *box-02* ]]
    retry="$(grep 'new-host.sh .*--from reboot' <<< "$output")"
    [[ "$retry" == *"box-02 02:00:00:00:00:02"* && "$retry" != *box-01* ]]
    [[ "$retry" == *"--reboot auto"* && "$retry" == *"--reboot-wait 77"* ]]
}

@test "new-host:同時等 docker 和重開機時回 3，分開列出接續指令" {
    printf 'box-01 4\nbox-02 3\n' > "$T/onboard-rc"
    run two
    [ "$status" -eq 3 ]
    [ ! -s "$T/log/zabbix" ]
    reboot_cmd="$(grep 'new-host.sh .*--from reboot' <<< "$output")"
    docker_cmd="$(grep 'new-host.sh .*--from rootless' <<< "$output")"
    [[ "$reboot_cmd" == *box-01* && "$reboot_cmd" != *box-02* ]]
    [[ "$docker_cmd" == *box-02* && "$docker_cmd" != *box-01* ]]
}

@test "new-host:說明列出重開選項和結束碼 4" {
    run bash /repo/onboard/new-host.sh --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"--reboot auto|manual"* && "$output" == *"--reboot-wait"* ]]
    grep -E '4.*重開|重開.*4' <<< "$output"
    grep -Fq 'noise sshdlog mdns monitor reboot gpu-exporter cleanup verify' <<< "$output"
}

personal() { printf 'SESSION_USER=ldapuser\nSSH_IDENTITY=%s/key\n' "$T" >> "$T/onboard.conf"; }

@test "個人管理密碼排在管理密碼後，只問一次且不洩漏到接續指令" {
    personal
    echo "box-01 1" > "$T/onboard-rc"
    run interactive --login installer --from admin --skip ldap,monitor --reboot manual <<'INPUT'
密碼=login-s3cret
密碼=admin-s3cret
密碼=admin-s3cret
密碼=session-s3cret
開始嗎=y
INPUT
    [ "$status" -eq 1 ]
    [[ "$output" == *"管理帳號 opsadmin"*"個人管理帳號 ldapuser 的密碼"* ]]
    [[ "$output$(steps)$(calls)" != *s3cret* ]]
    [ ! -e "$T/log/leak" ]
    grep -q -- '--session-pw-file .*session.pw' "$T/log/steps"
    retry="$(grep 'new-host.sh .*--from admin' <<< "$output")"
    [[ "$retry" != *"$XDG_RUNTIME_DIR"* && "$retry" != *--session-pw-file* ]]
    [ -z "$(ls -A "$XDG_RUNTIME_DIR")" ]
}

@test "無終端機依範圍列出個人、安裝與管理密碼" {
    personal
    run no_tty --login installer
    [ "$status" -ne 0 ]
    [[ "$output" == *--login-pw-file*--admin-pw-file*--session-pw-file* ]]
    for start in timesync sessionkey folders; do
        run no_tty --login installer --from "$start"
        [ "$status" -ne 0 ]
        [[ "$output" == *--session-pw-file* && "$output" != *--admin-pw-file* ]]
        if [ "$start" = folders ]; then [[ "$output" != *--login-pw-file* ]]; else [[ "$output" == *--login-pw-file* ]]; fi
    done
    run no_tty --from zabbix --nas-user nasowner --nas-pw-file "$T/default.pw"
    [ "$status" -eq 0 ]
}

@test "續跑保留安裝帳號與個人密碼檔，folders 起不再用安裝帳號登入" {
    personal
    echo "box-01 1" > "$T/onboard-rc"
    for start in timesync folders; do
        : > "$T/log/steps"
        run no_tty --login installer --from "$start" --skip ldap,monitor --reboot manual --login-pw-file "$T/default.pw" --session-pw-file "$T/default.pw"
        [ "$status" -eq 1 ]
        [[ "$(steps)" == *"--session-pw-file $T/default.pw"* ]]
        if [ "$start" = folders ]; then [[ "$(steps)" != *"--login installer"* ]]; else [[ "$(steps)" == *"--login installer"* ]]; fi
        retry="$(grep 'new-host.sh .*--from' <<< "$output")"
        [[ "$retry" == *"--login installer"*"--session-pw-file $T/default.pw"* ]]
    done
}

@test "備援帳號在 tailscale 失敗，續跑指令保留 --login 且不帶 --remove-account" {
    personal
    admin="$(sed -n 's/^ADMIN_USER=//p' "$T/onboard.conf")"
    echo 'tailscale 1' > "$T/onboard-rc"
    run no_tty --login "$admin" --from tailscale --skip ldap,monitor --reboot manual --login-pw-file "$T/default.pw" --session-pw-file "$T/default.pw"
    [ "$status" -eq 1 ]
    [[ "$(steps)" == *"--from tailscale"*"--login $admin"* ]]
    [[ "$(steps)" != *--remove-account* ]]
    retry="$(grep 'new-host.sh .*--from tailscale' <<< "$output")"
    [[ "$retry" == *"--login $admin"* ]]
    [[ "$retry" != *--remove-account* ]]
}

@test "個人密碼檔拒絕寬鬆權限與 repo 路徑，說明列出無人操作參數" {
    personal
    cp "$T/default.pw" "$R/session.pw"
    chmod 644 "$T/default.pw"
    for f in "$T/default.pw" "$R/session.pw"; do
        run no_tty --session-pw-file "$f"
        [ "$status" -ne 0 ]
        [[ "$output" == *"$f"* ]]
    done
    [ ! -s "$T/log/steps" ]
    run bash /repo/onboard/new-host.sh --help
    [[ "$output" == *"homes sessionkey"*"不用人在旁邊"*"--session-pw-file"* ]]
}

@test "new-host 在執行步驟前拒絕與 SESSION_USER 同名的安裝帳號" {
    personal
    run no_tty --login ldapuser
    [ "$status" -ne 0 ]
    [[ "$output" == *安裝帳號請另外取名* ]]
    [ -z "$(steps)" ]
}

@test "new-host:NAS 密碼檔讀不到時在修改前停，本機檔優先" {
    printf 'NAS_SSH=vault\nADMIN_PW_NAS=/private/admin\n' >> "$T/onboard.conf"
    sed -i '/^case "\$a" in/a\    *"vault test -r /private/admin") exit 1 ;;' "$T/bin/ssh"
    run setsid -w "${base[@]}" "${one[@]}" --login installer --login-pw-file "$T/default.pw" --yes --skip ldap,nfs,zabbix --reboot manual
    [ "$status" -ne 0 ]
    [[ "$(calls)" == *"vault test -r /private/admin"* ]]
    [ -z "$(steps)" ]
    : > "$T/log/calls"
    run nh "${one[@]}" --login installer --yes
    [ "$status" -eq 0 ]
    [[ "$(calls)" != *vault* ]]
}

auto_setup() {
    printf 'AUTO_CLASS_NVIDIA=gpu\nAUTO_CLASS_OTHER=bare\n' >> "$T/onboard.conf"
    mkdir -p "$T/pci/0"
    echo 0x10de > "$T/pci/0/vendor"
    echo 0x030200 > "$T/pci/0/class"
    mv "$T/bin/ssh" "$T/bin/original"
    stub ssh '
case "${!#}" in
    *"/sys/bus/pci/devices"*)
        echo probe >> "$T/log/probes"
        [[ "$*" == *StrictHostKeyChecking=yes* ]] || exit 1
        if [[ "$*" == *opsadmin@* ]]; then
            [[ "$*" == *PreferredAuthentications=publickey* && "$*" == *IdentitiesOnly=no* && "$*" == *"-i $T/key"* ]] || exit 1
            [[ "$*" != *IdentitiesOnly=yes* && "$*" != *PubkeyAuthentication=no* && -z "${ONBOARD_SSH_PW:-}" ]] || exit 1
        else
            [[ "$*" == *NumberOfPasswordPrompts=1* ]] || exit 1
            [ "$SSH_ASKPASS_REQUIRE" = force ] && [ "$("$SSH_ASKPASS" Password:)" = sample ] || exit 1
        fi
        [ ! -f "$T/fail" ] || exit 255
        if [ -f "$T/noise" ]; then echo noise; exit 0; fi
        cmd="${!#}"
        sh -c "${cmd//\/sys\/bus\/pci\/devices/$T/pci}" ;;
    *) exec "$T/bin/original" "$@" ;;
esac'
    auto=(--class auto --login installer --yes box-01 02:00:00:00:00:01)
}

@test "new-host:auto 用備援帳號的金鑰重新上線，未設 LDAP_CHECK_USER 也保留帳號" {
    personal
    auto_setup
    sed -i '/^LDAP_CHECK_USER=/d' "$T/onboard.conf"
    run nh --class auto --login opsadmin --session-pw-file "$T/default.pw" --yes box-01 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    [ "$(cat "$T/log/probes")" = probe ]
    [[ "$output" == *保留*opsadmin* ]]
    [[ "$(steps)" == *"--login opsadmin"* && "$(steps)" != *--remove-account* ]]
}

@test "new-host:auto 偵測 NVIDIA 顯示卡，接續指令使用實際類別" {
    auto_setup
    echo 'box-01 1' > "$T/onboard-rc"
    run nh "${auto[@]}"
    [ "$status" -ne 0 ]
    [[ "$output" == *"偵測到 NVIDIA 顯示卡"*"類別用 gpu"*"bash onboard/new-host.sh "*"--class gpu"* ]]
    [[ "$output" != *"--class auto"* && "$(steps)" == *"--class gpu"* ]]
    [ "$(cat "$T/log/probes")" = probe ]
}

@test "new-host:auto 沒有 NVIDIA 或只有 NVIDIA 音效時選其他類別" {
    auto_setup
    echo 0x1234 > "$T/pci/0/vendor"
    run nh "${auto[@]}"
    [ "$status" -eq 0 ]
    [[ "$output" == *"類別用 bare"* ]]
    echo 0x10de > "$T/pci/0/vendor"
    echo 0x040300 > "$T/pci/0/class"
    run nh "${auto[@]}"
    [ "$status" -eq 0 ]
    [[ "$output" == *"類別用 bare"* ]]
}

@test "new-host:auto 登入失敗或輸出異常時停止" {
    auto_setup
    touch "$T/fail"
    run nh "${auto[@]}"
    [ "$status" -ne 0 ]
    [ "$(cat "$T/log/probes")" = probe ]
    rm "$T/fail"
    touch "$T/noise"
    run nh "${auto[@]}"
    [ "$status" -ne 0 ]
    [ -z "$(steps)" ]
}

@test "new-host:auto 指紋或 MAC 不符時不登入" {
    auto_setup
    run nh "${auto[@]}" --hostkey-fp SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
    [ "$status" -ne 0 ]
    echo 02:00:00:00:00:02 > "$T/mac.192.0.2.45"
    run nh "${auto[@]}"
    [ "$status" -ne 0 ]
    [ ! -e "$T/log/probes" ]
    [ -z "$(steps)" ]
}

@test "new-host:auto 拒絕多台、dry-run、缺少登入帳號或無效類別" {
    auto_setup
    run nh "${auto[@]}" box-02 02:00:00:00:00:02
    [ "$status" -ne 0 ]
    run nh "${auto[@]}" --dry-run
    [ "$status" -ne 0 ]
    [[ "$output" == *"不登入主機"* ]]
    run nh --class auto --yes box-01 02:00:00:00:00:01
    [ "$status" -ne 0 ]
    sed -i 's/AUTO_CLASS_OTHER=bare/AUTO_CLASS_OTHER=missing/' "$T/onboard.conf"
    run nh "${auto[@]}"
    [ "$status" -ne 0 ]
    [ ! -e "$T/log/probes" ]
    [ -z "$(steps)" ]
}

@test "new-host:NAS 密碼路徑和 SSH 名稱須有效" {
    echo ADMIN_PW_NAS=/private/admin >> "$T/onboard.conf"
    run nh "${one[@]}" --yes
    [ "$status" -ne 0 ]
    echo NAS_SSH=-bad >> "$T/onboard.conf"
    run nh "${one[@]}" --yes
    [ "$status" -ne 0 ]
    printf 'NAS_SSH=vault\nADMIN_PW_NAS=relative\n' >> "$T/onboard.conf"
    run nh "${one[@]}" --yes
    [ "$status" -ne 0 ]
    [ -z "$(steps)" ]
}

@test "new-host:auto 只問一次密碼和指紋，偵測後仍確認開始" {
    auto_setup
    : > "$T/kh"
    printf 'NAS_SSH=vault\nADMIN_PW_NAS=/private/admin\n' >> "$T/onboard.conf"
    run python3 /repo/onboard/test/new-host-tty.py "${base[@]}" --class auto --login installer --skip ldap,nfs,zabbix --reboot manual box-01 02:00:00:00:00:01 <<'INPUT'
密碼=sample
和主控台上的一樣嗎?[y/N]=y
開始嗎=y
INPUT
    [ "$status" -eq 0 ]
    [[ "$output" == *"類別用 gpu"*"開始嗎"* ]]
    [[ "$(steps)" == *"--class gpu"*"--hostkey-fp SHA256:"*"--login-pw-file"* ]]
    [ ! -s "$T/kh" ]
}

@test "new-host:第二段首台失敗，下一台未執行，兩台都從 reboot 接續" {
    cat > "$T/onboard-hook" <<'HOOK'
if [[ "$args" == *" --until monitor "* ]]; then
    echo '【12/12】monitor:完成'
elif [ "$host" = box-01 ]; then
    exit 1
fi
HOOK
    run two --reboot auto
    [ "$status" -eq 1 ]
    [ "$(grep -c -- '--until monitor' "$T/log/steps")" -eq 2 ]
    [ "$(grep -c -- '--from reboot' "$T/log/steps")" -eq 1 ]
    grep -q -- '--host box-01 .*--from reboot' "$T/log/steps"
    grep -q 'box-01 .*失敗（reboot）' <<< "$output"
    grep -q 'box-02 .*未執行' <<< "$output"
    retry="$(grep 'new-host.sh .*--from reboot' <<< "$output")"
    [[ "$retry" == *box-01* && "$retry" == *box-02* ]]
    [ ! -s "$T/log/zabbix" ]
}

@test "new-host:三台中一台失敗，另外兩台進 Zabbix，照記錄的最後一步重跑成功" {
    cat > "$T/onboard-hook" <<'HOOK'
if [[ "$host" == box-02 && "$args" != *" --from syslog "* ]]; then
    echo '【3/8】homes:完成'
    echo '【4/8】syslog:開始'
    echo '執行失敗' >&2
    exit 1
fi
HOOK
    run three --jobs 2
    echo "$output"
    [ "$status" -eq 1 ]
    grep -q 'box-02 .*失敗（syslog）' <<< "$output"
    [[ "$output" == *"$MH_LOG_DIR/box-02.log"* ]]
    grep -q '【4/8】syslog:' "$MH_LOG_DIR/box-02.log"
    [ "$(grep -c -- '--from reboot' "$T/log/steps")" -eq 2 ]
    ! grep -q -- '--host box-02 .*--from reboot' "$T/log/steps" || false
    [ "$(wc -l < "$T/log/zabbix")" -eq 1 ]
    args="$(cat "$T/log/zabbix")"
    [[ "$args" == *"--host box-01"* && "$args" == *"--host box-03"* && "$args" != *box-02* ]]
    retry="$(grep 'bash onboard/new-host.sh ' <<< "$output")"
    [[ "$retry" == *"--jobs 2"*"box-02 02:00:00:00:00:02 --from syslog"* && "$retry" != *box-01* && "$retry" != *box-03* ]]
    : > "$T/log/steps"
    cd /repo
    run setsid -w bash -c "$retry"
    [ "$status" -eq 0 ]
    [ "$(kinds)" = "onboard " ]
    grep -q -- '--host box-02 .*--from syslog' "$T/log/steps"
    tail -1 "$T/log/zabbix" | grep -q -- '--host box-02'
}

@test "new-host:略過 reboot 時只做一段，不限制到 monitor" {
    echo 'box-02 2' > "$T/onboard-rc"
    run two --skip reboot
    [ "$status" -eq 2 ]
    [ "$(kinds)" = "add-host nfs onboard onboard " ]
    [[ "$(steps)" != *--until* && "$(steps)" != *"--from reboot"* ]]
}

@test "new-host:三台指定 --jobs 2，最多同時執行兩台" {
    cat > "$T/onboard-hook" <<'HOOK'
echo "+ $host" >> "$T/log/jobs"
for i in {1..100}; do
    [ "$(grep -c '^+' "$T/log/jobs")" -lt 2 ] || break
    sleep 0.05
done
sleep 0.3
echo "- $host" >> "$T/log/jobs"
HOOK
    run three --jobs 2 --skip reboot
    [ "$status" -eq 0 ]
    awk '$1=="+" {n++; count++; if(n>peak) peak=n} $1=="-" {n--}
         END {exit !(count==3 && peak==2 && n==0)}' "$T/log/jobs"
}

@test "new-host:--jobs 超出範圍或不是整數時不開始" {
    for n in 0 51 abc; do
        run two --jobs "$n"
        [ "$status" -ne 0 ]
        [[ "$output" == *--jobs* ]]
    done
    [ -z "$(calls)$(steps)" ]
    [ ! -e "$T/log/zabbix" ]
}

login_stub() {
    mv "$T/bin/ssh" "$T/bin/original"
    stub ssh '
case "$*" in
    "-G "*) exec "$T/bin/original" "$@" ;;
    *192.0.2.*)
        echo "$(echo "$*" | tr "\n" " ")" >> "$T/log/login"
        if env | grep -q s3cret; then touch "$T/log/leak"; fi
        source "$T/check"
        exit 0 ;;
esac
exec "$T/bin/original" "$@"'
}

@test "new-host:登入或 sudo 密碼錯只試首台，修改前停下並列出整批重跑指令" {
    login_stub
    echo login-s3cret > "$T/lpw"
    chmod 600 "$T/lpw"
    cat > "$T/check" <<'HOOK'
[ "$("$SSH_ASKPASS" "Password:")" = login-s3cret ] || exit 99
read -r pw
[ "$pw" = login-s3cret ] || exit 99
if [ -f "$T/sudo" ]; then
    echo 'sudo: 1 incorrect password attempt' >&2
    exit 1
fi
echo 'Permission denied (publickey,password).' >&2
exit 255
HOOK
    for start in add-host admin; do
        : > "$T/log/login"
        opts=()
        if [ "$start" = admin ]; then touch "$T/sudo"; opts=(--from admin); fi
        run two --login installer --login-pw-file "$T/lpw" "${opts[@]}"
        [ "$status" -eq 1 ]
        [[ "$output" == *密碼錯誤* ]]
        [ "$(wc -l < "$T/log/login")" -eq 1 ]
        args="$(cat "$T/log/login")"
        [[ "$args" == *NumberOfPasswordPrompts=1* && "$args" == *installer* && "$args" == *192.0.2.45* ]]
        [[ "$args" == *"sudo -S -p '' -v"* && "$args" != *"sudo -n"* ]]
        grep -q "new-host.sh .*box-01 .*box-02 .*--from $start" <<< "$output"
        [ -z "$(steps)" ]
        [ ! -e "$T/log/zabbix" ]
        [ ! -e "$T/log/leak" ]
        [[ "$output$(calls)" != *s3cret* ]]
        ! grep -rqs s3cret "$MH_LOG_DIR" || false
    done
}

@test "new-host:首台連不上，只有通過預檢的主機進入共用步驟和 onboard" {
    login_stub
    cat > "$T/check" <<'HOOK'
if [[ "$*" == *192.0.2.45* ]]; then
    echo 'Connection timed out' >&2
    exit 255
fi
HOOK
    run two
    [ "$status" -eq 1 ]
    grep -q 'box-01 .*連不上' <<< "$output"
    [ "$(wc -l < "$T/log/login")" -eq 2 ]
    [ "$(grep -c opsadmin "$T/log/login")" -eq 2 ]
    [ "$(kinds)" = "add-host nfs onboard onboard " ]
    grep -q '^add-host add box-02 02:00:00:00:00:02 --config' "$T/log/steps"
    grep -q '^nfs .*--ip 192.0.2.46' "$T/log/steps"
    [[ "$(steps)" != *box-01* && "$(steps)" != *192.0.2.45* ]]
    [[ "$(cat "$T/log/zabbix")" == *"--host box-02"* && "$(cat "$T/log/zabbix")" != *box-01* ]]
    retry="$(grep 'new-host.sh .*--from add-host' <<< "$output")"
    [[ "$retry" == *box-01* && "$retry" != *box-02* ]]
}

@test "new-host:一台的金鑰登入被拒，其他主機照做，不當成密碼錯誤" {
    login_stub
    cat > "$T/check" <<'HOOK'
if [[ "$*" == *192.0.2.45* ]]; then
    echo 'Permission denied (publickey).' >&2
    exit 255
fi
HOOK
    run two
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" != *密碼錯誤* ]]
    grep -q 'box-01 .*失敗（登入檢查）' <<< "$output"
    [ "$(wc -l < "$T/log/login")" -eq 2 ]
    [[ "$(steps)" == *"--host box-02 "* && "$(steps)" != *box-01* ]]
    [[ "$(cat "$T/log/zabbix")" == *"--host box-02"* ]]
}

@test "new-host:一台查不到保留 IP 時只略過它，從原本的步驟接續" {
    sed -i '/box-01/d' "$T/nas-dns"
    run two --from verify --current-ip box-01=192.0.2.45
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$(steps)" == *"--host box-02 "* && "$(steps)" != *box-01* ]]
    [[ "$(cat "$T/log/zabbix")" == *"--host box-02"* ]]
    retry="$(grep 'bash onboard/new-host.sh ' <<< "$output")"
    [[ "$retry" == *box-01*"--from verify"* && "$retry" != *box-02* ]]
    grep -q 'box-01 .*查不到保留 IP' <<< "$output"
}

@test "new-host:自動重開時首台還沒重開，就不做下一台" {
    echo 'box-01 4' > "$T/onboard-rc"
    run two --reboot auto
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(grep -c -- '--from reboot' "$T/log/steps")" -eq 1 ]
    grep -q -- '--host box-01 .*--from reboot' "$T/log/steps"
    grep -q 'box-01 .*等重開機' <<< "$output"
    grep -q 'box-02 .*未執行' <<< "$output"
    [ "$(grep 'new-host.sh .*--from reboot' <<< "$output" | grep -o 'box-0[12]' | sort -u | tr '\n' ' ')" = "box-01 box-02 " ]
    [ ! -s "$T/log/zabbix" ]
}

@test "new-host:有第二段時 NAS 上的管理密碼不能取代本機密碼檔" {
    printf 'NAS_SSH=vault\nADMIN_PW_NAS=/private/admin\n' >> "$T/onboard.conf"
    run setsid -w "${base[@]}" --class gpu --yes --login installer --login-pw-file "$T/default.pw" --skip ldap,nfs,zabbix --reboot manual "${pair[@]}"
    [ "$status" -ne 0 ]
    [[ "$output" == *--admin-pw-file* ]]
    [ -z "$(steps)" ]
}

@test "new-host:第一段收到 TERM 後清掉程序和密碼暫存，列出接續指令，不做 Zabbix" {
    cat > "$T/onboard-hook" <<'HOOK'
echo "$$" > "$T/pid.$host"
if [ "$host" = box-01 ]; then
    for i in {1..100}; do
        [ ! -s "$T/pid.box-02" ] || break
        sleep 0.03
    done
    kill -TERM "$(cat "$T/parent")"
fi
exec sleep 6
HOOK
    run python3 /repo/onboard/test/new-host-tty.py bash -c 'echo "$$" > "$T/parent"; exec "$@"' _ "${base[@]}" --class gpu --from syslog --reboot auto --nas-user nasowner --nas-pw-file "$T/default.pw" "${pair[@]}" <<'INPUT'
密碼=admin-s3cret
開始嗎=y
INPUT
    echo "$output"
    [ "$status" -eq 143 ]
    [ -s "$T/log/admin.path" ]
    [ ! -e "$(cat "$T/log/admin.path")" ]
    [ ! -s "$T/log/zabbix" ]
    for n in box-01 box-02; do
        [ -s "$T/pid.$n" ]
        ! kill -0 "$(cat "$T/pid.$n")" 2>/dev/null || false
        grep -q "$n .*已中斷" <<< "$output"
        grep -q "new-host.sh .*$n .*--from syslog" <<< "$output"
    done
    [ -z "$(ls -A "$XDG_RUNTIME_DIR")" ]
    [[ "$output" != *"$XDG_RUNTIME_DIR"* && "$output" != *s3cret* ]]
}

@test "new-host:同時啟動兩份單台工作時 add-host 排隊" {
    cat >> "$R/network/add-host.sh" <<'HOOK'
if flock -n "/tmp/nas_setup-shared-$UID.lock" true; then exit 1; fi
mkdir "$T/adding" || exit 1
sleep 0.5
rmdir "$T/adding"
HOOK
    nh "${one[@]}" --yes > "$T/first" 2>&1 &
    first=$!
    nh --class gpu --yes box-02 02:00:00:00:00:02 > "$T/second" 2>&1 &
    second=$!
    rc=0
    wait "$first" || rc=$?
    wait "$second" || rc=$?
    [ "$rc" -eq 0 ]
    [ "$(grep -c '^add-host ' "$T/log/steps")" -eq 2 ]
}

@test "new-host:從 verify 開始只跑一段，預檢使用個人金鑰和對應的 sudo 密碼" {
    personal
    login_stub
    echo personal-s3cret > "$T/spw"
    chmod 600 "$T/spw"
    cat > "$T/check" <<'HOOK'
[[ "$*" == *ldapuser* && "$*" == *"$T/key"* ]] || exit 99
read -r pw
[ "$pw" = personal-s3cret ] || exit 99
HOOK
    run two --from verify --session-pw-file "$T/spw"
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$T/log/login")" -eq 2 ]
    [ "$(kinds)" = "onboard onboard " ]
    [ "$(grep -c -- '--from verify' "$T/log/steps")" -eq 2 ]
    [ ! -e "$T/log/leak" ]
    [[ "$output$(calls)$(steps)" != *s3cret* ]]
    ! grep -rqs s3cret "$MH_LOG_DIR" || false
}
