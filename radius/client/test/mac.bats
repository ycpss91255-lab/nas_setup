#!/usr/bin/env bats

setup() {
    T="$(mktemp -d "${BATS_TMPDIR:-/tmp}/mac.XXXXXX")"
    unset LC_ALL LC_MESSAGES LANG LANGUAGE
    export HOME="$T/home" LAB_WIFI_SYSFS="$T/net" PATH="$T:$PATH"
    mkdir "$HOME"
    printf '#!/bin/sh\necho sample\n' > "$T/hostname"
    chmod +x "$T/hostname"
    mkdir "$HOME/Desktop"
    file="$T/mac-sample.txt"
    desktop_file="$HOME/Desktop/mac-sample.txt"
}

teardown() {
    rm -rf "$T"
}

check_report() {
    local script="$T/$1"
    cp "$BATS_TEST_DIRNAME/../templates/$1" "$script"
    run bash "$script" --lang en
    [ "$status" = 0 ]
    [[ "$output" == *sample*"$2"*"$3"*Wired*"$file"*"Give this file to the lab administrator"* ]]
    [ "${lines[${#lines[@]}-1]}" = "Register this address: 00:00:5e:00:53:02" ]
    [[ "$output" != *"<=="* ]]
    report="$(cat "$file")"
    [[ "$report" == *sample*"$2"*Wi-Fi*"00:00:5e:00:53:01"*Permanent*"00:00:5e:00:53:02"*"$3"*Wired*"00:00:5e:00:53:03"* ]]
    [ "$(tail -n 1 "$file")" = "Register this address: 00:00:5e:00:53:02" ]
    [[ "$report" != *virtual* && "$report" != *:04* ]]
    [ "$(grep -o ':03' "$file" | wc -l)" -eq 1 ]
    [ ! -e "$desktop_file" ]
    mv "$file" "$T/english"
    run bash "$script" --lang zh
    [ "$status" = 0 ]
    [[ "$output" == *主機名稱*"$2"*"（無線網卡）MAC 位址："*"永久 MAC 位址："*"$3"*"（有線）MAC 位址："*"$file"*把這個檔案交給管理員* ]]
    [ "${lines[${#lines[@]}-1]}" = "請登記這個位址：00:00:5e:00:53:02" ]
    local line
    for line in "${lines[@]}"; do
        [[ "$line" != "Hostname: "* && "$line" != *" (Wi-Fi) MAC: "* && "$line" != *" (Wired) MAC: "* && "$line" != *"  Permanent MAC: "* && "$line" != *"<=="* && "$line" != "Register "* ]]
    done
    cmp "$T/english" "$file"
    [ ! -e "$desktop_file" ]

    rm "$file"
    mkdir "$file"
    run bash "$script"
    [ "$status" = 0 ]
    [[ "$output" == *"$desktop_file"* ]]
    cmp "$T/english" "$desktop_file"
    [ ! -e "$HOME/mac-sample.txt" ]

    rm -r "$HOME/Desktop"
    run bash "$script"
    [ "$status" = 0 ]
    [[ "$output" == *"$HOME/mac-sample.txt"* ]]
    cmp "$T/english" "$HOME/mac-sample.txt"
}

@test "Linux 排除 lo 和虛擬卡，列出目前與永久 MAC" {
    mkdir -p "$LAB_WIFI_SYSFS"/{lo/device,wlan0/device,wlan0/wireless,eth0/device,virtual} "$T/bus/pci"
    ln -s "$T/bus/pci" "$LAB_WIFI_SYSFS/wlan0/device/subsystem"
    cat > "$T/ip" <<'SH'
#!/bin/sh
[ "$*" = "-o link" ] || exit 1
cat <<'LINK'
1: lo: link/ether 02:00:00:00:00:04
2: wlan0: <UP> mtu 1500 link/ether 00:00:5e:00:53:01 brd ff:ff:ff:ff:ff:ff permaddr 00:00:5e:00:53:02
3: eth0: <DOWN> link/ether 00:00:5e:00:53:03
4: virtual: link/ether 02:00:00:00:00:04
LINK
SH
    chmod +x "$T/ip"
    check_report wifi-mac-linux.sh wlan0 eth0
}

