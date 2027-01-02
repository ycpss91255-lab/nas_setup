#!/usr/bin/env bats

setup() {
    T="$(mktemp -d "${BATS_TMPDIR:-/tmp}/mac.XXXXXX")"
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
    run bash "$script"
    [ "$status" = 0 ]
    [[ "$output" == *sample*"$2"*"<== Wi-Fi"*"$3"*Wired*"$file"*"Give this file to the lab administrator"* ]]
    report="$(cat "$file")"
    [[ "$report" == *sample*"$2"*Wi-Fi*"02:00:00:00:00:01"*Permanent*"02:00:00:00:00:02"*"$3"*Wired*"02:00:00:00:00:03"* ]]
    [[ "$report" != *virtual* && "$report" != *:04* ]]
    [ "$(grep -o ':03' "$file" | wc -l)" -eq 1 ]
    [ ! -e "$desktop_file" ]
    mv "$file" "$T/english"
    run bash "$script" --lang zh
    [ "$status" = 0 ]
    [[ "$output" == *主機名稱*"$2"*"（無線網卡）MAC 位址："*"永久 MAC 位址："*"<== 無線網卡"*"$3"*"（有線）MAC 位址："*"$file"*把這個檔案交給管理者* ]]
    local line
    for line in "${lines[@]}"; do
        [[ "$line" != "Hostname: "* && "$line" != *" (Wi-Fi) MAC: "* && "$line" != *" (Wired) MAC: "* && "$line" != *"  Permanent MAC: "* && "$line" != *"  <== Wi-Fi" ]]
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
    mkdir -p "$LAB_WIFI_SYSFS"/{lo/device,wlan0/device,wlan0/wireless,eth0/device,virtual}
    cat > "$T/ip" <<'SH'
#!/bin/sh
[ "$*" = "-o link" ] || exit 1
cat <<'LINK'
1: lo: link/ether 02:00:00:00:00:04
2: wlan0: <UP> mtu 1500 link/ether 02:00:00:00:00:01 brd ff:ff:ff:ff:ff:ff permaddr 02:00:00:00:00:02
3: eth0: <DOWN> link/ether 02:00:00:00:00:03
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
Ethernet Address: 02:00:00:00:00:02

Hardware Port: Wired Permanent Hostname Wi-Fi LAN
Device: en1
Ethernet Address: 02:00:00:00:00:03
PORTS
SH
    cat > "$T/ifconfig" <<'SH'
#!/bin/sh
case "$1" in
    en0) echo '    ether 02:00:00:00:00:01' ;;
    en1) echo '    ether 02:00:00:00:00:03' ;;
esac
SH
    chmod +x "$T/networksetup" "$T/ifconfig"
    check_report wifi-mac-macos.command en0 "Wired Permanent Hostname Wi-Fi LAN (en1)"
}

@test "Linux 沒有 permaddr 而且目前是隨機位址時，標示永久 MAC 未知" {
    mkdir -p "$LAB_WIFI_SYSFS"/wlan0/{device,wireless}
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
