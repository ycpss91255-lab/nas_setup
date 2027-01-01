setup() {
    export T="$BATS_TEST_TMPDIR" PATH="$BATS_TEST_DIRNAME:$PATH"
    cd "$T"
    tool="$BATS_TEST_DIRNAME/../cutover.sh"
    touch mode
    python3 "$BATS_TEST_DIRNAME/fake-nas.py" 3>&- &
    server=$!
    for i in {1..100}; do [ ! -s port ] || break; sleep .03; done
    [ -s port ]
    echo pw+xyz > pw
    chmod 600 pw
    cat > conf <<CFG
NAS_SSH=nas.example.net
NAS_USER=owner
NAS_PW_FILE=$T/pw
DHCP_IF=eth0
WAIT_SECONDS=1
BACKUP_DIR=$T/backups
CFG
    fixture
}

fixture() {
    cat > nm.conf <<'CFG'
[interface0]
ifname=eth0
ip=192.0.2.2
subnet_mask=255.255.255.0
domain_name_server4_1=192.0.2.3
domain_name_server4_2=
domain_name_server4_type=0
ip4_type=STATIC
mtu=1500
speed=0
default_gateway=192.0.2.1
extra=keep
CFG
    cat > nm_dhcpd.conf <<'CFG'
[interface1]
ifname = eth1
reserved_ip = other
[interface0]
ifname = eth0
dhcp_ip_range_s = 192.0.2.20
dhcp_ip_range_e = 192.0.2.90
dhcp_mask = 255.255.255.0
option_routers = 192.0.2.1
DNS_primary = 192.0.2.2
DNS_secondary = 192.0.2.3
max_lease_time = 86400
domain_name = example.net
next_server = 192.0.2.8
file_name = boot
netbios_name_servers = 192.0.2.9
reserved_ip = []
extra = keep
CFG
    printf 'option routers 192.0.2.1;\ndefault-lease-time 86400;\nmax-lease-time 86400;\nhost node { }\n' > dhcpd_eth0.conf
}

teardown() {
    kill "$server" || true
    wait "$server" || true
}

invoke() {
    run "$tool" --config conf "$@"
    [[ "$output" != *pw+xyz* && "$output" != *sidSecret* && ! -e leak ]]
}

@test "拒絕未知鍵、特殊字元與不合法值" {
    for bad in 'X=y' 'NAS_USER=$x' 'NAS_USER="x"' 'NAS_USER=x;y' 'NAS_USER=x\y' 'LEASE_SEC=0' 'DHCP_IF=../x' 'NAS_SSH=-V'; do
        echo "$bad" >> conf
        invoke prepare --dry-run
        [ "$status" != 0 ]
        sed -i '$d' conf
    done
    [ ! -e ssh.log ]
}

@test "預覽不需要密碼，不登入或備份" {
    rm pw
    invoke prepare --dry-run
    [ "$status" = 0 ]
    [[ "$output" == *dhcp_leaseTime*3600* && "$output" == *reserved_ip* && "$output" == *dhcpd* ]]
    [ ! -e calls ] && [ ! -e backups ]
}

@test "現況唯讀" {
    rm pw
    invoke status
    [ "$status" = 0 ]
    [[ "$output" == *86400* && "$output" == *192.0.2.1* && "$output" == *20002* ]]
    [ ! -e calls ] && [ ! -e backups ]
}

