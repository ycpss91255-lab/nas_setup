#!/usr/bin/env bats

setup() {
    BATS_TEST_TMPDIR="${BATS_TEST_TMPDIR:-$(mktemp -d)}"
    export T="$BATS_TEST_TMPDIR" HOME="$BATS_TEST_TMPDIR/home" TMPDIR="$BATS_TEST_TMPDIR/tmp"
    cd "$T"
    mkdir -p bin "$HOME" "$TMPDIR" nas/{etc/config,etc/dhcp,var/lib/dhcpd,var/state/dhcp,proc/4321}
    export PATH="$T/bin:$PATH"
    install -D -m 755 "$BATS_TEST_DIRNAME/transport" station/bin/docker
    cp "$BATS_TEST_DIRNAME/fake-socket.py" .
    mkdir -p nas/sys/class/net/eth0
    echo 1 > nas/sys/class/net/eth0/carrier
    for tool in ssh curl ip getcfg; do
        install -m 755 "$BATS_TEST_DIRNAME/transport" "bin/$tool"
    done
    nm=nas/etc/config/nm_dhcpd.conf
    runtime=nas/etc/dhcp/dhcpd_eth0.conf
    pid=nas/var/lib/dhcpd/eth0.pid
    leases=nas/var/state/dhcp/dhcpd_eth0.leases
    printf '/usr/sbin/dhcpd\0-cf\0/etc/dhcp/dhcpd_eth0.conf\0' > nas/proc/4321/cmdline
    cat > nas/etc/config/nm.conf <<'CFG'
[interface2]
ifname=eth0
ip=192.0.2.2
subnet_mask=255.255.255.0
ip4_type=STATIC
CFG
    cat > conf <<CFG
DHCP_IF=eth0
RANGE_START=192.0.2.200
RANGE_END=192.0.2.249
MASK=255.255.255.0
GATEWAY=192.0.2.1
DNS1=192.0.2.3
DNS2=192.0.2.4
DOMAIN=example.com
LEASE_SEC=86400
RESERVED_FILE=$T/reserved
ALLOW_OTHER_DHCP=yes
CFG
    printf 'node-01 02:00:00:00:00:01 192.0.2.10\nnode-02 02:00:00:00:00:02 192.0.2.11\n' > reserved
    printf 'nas+pw&?=7\n' > pw
    chmod 600 pw
    touch mode
    python3 "$BATS_TEST_DIRNAME/fake-nas.py" 3>&- &
    server=$!
    for i in {1..100}; do [ ! -s port ] || break; sleep .03; done
    [ -s port ]
}

teardown() {
    if [ -n "${server:-}" ]; then
        kill "$server" || true
        wait "$server" || true
    fi
}

invoke() {
    : > calls
    : > writes
    : > argv
    : > docker.calls
    : > backups
    local start=$SECONDS
    run timeout 60 bash "$BATS_TEST_DIRNAME/../deploy.sh" "$@" --nas nas.example.com \
        --conf "$T/conf" --user owner --password-file "$T/pw" -y </dev/null
    if [ "$1" = here ]; then printf '# here 耗時 %s 秒\n' "$((SECONDS-start))" >&3; fi
    printf '%s' "$output" > output
    python3 - <<'PY'
import base64
import json
from pathlib import Path
from urllib.parse import unquote_to_bytes
secret = Path("pw").read_bytes().strip()
for file in ("argv", "output", "writes"):
    data = Path(file).read_bytes()
    for stream in (data, unquote_to_bytes(data)):
        assert secret not in stream and base64.b64encode(secret) not in stream
for line in Path("writes").read_text().splitlines():
    for entry in json.loads(line)["reserved_ip"]:
        assert entry["action"] in ("POST", "DELETE")
        assert entry["dhcp_interface"] == "eth0"
PY
    [ ! -e leak ]
    [ ! -e bad-request ]
    [ "$(grep -cx /cgi-bin/authLogin.cgi calls || true)" -le 1 ]
}

unchanged() {
    [ ! -s writes ]
    if grep -q /dhcpd/combo calls; then return 1; fi
    manifest > after
    diff -u before after
}

manifest() {
    find nas -type f -print0 | sort -z | xargs -0 sha256sum
}

snapshot() {
    manifest > before
}

