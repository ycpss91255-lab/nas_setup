#!/usr/bin/env bats

SCRIPT="$BATS_TEST_DIRNAME/../inventory-check.sh"

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"
    mkdir -p "$T/bin" "$T/nas"
    cp "$BATS_TEST_DIRNAME/fake-inventory-ssh.sh" "$T/bin/ssh"
    cp "$BATS_TEST_DIRNAME/fake-inventory-getent.sh" "$T/bin/getent"
    chmod +x "$T/bin/ssh" "$T/bin/getent"
    export PATH="$T/bin:$PATH" FAKE_DIR="$T"
    cat > "$T/nas/dhcpd.conf" <<'EOF'
subnet 192.0.2.0 netmask 255.255.255.0 {
range 192.0.2.150 192.0.2.249;
host 192.0.2.21 {
hardware ethernet 02:00:00:00:00:21;
fixed-address 192.0.2.21;
}
host 192.0.2.141 {
hardware ethernet 02:00:00:00:01:41;
fixed-address 192.0.2.141;
}
host 192.0.2.250 {
hardware ethernet 02:00:00:00:02:50;
fixed-address 192.0.2.250;
}
}
EOF
    cat > "$T/nas/lab.hosts" <<'EOF'
192.0.2.2      nas.lab.example
192.0.2.21     node-001.lab.example
192.0.2.141    gpu-001.lab.example
192.0.2.250    router.lab.example
EOF
    printf 'node-001 site.node-001\ngpu-001 site.gpu-001\n' > "$T/hosts.list"
    printf 'site.node-001 ip.site.node-001\nsite.gpu-001 ip.site.gpu-001\n' > "$T/sshmap"
    printf 'ip.site.node-001 192.0.2.21\nip.site.gpu-001 192.0.2.141\n' > "$T/dns"
}

teardown() { rm -rf "$T"; }

check() {
    bash "$SCRIPT" --nas-ssh nas --dhcpd-conf /nas/dhcpd.conf --dns-hosts /nas/lab.hosts \
        --hosts-list "$T/hosts.list" --ssh-prefix site --ignore router "$@"
}

@test "--help 用中文說明用法" {
    run bash "$SCRIPT" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"用法"* ]]
    [[ "$output" == *"--hosts-list"* ]]
}

@test "三邊一致時結束碼 0,每台列 OK" {
    run check
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"*"node-001"*"192.0.2.21"* ]]
    [[ "$output" == *"OK"*"gpu-001"*"192.0.2.141"* ]]
    [[ "$output" != *"NG"* ]]
}

@test "NAS 有保留、主機清單沒有：回報 NG,結束碼 1" {
    printf 'node-001 site.node-001\n' > "$T/hosts.list"
    run check
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG"*"gpu-001"*"192.0.2.141"*"主機清單"* ]]
}

@test "ssh 設定解析不到 IP:回報 NG" {
    printf 'site.node-001 ip.site.node-001\n' > "$T/sshmap"
    run check
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG"*"gpu-001"*"ssh"* ]]
}

@test "ssh 設定連到的 IP 和保留不同：回報 NG 並列出兩個 IP" {
    printf 'ip.site.node-001 192.0.2.21\nip.site.gpu-001 198.51.100.73\n' > "$T/dns"
    run check
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG"*"gpu-001"*"198.51.100.73"*"192.0.2.141"* ]]
}

@test "主機清單有、NAS 沒有保留：回報 NG" {
    printf 'node-001 site.node-001\ngpu-001 site.gpu-001\nold-002 site.old-002\n' > "$T/hosts.list"
    printf 'site.node-001 ip.site.node-001\nsite.gpu-001 ip.site.gpu-001\nsite.old-002 ip.site.old-002\n' > "$T/sshmap"
    printf 'ip.site.node-001 192.0.2.21\nip.site.gpu-001 192.0.2.141\nip.site.old-002 192.0.2.99\n' > "$T/dns"
    run check
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG"*"old-002"*"保留"* ]]
}

@test "--ignore 的名稱不檢查;沒給時 router 也要在清單裡" {
    run bash "$SCRIPT" --nas-ssh nas --dhcpd-conf /nas/dhcpd.conf --dns-hosts /nas/lab.hosts \
        --hosts-list "$T/hosts.list" --ssh-prefix site
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG"*"router"* ]]
    run check
    [ "$status" -eq 0 ]
    [[ "$output" != *"router"*"NG"* ]]
}

@test "保留的 IP 在 DNS 沒有名稱：回報 NG" {
    sed -i '/router/d' "$T/nas/lab.hosts"
    run check
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG"*"192.0.2.250"*"名稱"* ]]
}

@test "主機清單格式錯誤：結束碼 2,不連 NAS" {
    printf 'node-001\n' > "$T/hosts.list"
    run check
    [ "$status" -eq 2 ]
    [ ! -e "$T/ssh-nas-called" ]
}

@test "讀不到 NAS 的設定：結束碼 2" {
    run bash "$SCRIPT" --nas-ssh nas --dhcpd-conf /nas/missing.conf --dns-hosts /nas/lab.hosts \
        --hosts-list "$T/hosts.list" --ssh-prefix site
    [ "$status" -eq 2 ]
    [[ "$output" == *"讀不到"* ]]
}

@test "只讀:對 NAS 只執行 cat" {
    run check
    [ "$status" -eq 0 ]
    run grep -v '^cat ' "$T/ssh-nas-called"
    [ "$status" -ne 0 ]
}
