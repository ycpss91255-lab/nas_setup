#!/usr/bin/env bats

load helper

setup() {
    common_setup
    R="$T/repo"; export ONBOARD_ROOT="$R"
    mkdir -p "$R/network" "$R/ldap" "$R/onboard" "$R/syslog" "$R/monitor/client"
    printf '#!/bin/bash\necho "add-host $*" >> %s/log/steps\n' "$T" > "$R/network/add-host.sh"
    printf '#!/bin/bash\necho "nfs $*" >> %s/log/steps\n' "$T" > "$R/ldap/nas-nfs-access.sh"
    cat > "$R/onboard/onboard.sh" <<STUB
#!/bin/bash
if [ "\$1" = info ]; then exec bash /repo/onboard/onboard.sh "\$@"; fi
echo "onboard \$*" >> $T/log/steps
while read -r m rc; do [[ " \$* " == *" \$m "* ]] && exit "\$rc"; done < <(cat $T/onboard-rc 2>/dev/null)
exit 0
STUB
    : > "$T/onboard-rc"
    ssh-keygen -q -t ed25519 -N '' -f "$T/key"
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
DOMAIN=lab.example
HOSTS_PREFIX=ip.lab
SSH_PREFIX=lab
NAS_USER=nasowner
CONF
    printf '192.0.2.45 ip.lab.box-01\n192.0.2.46 ip.lab.box-02\n' > "$T/hosts"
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
    "-G "*) n="\${!#}"; echo "hostname \$n"; echo "hostkeyalias ip.lab.\$n"; exit 0 ;;
    *"/etc/exports"*) cat $T/exports; exit 0 ;;
    *".leases"*) cat $T/leases; exit 0 ;;
    *"command -v docker"*) [ -f $T/nodocker ] && exit 1; echo /usr/bin/docker; exit 0 ;;
    *sudo*) touch $T/renewed; exit 0 ;;
esac
exit 0
STUB
    cat > "$T/bin/ip" <<STUB
#!/bin/bash
echo "ip \$*" >> $T/log/calls
[ "\$1" = neigh ] || exit 0
i="\${!#}"; m="\$(cat $T/mac.\$i 2>/dev/null)"
if [ -n "\$m" ] && { [ -f $T/up.\$i ] || [ -f $T/renewed ]; }; then echo "\$i dev eth0 lladdr \$m REACHABLE"; fi
exit 0
STUB
    printf '#!/bin/bash\nexit 0\n' > "$T/bin/ping"
    cat > "$T/bin/getent" <<STUB
#!/bin/bash
awk -v n="\$2" '\$2==n{print \$1"  "\$2; f=1} END{exit !f}' $T/hosts
STUB
    chmod +x "$T/bin/"*
    setup_done
}
teardown() { common_teardown; }

nh() { bash /repo/onboard/new-host.sh --config "$T/onboard.conf" --add-host-config "$T/add-host.conf" --renew-wait 2 "$@"; }
two() { nh --class gpu --yes "$@" box-01 02:00:00:00:00:01 box-02 02:00:00:00:00:02; }
steps() { cat "$T/log/steps" 2>/dev/null || true; }
kinds() { awk '{print $1}' "$T/log/steps" | tr '\n' ' '; }

@test "new-host:--help 是中文說明,結束碼 0" {
    run bash /repo/onboard/new-host.sh --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"新主機上線"* ]]
    [[ "$output" == *"--from"* ]]
}

