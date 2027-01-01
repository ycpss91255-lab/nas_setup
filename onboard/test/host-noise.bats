#!/usr/bin/env bats

setup() {
    unset ROOT HOST_NOISE_MOVED
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    ROOT="$(mktemp -d)"
    export ROOT
    export PATH="$ROOT/bin:$PATH"
    mkdir -p "$ROOT"/{bin,etc/netplan,etc/logrotate.d,etc/systemd/network,run/systemd/network}
    plan="$ROOT/etc/netplan/main.yaml"
    echo 'network: {renderer: NetworkManager}' > "$plan"
    old="$ROOT/etc/logrotate.d/cloud-init"
    echo sample | tee "$old" > "$old-base"
    touch "$ROOT/actions"
    cat > "$ROOT/bin/systemctl" <<'SH'
#!/bin/bash
case "$1" in
    is-active) echo "${ACTIVE:-active}" ;;
    is-enabled)
        if [ "${STATE:-}" = masked ]; then echo masked; exit 0; fi
        if [ -f "$ROOT/$2.disabled" ]; then
            if [ "$2" = other.service ]; then echo "${AFTER:-disabled}"; else echo disabled; fi
            exit 1
        fi
        if [ "$2" = other.service ]; then echo "${BEFORE:-enabled}"; else echo "${STATE:-enabled}"; fi ;;
    disable)
        echo "$*" >> "$ROOT/actions"
        shift
        if [ "$1" = --now ]; then shift; fi
        for unit in "$@"; do
            touch "$ROOT/$unit.disabled"
            [ "$unit" != "${FAIL_UNIT:-}" ] || exit 1
        done ;;
    enable)
        echo "$*" >> "$ROOT/actions"
        rm -f "$ROOT/$2.disabled" ;;
    list-unit-files)
        if [ "${EXTRA:-}" = 1 ]; then echo "systemd-networkd-resolve-hook.socket masked enabled"; fi
        [ "${TEMPLATE:-}" != 1 ] || echo 'getty@.service enabled'
        echo 'once.service enabled enabled'
        echo 'other.service enabled enabled'
        ;;
    show)
        if [[ "$3 $4 $5" = "-p RequiredBy,RequisiteOf,BoundBy --value" || "$3 $4 $5" = "-p RequiredBy,BoundBy --value" ]]; then
            if [[ "$4" == *RequisiteOf* && "$2" = "${REQUIRED_TARGET:-}" ]]; then echo pending.service; fi
            case "$2" in
                systemd-networkd.service) echo "once.service other.service"; echo "${BOUND:-}" ;;
                systemd-networkd.socket) [ "${SHOW_FAIL:-}" != 1 ] || exit 1; echo "systemd-networkd.service ${SOCKET_USERS:-}" ;;
                systemd-networkd-wait-online.service|systemd-networkd-*.socket) ;;
                *) exit 1 ;;
            esac
            exit 0
        fi
        [ "$2" != getty@.service ] || exit 1
        echo systemd-networkd.service
        ;;
    cat) case "$2" in
             systemd-networkd-varlink.socket) [ "${EXTRA:-}" = 1 ] || exit 1 ;;
             systemd-networkd-resolve-hook.socket) exit 1 ;;
         esac
         echo '[Unit]'; echo "ConditionPathExists=!/${2%.service}" ;;
    *) echo "$*" >> "$ROOT/actions" ;;
esac
SH
    touch "$ROOT/once" "$ROOT/other"
    printf '%s\n' '#!/bin/bash' 'echo "1 lo loopback carrier unmanaged"' 'echo "2 eth ether routable ${SETUP:-unmanaged}"' > "$ROOT/bin/networkctl"
    printf '%s\n' '#!/bin/bash' 'echo " /etc/logrotate.d/cloud-init hash ${FLAG-obsolete}"' > "$ROOT/bin/dpkg-query"
    printf '%s\n' '#!/bin/bash' 'echo "$*" >> "$ROOT/actions"' 'exit "${FAIL:-0}"' > "$ROOT/bin/logrotate"
    chmod +x "$ROOT/bin/"*
}