@test "備份、完整 PUT 只改租期、輪詢且不登出" {
    echo LEASE_SEC=7200 >> conf
    invoke prepare
    [ "$status" = 0 ]
    [ "$(xargs < calls)" = 'authLogin.cgi combo asd asd' ]
    [ ! -e logout ]
    jq -e '. == {interface_setting:{},vswitch_dhcpd:{},enable_dhcpd:{},reserved_ip:[],clear_client:{},dhcpd:{
        action:"PUT",dhcp_interface:"eth0",dhcp_ipRange_s:"192.0.2.20",dhcp_ipRange_e:"192.0.2.90",
        dhcp_WINSserver:"192.0.2.9",dhcp_TFTPserver:"192.0.2.8",dhcp_gateway:"192.0.2.1",
        dhcp_mask:"255.255.255.0",dhcp_DNS:"192.0.2.2,192.0.2.3",dhcp_leaseTime:7200,
        dhcp_DNSsuffix:"example.net",dhcp_bootFile:"boot"}}' put
    [ "$(stat -c %a backups/*-prepare)" = 700 ]
    [ "$(find backups -type f -perm 600 | wc -l)" = 8 ]
    grep -q 86400 backups/*/nm_dhcpd.conf
}

@test "密碼檔權限不符就停" {
    chmod 644 pw
    invoke prepare
    [ "$status" != 0 ]
    [ ! -e calls ]
}

@test "忽略舊網頁位址與憑證設定，請求只經 SSH 標準輸入傳遞" {
    printf 'NAS_WEB=https://old.example.net\nNAS_CACERT=/missing/ca.pem\n' >> conf
    invoke prepare
    [ "$status" = 0 ]
    [ "$(grep -c ' nas.example.net curl -q -sk ' ssh.log)" = 4 ]
    ! grep -Eq 'pw\+xyz|cHcreHl6|sidSecret|dhcp_leaseTime|pwd=' ssh.log || false
    [ ! -e logout ]
}

@test "遇到兩步驟驗證只登入一次，停止且不寫入" {
    for tag in need_2sv need_2_step_verification; do
        echo "$tag" > mode
        : > calls
        invoke prepare
        [ "$status" != 0 ]
        [[ "$output" == *兩步驟驗證* && "$output" != *驗證碼* ]]
        [ "$(cat calls)" = authLogin.cgi ]
        [ ! -e writes ]
    done
}

@test "登入失敗不重試" {
    echo deny > mode
    invoke prepare
    [ "$status" != 0 ]
    [ "$(cat calls)" = authLogin.cgi ]
}

@test "從終端機只問帳密" {
    sed -i '/^NAS_USER=/d;/^NAS_PW_FILE=/d' conf
    run python3 "$BATS_TEST_DIRNAME/terminal.py" "$tool"
    [ "$status" = 0 ]
    [ ! -e logout ]
    [ ! -e leak ]
    [ "$(grep -c authLogin calls)" = 1 ]
}

@test "帳號提示預設值可直接 Enter，不顯示密碼" {
    sed -i '/^NAS_PW_FILE=/d' conf
    run python3 "$BATS_TEST_DIRNAME/terminal_default.py" "$tool"
    [ "$status" = 0 ]
    [ ! -e logout ]
    [ ! -e leak ]
    [ "$(grep -c authLogin calls)" = 1 ]
}

@test "非目標鍵、其他介面保留、host、閘道、租期、程序或 API 異常都停止並提示還原" {
    for m in key reservation host router lease down error; do
        fixture
        rm -f logout down
        echo "$m" > mode
        invoke prepare
        [ "$status" != 0 ]
        [[ "$output" == *還原* ]]
        [ ! -e logout ]
    done
}

@test "欄位不完整不得寫入" {
    sed -i '/^file_name/d' nm_dhcpd.conf
    invoke prepare
    [ "$status" != 0 ]
    [ ! -e calls ]
}

@test "審查回歸測試" {
    PYTHONPATH="$BATS_TEST_DIRNAME/.." python3 "$BATS_TEST_DIRNAME/review.py"
}

@test "還原租期重新讀回並檢查程序" {
    rm pw
    echo "HELPER_DIR=$T/helper" >> conf
    invoke restore-lease --seconds 7200
    [ "$status" = 0 ]
    grep -q 7200 nm_dhcpd.conf
    [ ! -e calls ]
    grep -q 86400 backups/*-restore-lease/nm_dhcpd.conf
    grep -q "BatchMode=yes.*requests/.*tmp.*mv " ssh.log
    grep -qx "lease 7200" helper/requests/*.req
    [ "$(grep -c /proc/123/cmdline ssh.log)" = 2 ]
}

full_config() {
    sed -n '/^GW=/,$p' "$BATS_TEST_DIRNAME/../cutover.conf.example" >> conf
    printf 'HOSTS_LIST=%s/list\nSUDO_PW_FILE=%s/pw\n' "$T" "$T" >> conf
    echo 'node node.example.net' > list
    printf '192.0.2.1 jump gw\n192.0.2.4 sim\n' > hosts
}

@test "輪詢時 SSH 斷一次會繼續等結果，不重送寫入" {
    echo asd > drop
    invoke prepare
    [ "$status" = 0 ]
    [ "$(xargs < calls)" = 'authLogin.cgi combo asd asd' ]
}

@test "輪詢時 SSH 一直斷線就停止並說明，不重送寫入" {
    echo asd-always > drop
    invoke prepare
    [ "$status" != 0 ]
    [[ "$output" == *"經 SSH 呼叫 NAS API 失敗"* ]]
    [ "$(wc -l < dropped)" = 4 ]
    [ "$(xargs < calls)" = 'authLogin.cgi combo' ]
}

@test "輪詢時 NAS 回 HTTP 錯誤就停止，不當成 SSH 斷線重試" {
    echo asd403 > mode
    invoke prepare
    [ "$status" != 0 ]
    [[ "$output" == *"HTTP 200"* ]]
    [ "$(xargs < calls)" = 'authLogin.cgi combo asd' ]
}

@test "寫入後 SSH 斷線時失敗並顯示原因，不重送寫入" {
    echo combo > drop
    invoke prepare
    [ "$status" != 0 ]
    [[ "$output" == *"ssh: 連線中斷"* ]]
    [ "$(xargs < calls)" = 'authLogin.cgi combo' ]
}

@test "切換遇到兩步驟驗證時只登入一次，不切換也不寫入" {
    full_config
    echo need_2sv > mode
    invoke cutover --yes
    [ "$status" != 0 ]
    [[ "$output" == *兩步驟驗證* ]]
    [ "$(cat calls)" = authLogin.cgi ]
    [ ! -e writes ]
    ! grep -Eq 'jump-gateway.sh (strict-off|apply|rollback)|hosts.bak-' ssh.log || false
}

@test "還原時登入失敗或要求兩步驟驗證，只登入一次，仍回復跳板機" {
    full_config
    for m in deny need_2sv; do
        echo "$m" > mode
        : > calls
        : > ssh.log
        invoke rollback
        [ "$status" != 0 ]
        [[ "$output" == *還原失敗項目*nas*dhcp* ]]
        [ "$(cat calls)" = authLogin.cgi ]
        grep -q 'jump-gateway.sh rollback' ssh.log
        [ ! -e writes ]
    done
}

@test "切換和離線還原各登入一次，完整帶入 NAS 介面並保留租期" {
    full_config
    invoke cutover --yes
    [ "$status" = 0 ]
    [ "$(grep -c authLogin calls)" = 1 ]
    [ ! -e logout ]
    jq -es 'length==2 and .[0].interface_setting=={} and .[0].dhcpd==.[1].dhcpd and
        .[0].dhcpd.dhcp_leaseTime==86400 and .[0].dhcpd.dhcp_gateway=="192.0.2.4" and
        .[1].interface_setting=={dhcp_interface:"eth0",interface:"eth0",ip:"192.0.2.2",mask:"255.255.255.0",
        dns1:"192.0.2.2",dns2:"203.0.113.53",dns_type:1,gw:"192.0.2.4",ip4_type:"STATIC",mtu:"1500",speed:"auto"}' writes
    [[ "$output" == *owner* ]]
    grep -q "speed = 0" nm.conf
    grep -q 'sim gw' hosts
    grep -q 'sync --full' ssh.log
    grep -q 'jump-gateway.sh applied' ssh.log
    test -f backups/current.json
    test -f "$(ls hosts.bak-*-gateway)"
    sed -i 's/default-lease-time 86400/default-lease-time 42/' dhcpd_eth0.conf
    grep -q 'jump-gateway.sh strict' ssh.log
    grep -q 'jump-gateway.sh confirm' ssh.log
    rm ssh.log
    invoke rollback
    [ "$status" = 0 ]
    [ "$(grep -c authLogin calls)" = 2 ]
    [ ! -e logout ]
    [ "$(cat gateway)" = 192.0.2.1 ]
    grep -q 'jump gw' hosts
    grep -q 'option_routers = 192.0.2.1' nm_dhcpd.conf
    ! grep -v ' nas.example.net curl -q -sk ' ssh.log | grep -q curl || false
    ! grep -Eq 'corp_routes|pw\+xyz|sidSecret|dhcp_leaseTime' ssh.log || false
}

@test "sudo 密碼空白時連線前停止" {
    full_config
    : > pw
    invoke cutover --yes
    [ "$status" != 0 ]
    [ ! -e ssh.log ]
}

@test "dns 失敗後續跑只搬移別名並完成驗證與確認" {
    full_config
    sed -i 's/jump gw/jump/' hosts
    invoke cutover --yes
    [ "$status" != 0 ]
    [[ "$output" == *"dns NG"* ]]
    sed -i 's/jump$/jump gw/' hosts
    invoke cutover --from dns --yes
    [ "$status" = 0 ]
    [ "$(grep -c authLogin calls)" = 1 ]
    [ "$(grep -c 'sync --full' ssh.log)" = 1 ]
    [ "$(grep -c 'jump-gateway.sh apply' ssh.log)" = 1 ]
    [ "$(wc -l < writes)" = 2 ]
    diff -u <(printf '192.0.2.1 jump\n192.0.2.4 sim gw\n') hosts
    grep -q 'jump-gateway.sh confirm' ssh.log
    invoke cutover --from bogus --yes
    [ "$status" != 0 ]
}

@test "沒有交易時不得續跑" {
    full_config
    invoke cutover --from dns --yes
    [ "$status" != 0 ]
}

@test "小幫手回錯或回成功但閘道變動都停止" {
    echo "HELPER_DIR=$T/helper" >> conf
    for m in error router; do
        echo "$m" > mode
        invoke restore-lease --seconds 7200
        [ "$status" != 0 ]
        [[ "$output" == *還原* ]]
        [ ! -e calls ]
    done
}

@test "備援 DNS 可空，無效位址與缺少連接埠回中文錯誤" {
    full_config
    echo NAS_DNS2= >> conf
    invoke cutover --dry-run
    [ "$status" = 0 ]
    for bad in NAS_DNS=x NAS_DNS2=x PROBE_IP=x DNS_SERVER=x CORP_PROBE=x:53 CORP_PROBE=192.0.2.8; do
        echo "$bad" >> conf
        invoke cutover --dry-run
        [ "$status" != 0 ]
        [[ "$output" == *錯誤*"${bad%%=*}"* ]]
        sed -i '$d' conf
    done
}

@test "還原租期拒絕不安全的路徑和超出範圍的秒數" {
    echo 'HELPER_DIR=/tmp/a&b' >> conf
    invoke restore-lease --seconds 600
    [ "$status" != 0 ]
    echo "HELPER_DIR=$T/helper" >> conf
    for n in 599 604801 0600; do
        invoke restore-lease --seconds "$n"
        [ "$status" != 0 ]
    done
    [ ! -e ssh.log ]
}

@test "獨立租期 client 收到 INT 或 TERM 就收回等待中的請求" {
    touch pending
    python3 - <<'PY'
import pathlib, signal, subprocess, time
for sig in (signal.SIGINT, signal.SIGTERM):
    ready = pathlib.Path("waiting")
    ready.unlink(missing_ok=True)
    with subprocess.Popen(["bash", "/repo/network/nas-dhcp-client.sh", "nas.example.net",
                           str(pathlib.Path.cwd() / "helper"), "7200"]) as client:
        for _ in range(200):
            if ready.exists():
                break
            time.sleep(.01)
        assert ready.exists()
        client.send_signal(sig)
        assert client.wait(timeout=2) == 128 + sig
        assert not list(pathlib.Path("helper/requests").glob("*.req"))
PY
}

@test "還原租期逾時會送 TERM 並等 client 收回請求" {
    echo "HELPER_DIR=$T/helper" >> conf
    touch pending
    cat > sitecustomize.py <<'PY'
import pathlib, subprocess, time
wait = subprocess.Popen.wait
def expire(proc, timeout=None):
    if "nas-dhcp-client.sh" in str(proc.args) and timeout is not None and timeout >= 100:
        pathlib.Path("timeout").write_text(str(int(timeout)))
        for _ in range(200):
            if pathlib.Path("waiting").exists():
                raise subprocess.TimeoutExpired(proc.args, timeout)
            time.sleep(.01)
    return wait(proc, timeout)
subprocess.Popen.wait = expire
PY
    export PYTHONPATH="$T"
    invoke restore-lease --seconds 7200
    [ "$status" != 0 ]
    [ -f waiting ]
    [ "$(cat timeout)" -ge 180 ]
    [ -z "$(compgen -G 'helper/requests/*.req')" ]
}