expect_combo() {
    python3 - "$@" <<'PY'
import json
import sys
from pathlib import Path
rows = [json.loads(line) for line in Path("writes").read_text().splitlines()]
assert len(rows) == len(sys.argv) - 1
for row, action in zip(rows, sys.argv[1:]):
    assert set(row) == {"interface_setting", "vswitch_dhcpd", "dhcpd", "enable_dhcpd", "reserved_ip", "clear_client"}
    assert row["interface_setting"] == row["vswitch_dhcpd"] == row["clear_client"] == {}
    if action == "disable":
        assert row["dhcpd"] == {} and row["reserved_ip"] == []
        assert row["enable_dhcpd"] == dict(action="DELETE", dhcp_interface="eth0")
        continue
    old = action == "restore"
    assert row["enable_dhcpd"] == {}
    assert row["dhcpd"] == dict(action="PUT" if old else action, dhcp_interface="eth0",
        dhcp_ipRange_s="192.0.2.200", dhcp_ipRange_e="192.0.2.249", dhcp_mask="255.255.255.0",
        dhcp_gateway="192.0.2.1", dhcp_DNS="192.0.2.3,192.0.2.4", dhcp_DNSsuffix="example.com",
        dhcp_leaseTime=3600 if old else 86400, dhcp_WINSserver="", dhcp_bootFile="", dhcp_TFTPserver="")
    expected = []
    if action == "POST":
        expected.append(dict(action="POST", dhcp_interface="eth0", device_name="node-01",
                             reserved_mac="02:00:00:00:00:01", reserved_ip="192.0.2.10"))
    expected.append(dict(action="DELETE" if old else "POST", dhcp_interface="eth0", device_name="node-02",
                         reserved_mac="02:00:00:00:00:02", reserved_ip="192.0.2.11"))
    assert sorted(row["reserved_ip"], key=lambda r: r["device_name"]) == expected
PY
}

create() {
    invoke here
    [ "$status" = 0 ]
    expect_combo POST
    [ "$(grep -cx /cgi-bin/authLogin.cgi calls)" = 1 ]
    grep -qx /netmgr/api.fcgi/api/asd calls
    grep -q 'dhcp_status = enable' "$nm"
    grep -q 'fixed-address 192.0.2.11;' "$runtime"
    [ -s "$pid" ]
}

existing() {
    cp reserved full
    sed -i '2d' reserved
    sed -i 's/86400/3600/' conf
    invoke here
    [ "$status" = 0 ]
    grep -q 'max_lease_time = 3600' "$nm"
    mv full reserved
    sed -i 's/3600/86400/' conf
    snapshot
}

@test "首次建立沒有租約檔仍送出完整 POST，重跑不寫入" {
    [ ! -e "$leases" ]
    create
    grep -Fxq '這次寫入會重啟 DHCP' output
    snapshot
    for action in plan here; do
        invoke "$action"
        [ "$status" = 0 ]
        [[ "$output" != *這次寫入會重啟* ]]
        unchanged
    done
}

add_lease() {
    cat >> "$leases" <<EOF
lease 192.0.2.$1 {
  ends $2;
  binding state ${3:-active};
  next binding state free;
  hardware ethernet ${4:-02:00:00:00:ab:cd};
  client-hostname "lease-client";
}
EOF
}

@test "重啟後保留有效租約，租約備份與設定同名且權限為 600" {
    existing
    add_lease 200 '3 2099/01/01 00:00:00'
    invoke here --replace
    [ "$status" = 0 ]
    grep -q '^ok .*租約' output
    backup=$(sed -n 's/^原設定已備份至 //p' output)
    [ -f "$backup" ]
    [ "$(stat -c %a "$backup.leases")" = 600 ]
    cmp "$leases" "$backup.leases"
}

@test "清空只計最後一筆仍有效且未改為保留的租約，不還原設定" {
    existing
    add_lease 200 never
    add_lease 201 '3 2099/01/01 00:00:00'
    add_lease 202 never
    add_lease 202 never free
    add_lease 203 never active 02:00:00:00:00:02
    cp "$leases" original
    echo clear > mode
    invoke here --replace
    [ "$status" = 1 ]
    expect_combo PUT
    grep -q 'max_lease_time = 86400' "$nm"
    backup=$(sed -n 's/^原設定已備份至 //p' output)
    grep -Fxq "NG 2 筆租約在重啟後不見，備份在 $backup.leases" output
    cmp original "$backup.leases"
    [[ "$output" != *lease-client* && "$output" != *02:00:00:00:ab:cd* ]]
}