@test "macOS 依硬體連接埠和裝置比對目前與永久 MAC" {
    cat > "$T/networksetup" <<'SH'
#!/bin/sh
[ "$1" = -listallhardwareports ] || exit 1
cat <<'PORTS'
Hardware Port: Wi-Fi
Device: en0
Ethernet Address: 00:00:5e:00:53:02

Hardware Port: Wired Permanent Hostname Wi-Fi LAN
Device: en1
Ethernet Address: 00:00:5e:00:53:03
PORTS
SH
    cat > "$T/ifconfig" <<'SH'
#!/bin/sh
case "$1" in
    en0) echo '    ether 00:00:5e:00:53:01' ;;
    en1) echo '    ether 00:00:5e:00:53:03' ;;
esac
SH
    printf '#!/bin/sh\nprintf "+-o en0\\n  \\"IOBuiltin\\" = Yes\\n  \\"BSD Name\\" = \\"en0\\"\\n"\n' > "$T/ioreg"
    chmod +x "$T/networksetup" "$T/ifconfig" "$T/ioreg"
    check_report wifi-mac-macos.command en0 "Wired Permanent Hostname Wi-Fi LAN (en1)"
}

@test "Linux 沒有 permaddr 而且目前是隨機位址時，標示永久 MAC 未知" {
    mkdir -p "$LAB_WIFI_SYSFS"/wlan0/{device,wireless} "$T/bus/pci"
    ln -s "$T/bus/pci" "$LAB_WIFI_SYSFS/wlan0/device/subsystem"
    echo 3 > "$LAB_WIFI_SYSFS/wlan0/addr_assign_type"
    printf '#!/bin/sh\necho "2: wlan0: <UP> link/ether 02:00:00:00:00:09 brd ff:ff:ff:ff:ff:ff"\n' > "$T/ip"
    chmod +x "$T/ip"
    cp "$BATS_TEST_DIRNAME/../templates/wifi-mac-linux.sh" "$T/s.sh"
    run bash "$T/s.sh"
    [ "$status" = 0 ]
    grep -q 'wlan0 (Wi-Fi) MAC: 02:00:00:00:00:09  Permanent MAC: unknown' "$file"
    rm "$file"
    run bash "$T/s.sh" --lang zh
    [ "$status" = 0 ]
    [[ "$output" == *"永久 MAC 位址：未知"* ]]
    grep -q 'wlan0 (Wi-Fi) MAC: 02:00:00:00:00:09  Permanent MAC: unknown' "$file"
}

linux_adapter() {
    local dir="$LAB_WIFI_SYSFS/$1" parent="$T/devices/$1"
    mkdir -p "$dir/wireless" "$parent/if" "$T/bus/$2"
    ln -s "$parent/if" "$dir/device"
    ln -s "$T/bus/$2" "$parent/if/subsystem"
    echo "${5:-0}" > "$dir/addr_assign_type"
    case "$2" in
        usb) [ -z "${6:-}" ] || echo "$6" > "$parent/removable" ;;
        *) [ -z "${6:-}" ] || echo "$6" > "$parent/if/removable" ;;
    esac
    printf '%s: <UP> link/ether %s brd ff:ff:ff:ff:ff:ff%s\n' "9: $1" "$3" "${4:+ permaddr $4}" >> "$T/links"
    printf '#!/bin/sh\ncat "%s/links"\n' "$T" > "$T/ip"
    printf '#!/bin/sh\nexit 1\n' > "$T/ethtool"
    chmod +x "$T/ip" "$T/ethtool"
}

contact_only() {
    run bash "$1" --lang en
    [ "$status" -eq 1 ]
    [ "$output" = "Contact the lab administrator." ]
    run bash "$1" --lang zh
    [ "$status" -eq 1 ]
    [ "$output" = "請聯絡管理員。" ]
    [ ! -e "$file" ]
    [ ! -e "$desktop_file" ]
}