@test "new-host:兩台依序 add-host、onboard 前半、一次 NFS、onboard 後半" {
    run two
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(kinds)" = "add-host onboard onboard nfs onboard onboard " ]
    grep -q "^add-host add box-01 02:00:00:00:00:01 box-02 02:00:00:00:00:02 --config $T/add-host.conf --yes$" "$T/log/steps"
    sed -n 2p "$T/log/steps" | grep -q -- '--host box-01 --class gpu --name box-01 --no-nfs-allow --until ldap'
    sed -n 3p "$T/log/steps" | grep -q -- '--host box-02 '
    sed -n 5p "$T/log/steps" | grep -q -- '--host box-01 --class gpu --name box-01 --no-nfs-allow --from folders'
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
    ! grep -q '^nfs ' "$T/log/steps"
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

@test "new-host:--merge-to-ldap 時前半做到 uid(ldap 移到 uid 前面)" {
    run two --merge-to-ldap alice
    [ "$status" -eq 0 ]
    sed -n 2p "$T/log/steps" | grep -q -- '--until uid --merge-to-ldap alice'
}

@test "new-host:--login 只帶給前半段" {
    run two --login installer
    [ "$status" -eq 0 ]
    sed -n 2p "$T/log/steps" | grep -q -- '--login installer'
    ! sed -n 5p "$T/log/steps" | grep -q -- '--login'
}

@test "new-host:--from nfs 跳過 add-host 與前半段" {
    run two --from nfs
    [ "$status" -eq 0 ]
    [ "$(kinds)" = "nfs onboard onboard " ]
}

@test "new-host:--from syslog 只做後半段的那一步之後,不做 NFS" {
    run two --from syslog
    [ "$status" -eq 0 ]
    [ "$(kinds)" = "onboard onboard " ]
    grep -q -- '--from syslog' "$T/log/steps"
}

@test "new-host:--from admin 前半段從 admin 開始" {
    run two --from admin
    [ "$status" -eq 0 ]
    [ "$(kinds)" = "onboard onboard nfs onboard onboard " ]
    sed -n 1p "$T/log/steps" | grep -q -- '--from admin --until ldap'
}

@test "new-host:不認得的 --from 時停止,什麼都不做" {
    run two --from nope
    [ "$status" -ne 0 ]
    [[ "$output" == *"不認得的步驟"* ]]
    [ ! -s "$T/log/steps" ]
}

@test "new-host:某台失敗就停下,後面的主機不做,印出接著做的指令" {
    echo "box-01 4" > "$T/onboard-rc"
    run two
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(kinds)" = "add-host onboard " ]
    [[ "$output" == *"--from hostname"* ]]
}

@test "new-host:驗證有 NG 時結束碼 2,不說全部完成" {
    printf -- '--from 2\n' > "$T/onboard-rc"
    run two
    echo "$output"
    [ "$status" -eq 2 ]
    [[ "$output" != *"全部完成"* ]]
    [[ "$output" == *"NG"* ]]
}

@test "new-host:主機還沒拿到保留 IP 時,從 NAS 租約找現在的 IP,用同一個主機金鑰別名續租,等到保留 IP" {
    rm "$T/up.192.0.2.45"
    printf 'lease 192.0.2.160 {\n  binding state active;\n  hardware ethernet 02:00:00:00:00:01;\n}\n' > "$T/leases"
    run nh --class gpu --yes --login installer box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q 'ssh -t -o HostName=192.0.2.160 -o HostKeyAlias=ip.lab.box-01 installer@box-01 sudo' "$T/log/calls"
    [[ "$output" == *"192.0.2.45"* ]]
}

@test "new-host:已經在保留 IP 上時不續租" {
    run two
    [ "$status" -eq 0 ]
    ! grep -q 'ssh -t' "$T/log/calls"
}

@test "new-host:租約找不到時用 --current-ip" {
    rm "$T/up.192.0.2.45"
    run nh --class gpu --yes --current-ip box-01=192.0.2.170 box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q 'HostName=192.0.2.170' "$T/log/calls"
}

@test "new-host:租約找不到也沒有 --current-ip 時停止並說明" {
    rm "$T/up.192.0.2.45"
    run nh --class gpu --yes box-01 02:00:00:00:00:01
    [ "$status" -ne 0 ]
    [[ "$output" == *"--current-ip"* ]]
    ! grep -q '^onboard ' "$T/log/steps"
}

@test "new-host:續租後等不到保留 IP 就停止" {
    rm "$T/up.192.0.2.45" "$T/mac.192.0.2.45"
    printf 'lease 192.0.2.160 {\n  binding state active;\n  hardware ethernet 02:00:00:00:00:01;\n}\n' > "$T/leases"
    run nh --class gpu --yes box-01 02:00:00:00:00:01
    [ "$status" -ne 0 ]
    [[ "$output" == *"--from renew"* ]]
}

@test "new-host:DHCP_MODE=api 會多一次 NAS 登入,停止" {
    sed -i 's/DHCP_MODE=helper/DHCP_MODE=api/' "$T/add-host.conf"
    run two
    [ "$status" -ne 0 ]
    [[ "$output" == *"DHCP_MODE"* ]]
    [ ! -s "$T/log/steps" ]
}

@test "new-host:目標沒有 docker 而類別跳過 docker 時,做到 syslog 停下,說明裝好後 --from monitor" {
    touch "$T/nodocker"
    run nh --class gpu --yes box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 3 ]
    tail -n1 "$T/log/steps" | grep -q -- '--from folders --until syslog'
    [[ "$output" == *"--from monitor"* ]]
}

@test "new-host:--dry-run 不改東西、不登入 NAS、不續租,用 verify 檢查 onboard" {
    run nh --class gpu --dry-run box-01 02:00:00:00:00:01
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(kinds)" = "add-host onboard " ]
    grep -q -- '^add-host add box-01 02:00:00:00:00:01 --config .* --dry-run$' "$T/log/steps"
    grep -q -- '--from verify' "$T/log/steps"
    ! grep -q 'ssh -t' "$T/log/calls"
    [[ "$output" == *"已完成"* ]]
}

@test "new-host:--dry-run 列出 NFS 要加哪些 IP,不呼叫 nas-nfs-access" {
    printf '"/share/D/homes" 192.0.2.45(rw)\n"/share/D/lab-share" 10.0.0.9(rw)\n' > "$T/exports"
    run nh --class gpu --dry-run box-01 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    ! grep -q '^nfs ' "$T/log/steps"
    [[ "$output" == *"lab-share"*"192.0.2.45"* ]]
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
    stub ssh 'for a; do case "$a" in *SSH_CONNECTION*) echo 192.0.2.45 ;; *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host box-01 --class gpu --name box-01 --skip verify,monitor --no-nfs-allow
    echo "$output"
    [ "$status" -eq 0 ]
    ! grep -q '^nfs-real' "$T/log/steps"
}

@test "onboard info:列出步驟、資料夾、管理帳號、跳過的步驟" {
    run bash /repo/onboard/onboard.sh info --config "$T/onboard.conf" --class gpu
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'steps hostname admin tailscale timesync uid ldapca ldap folders docker syslog monitor gpu-exporter verify' <<< "$output"
    grep -qx 'shares homes,lab-share' <<< "$output"
    grep -qx 'admin opsadmin' <<< "$output"
    grep -qx 'skip docker' <<< "$output"
    grep -qx 'docker skip' <<< "$output"
    run bash /repo/onboard/onboard.sh info --config "$T/onboard.conf" --class gpu --merge-to-ldap alice
    grep -q '^steps .* ldap uid folders' <<< "$output"
}