@test "只有過期租約時清空仍通過" {
    existing
    add_lease 200 '6 2000/01/01 00:00:00'
    echo clear > mode
    invoke here --replace
    [ "$status" = 0 ]
    grep -q '^ok .*租約' output
}

@test "同一位址改發給別台也算遺失" {
    existing
    add_lease 200 never
    echo reissue > mode
    invoke here --replace
    [ "$status" = 1 ]
    grep -q '^NG 1 筆租約在重啟後不見' output
}

@test "新範圍外的租約另列，不算失敗" {
    existing
    add_lease 150 never
    echo clear > mode
    invoke here --replace
    [ "$status" = 0 ]
    grep -q '^1 筆租約不在新的動態範圍內' output
}

@test "套用期間正常到期的租約不算遺失" {
    existing
    add_lease 200 "5 $(date -u -d '+2 seconds' '+%Y/%m/%d %H:%M:%S')"
    echo clear-slow > mode
    invoke here --replace
    [ "$status" = 0 ]
    grep -q '^ok .*租約' output
}

@test "已啟用但讀不到租約檔時不更新也不停用" {
    existing
    rm "$leases"
    snapshot
    for action in here remove; do
        invoke "$action" --replace
        [ "$status" = 1 ]
        [[ "$output" == *租約* ]]
        unchanged
    done
}

@test "停用只備份租約，清空也不比對" {
    create
    add_lease 200 never
    cp "$leases" original
    echo clear > mode
    invoke remove
    [ "$status" = 0 ]
    expect_combo disable
    backup=$(sed -n 's/^原設定已備份至 //p' output)
    cmp original "$backup.leases"
    [ ! -s "$leases" ]
}

expect_changes() {
    python3 - "$@" <<'PY'
import json
import sys
from pathlib import Path
actual = []
for line in Path("writes").read_text().splitlines():
    row = json.loads(line)
    op = row["dhcpd"].get("action", "-")
    if row["enable_dhcpd"]:
        assert row["enable_dhcpd"] == dict(action="DELETE", dhcp_interface="eth0")
        op = "disable"
    actual.append(" ".join([op] + [r["action"] + " " + r["reserved_ip"] for r in row["reserved_ip"]]))
assert actual == sys.argv[1:], actual
PY
}

@test "只移除一筆保留，不重送未變動的資料" {
    create
    sed -i '2d' reserved
    invoke here --replace
    [ "$status" = 0 ]
    expect_changes "PUT DELETE 192.0.2.11"
    grep -q node-01 "$nm"
    if grep -q node-02 "$nm"; then return 1; fi
}

@test "同一 MAC 改 IP 或同一 IP 改 MAC 先刪除再分包新增" {
    create
    sed -i '2s/192.0.2.11/192.0.2.12/' reserved
    invoke here --replace
    [ "$status" = 0 ]
    expect_changes "- DELETE 192.0.2.11" "PUT POST 192.0.2.12"
    sed -i '2s/:02 /:03 /' reserved
    invoke here --replace
    [ "$status" = 0 ]
    expect_changes "- DELETE 192.0.2.12" "PUT POST 192.0.2.12"
    grep -q '02:00:00:00:00:03' "$runtime"
}

@test "RESERVED_FILE 空檔搭配 --replace 逐筆移除既有保留" {
    create
    : > reserved
    invoke here --replace
    [ "$status" = 0 ]
    expect_changes "PUT DELETE 192.0.2.10 DELETE 192.0.2.11"
    [ "$(grep -Fxc 'reserved_ip = []' "$nm")" = 2 ]
}

@test "只完成刪除就回錯時，還原只補回原保留" {
    create
    snapshot
    sed -i '2s/192.0.2.11/192.0.2.12/' reserved
    echo error > mode
    invoke here --replace
    [ "$status" = 1 ]
    expect_changes "- DELETE 192.0.2.11" "PUT POST 192.0.2.11"
    sha256sum -c before
}

@test "改綁後回錯時，還原也先刪除新 IP 再補回原 IP" {
    create
    snapshot
    sed -i '2s/192.0.2.11/192.0.2.12/' reserved
    echo ok,error > mode
    invoke here --replace
    [ "$status" = 1 ]
    expect_changes "- DELETE 192.0.2.11" "PUT POST 192.0.2.12" "- DELETE 192.0.2.12" "PUT POST 192.0.2.11"
    sha256sum -c before
}