run_linux() {
    cp "$BATS_TEST_DIRNAME/../templates/wifi-mac-linux.sh" "$T/s.sh"
    run bash "$T/s.sh" "$@"
    [ "$status" = 0 ]
}

allow_import() {
    local line pattern='^(.+) \(Wi-Fi\) MAC: ([^[:space:]]+)(  Permanent MAC: ([^[:space:]]+))?  <== Wi-Fi$'
    marked=""
    while IFS= read -r line; do
        [[ "$line" == *'<== Wi-Fi' ]] || continue
        [[ "$line" =~ $pattern ]]
        marked="$marked${BASH_REMATCH[1]} ${BASH_REMATCH[4]:-${BASH_REMATCH[2]}};"
        [[ "${BASH_REMATCH[4]:-${BASH_REMATCH[2]}}" =~ ^(unknown$|[[:xdigit:]][048cC]:) ]]
    done < "$file"
}

@test "Linux 一張內建無線網卡時直接列出要登記的位址" {
    linux_adapter wlan0 pci 00:00:5e:00:53:01
    run_linux
    [ "$(cat "$file")" = 'Hostname: sample
wlan0 (Wi-Fi) MAC: 00:00:5e:00:53:01  <== Wi-Fi
Register this address: 00:00:5e:00:53:01' ]
    allow_import
    [ "$marked" = "wlan0 00:00:5e:00:53:01;" ]
    run_linux --lang zh
    [ "$output" = "主機名稱：sample
wlan0 （無線網卡）MAC 位址：00:00:5e:00:53:01
$file
把這個檔案交給管理員
請登記這個位址：00:00:5e:00:53:01" ]
}

@test "Linux 只選內建的無線網卡，畫面和檔案都不提 USB 的那張" {
    linux_adapter wlan0 usb 00:00:5e:00:53:01 '' 0 removable
    linux_adapter wlan1 pci 02:00:00:00:00:09 00:00:5e:00:53:02
    run_linux
    [ "$(cat "$file")" = 'Hostname: sample
wlan1 (Wi-Fi) MAC: 02:00:00:00:00:09  Permanent MAC: 00:00:5e:00:53:02  <== Wi-Fi
Register this address: 00:00:5e:00:53:02' ]
    [[ "$output" != *wlan0* && "$output" != *USB* ]]
}

@test "Linux 走內部 USB 的內建網卡依核心的 removable 判斷" {
    linux_adapter wlan0 usb 00:00:5e:00:53:01 '' 0 fixed
    linux_adapter wlan1 usb 00:00:5e:00:53:02 '' 0 removable
    run_linux
    allow_import
    [ "$marked" = "wlan0 00:00:5e:00:53:01;" ]
}

@test "Linux 找不到或分不出內建網卡時，只請使用者聯絡管理員" {
    cp "$BATS_TEST_DIRNAME/../templates/wifi-mac-linux.sh" "$T/s.sh"
    for state in removable unknown ''; do
        rm -rf "$LAB_WIFI_SYSFS" "$T/links" "$T/devices"
        linux_adapter wlan0 usb 00:00:5e:00:53:01 '' 0 "$state"
        contact_only "$T/s.sh"
    done
    rm -rf "$LAB_WIFI_SYSFS" "$T/links" "$T/devices"
    linux_adapter wlan0 pci 00:00:5e:00:53:01 '' 0 removable
    contact_only "$T/s.sh"
    echo unknown > "$T/devices/wlan0/if/removable"
    contact_only "$T/s.sh"
    rm -rf "$LAB_WIFI_SYSFS" "$T/links" "$T/devices"
    linux_adapter wlan0 pci 00:00:5e:00:53:01
    linux_adapter wlan1 pci 00:00:5e:00:53:02
    contact_only "$T/s.sh"
    : > "$T/links"
    contact_only "$T/s.sh"
}

@test "Linux 查不到永久位址時不要求登記目前的位址" {
    linux_adapter wlan0 pci 02:00:00:00:00:09 '' 3
    run_linux
    allow_import
    [ "$marked" = "wlan0 unknown;" ]
    [[ "$output" != *"Register this address"* ]]
    [[ "${lines[${#lines[@]}-1]}" == "Permanent address not found. Do not register the address above."* ]]
    run_linux --lang zh
    [[ "${lines[${#lines[@]}-1]}" == "查不到永久位址，不要登記上面的位址。"* ]]
}

@test "Linux 讀不到位址種類時當成查不到永久位址，提示安裝 ethtool" {
    linux_adapter wlan0 pci 02:00:00:00:00:09 '' 3
    find "$T" -name addr_assign_type -delete
    run_linux
    allow_import
    [ "$marked" = "wlan0 unknown;" ]
    [[ "$output" != *"Register this address"* ]]
    [[ "${lines[${#lines[@]}-1]}" == *"install ethtool"* ]]
    run_linux --lang zh
    [[ "${lines[${#lines[@]}-1]}" == *"安裝 ethtool"* ]]
}

@test "Linux 改過的位址和永久位址相同時，用 ethtool 確認永久位址" {
    linux_adapter wlan0 pci 00:00:5e:00:53:01 '' 3
    printf '#!/bin/sh\n[ "$*" = "-P wlan0" ] && echo "Permanent address: 00:00:5e:00:53:01"\n' > "$T/ethtool"
    run_linux
    [ "$(tail -n 1 "$file")" = "Register this address: 00:00:5e:00:53:01" ]
    [[ "$output" != *unknown* ]]
}

@test "Linux 依語系選語言，LC_ALL 優先，LANGUAGE 只在非 C 語系生效，--lang 最優先" {
    linux_adapter wlan0 pci 00:00:5e:00:53:01
    LANG=zh_TW.UTF-8 run_linux
    [[ "$output" == 主機名稱* ]]
    LANG=zh_CN.UTF-8 run_linux
    [[ "$output" == 主機名稱* ]]
    LANG=ja_JP.UTF-8 run_linux
    [[ "$output" == Hostname* ]]
    LC_MESSAGES=zh_TW.UTF-8 LANG=en_US.UTF-8 run_linux
    [[ "$output" == *主機名稱* ]]
    LC_ALL=C LC_MESSAGES=zh_TW.UTF-8 LANG=zh_TW.UTF-8 LANGUAGE=zh_TW run_linux
    [[ "$output" == *Hostname* && "$output" != *主機名稱* ]]
    LANG=en_US.UTF-8 LANGUAGE=zh_TW:en run_linux
    [[ "$output" == 主機名稱* ]]
    LANG=zh_TW.UTF-8 LANGUAGE=en:zh_TW run_linux
    [[ "$output" == Hostname* ]]
    LANG=zh_TW.UTF-8 run_linux --lang en
    [[ "$output" == Hostname* ]]
}

mac_ports() {
    printf '#!/bin/sh\ncat "%s/ports"\n' "$T" > "$T/networksetup"
    cat > "$T/ifconfig" <<'SH'
#!/bin/sh
echo '    ether 02:00:00:00:00:09'
if [ "$1" = en0 ]; then echo '    status: active'; else echo '    status: inactive'; fi
SH
    cat > "$T/ioreg" <<'SH'
#!/bin/sh
cat <<'REG'
+-o en0  <class IOEthernetInterface>
    {
      "IOBuiltin" = Yes
      "BSD Name" = "en0"
    }
+-o en1  <class IOEthernetInterface>
    {
      "BSD Name" = "en1"
      "IOBuiltin" = No
    }
REG
SH
    printf '#!/bin/sh\n[ -f "%s/langs" ] && cat "%s/langs"\n' "$T" "$T" > "$T/defaults"
    chmod +x "$T/networksetup" "$T/ifconfig" "$T/ioreg" "$T/defaults"
    printf 'Hardware Port: Wi-Fi\nDevice: en0\nEthernet Address: %s\n' "$1" > "$T/ports"
    cp "$BATS_TEST_DIRNAME/../templates/wifi-mac-macos.command" "$T/m.command"
}

@test "macOS 只選系統標示為內建的無線網卡" {
    mac_ports 00:00:5e:00:53:02
    printf 'Hardware Port: Wi-Fi 2\nDevice: en1\nEthernet Address: 00:00:5e:00:53:03\n' >> "$T/ports"
    run bash "$T/m.command" --lang en
    [ "$status" = 0 ]
    [ "$(cat "$file")" = 'Hostname: sample
Wi-Fi (en0) (Wi-Fi) MAC: 02:00:00:00:00:09  Permanent MAC: 00:00:5e:00:53:02  <== Wi-Fi
Register this address: 00:00:5e:00:53:02' ]
    [[ "$output" != *en1* && "$output" != *"<=="* ]]
    allow_import
    [ "$marked" = "Wi-Fi (en0) 00:00:5e:00:53:02;" ]
}

@test "macOS 沒有內建網卡或查不到標示時，只請使用者聯絡管理員" {
    mac_ports 00:00:5e:00:53:02
    printf 'Hardware Port: Wi-Fi\nDevice: en1\nEthernet Address: 00:00:5e:00:53:03\n' > "$T/ports"
    contact_only "$T/m.command"
    printf 'Hardware Port: Wi-Fi\nDevice: en7\nEthernet Address: 00:00:5e:00:53:03\n' > "$T/ports"
    contact_only "$T/m.command"
    : > "$T/ports"
    contact_only "$T/m.command"
}

@test "macOS 用有介面名稱的全部系統項目查內建，不限一種驅動類別" {
    mac_ports 00:00:5e:00:53:02
    { echo '#!/bin/bash'; echo '[ "$*" = "-r -k BSD Name -d 1 -l" ] || exit 0'; tail -n +2 "$T/ioreg"; } > "$T/ioreg.new"
    chmod +x "$T/ioreg.new"
    mv "$T/ioreg.new" "$T/ioreg"
    run bash "$T/m.command" --lang en
    [ "$status" = 0 ]
    [[ "$output" == *"Register this address: 00:00:5e:00:53:02" ]]
}

@test "macOS 網卡後面還有很多輸出時仍查得到內建" {
    mac_ports 00:00:5e:00:53:02
    printf 'seq 200000 | sed "s/^/      filler /"\n' >> "$T/ioreg"
    run bash "$T/m.command" --lang en
    [ "$status" = 0 ]
    [[ "$output" == *"Register this address: 00:00:5e:00:53:02" ]]
}

@test "macOS 沒有永久位址時標示未知，不要求登記目前的位址" {
    mac_ports N/A
    run bash "$T/m.command" --lang en
    [ "$status" = 0 ]
    allow_import
    [ "$marked" = "Wi-Fi (en0) unknown;" ]
    [[ "$output" != *"Register this address"* ]]
}

@test "macOS 依系統第一個語言選語言，讀不到時看語系，--lang 最優先" {
    mac_ports 00:00:5e:00:53:02
    printf '(\n    "zh-Hant-TW",\n    "en-TW"\n)\n' > "$T/langs"
    run bash "$T/m.command"
    [[ "$output" == 主機名稱* ]]
    run bash "$T/m.command" --lang en
    [[ "$output" == Hostname* ]]
    printf '(\n    en,\n    "zh-Hant-TW"\n)\n' > "$T/langs"
    LANG=zh_TW.UTF-8 run bash "$T/m.command"
    [[ "$output" == Hostname* ]]
    rm "$T/langs"
    LANG=zh_TW.UTF-8 run bash "$T/m.command"
    [[ "$output" == 主機名稱* ]]
    run bash "$T/m.command"
    [[ "$output" == Hostname* ]]
}
