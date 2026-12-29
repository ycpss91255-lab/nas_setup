#!/usr/bin/env bats

B=/repo/radius/client/build-kit.sh
CA=/repo/radius/client/test/fixtures/test-ca.pem

setup() { T="$(mktemp -d)"; export HOME="$T/home"; }
teardown() { rm -rf "$T"; }
fp() { openssl x509 -in "$CA" -noout -fingerprint -sha256 | sed 's/.*=//'; }

@test "build-kit.sh 沒有註解" {
    ! grep -nE '^[[:space:]]*#([^!]|$)|[[:space:]]#[[:space:]]' "$B"
}

@test "--help 顯示用法" {
    run bash "$B" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *--ssid* ]]
    [[ "$output" == *--expect-sha256* ]]
}

@test "產生全部檔案，沒有留下未填的值，SHA256SUMS 對得上" {
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit"
    [ "$status" -eq 0 ]
    for f in wifi-setup-linux.sh wifi-setup-windows.ps1 wifi-setup-windows.cmd LabWiFi.mobileconfig wifi-ca.pem SHA256SUMS; do
        [ -s "$T/kit/$f" ] || { echo "少了 $f"; false; }
    done
    ! grep -l '__WIFI_' "$T/kit"/*
    (cd "$T/kit" && sha256sum -c --quiet SHA256SUMS)
    [ -x "$T/kit/wifi-setup-linux.sh" ]
}

@test "Windows 腳本保留 UTF-8 BOM(Windows PowerShell 5.1 才讀得懂中文)" {
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" >/dev/null
    [ "$(head -c3 "$T/kit/wifi-setup-windows.ps1" | od -An -tx1 | tr -d ' ')" = efbbbf ]
}

@test "--expect-sha256 相符時產生(大小寫、冒號都可以)" {
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --expect-sha256 "$(fp | tr A-F a-f)"
    [ "$status" -eq 0 ]
}

@test "--expect-sha256 不符時停止，不產生檔案" {
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --expect-sha256 "$(printf '%064d' 0)"
    [ "$status" -ne 0 ]
    [ ! -e "$T/kit/wifi-setup-linux.sh" ]
}

@test "SSID 含特殊字元時停止" {
    for s in 'a b' "a'b" 'a"b' 'a$b' '' "$(printf 'x%.0s' {1..33})" '-x' '.x' 'a__WIFI_SSID__'; do
        run bash "$B" --ssid "$s" --ca "$CA" --out "$T/kit"
        [ "$status" -ne 0 ] || { echo "沒擋:$s"; false; }
    done
}

@test "不是 CA 的憑證停止" {
    openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -subj /CN=leaf -days 1 -addext basicConstraints=critical,CA:false -out "$T/leaf.pem" 2>/dev/null
    run bash "$B" --ssid LabWiFi --ca "$T/leaf.pem" --out "$T/kit"
    [ "$status" -ne 0 ]
}

@test "repo 裡沒有產生好的成品" {
    ! find /repo/radius/client -name '*.mobileconfig' -o -name 'wifi-ca.pem' | grep .
}

@test "參數最後一個沒給值時說明錯誤" {
    run bash "$B" --ssid LabWiFi --ca "$CA" --out
    [ "$status" -ne 0 ]
    [[ "$output" == *--out* ]]
}