@test "首次建立失敗會刪除該介面設定" {
    snapshot
    echo error > mode
    invoke here
    [ "$status" = 1 ]
    expect_changes "POST POST 192.0.2.10 POST 192.0.2.11" DELETE
    manifest > after
    diff -u before after
}

@test "還原 PUT 被拒絕仍補回保留並停用原本停用的介面" {
    create
    invoke remove
    [ "$status" = 0 ]
    snapshot
    sed -i '2d' reserved
    echo error,reject > mode
    invoke here --replace
    [ "$status" = 1 ]
    expect_changes "PUT DELETE 192.0.2.11" "PUT POST 192.0.2.11" "- POST 192.0.2.11" disable
    [[ "$output" == *已還原* ]]
    [ ! -e "$pid" ]
    sha256sum -c before
}

@test "未指定 DNS2 時只送主要 DNS，不附帶空位址" {
    sed -i '/^DNS2=/d' conf
    invoke here
    [ "$status" = 0 ]
    python3 - <<'PY'
import json
from pathlib import Path
assert json.loads(Path("writes").read_text())["dhcpd"]["dhcp_DNS"] == "192.0.2.3"
PY
    grep -Fxq 'option domain-name-servers 192.0.2.3;' "$runtime"
}

@test "實際用 ISC dhcpd 檢查產生的設定" {
    command -v dhcpd >/dev/null || skip "測試映像未安裝 isc-dhcp-server"
    create
    dhcpd -t -cf "$T/$runtime"
}

@test "plan 列出差異，here 未給 --replace 時保留現況，確認後備份再 PUT" {
    existing
    invoke plan
    [ "$status" = 0 ]
    [[ "$output" == *3600* && "$output" == *86400* ]]
    grep -Fxq '這次寫入會重啟 DHCP' output
    unchanged
    invoke plan --strict
    [ "$status" = 1 ]
    [[ "$output" == *--replace* ]]
    unchanged
    invoke plan --strict --replace
    [ "$status" = 0 ]
    unchanged
    invoke here
    [[ "$output" == *--replace* && "$output" == *86400* ]]
    unchanged
    invoke here --replace
    [ "$status" = 0 ]
    expect_combo PUT
    grep -q '^0o600 ' backups
    grep -q 'max_lease_time = 86400' "$nm"
    grep -q 'fixed-address 192.0.2.11;' "$runtime"
}

@test "登入失敗、非管理員及兩種兩步驟回應都停止，不重試或詢問驗證碼" {
    snapshot
    for reason in deny nonadmin need_2sv need_2_step_verification; do
        echo "$reason" > mode
        invoke here
        [ "$status" = 1 ]
        [ "$(grep -cx /cgi-bin/authLogin.cgi calls)" = 1 ]
        if [[ "$reason" == need_* ]]; then
            [[ "$output" == *兩步驟* && "$output" != *輸入*驗證碼* ]]
        fi
        unchanged
    done
}

rollback() {
    existing
    echo "$1" > mode
    invoke here --replace
    [ "$status" = 1 ]
    expect_combo PUT restore
    sha256sum -c before
    [ -s "$pid" ]
}

@test "寫入後非首筆 err_code 失敗，還原租期與保留清單" {
    rollback error
}

@test "nm_dhcpd.conf 次要 DNS 讀回錯誤時還原" {
    rollback nm
}

@test "執行設定 host 數量相同但保留 IP 不符時還原" {
    rollback host
}

@test "寫入後 dhcpd 沒有啟動時還原" {
    rollback down
}

@test "check 唯讀，分別檢查持久設定、執行設定與介面程序" {
    create
    snapshot
    invoke check
    [ "$status" = 0 ]
    [[ "$output" == *ok* ]]
    unchanged
    for file in "$nm" "$runtime" nas/proc/4321/cmdline; do
        cp "$file" original
        case "$file" in
            "$nm") sed -i 's/node-02/node-03/' "$file" ;;
            "$runtime") sed -i 's/default-lease-time 86400/default-lease-time 300/' "$file" ;;
            *) printf 'dhcpd\0-cf\0/etc/dhcp/dhcpd_eth1.conf\0' > "$file" ;;
        esac
        snapshot
        invoke check
        [ "$status" = 1 ]
        [[ "$output" == *NG* ]]
        unchanged
        mv original "$file"
    done
}

