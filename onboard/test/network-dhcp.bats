#!/usr/bin/env bats

load helper

setup() {
    common_setup
    unset SSH_CONNECTION
    export NET_ROOT="$T/root" NET_SYS="$T/sys/class/net" NET_WAIT=1
    NP="$NET_ROOT/etc/netplan"
    NM="$NET_ROOT/etc/NetworkManager/system-connections"
    CLOUD="$NET_ROOT/etc/cloud/cloud.cfg.d"
    YAML="$NP/01-nas-dhcp.yaml"
    CFG="$CLOUD/99-nas-disable-network.cfg"
    LOG="$NET_ROOT/var/log/nas-network-dhcp.log"
    mkdir -p "$NP" "$NM" "$CLOUD" "$NET_ROOT/var/log" "$NET_SYS"/{eno1,eno2}/device
    printf 'network:\n  version: 2\n  ethernets:\n    eno1:\n      addresses: [192.0.2.10/24]\n' > "$NP/50-static.yaml"
    printf 'network:\n  version: 2\n  ethernets:\n    eno2:\n      dhcp4: true\n' > "$NP/90-NM-old.yaml"
    echo keep > "$NP/notes"
    printf '[connection]\nid=office\ntype=ethernet\ninterface-name=eno2\n' > "$NM/office.nmconnection"
    printf '[connection]\nid=home\ntype=wifi\n' > "$NM/home"
    echo 'preserve_hostname: true' > "$CLOUD/10-local.cfg"
    echo 'default via 192.0.2.1 dev eno1 proto dhcp metric 100' > "$T/route"
    echo '2: eno1    inet 192.0.2.10/24 scope global eno1' > "$T/addr"
    touch "$T/active" "$T/log/calls"
    stub ip 'case "$*" in
        "-4 route show default") cat "$T/route" ;;
        "route get 198.51.100.8") echo "198.51.100.8 via 192.0.2.1 dev eno2 src 192.0.2.10" ;;
        "-4 -o addr show dev eno1 scope global") cat "$T/addr" ;;
        "-4 -o addr show dev eno2 scope global") exit 0 ;;
        *) exit 1 ;;
    esac'
    stub netplan 'case "$*" in
        generate) cp -a "$NET_ROOT/etc" "$T/generated"; [ ! -e "$T/generate-fail" ] ;;
        apply) cp -a "$NET_ROOT/etc" "$T/apply-$(grep -cx "netplan apply" "$T/log/calls")" ;;
        *) exit 1 ;;
    esac'
    stub nmcli
    stub systemctl '[[ " $* " == *" is-active "* && "$*" == *NetworkManager* ]] || exit 1
    if [ -e "$T/active" ]; then echo active; else echo inactive; exit 3; fi'
    stub systemd-run
    stub ping '[ ! -e "$T/fail-${@: -1}" ]'
    setup_done
}
teardown() { common_teardown; }
dhcp() { bash /repo/onboard/network-dhcp.sh "$@"; }

dynamic_addr() {
    echo '2: eno1    inet 192.0.2.20/24 brd 192.0.2.255 scope global dynamic eno1' > "$T/addr"
}

