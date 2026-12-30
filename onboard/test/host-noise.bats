#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    export ROOT="$BATS_TEST_TMPDIR"
    export PATH="$ROOT/bin:$PATH"
    mkdir -p "$ROOT"/{bin,etc/netplan,etc/logrotate.d,etc/systemd/network,run/systemd/network}
    plan="$ROOT/etc/netplan/main.yaml"
    echo 'renderer: NetworkManager' > "$plan"
    old="$ROOT/etc/logrotate.d/cloud-init"
    echo sample | tee "$old" > "$old-base"
    touch "$ROOT/actions"
    cat > "$ROOT/bin/systemctl" <<'SH'
#!/bin/bash
case "$1" in
    is-active) echo "${ACTIVE:-active}" ;;
    is-enabled) echo "${STATE:-enabled}" ;;
    list-unit-files)
        [ "${TEMPLATE:-}" != 1 ] || echo 'getty@.service enabled'
        echo 'once.service enabled enabled'
        echo 'other.service enabled enabled'
        ;;
    show)
        [ "$2" != getty@.service ] || exit 1
        echo systemd-networkd.service
        ;;
    cat) echo '[Unit]'; echo "ConditionPathExists=!/${2%.service}" ;;
    *) echo "$*" >> "$ROOT/actions" ;;
esac
SH
    touch "$ROOT/once" "$ROOT/other"
    printf '%s\n' '#!/bin/bash' 'echo "1 lo loopback carrier unmanaged"' 'echo "2 eth ether routable ${SETUP:-unmanaged}"' > "$ROOT/bin/networkctl"
    printf '%s\n' '#!/bin/bash' 'echo " /etc/logrotate.d/cloud-init hash ${FLAG-obsolete}"' > "$ROOT/bin/dpkg-query"
    printf '%s\n' '#!/bin/bash' 'echo "$*" >> "$ROOT/actions"' 'exit "${FAIL:-0}"' > "$ROOT/bin/logrotate"
    chmod +x "$ROOT/bin/"*
}

noise() { bash /repo/onboard/host-noise.sh "$@"; }

@test "先停用已完成的相依服務，再停用及遮罩三個單元，重跑不重複處理" {
    noise here
    units='systemd-networkd.socket systemd-networkd.service systemd-networkd-wait-online.service'
    diff - <(head -4 "$ROOT/actions") <<TXT
disable once.service
disable other.service
disable --now $units
mask $units
TXT
    cmp "$old-base" "$ROOT"/var/backups/nas-setup/logrotate.d-cloud-init.bak-*
    [ ! -e "$old" ]
    grep -Fx -- "--debug $ROOT/etc/logrotate.conf" "$ROOT/actions"
    export STATE=masked
    run noise here
    [ "$status" = 0 ]
    [[ "$output" == *已處理* ]]
    [ "$(wc -l < "$ROOT/actions")" = 5 ]
}

@test "啟用清單含範本單元時仍處理相依服務並停用及遮罩 networkd" {
    TEMPLATE=1 noise here
    grep -Fx 'disable once.service' "$ROOT/actions"
    grep -F 'disable --now systemd-networkd.socket systemd-networkd.service' "$ROOT/actions"
    grep -F 'mask systemd-networkd.socket systemd-networkd.service' "$ROOT/actions"
}

@test "有未完成的相依服務時全部保留，仍處理重複設定" {
    rm "$ROOT/other"
    run noise here
    [ "$status" = 0 ]
    [[ "$output" == *警告*other.service* ]]
    [ "$(wc -l < "$ROOT/actions")" = 1 ]
    [ ! -e "$old" ]
}

@test "逐一檢查管理程式、介面、設定檔與 netplan" {
    rm "$old"
    ACTIVE=inactive noise here
    SETUP=configured noise here
    for f in "$ROOT/etc/systemd/network/a.network" "$ROOT/run/systemd/network/b.netdev"; do
        touch "$f"
        noise here
        rm "$f"
    done
    echo '  renderer: "networkd"' >> "$plan"
    noise here
    printf '%s\n' 'network:' '  renderer: NetworkManager' '  ethernets:' '    eth:' '      renderer :' '        networkd' > "$plan"
    noise here
    echo '# renderer: NetworkManager' > "$plan"
    noise here
    [ ! -s "$ROOT/actions" ]
}

@test "檢查與預演不修改" {
    echo 'network: {version: 2, renderer: "NetworkManager"}' > "$plan"
    run noise check
    [ "$status" = 0 ]
    for unit in systemd-networkd.{service,socket} systemd-networkd-wait-online.service; do
        [[ "$output" == *"$unit"*enabled*active* ]]
    done
    [[ "$output" == *"networkd 適用"* ]]
    noise here --dry-run
    [ -f "$old" ]
    [ ! -s "$ROOT/actions" ]
}

@test "非過時、內容不同或缺少新版都保留" {
    export STATE=masked
    FLAG=current noise here
    echo different > "$old-base"
    noise here
    rm "$old-base"
    noise here
    [ -f "$old" ]
    [ ! -s "$ROOT/actions" ]
}

@test "輪替檢查失敗會還原並報錯" {
    export FAIL=1 STATE=masked
    run noise here
    [ "$status" != 0 ]
    [[ "$output" == *還原* ]]
    cmp "$old" "$old-base"
}