@test "remove 只送 enable_dhcpd DELETE，保留現有設定與清單，重跑不寫入" {
    create
    sha256sum reserved > list
    sed 's/dhcp_status = enable/dhcp_status = disable/' "$nm" > disabled
    invoke remove
    [ "$status" = 0 ]
    expect_combo disable
    cmp disabled "$nm"
    [ ! -e "$pid" ]
    snapshot
    invoke remove
    [ "$status" = 0 ]
    unchanged
    sha256sum -c list
}

@test "拒絕未知鍵、非法字元、重複保留資料及動態範圍內的 IP" {
    snapshot
    cp conf valid
    for bad in 'UNKNOWN=x' 'LEASE_SEC=$(id)' 'DHCP_IF=../eth0'; do
        sed "/^${bad%%=*}=/d" valid > conf
        echo "$bad" >> conf
        invoke here
        [ "$status" = 2 ]
        unchanged
        cp valid conf
    done
    for bad in 'node-01 02:00:00:00:00:03 192.0.2.12' 'node-03 02:00:00:00:00:01 192.0.2.12' \
        'node-03 02:00:00:00:00:03 192.0.2.11' 'node-03 02:00:00:00:00:03 192.0.2.200'; do
        echo "$bad" >> reserved
        invoke here
        [ "$status" = 2 ]
        unchanged
        sed -i '$d' reserved
    done
}

@test "沒有終端機時一次列出缺少的必填鍵，連線前結束" {
    sed -i '/^MASK=/d; /^RANGE_END=/d; /^DNS1=/d' conf
    invoke here
    [ "$status" = 2 ]
    [[ "$output" == *MASK* && "$output" == *RANGE_END* && "$output" == *DNS1* ]]
    [ ! -s argv ]
}

@test "介面不存在、使用動態 IP 或不同網段時不寫入" {
    cp nas/etc/config/nm.conf card
    for change in 's/eth0/eth9/' 's/STATIC/DHCP/' 's/192.0.2.2/192.0.3.2/'; do
        sed "$change" card > nas/etc/config/nm.conf
        snapshot
        invoke here
        [ "$status" = 1 ]
        unchanged
    done
}

@test "沒有映像檔或探測失敗時需要人工確認" {
    sed -i '/^ALLOW_OTHER_DHCP=/d' conf
    touch no-image
    snapshot
    invoke plan
    [ "$status" = 0 ]
    [[ "$output" == *無法探測* && "$output" == *人工確認* ]]
    grep -q '^image inspect python:' docker.calls
    [ ! -e probe.py ]
    unchanged
    invoke plan --strict
    [ "$status" = 1 ]
    [[ "$output" == *ALLOW_OTHER_DHCP* ]]
    unchanged
    rm no-image
    touch probe-failed
    invoke here
    [ "$status" = 1 ]
    [[ "$output" == *無法探測* && "$output" == *ALLOW_OTHER_DHCP* ]]
    unchanged
}

@test "未啟用且無回應或只有本機回應時自動通過" {
    sed -i '/^ALLOW_OTHER_DHCP=/d' conf
    snapshot
    invoke plan --strict
    [ "$status" = 0 ]
    [[ "$output" == *"ok 探測沒有收到其他 DHCP 回應"* ]]
    image=$(awk '/^python:/ {print $1; exit}' "$BATS_TEST_DIRNAME/../../monitor/zabbix/images.lock")
    grep -Fx "image inspect $image" docker.calls
    grep -Fx "run --rm -i --pull never --network host --cap-drop ALL --cap-add NET_RAW --security-opt no-new-privileges --memory 64m --cpus 0.5 --read-only $image python - eth0" docker.calls
    cmp "$BATS_TEST_DIRNAME/../probe.py" probe.py
    unchanged
    invoke here
    [ "$status" = 0 ]
    echo '192.0.2.2 192.0.2.2' > servers
    snapshot
    invoke check
    [ "$status" = 0 ]
    [[ "$output" == *"ok 探測沒有收到其他 DHCP 回應"* ]]
    unchanged
}