teardown() {
    [ -z "${HOST_NOISE_MOVED:-}" ] || [ -e /.dockerenv ] || [ ! -e /.dockerenv.noise ] || mv /.dockerenv.noise /.dockerenv
    [ -z "${ROOT:-}" ] || rm -rf "$ROOT"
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

@test "讀取發行版預設與各目錄的 networkd 設定" {
    mkdir -p "$ROOT"/{lib,usr/lib,run}/netplan
    mv "$plan" "$ROOT/usr/lib/netplan/00-network-manager-all.yaml"
    run noise check
    [[ "$output" == *"networkd 適用"* ]]
    for dir in lib usr/lib etc run; do
        f="$ROOT/$dir/netplan/other.yaml"
        echo 'network: {renderer: networkd}' > "$f"
        run noise check
        [[ "$output" == *"跳過 networkd"* ]]
        rm "$f"
    done
}

@test "各檔介面都要有本檔或自身的 NetworkManager 設定" {
    for group in ethernets wifis bridges bonds vlans tunnels vrfs dummy-devices virtual-ethernets modems custom; do
        f="$ROOT/etc/netplan/extra.yaml"
        echo "network: {$group: {a: {renderer: NetworkManager}, b: {}}}" > "$f"
        run noise check
        [[ "$output" == *"跳過 networkd"* ]]
        echo "network: {$group: {a: {renderer: NetworkManager}}}" > "$f"
        run noise check
        [[ "$output" == *"networkd 適用"* ]]
    done
}

@test "無法解析 yaml 或沒有解析器就保留 networkd" {
    echo 'network: [' > "$ROOT/etc/netplan/bad.yaml"
    run noise check
    [[ "$output" == *"跳過 networkd"* ]]
    rm "$ROOT/etc/netplan/bad.yaml"
    ln -s /bin/false "$ROOT/bin/python3"
    run noise check
    [[ "$output" == *"跳過 networkd"* ]]
}

@test "networkd 執行中但找不到 networkctl 時保留" {
    rm "$ROOT/bin/networkctl"
    mkdir "$ROOT/system"
    find /usr/sbin -mindepth 1 -maxdepth 1 ! -name networkctl -exec ln -sf -t "$ROOT/system" {} +
    find /usr/bin -mindepth 1 -maxdepth 1 ! -name networkctl -exec ln -sf -t "$ROOT/system" {} +
    export PATH="$ROOT/bin:$ROOT/system"
    run noise check
    [[ "$output" == *networkctl*"跳過 networkd"* ]]
}

@test "反向相依包含綁定與 socket 的範本實例，重複只停用一次" {
    rm "$old"
    export BOUND=task@x_1.service SOCKET_USERS="once.service job@y_2.service"
    run noise here
    [[ "$output" == *task@x_1.service* ]]
    [ ! -s "$ROOT/actions" ]
    touch "$ROOT/task@x_1"
    run noise here
    [[ "$output" == *job@y_2.service* ]]
    [ ! -s "$ROOT/actions" ]
    touch "$ROOT/job@y_2"
    noise here
    grep -Fx 'disable task@x_1.service' "$ROOT/actions"
    grep -Fx 'disable job@y_2.service' "$ROOT/actions"
    [ "$(grep -Fxc 'disable once.service' "$ROOT/actions")" = 1 ]
}

@test "無法查詢 socket 反向相依就不做任何停用" {
    rm "$old"
    SHOW_FAIL=1 run noise here
    [[ "$output" == *警告*systemd-networkd.socket* ]]
    [ ! -s "$ROOT/actions" ]
}

@test "從 cat 與清單找到額外 socket，顯示狀態並排除自身相依" {
    export EXTRA=1 SOCKET_USERS="systemd-networkd-varlink.socket systemd-networkd-resolve-hook.socket"
    run noise check
    for unit in $SOCKET_USERS; do
        [[ "$output" == *"$unit is-enabled="* ]]
    done
    noise here
    grep -F "disable --now " "$ROOT/actions" | grep -F "$SOCKET_USERS"
    grep -F "mask " "$ROOT/actions" | grep -F "$SOCKET_USERS"
}

@test "上線文件都列出 networkd 遮罩與還原指令" {
    for doc in /repo/onboard/README.md; do
        grep -F 'systemctl mask ' "$doc"
        grep -F 'systemctl unmask ' "$doc"
        grep -F 'systemctl enable ' "$doc"
        grep -F 'systemd-networkd-varlink.socket' "$doc"
        grep -F 'systemd-networkd-resolve-hook.socket' "$doc"
    done
}

@test "netplan 同名檔只解析最高順位的版本" {
    mkdir -p "$ROOT"/{lib,usr/lib,run}/netplan
    echo 'network: [' > "$ROOT/lib/netplan/main.yaml"
    echo 'network: {renderer: networkd}' > "$ROOT/usr/lib/netplan/main.yaml"
    run noise check
    [[ "$output" == *"networkd 適用"* ]]
    mv "$plan" "$ROOT/run/netplan/main.yaml"
    echo 'network: [' > "$plan"
    run noise check
    [[ "$output" == *"networkd 適用"* ]]
}

@test "空檔和指向 /dev/null 的連結也遮蔽低順位 netplan" {
    mkdir -p "$ROOT/run/netplan"
    echo 'network: {renderer: networkd}' > "$ROOT/etc/netplan/extra.yaml"
    f="$ROOT/run/netplan/extra.yaml"
    touch "$f"
    run noise check
    [[ "$output" == *"networkd 適用"* ]]
    ln -sf /dev/null "$f"
    run noise check
    [[ "$output" == *"networkd 適用"* ]]
    rm "$plan"
    echo 'network: {renderer: NetworkManager}' > "$ROOT/etc/netplan/extra.yaml"
    run noise check
    [[ "$output" == *"跳過 networkd"* ]]
}

@test "每個遮罩目標都要檢查 RequisiteOf" {
    export EXTRA=1
    for target in systemd-networkd.{service,socket} systemd-networkd-wait-online.service systemd-networkd-{varlink,resolve-hook}.socket; do
        REQUIRED_TARGET="$target" run noise check
        [ "$status" = 0 ]
        [[ "$output" == *pending.service*"跳過 networkd"* ]]
    done
}

@test "static 或發行版與執行期 wants 拉起的相依服務在停用前跳過" {
    rm "$old"
    BEFORE=static run noise here
    [[ "$output" == *other.service*static*"跳過 networkd"* ]]
    for dir in usr/lib lib run; do
        wants="$ROOT/$dir/systemd/system/multi-user.target.wants"
        mkdir -p "$wants"
        ln -s ../other.service "$wants/other.service"
        run noise here
        [[ "$output" == *other.service*"跳過 networkd"* ]]
        rm "$wants/other.service"
    done
    [ ! -s "$ROOT/actions" ]
}

@test "相依服務停用後仍可拉起就還原並跳過遮罩" {
    for state in enabled enabled-runtime static indirect alias; do
        AFTER="$state" run noise here
        [ "$status" = 0 ]
        [[ "$output" == *other.service*"$state"*"跳過 networkd"* ]]
        [ ! -e "$ROOT/once.service.disabled" ]
    done
    ! grep -E '^(disable --now|mask )' "$ROOT/actions"
}

@test "相依服務或 networkd 批次停用中途失敗要還原並繼續處理輪替" {
    for unit in other.service systemd-networkd.service; do
        cp "$old-base" "$old"
        FAIL_UNIT="$unit" run noise here
        [ "$status" = 0 ]
        [[ "$output" == *失敗*"跳過 networkd"* ]]
        [ ! -e "$old" ]
        [ -z "$(find "$ROOT" -name '*.disabled')" ]
        [ "$(grep -c '^mask ' "$ROOT/actions")" = 0 ]
    done
}

@test "非容器環境跳過時不刪除外部已設定的 ROOT" {
    keep="$BATS_TEST_TMPDIR/keep"
    mkdir "$keep"
    touch "$keep/keep"
    [ ! -e /.dockerenv.noise ]
    [ ! -L /.dockerenv.noise ]
    HOST_NOISE_MOVED=1
    mv /.dockerenv /.dockerenv.noise
    run env ROOT="$keep" bats -f '有未完成的相依服務' "$BATS_TEST_FILENAME"
    [ -e /.dockerenv ] || mv /.dockerenv.noise /.dockerenv
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"1..1"* ]]
    [[ "$output" == *"# skip"* ]]
    [ -f "$keep/keep" ]
}
