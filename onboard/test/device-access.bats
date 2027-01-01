#!/usr/bin/env bats

load helper

setup() {
    common_setup
    mkdir -p "$T/repo/onboard" "$T/repo/devices"
    cp /repo/onboard/device-access.sh "$T/repo/onboard/" 2>/dev/null || true
    cat > "$T/repo/devices/lab-device" <<'SH'
#!/bin/bash
echo "lab-device $*" >> "$T/log/calls"
case "$1" in
    install)
        [ ! -e "$T/install-fail" ] || exit 1
        mkdir -p /etc/lab-device
        cp "$3" /etc/lab-device/devices.csv
        cp "$5" /etc/lab-device/config ;;
    validate) [ ! -e "$T/validate-fail" ] ;;
    check) cat "$T/check" 2>/dev/null; [ ! -e "$T/check-fail" ] ;;
esac
SH
    printf 'acl\nsssd-tools\nsssd-dbus\n' > "$T/pkgs"
    stub dpkg-query 'grep -qx -- "${@: -1}" "$T/pkgs" && printf "install ok installed" || exit 1'
    stub apt-get 'for a; do case "$a" in -*|install) ;; *) echo "$a" >> "$T/pkgs" ;; esac; done'
    stub getent '[ ! -e "$T/no-group" ] && [ "$*" = "-s sss group example-group" ] && echo "example-group:*:1000012:"'
    stub systemctl '[ ! -e "$T/timer-off" ]'
    header=host,name,vendor,product,serial,port
    setup_done
}
teardown() {
    setup_ok || return 0
    rm -rf /etc/lab-device
    rm -f /usr/local/bin/lab-device
    common_teardown
}
d() { bash "$T/repo/onboard/device-access.sh" "$@" --group example-group; }

@test "device-access:全新主機安裝程式、空表和群組設定" {
    run d here
    echo "$output"
    [ "$status" -eq 0 ]
    cmp "$T/repo/devices/lab-device" /usr/local/bin/lab-device
    [ "$(stat -c '%U:%G:%a' /usr/local/bin/lab-device)" = root:root:755 ]
    [ "$(cat /etc/lab-device/devices.csv)" = "$header" ]
    [ "$(cat /etc/lab-device/config)" = GROUP=example-group ]
    ! calls | grep -q '^apt-get' || false
}

@test "device-access:已有對應表和設定時保留，只更新群組" {
    mkdir -p /etc/lab-device
    printf '%s\nnode-01,cam,abcd,0123,S-1,\n' "$header" > /etc/lab-device/devices.csv
    printf 'GROUP=old-group\nMAX_STALE_HOURS=9\nON_STALE=keep\nON_REVOKE=kill\n' > /etc/lab-device/config
    cp /etc/lab-device/devices.csv "$T/before"
    run d here
    [ "$status" -eq 0 ]
    cmp "$T/before" /etc/lab-device/devices.csv
    [ "$(sort /etc/lab-device/config)" = $'GROUP=example-group\nMAX_STALE_HOURS=9\nON_REVOKE=kill\nON_STALE=keep' ]
}

@test "device-access:既有對應表或設定不合格時，不換掉原本的程式" {
    mkdir -p /etc/lab-device
    echo old > /etc/lab-device/devices.csv
    echo old > /usr/local/bin/lab-device
    touch "$T/validate-fail"
    run d here
    [ "$status" -ne 0 ]
    [ "$(cat /usr/local/bin/lab-device)" = old ]
    [ "$(cat /etc/lab-device/devices.csv)" = old ]
}

@test "device-access:安裝失敗時換回原本的程式" {
    mkdir -p /etc/lab-device
    echo "$header" > /etc/lab-device/devices.csv
    echo old > /usr/local/bin/lab-device
    touch "$T/install-fail"
    run d here
    [ "$status" -ne 0 ]
    [ "$(cat /usr/local/bin/lab-device)" = old ]
}

@test "device-access:缺少的套件才安裝" {
    echo sssd-tools > "$T/pkgs"
    run d here
    [ "$status" -eq 0 ]
    calls | grep '^apt-get' | grep -q 'install.* acl sssd-dbus$'
}

@test "device-access:查不到群組或安裝失敗時停下，不回報完成" {
    touch "$T/no-group"
    run d here
    [ "$status" -ne 0 ]
    [[ "$output" == *查不到設備群組*example-group* ]]
    ! calls | grep -q '^lab-device install' || false
    rm "$T/no-group"; touch "$T/install-fail"
    run d here
    [ "$status" -ne 0 ]
    [[ "$output" != *完成* ]]
}

@test "device-access:check 通過時最後一行是結果且不改東西" {
    d here
    before="$(stat -c '%y' /etc/lab-device/* /usr/local/bin/lab-device)"
    run d check
    [ "$status" -eq 0 ]
    [[ "${lines[-1]}" == *外接設備授權* ]]
    [ "$before" = "$(stat -c '%y' /etc/lab-device/* /usr/local/bin/lab-device)" ]
}

@test "device-access:check 找得出沒安裝、版本不同、群組不同、查不到群組、計時器停用和模組檢查失敗" {
    run d check
    [ "$status" -ne 0 ]
    [[ "${lines[-1]}" == *沒有安裝* ]]
    d here
    echo '# old' >> /usr/local/bin/lab-device
    run d check
    [ "$status" -ne 0 ]
    [[ "${lines[-1]}" == *版本* ]]
    d here
    sed -i 's/example/other/' /etc/lab-device/config
    run d check
    [ "$status" -ne 0 ]
    [[ "${lines[-1]}" == *群組* ]]
    d here
    for f in no-group timer-off check-fail; do
        touch "$T/$f"
        run d check
        [ "$status" -ne 0 ]
        rm "$T/$f"
    done
    run d check
    [ "$status" -eq 0 ]
}

@test "device-access:參數不對時不做事" {
    run bash "$T/repo/onboard/device-access.sh" here
    [ "$status" -ne 0 ]
    run bash "$T/repo/onboard/device-access.sh" here --group
    [ "$status" -ne 0 ]
    run bash "$T/repo/onboard/device-access.sh" other --group example-group
    [ "$status" -ne 0 ]
    [ -z "$(calls)" ]
}