@test "混合回應只列其他伺服器，預設禁止寫入" {
    sed -i '/^ALLOW_OTHER_DHCP=/d' conf
    printf '%s\n' '192.0.2.2 192.0.2.2' '192.0.2.9 192.0.2.9' > servers
    snapshot
    invoke plan
    [ "$status" = 0 ]
    grep -Fx '192.0.2.9 192.0.2.9' output
    [[ "$output" != *"192.0.2.2 192.0.2.2"* ]]
    unchanged
    invoke plan --strict
    [ "$status" = 1 ]
    [[ "$output" == *ALLOW_OTHER_DHCP* ]]
    unchanged
    invoke here
    [ "$status" = 1 ]
    unchanged
    echo ALLOW_OTHER_DHCP=yes >> conf
    invoke here
    [ "$status" = 0 ]
}

@test "來源或 Option 54 任一不同都列出兩個位址並阻止寫入" {
    sed -i '/^ALLOW_OTHER_DHCP=/d' conf
    printf '%s\n' '192.0.2.9 192.0.2.2' '192.0.2.2 192.0.2.8' > servers
    snapshot
    invoke here
    [ "$status" = 1 ]
    [[ "$output" == *需要確認其他* && "$output" != *DONE* ]]
    grep -Fx '192.0.2.9 192.0.2.2' output
    grep -Fx '192.0.2.2 192.0.2.8' output
    unchanged
}

@test "空輸出或只有回應而沒有完成標記都需要人工確認" {
    sed -i '/^ALLOW_OTHER_DHCP=/d' conf
    touch incomplete
    snapshot
    invoke plan --strict
    [ "$status" = 1 ]
    [[ "$output" == *無法探測* && "$output" != *"ok 探測"* ]]
    unchanged
    echo '192.0.2.9 192.0.2.2' > servers
    invoke here
    [ "$status" = 1 ]
    [[ "$output" == *無法探測* && "$output" != *需要確認其他* ]]
    unchanged
    echo ALLOW_OTHER_DHCP=yes >> conf
    invoke here
    [ "$status" = 0 ]
}

@test "設定完全相符時嚴格模式仍要檢查其他回應與探測失敗" {
    create
    sed -i '/^ALLOW_OTHER_DHCP=/d' conf
    snapshot
    echo '192.0.2.9 192.0.2.2' > servers
    invoke plan --strict
    [ "$status" = 1 ]
    [[ "$output" == *需要確認其他* && "$output" == *不寫入* ]]
    unchanged
    rm servers
    touch probe-failed
    invoke plan --strict
    [ "$status" = 1 ]
    [[ "$output" == *無法探測* && "$output" == *不寫入* ]]
    unchanged
    rm probe-failed
    invoke plan --strict
    [ "$status" = 0 ]
    [[ "$output" == *"ok 探測"* ]]
    unchanged
}

@test "介面沒有連線或無法讀取連線狀態時不能判定探測通過" {
    sed -i '/^ALLOW_OTHER_DHCP=/d' conf
    touch run-probe
    invoke plan --strict
    [ "$status" = 0 ]
    [[ "$output" == *"ok 探測"* ]]
    echo 0 > nas/sys/class/net/eth0/carrier
    invoke plan --strict
    [ "$status" = 1 ]
    [[ "$output" == *無法探測* && "$output" != *"ok 探測"* ]]
    rm nas/sys/class/net/eth0/carrier
    invoke plan --strict
    [ "$status" = 1 ]
    [[ "$output" == *無法探測* && "$output" != *"ok 探測"* ]]
}

@test "停用後再執行 here 會帶完整欄位重新啟用" {
    create
    invoke remove
    [ "$status" = 0 ]
    : > writes
    invoke here
    [ "$status" = 0 ]
    python3 - <<'PY'
import json
from pathlib import Path
rows = [json.loads(line) for line in Path("writes").read_text().splitlines()]
assert len(rows) == 1 and rows[0]["dhcpd"] == {} and rows[0]["reserved_ip"] == []
switch = rows[0]["enable_dhcpd"]
assert switch["action"] == "POST" and switch["dhcp_leaseTime"] == 86400
assert switch["dhcp_ipRange_s"] == "192.0.2.200" and switch["dhcp_DNS"] == "192.0.2.3,192.0.2.4"
PY
    grep -q 'dhcp_status = enable' "$nm"
}