ready() {
    dynamic_addr
    rm "$NP"/*.yaml "$NM/office.nmconnection" "$NM/home"
    printf 'network:\n  version: 2\n  renderer: NetworkManager\n  ethernets:\n    eno1:\n      dhcp4: true\n' > "$YAML"
    chmod 600 "$YAML"
    echo 'network: {config: disabled}' > "$CFG"
}

snapshot() {
    find "$NET_ROOT" -printf '%p %m %i %T@\n' | sort
    find "$NET_ROOT" -type f -exec sha256sum {} + | sort
}

unchanged() {
    [ "$(snapshot)" = "$before" ]
    run grep -E '^(netplan|nmcli|systemd-run|ping) ' "$T/log/calls"
    [ "$status" -eq 1 ]
}

refused() {
    local reason="$1"
    shift
    before="$(snapshot)"
    run dhcp here "$@"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$reason"* ]]
    unchanged
}

assert_yaml() {
    [ "$(printf '%s\n' "$NP"/*.yaml)" = "$YAML" ]
    [ "$(stat -c %a "$YAML")" = 600 ]
    python3 - "$YAML" "$1" "$2" <<'PY'
import sys, yaml
path, renderer, iface = sys.argv[1:]
with open(path) as f:
    network = yaml.safe_load(f)["network"]
assert network["renderer"] == renderer
assert network["ethernets"] == {iface: {"dhcp4": True}}
PY
}

prepare_apply() {
    cp -a "$NET_ROOT/etc" "$T/original"
    run dhcp here "$@"
    echo "$output"
    [ "$status" -eq 0 ]
    local backups=("$NP".bak-*)
    [ "${#backups[@]}" -eq 1 ]
    stamp="${backups[0]##*.bak-}"
    [[ "$stamp" =~ ^[0-9]{8}-[0-9]{6}$ ]]
    [ -f "$YAML" ]
    [ -z "$(ls -A "$NM")" ]
    [ "$(cat "$CFG")" = 'network: {config: disabled}' ]
}

assert_restored() {
    local etc="$1"
    diff -r "$T/original/netplan" "$etc/netplan"
    diff -r "$T/original/NetworkManager/system-connections" "$etc/NetworkManager/system-connections"
    diff -r "$T/original/cloud/cloud.cfg.d" "$etc/cloud/cloud.cfg.d"
}

expect_rollback() {
    run dhcp apply --iface eno1 --backup "$stamp" "$@"
    echo "$output"
    [ "$status" -ne 0 ]
    grep -q '已還原' "$LOG"
    [ "$(calls | grep -cx 'netplan apply')" -eq 2 ]
    [ -f "$T/apply-1/netplan/01-nas-dhcp.yaml" ]
    assert_restored "$T/apply-2"
    assert_restored "$NET_ROOT/etc"
    [ "$(stat -c '%a %U:%G' "$NP" "$NM")" = "$(stat -c '%a %U:%G' "$T/original/netplan" "$T/original/NetworkManager/system-connections")" ]
}

check_failed() {
    before="$(snapshot)"
    run dhcp check --iface eno1
    echo "$output"
    [ "$status" -eq 1 ]
    grep -Eiq "$1" <<< "$output"
    unchanged
}

@test "network-dhcp:預演列出備份、移除及寫入的檔案，完全不改檔" {
    before="$(snapshot)"
    run dhcp here --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" =~ 備份|bak-|backup ]]
    for name in netplan system-connections 50-static.yaml 90-NM-old.yaml office.nmconnection home 01-nas-dhcp.yaml 99-nas-disable-network.cfg; do
        [[ "$output" == *"$name"* ]]
    done
    unchanged
}

@test "network-dhcp:依預設路由改用 DHCP，完整備份兩個目錄並交給背景服務套用" {
    prepare_apply --nas nas.local
    [[ "$output" == *"/var/log/nas-network-dhcp.log"* ]]
    calls | grep -Fxq 'ip -4 route show default'
    assert_yaml NetworkManager eno1
    cmp "$T/original/netplan/notes" "$NP/notes"
    cmp "$T/original/cloud/cloud.cfg.d/10-local.cfg" "$CLOUD/10-local.cfg"
    [ "$(stat -c %a "$NP.bak-$stamp")" = 700 ]
    [ "$(stat -c %a "$NM.bak-$stamp")" = 700 ]
    diff -r "$T/original/netplan" "$NP.bak-$stamp"
    diff -r "$T/original/NetworkManager/system-connections" "$NM.bak-$stamp"
    diff -r "$T/generated" "$NET_ROOT/etc"
    [ "$(calls | awk '/^(netplan|systemd-run) / {print $1,$2}')" = $'netplan generate\nsystemd-run --unit' ]
    unit="$(calls | grep '^systemd-run ')"
    [[ "$unit" == "systemd-run --unit nas-network-dhcp --collect bash /"* ]]
    [[ "$unit" == *" apply --iface eno1 --backup $stamp --nas nas.local" ]]
    copy="$(awk '{print $6}' <<< "$unit")"
    [ "$copy" != /repo/onboard/network-dhcp.sh ] || false
    cmp /repo/onboard/network-dhcp.sh "$copy"
}

@test "network-dhcp:指定另一張有線網卡且 NetworkManager 未啟用時使用 networkd" {
    rm "$T/active"
    run dhcp here --iface eno2
    [ "$status" -eq 0 ]
    assert_yaml networkd eno2
    calls | grep -q ' apply --iface eno2 '
}

@test "network-dhcp:SSH 用戶端走不同網卡時停止且不改檔" {
    export SSH_CONNECTION='198.51.100.8 54321 192.0.2.10 22'
    refused SSH --iface eno1
    calls | grep -Fxq 'ip route get 198.51.100.8'
}

@test "network-dhcp:sudo 清掉 SSH_CONNECTION 時仍從上層程序找到 SSH 用戶端" {
    before="$(snapshot)"
    run env SSH_CONNECTION='198.51.100.8 54321 192.0.2.10 22' bash -c 'env -u SSH_CONNECTION bash /repo/onboard/network-dhcp.sh here --iface eno1; exit $?'
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *SSH* ]]
    unchanged
}

@test "network-dhcp:無線網卡即使有實體裝置也停止且不改檔" {
    mkdir "$NET_SYS/eno1/wireless"
    refused eno1
}

@test "network-dhcp:沒有實體裝置的網卡停止且不改檔" {
    rmdir "$NET_SYS/eno1/device"
    refused eno1
}

@test "network-dhcp:遇到橋接、綁定等特殊 netplan 設定時列出檔名且不改檔" {
    for kind in bridges bonds vlans tunnels vrfs nm-devices modems dummy-devices virtual-ethernets openvswitch '"unknown"'; do
        printf 'network:\n  version: 2\n  %s: {}\n' "$kind" > "$NP/30-special.yaml"
        refused 30-special.yaml
    done
}

@test "network-dhcp:遇到 VPN 等特殊 NetworkManager 連線時列出檔名且不改檔" {
    for kind in vpn bridge bond vlan wireguard tun gsm dummy unknown; do
        printf '[connection]\nid=special\ntype=%s\n' "$kind" > "$NM/special.nmconnection"
        refused special.nmconnection
    done
}

@test "network-dhcp:缺少 netplan 指令時停止且不改檔" {
    rm "$T/bin/netplan"
    run command -v netplan
    [ "$status" -ne 0 ]
    refused netplan
}

@test "network-dhcp:拒絕流式 network、無法辨識的鍵與巢狀 openvswitch" {
    for data in 'network: {version: 2}' 'network: []' 'network:\n  broken' " 'bridges': {}" 'ethernets: *alias' 'ethernets:\n  eno1:\n    "openvswitch": {}' 'ethernets: {eno1: {openvswitch: {}}}'; do
        printf '%b\n' "$data" > "$NP/extra.yaml"
        refused extra.yaml
    done
}

@test "network-dhcp:接受空檔、註解、引號鍵與沒有 network 的區塊設定" {
    touch "$NP/empty.yaml"
    echo '  # bridges: {}' > "$NP/comment.yaml"
    printf '"network":\n  "version": 2\n' > "$NP/quoted.yaml"
    printf "version: 2\n'ethernets':\n  eno3:\n    dhcp4: true\n" > "$NP/root.yaml"
    prepare_apply
}

@test "network-dhcp:拒絕 NM 從屬連線，只看 connection 段，保留 loopback 及無 type 的檔" {
    for key in master controller slave-type port-type; do
        printf '[connection]\n%s = br0\ntype=ethernet\n' "$key" > "$NM/port"
        refused port
    done
    printf '[connection]\ntype=802-3-ethernet\n[ethernet]\nmaster=x\ntype=other\n' > "$NM/port"
    printf '[connection]\ntype=802-11-wireless\n' > "$NM/wlan"
    printf '[connection]\ntype=loopback\n' > "$NM/lo"
    printf '[connection]\ncontroller=x\n' > "$NM/other"
    run dhcp here
    [ "$status" -eq 0 ]
    [ "$(ls "$NM")" = $'lo\nother' ]
}

@test "network-dhcp:set-name 需要 MAC 並保留介面名稱" {
    echo '      "set-name": eno1' >> "$NP/50-static.yaml"
    refused MAC
    echo 02:00:00:00:00:01 > "$NET_SYS/eno1/address"
    prepare_apply
    grep -Fx '      match: {macaddress: "02:00:00:00:00:01"}' "$YAML"
    grep -Fx '      set-name: "eno1"' "$YAML"
    dynamic_addr
    dhcp check
}

@test "network-dhcp:重跑先換入新檔才刪舊檔，失敗還原原有 DHCP 檔" {
    cp "$NP/50-static.yaml" "$YAML"
    stub mv '[[ -f "${@: -2:1}" && -f "$NET_ROOT/etc/netplan/50-static.yaml" && -f "$NET_ROOT/etc/NetworkManager/system-connections/home" ]] || exit 1
    /bin/mv "$@"'
    prepare_apply
    calls | grep "^mv .*01-nas-dhcp.yaml$"
    cmp "$T/original/netplan/01-nas-dhcp.yaml" "$NP.bak-$stamp/01-nas-dhcp.yaml"
    expect_rollback
}

@test "network-dhcp:套用逾時立即還原，還原也限制 60 秒" {
    prepare_apply
    dynamic_addr
    stub timeout 'if [[ "$*" == "-k 5 60 netplan apply" && ! -e "$T/apply-1" ]]; then
        netplan apply
        exit 124
    fi
    exec /usr/bin/timeout "$@"'
    expect_rollback
    [ "$(calls | grep -cx 'timeout -k 5 60 netplan apply')" -eq 2 ]
    [ "$(calls | grep -cx 'timeout -k 5 60 nmcli connection reload')" -eq 2 ]
}

@test "network-dhcp:還原時 nmcli 卡住也會被逾時中止，仍套用還原後的 netplan" {
    prepare_apply
    stub nmcli 'if [ -e "$T/apply-1" ]; then exec sleep 30; fi'
    stub timeout 'if [ "$1" = -k ]; then shift 3; exec /usr/bin/timeout -k 1 1 "$@"; fi
    if [ "$1" = 60 ]; then shift; exec /usr/bin/timeout 1 "$@"; fi
    exec /usr/bin/timeout "$@"'
    SECONDS=0
    run dhcp apply --iface eno1 --backup "$stamp"
    [ "$status" -ne 0 ]
    [ "$SECONDS" -lt 20 ]
    [ "$(calls | grep -cx 'netplan apply')" -eq 2 ]
    assert_restored "$NET_ROOT/etc"
}

@test "network-dhcp:netplan 複製失敗保留現有檔且不再套用，仍還原 NM 和 cloud" {
    prepare_apply
    touch "$NP/extra"
    stub cp '[[ "$*" != *netplan.bak-* ]] || exit 1
    exec /bin/cp "$@"'
    run dhcp apply --iface eno1 --backup "$stamp"
    [ "$status" -ne 0 ]
    grep -q '還原未完成' "$LOG"
    [ -f "$NP/extra" ]
    [ -f "$YAML" ]
    [ "$(calls | grep -cx 'netplan apply')" -eq 1 ]
    diff -r "$NM.bak-$stamp" "$NM"
    [ ! -e "$CFG" ]
}

@test "network-dhcp:NM 複製失敗仍套用還原成功的 netplan" {
    prepare_apply
    touch "$NM/extra" "$NP/extra"
    stub cp '[[ "$*" != *system-connections.bak-* ]] || exit 1
    exec /bin/cp "$@"'
    run dhcp apply --iface eno1 --backup "$stamp"
    [ "$status" -ne 0 ]
    grep -q '還原未完成' "$LOG"
    [ -f "$NM/extra" ]
    diff -r "$NP.bak-$stamp" "$T/apply-2/netplan"
}

@test "network-dhcp:cloud-init 忽略註解和非 cfg 檔" {
    echo '  # network: {config: disabled}' > "$CLOUD/20-comment.cfg"
    echo 'network: {config: disabled}' > "$CLOUD/30-old.cfg.bak"
    prepare_apply
}

@test "network-dhcp:cloud-init 還原失敗仍套用還原成功的 netplan" {
    prepare_apply
    rm "$CFG"
    mkdir "$CFG"
    run dhcp apply --iface eno1 --backup "$stamp"
    [ "$status" -ne 0 ]
    grep -q '還原未完成' "$LOG"
    diff -r "$NP.bak-$stamp" "$T/apply-2/netplan"
}

@test "network-dhcp:check 要求指定介面的 DHCP 且沒有靜態或無線設定" {
    ready
    cp "$YAML" "$T/valid"
    for edit in 's/eno1/eno2/' 's/true/false/' '/dhcp4/d'; do
        sed "$edit" "$T/valid" > "$YAML"
        check_failed netplan
    done
    sed 's/true/false/' "$T/valid" > "$YAML"
    printf '    eno2:\n      dhcp4: true\n' >> "$YAML"
    check_failed netplan
    for line in '      addresses: []' '      "gateway4": 192.0.2.1' '      routes: []' '  wifis: {}'; do
        cat "$T/valid" > "$YAML"
        echo "$line" >> "$YAML"
        check_failed netplan
    done
}

@test "network-dhcp:交給 systemd-run 時前景忽略 HUP" {
    stub systemd-run 'kill -HUP "$PPID"; sleep 0.1'
    prepare_apply
}

@test "network-dhcp:拒絕選項或含非法字元的 NAS，接受 IPv6" {
    for host in -c 'nas local' 'nas/x' nas_test; do
        refused NAS --nas "$host"
    done
    prepare_apply --nas 2001:db8::1
}

@test "network-dhcp:連線失敗一次後重新累計三次成功" {
    export NET_WAIT=8
    prepare_apply
    dynamic_addr
    stub ping '[[ "$(grep -c "^ping " "$T/log/calls")" != 2 ]]'
    stub sleep 'exec /bin/sleep "$@"'
    dhcp apply --iface eno1 --backup "$stamp"
    [ "$(calls | grep -c '^ping ')" -eq 5 ]
    [ "$(calls | grep -cx 'sleep 1')" -eq 4 ]
}

@test "network-dhcp:手動還原說明涵蓋最後一次套用、斷電與原目錄權限" {
    section="$(sed -n '/^### 網路改用 DHCP/,/^### 主機設定/p' /repo/onboard/README.md)"
    [[ "$section" == *最後一次*時間戳*OK* ]]
    [[ "$section" == *'記錄出現 `OK` 之前斷電不會自動還原，要在主控台照手動還原做'* ]]
    [[ "$section" == *'sudo cp -a '*'/.'*'sudo chmod '*01-nas-dhcp.yaml* ]]
}

@test "network-dhcp:產生設定失敗時還原三處設定且不套用" {
    cp -a "$NET_ROOT/etc" "$T/original"
    touch "$T/generate-fail"
    run dhcp here
    [ "$status" -ne 0 ]
    [ -f "$T/generated/netplan/01-nas-dhcp.yaml" ]
    [ -z "$(ls -A "$T/generated/NetworkManager/system-connections")" ]
    [ -f "$T/generated/cloud/cloud.cfg.d/99-nas-disable-network.cfg" ]
    assert_restored "$NET_ROOT/etc"
    run grep -E '^(netplan apply|systemd-run |nmcli )' "$T/log/calls"
    [ "$status" -eq 1 ]
}

@test "network-dhcp:套用前重新載入連線，取得動態位址且閘道與 NAS 可達時記錄成功" {
    export NET_WAIT=5
    prepare_apply --nas nas.local
    dynamic_addr
    : > "$T/log/calls"
    run dhcp apply --iface eno1 --backup "$stamp" --nas nas.local
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(calls | grep -E '^(nmcli|netplan) ')" = $'nmcli connection reload\nnetplan apply' ]
    calls | grep -Fxq 'ip -4 -o addr show dev eno1 scope global'
    calls | grep -Fxq 'ip -4 route show default'
    calls | grep -E '^ping .*192\.0\.2\.1$'
    [ "$(calls | grep -Ec '^ping .*nas\.local$')" -eq 3 ]
    grep -wq OK "$LOG"
    assert_yaml NetworkManager eno1
    [ -z "$(ls -A "$NM")" ]
    [ -f "$CFG" ]
}

@test "network-dhcp:未指定 NAS 時只需閘道可達，使用 networkd 不重新載入 NM" {
    export NET_WAIT=0
    rm "$T/active"
    prepare_apply
    dynamic_addr
    run dhcp apply --iface eno1 --backup "$stamp"
    [ "$status" -eq 0 ]
    grep -wq OK "$LOG"
    [ "$(calls | grep -Ec '^ping .*192\.0\.2\.1$')" -eq 1 ]
    run grep '^nmcli ' "$T/log/calls"
    [ "$status" -eq 1 ]
}

@test "network-dhcp:套用後仍是固定位址，逾時還原三處設定並回傳失敗" {
    prepare_apply
    expect_rollback
}

@test "network-dhcp:取得動態位址但預設路由走另一張網卡時還原" {
    prepare_apply
    dynamic_addr
    echo 'default via 192.0.2.1 dev eno2' > "$T/route"
    expect_rollback
}

@test "network-dhcp:取得動態位址但閘道無法連通時還原" {
    prepare_apply
    dynamic_addr
    touch "$T/fail-192.0.2.1"
    expect_rollback
    calls | grep -E '^ping .*192\.0\.2\.1$'
}

@test "network-dhcp:閘道可達但指定的 NAS 無法連通時還原" {
    prepare_apply --nas nas.local
    dynamic_addr
    touch "$T/fail-nas.local"
    expect_rollback --nas nas.local
    calls | grep -E '^ping .*nas\.local$'
}

@test "network-dhcp:檢查動態位址及三處設定都合格時成功" {
    ready
    before="$(snapshot)"
    run dhcp check
    [ "$status" -eq 0 ]
    unchanged
}

@test "network-dhcp:檢查時指出固定位址不合格" {
    ready
    sed -i 's/ dynamic / /' "$T/addr"
    check_failed 'dynamic|DHCP|動態|固定'
}

@test "network-dhcp:檢查指定網卡沒有位址時不合格" {
    ready
    run dhcp check --iface eno2
    [ "$status" -eq 1 ]
    grep -Eiq 'eno2|位址|IPv4|dynamic|DHCP' <<< "$output"
}

@test "network-dhcp:檢查缺少指定的 DHCP 設定檔時不合格" {
    ready
    mv "$YAML" "$NP/02-other.yaml"
    check_failed 'netplan|yaml'
    rm "$NP/02-other.yaml"
    check_failed 'netplan|yaml'
}

@test "network-dhcp:檢查多出一般或 NetworkManager 同步的 YAML 時不合格" {
    ready
    for name in 50-static.yaml 90-NM-extra.yaml; do
        cp "$YAML" "$NP/$name"
        check_failed 'netplan|yaml|90-NM'
        rm "$NP/$name"
    done
}

@test "network-dhcp:檢查仍有有線或無線連線設定時各自不合格" {
    ready
    for kind in ethernet wifi; do
        printf '[connection]\nid=leftover\ntype=%s\n' "$kind" > "$NM/leftover"
        check_failed 'NetworkManager|NM|system-connections|ethernet|wi-?fi|有線|無線|leftover'
    done
}

@test "network-dhcp:檢查未停用 cloud-init 網路設定時不合格" {
    ready
    rm "$CFG"
    check_failed 'cloud'
}

@test "network-dhcp:沒有 cloud-init 設定目錄時不建立且檢查合格" {
    rm "$CLOUD/10-local.cfg"
    rmdir "$CLOUD"
    run dhcp here
    [ "$status" -eq 0 ]
    run test -e "$CLOUD"
    [ "$status" -eq 1 ]
    dynamic_addr
    run dhcp check
    [ "$status" -eq 0 ]
}

@test "network-dhcp:其他檔案已停用 cloud-init 網路設定時不新增檔案" {
    printf 'network:\n  config: disabled\n' > "$CLOUD/80-custom.cfg"
    cp -a "$CLOUD" "$T/cloud-before"
    run dhcp here
    [ "$status" -eq 0 ]
    assert_yaml NetworkManager eno1
    diff -r "$T/cloud-before" "$CLOUD"
    dynamic_addr
    run dhcp check
    [ "$status" -eq 0 ]
}

@test "network-dhcp:改成 DHCP 後重跑說明不用改，不再備份或呼叫 netplan" {
    prepare_apply
    dynamic_addr
    : > "$T/log/calls"
    before="$(snapshot)"
    run dhcp here
    [ "$status" -eq 0 ]
    [[ "$output" =~ 不用|不需|無需|不必|已符合|已是|已設定|略過|跳過|不變|不改 ]]
    unchanged
}
