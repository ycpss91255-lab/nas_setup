#!/usr/bin/env bats

SCRIPT="$BATS_TEST_DIRNAME/../inventory-check.sh"

setup() {
    T=""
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

teardown() { [ -z "$T" ] || rm -rf -- "$T"; }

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
    [[ "$output" != *"router"* ]]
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

@test "只讀:對 NAS 的命令完全等於 cat 兩個設定檔，各一次" {
    run check
    [ "$status" -eq 0 ]
    [ "$(cat "$T/ssh-nas-called")" = "$(printf 'cat /nas/dhcpd.conf\ncat /nas/lab.hosts')" ]
}

@test "設定檔路徑含 shell 特殊字元：結束碼 2,不連 NAS" {
    for p in '/nas/dhcpd.conf; id' '/nas/$(id)' 'nas/dhcpd.conf' '/nas/a b'; do
        run bash "$SCRIPT" --nas-ssh nas --dhcpd-conf "$p" --dns-hosts /nas/lab.hosts \
            --hosts-list "$T/hosts.list" --ssh-prefix site
        [ "$status" -eq 2 ]
        run bash "$SCRIPT" --nas-ssh nas --dhcpd-conf /nas/dhcpd.conf --dns-hosts "$p" \
            --hosts-list "$T/hosts.list" --ssh-prefix site
        [ "$status" -eq 2 ]
    done
    [ ! -e "$T/ssh-nas-called" ]
}

@test "--nas-ssh 以 - 開頭：結束碼 2,不連 NAS" {
    run bash "$SCRIPT" --nas-ssh -oProxyCommand=id --hosts-list "$T/hosts.list"
    [ "$status" -eq 2 ]
    [ ! -e "$T/ssh-nas-called" ]
}

@test "主機清單同名兩筆：結束碼 2,不連 NAS" {
    printf 'node-001 site.node-001\ngpu-001 site.gpu-001\ngpu-001 site.other\n' > "$T/hosts.list"
    run check
    [ "$status" -eq 2 ]
    [[ "$output" == *"gpu-001"* ]]
    [ ! -e "$T/ssh-nas-called" ]
}

@test "DHCP 同一個 IP 保留兩次：回報 NG" {
    cat >> "$T/nas/dhcpd.conf" <<'CONF'
host dup {
hardware ethernet 02:00:00:00:09:99;
fixed-address 192.0.2.141;
}
CONF
    run check
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG"*"192.0.2.141"*"重複"* ]]
}

@test "兩個保留 IP 對到同一個 DNS 名稱：回報 NG 並列出兩個 IP" {
    cat >> "$T/nas/dhcpd.conf" <<'CONF'
host 192.0.2.42 {
hardware ethernet 02:00:00:00:00:42;
fixed-address 192.0.2.42;
}
CONF
    printf '192.0.2.42     gpu-001.lab.example\n' >> "$T/nas/lab.hosts"
    run check
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG"*"gpu-001"*"192.0.2.141"*"192.0.2.42"* || "$output" == *"NG"*"gpu-001"*"192.0.2.42"*"192.0.2.141"* ]]
}

@test "結束後不留下暫存檔(成功與 NG 都一樣)" {
    mkdir "$T/tmp"
    TMPDIR="$T/tmp" run check
    [ "$status" -eq 0 ]
    [ -z "$(ls -A "$T/tmp")" ]
    printf 'node-001 site.node-001\n' > "$T/hosts.list"
    TMPDIR="$T/tmp" run check
    [ "$status" -eq 1 ]
    [ -z "$(ls -A "$T/tmp")" ]
}

@test "dhcpd 設定裡註解掉的 fixed-address 不算保留" {
    cat >> "$T/nas/dhcpd.conf" <<'CONF'
host old {
hardware ethernet 02:00:00:00:00:77;
#fixed-address 192.0.2.77;
# fixed-address 192.0.2.78;
}
CONF
    run check
    [ "$status" -eq 0 ]
    [[ "$output" != *"192.0.2.77"* ]]
    [[ "$output" != *"192.0.2.78"* ]]
}

@test "dhcpd 設定的 fixed-address 不是 IPv4:結束碼 2" {
    cat >> "$T/nas/dhcpd.conf" <<'CONF'
host named {
hardware ethernet 02:00:00:00:00:88;
fixed-address node-088.lab.example;
}
CONF
    run check
    [ "$status" -eq 2 ]
}

@test "主機清單是目錄或讀不到：結束碼 2,不連 NAS" {
    mkdir "$T/listdir"
    run bash "$SCRIPT" --nas-ssh nas --dhcpd-conf /nas/dhcpd.conf --dns-hosts /nas/lab.hosts \
        --hosts-list "$T/listdir" --ssh-prefix site
    [ "$status" -eq 2 ]
    [ ! -e "$T/ssh-nas-called" ]
}

@test "--ignore 的名稱不做 ssh 設定解析" {
    run check
    [ "$status" -eq 0 ]
    run grep -x 'site.router' "$T/ssh-G-called"
    [ "$status" -ne 0 ]
}

@test "沒給 --ssh-prefix:主機清單沒列的保留主機直接用名稱當 ssh 目標" {
    printf 'node-001 site.node-001\n' > "$T/hosts.list"
    printf 'site.node-001 ip.site.node-001\ngpu-001 ip.gpu-001\n' > "$T/sshmap"
    printf 'ip.site.node-001 192.0.2.21\nip.gpu-001 192.0.2.141\n' > "$T/dns"
    run bash "$SCRIPT" --nas-ssh nas --dhcpd-conf /nas/dhcpd.conf --dns-hosts /nas/lab.hosts \
        --hosts-list "$T/hosts.list" --ignore router
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG"*"gpu-001"*"主機清單沒有"* ]]
    [[ "$output" != *"解析不到"* ]]
    grep -qx 'gpu-001' "$T/ssh-G-called"
}

@test "ssh -G 輸出很長時(真實 OpenSSH)仍抓得到 IP" {
    run check
    [ "$status" -eq 0 ]
    [[ "$output" != *"解析不到"* ]]
}

@test "ssh 不讀這個腳本的標準輸入(不會吃掉迴圈要讀的資料)" {
    run check <<< "stdin-data"
    [ "$status" -eq 0 ]
    [ ! -s "$T/ssh-stdin" ]
}

@test "lab.hosts 是 CRLF 換行、沒有網域尾碼也對得上" {
    printf '192.0.2.21     node-001\r\n192.0.2.141    gpu-001\r\n192.0.2.250    router\r\n' > "$T/nas/lab.hosts"
    run check
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"*"node-001"*"192.0.2.21"* ]]
}

@test "lab.hosts 的行內註解不當成名稱" {
    printf '192.0.2.21 # node-001.lab.example\n192.0.2.21 node-001.lab.example # old\n192.0.2.141 gpu-001.lab.example\n192.0.2.250 router.lab.example\n' > "$T/nas/lab.hosts"
    run check
    [ "$status" -eq 0 ]
    [[ "$output" != *"#"* ]]
}

@test "lab.hosts 同一個 IP 有別名(同行或多行)時，主機清單列任一個名稱就算對上" {
    printf '192.0.2.21 alias-a.lab.example node-001.lab.example\n192.0.2.141 alias-b.lab.example\n192.0.2.141 gpu-001.lab.example\n192.0.2.250 router.lab.example\n' > "$T/nas/lab.hosts"
    run check
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"*"node-001"*"192.0.2.21"* ]]
    [[ "$output" == *"OK"*"gpu-001"*"192.0.2.141"* ]]
    [[ "$output" != *"alias-"* ]]
}

@test "dhcpd 設定是 CRLF、單行 host 區塊、行尾註解也解析得到" {
    printf 'host a { hardware ethernet 02:00:00:00:00:21; fixed-address 192.0.2.21; }\r\nhost b {\r\nhardware ethernet 02:00:00:00:01:41;\r\nfixed-address 192.0.2.141;#note\r\n}\r\nhost c { fixed-address 192.0.2.250; }\r\n' > "$T/nas/dhcpd.conf"
    run check
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"*"node-001"*"192.0.2.21"* ]]
    [[ "$output" == *"OK"*"gpu-001"*"192.0.2.141"* ]]
}

@test "--ssh-prefix 給空字串等於沒給" {
    printf 'node-001 site.node-001\n' > "$T/hosts.list"
    printf 'site.node-001 ip.site.node-001\ngpu-001 ip.gpu-001\n' > "$T/sshmap"
    printf 'ip.site.node-001 192.0.2.21\nip.gpu-001 192.0.2.141\n' > "$T/dns"
    run bash "$SCRIPT" --nas-ssh nas --dhcpd-conf /nas/dhcpd.conf --dns-hosts /nas/lab.hosts \
        --hosts-list "$T/hosts.list" --ssh-prefix "" --ignore router
    [ "$status" -eq 1 ]
    [[ "$output" != *"解析不到"* ]]
    grep -qx 'gpu-001' "$T/ssh-G-called"
}

@test "讀不到 NAS 的設定時，錯誤訊息附上 ssh 的原因" {
    run bash "$SCRIPT" --nas-ssh nas --dhcpd-conf /nas/missing.conf --dns-hosts /nas/lab.hosts \
        --hosts-list "$T/hosts.list"
    [ "$status" -eq 2 ]
    [[ "$output" == *"No such file"* ]]
}

@test "主機清單格式錯誤時報原檔的行號" {
    printf '# comment\n\nnode-001 site.node-001\nbad\n' > "$T/hosts.list"
    run check
    [ "$status" -eq 2 ]
    [[ "$output" == *"第 4 行"* ]]
}

@test "主機清單的 ssh 目標 user@host 格式要正確" {
    for t in '@node-001' 'a@@node-001' 'member@-x'; do
        printf 'node-001 %s\n' "$t" > "$T/hosts.list"
        run check
        [ "$status" -eq 2 ]
    done
    [ ! -e "$T/ssh-nas-called" ]
    printf 'node-001 member@node-001\n' > "$T/hosts.list"
    printf 'member@node-001 ip.site.node-001\n' > "$T/sshmap"
    run check
    [[ "$output" == *"OK"*"node-001"* ]]
}

@test "DNS 別名讓同一個名稱對到兩個保留 IP:回報 NG(別名在後面也要抓到)" {
    printf '192.0.2.21 node-001.lab.example\n192.0.2.141 gpu-001.lab.example node-001.lab.example\n192.0.2.250 router.lab.example\n' > "$T/nas/lab.hosts"
    run check
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG"*"node-001"*"192.0.2.21"*"192.0.2.141"* ]]
}

@test "ssh 目標解析到多個 IPv4:回報 NG 並列出全部" {
    printf 'ip.site.node-001 192.0.2.21\nip.site.gpu-001 192.0.2.141\nip.site.gpu-001 192.0.2.142\n' > "$T/dns"
    run check
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG"*"gpu-001"*"192.0.2.141"*"192.0.2.142"* ]]
}

@test "主機清單檔名像 awk 變數賦值(名稱=值)也照常讀檔" {
    cp "$T/hosts.list" "$T/env=lab.list"
    cd "$T"
    run bash "$SCRIPT" --nas-ssh nas --dhcpd-conf /nas/dhcpd.conf --dns-hosts /nas/lab.hosts \
        --hosts-list "env=lab.list" --ssh-prefix site --ignore router < /dev/null
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"*"node-001"* ]]
}

@test "主機清單格式錯誤時不把整行內容印出來" {
    printf 'node-001 site.node-001 tok-not-to-print\n' > "$T/hosts.list"
    run check
    [ "$status" -eq 2 ]
    [[ "$output" == *"第 1 行"* ]]
    [[ "$output" != *"tok-not-to-print"* ]]
}

@test "--ignore 給的是同一個 IP 的其他別名也算排除，不做 ssh 解析" {
    printf '192.0.2.21 node-001.lab.example\n192.0.2.141 gpu-001.lab.example\n192.0.2.250 ap.lab.example router.lab.example\n' > "$T/nas/lab.hosts"
    run check
    [ "$status" -eq 0 ]
    [[ "$output" != *"ap"*"NG"* && "$output" != *"NG"* ]]
    run grep -x 'site.ap' "$T/ssh-G-called"
    [ "$status" -ne 0 ]
}

@test "主機清單第一欄要是短名稱(不含 .)" {
    printf 'node-001.lab.example site.node-001\n' > "$T/hosts.list"
    run check
    [ "$status" -eq 2 ]
    [ ! -e "$T/ssh-nas-called" ]
}

@test "lab.hosts 不合法的名稱略過，不當成主機" {
    printf '192.0.2.21 node-001.lab.example\n192.0.2.141 gpu-001.lab.example\n192.0.2.250 .x -bad router.lab.example\n' > "$T/nas/lab.hosts"
    run check
    [ "$status" -eq 0 ]
    [[ "$output" != *"ssh 目標 )"* ]]
    [[ "$output" != *"-bad"* ]]
}

@test "dhcpd 設定註解裡有非 UTF-8 位元組也能解析" {
    printf '# \xff\xfe old\n' >> "$T/nas/dhcpd.conf"
    run check
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"*"node-001"* ]]
}

@test "執行中收到 TERM 也會清掉暫存檔" {
    mkdir "$T/tmp"
    TMPDIR="$T/tmp" FAKE_SLEEP=3 bash "$SCRIPT" --nas-ssh nas --dhcpd-conf /nas/dhcpd.conf \
        --dns-hosts /nas/lab.hosts --hosts-list "$T/hosts.list" --ssh-prefix site --ignore router &
    pid=$!
    sleep 1
    kill -TERM "$pid"
    wait "$pid" || true
    sleep 3
    [ -z "$(ls -A "$T/tmp")" ]
}

@test "dhcpd 同一個 host 區塊有兩個 fixed-address:結束碼 2" {
    cat >> "$T/nas/dhcpd.conf" <<'CONF'
host two {
hardware ethernet 02:00:00:00:00:66;
fixed-address 192.0.2.66;
fixed-address 192.0.2.67;
}
CONF
    run check
    [ "$status" -eq 2 ]
}

@test "dhcpd 的 host 區塊沒有結尾 }:結束碼 2" {
    printf 'host cut {\nhardware ethernet 02:00:00:00:00:66;\nfixed-address 192.0.2.66;\n' >> "$T/nas/dhcpd.conf"
    run check
    [ "$status" -eq 2 ]
}

@test "--ignore 給別名時，主機清單列的另一個別名也一起排除" {
    printf '192.0.2.21 node-001.lab.example\n192.0.2.141 gpu-001.lab.example\n192.0.2.250 ap.lab.example router.lab.example\n' > "$T/nas/lab.hosts"
    printf 'node-001 site.node-001\ngpu-001 site.gpu-001\nap site.ap\n' > "$T/hosts.list"
    run check
    [ "$status" -eq 0 ]
    [[ "$output" != *" ap "* ]]
    run grep -x 'site.ap' "$T/ssh-G-called"
    [ "$status" -ne 0 ]
}

@test "建不了暫存目錄：結束碼 2" {
    TMPDIR="$T/no-such-dir" run check
    [ "$status" -eq 2 ]
}

@test "找不到必要的工具(getent):結束碼 2,不連 NAS" {
    mkdir "$T/min"
    for c in awk python3 mktemp rm head tr cat sed yes seq; do
        ln -s "$(command -v "$c")" "$T/min/$c"
    done
    ln -s "$T/bin/ssh" "$T/min/ssh"
    PATH="$T/min" run "$BASH" "$SCRIPT" --nas-ssh nas --dhcpd-conf /nas/dhcpd.conf \
        --dns-hosts /nas/lab.hosts --hosts-list "$T/hosts.list" --ssh-prefix site --ignore router
    [ "$status" -eq 2 ]
    [[ "$output" == *"getent"* ]]
    [ ! -e "$T/ssh-nas-called" ]
}

@test "ssh 設定強制配置 TTY 時仍讀得到 NAS 設定" {
    FAKE_REQUEST_TTY=1 run check
    [ "$status" -eq 0 ]
}

@test "lab.hosts 不合法的網域名稱不算名稱" {
    printf '192.0.2.21 node-001.lab.example\n192.0.2.141 gpu-001..lab.example\n192.0.2.250 router.lab.example\n' > "$T/nas/lab.hosts"
    run check
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG"*"192.0.2.141"*"名稱"* ]]
}

@test "lab.hosts 名稱不分大小寫：大小寫不同的同名也算撞名" {
    printf '192.0.2.21 node-001.lab.example\n192.0.2.141 gpu-001.lab.example Node-001.lab.example\n192.0.2.250 router.lab.example\n' > "$T/nas/lab.hosts"
    run check
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG"*"node-001"*"192.0.2.21"*"192.0.2.141"* ]]
}

@test "--ignore 的 IP 和其他保留 IP 共用名稱時仍報撞名" {
    printf '192.0.2.21 node-001.lab.example\n192.0.2.141 gpu-001.lab.example\n192.0.2.250 router.lab.example node-001.lab.example\n' > "$T/nas/lab.hosts"
    run check
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG"*"node-001"*"192.0.2.21"*"192.0.2.250"* ]]
}

@test "dhcpd 的 host 區塊沒結尾就接下一個 host:結束碼 2" {
    printf 'host a {\nhardware ethernet 02:00:00:00:00:66;\nhost b {\nhardware ethernet 02:00:00:00:00:67;\nfixed-address 192.0.2.67;\n}\n' >> "$T/nas/dhcpd.conf"
    run check
    [ "$status" -eq 2 ]
}

@test "dhcpd 格式錯誤時不印出設定內容" {
    printf 'host bad {\nfixed-address 192.0.2.88 tok-not-to-print;\n}\n' >> "$T/nas/dhcpd.conf"
    run check
    [ "$status" -eq 2 ]
    [[ "$output" == *"bad"* ]]
    [[ "$output" != *"tok-not-to-print"* ]]
}

@test "--ignore 的名稱也在一般節點的 IP 上：報撞名，節點照常檢查" {
    printf '192.0.2.21 node-001.lab.example router.lab.example\n192.0.2.141 gpu-001.lab.example\n192.0.2.250 ap.lab.example router.lab.example\n' > "$T/nas/lab.hosts"
    run check
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG"*"router"*"192.0.2.21"*"192.0.2.250"* ]]
    [[ "$output" == *"OK"*"node-001"*"192.0.2.21"* ]]
}

@test "--ignore 的名稱出現在兩個保留 IP:報撞名" {
    printf 'host 192.0.2.251 {\nhardware ethernet 02:00:00:00:02:51;\nfixed-address 192.0.2.251;\n}\n' >> "$T/nas/dhcpd.conf"
    printf '192.0.2.251    router.lab.example\n' >> "$T/nas/lab.hosts"
    run check
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG"*"router"*"192.0.2.250"*"192.0.2.251"* ]]
}

@test "兩個被 --ignore 的設備共用別名：報撞名" {
    printf 'host 192.0.2.251 {\nhardware ethernet 02:00:00:00:02:51;\nfixed-address 192.0.2.251;\n}\n' >> "$T/nas/dhcpd.conf"
    printf '192.0.2.21 node-001.lab.example\n192.0.2.141 gpu-001.lab.example\n192.0.2.250 router.lab.example gw.lab.example\n192.0.2.251 switch.lab.example gw.lab.example\n' > "$T/nas/lab.hosts"
    run check --ignore router,switch
    [ "$status" -eq 1 ]
    [[ "$output" == *"NG"*"gw"*"192.0.2.250"*"192.0.2.251"* ]]
}