@test "已啟用卻沒有回應時視為沒有其他 DHCP，NAS 收不到自己的回應" {
    existing
    sed -i '/^ALLOW_OTHER_DHCP=/d' conf
    invoke plan --strict --replace
    [ "$status" = 0 ]
    [[ "$output" == *"ok 探測沒有收到其他 DHCP 回應"* ]]
}

@test "組成 DISCOVER 並只接受同一筆交易的完整 OFFER" {
    python3 -B - "$BATS_TEST_DIRNAME/.." <<'PY'
import socket
import struct
import sys
sys.path.insert(0, sys.argv[1])
from probe import discover, offer

xid = 0x12345678
mac = bytes.fromhex("020102030405")
frame = discover(xid, mac)
assert frame[:14] == b"\xff" * 6 + mac + b"\x08\x00"
assert frame[14] == 0x45 and frame[23] == 17
assert frame[26:34] == b"\0" * 4 + b"\xff" * 4
assert sum(struct.unpack("!10H", frame[14:34])) % 65535 == 0
assert struct.unpack_from("!H", frame, 16)[0] == len(frame) - 14
assert struct.unpack_from("!HHH", frame, 34) == (68, 67, len(frame) - 34)
assert frame[42:54] == struct.pack("!BBBBIHH", 1, 1, 6, 0, xid, 0, 0x8000)
assert frame[70:76] == mac
assert frame[278:286] == bytes.fromhex("63825363350101ff")
assert offer(frame, xid, mac) is None

reply = bytearray(frame)
reply[26:30] = socket.inet_aton("192.0.2.1")
reply[24:26] = b"\0\0"
total = sum(struct.unpack("!10H", reply[14:34]))
struct.pack_into("!H", reply, 24, 65535 - total % 65535)
struct.pack_into("!HH", reply, 34, 67, 68)
reply[42] = 2
reply[284] = 2
assert offer(reply, xid, mac) == ("192.0.2.1", "192.0.2.1")
reply[285:292] = bytes.fromhex("3604c0000209ff")
assert offer(reply, xid, mac) == ("192.0.2.1", "192.0.2.9")
assert offer(reply, xid + 1, mac) is None
reply[70] ^= 1
assert offer(reply, xid, mac) is None
reply[70] ^= 1
for end in range(len(reply)):
    assert offer(reply[:end], xid, mac) is None
reply[284] = 5
assert offer(reply, xid, mac) is None
reply[284] = 2
reply[286] = 255
assert offer(reply, xid, mac) is None
PY
}

@test "第一次送出前有逾時，兩輪收完才輸出完成標記" {
    cp "$BATS_TEST_DIRNAME/../probe.py" .
    touch trace
    run python3 -B fake-socket.py eth0
    [ "$status" = 0 ]
    [ "$output" = "send 0 True
wait 2
send 2 True
wait 6
192.0.2.9 192.0.2.2
192.0.2.9 192.0.2.9
DONE" ]
}

@test "探測在第一次送出時觸發十五秒鬧鐘會以非零結束並需要人工確認" {
    sed -i '/^ALLOW_OTHER_DHCP=/d' conf
    touch run-probe expire
    invoke plan --strict
    [ "$(cat alarm)" = 15 ]
    [ -e armed ]
    [ "$(cat probe-status)" -ne 0 ]
    [ "$status" = 1 ]
    [[ "$output" == *無法探測* && "$output" != *"ok 探測"* ]]
}

@test "探測自行處理鬧鐘，在容器的一號程序也會結束" {
    run python3 -B - "$BATS_TEST_DIRNAME/../probe.py" <<'PY'
import builtins, io, runpy, signal, socket, sys
handlers = []
signal.alarm = lambda seconds: handlers.append(signal.getsignal(signal.SIGALRM))
def stop(*args):
    raise SystemExit(0)
socket.socket = stop
real = builtins.open
builtins.open = lambda path, *a, **k: io.StringIO("1") if str(path).endswith("/carrier") else real(path, *a, **k)
path = sys.argv[1]
sys.argv = [path, "eth0"]
try:
    runpy.run_path(path, run_name="__main__")
except SystemExit:
    pass
assert callable(handlers[0]), handlers
try:
    handlers[0](signal.SIGALRM, None)
except SystemExit as error:
    assert error.code not in (0, None)
else:
    raise AssertionError
PY
    [ "$status" -eq 0 ]
}
