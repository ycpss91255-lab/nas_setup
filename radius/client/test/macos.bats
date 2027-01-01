#!/usr/bin/env bats

D="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
CA="$BATS_TEST_DIRNAME/fixtures/test-ca.pem"

setup() { T="$(mktemp -d)"; }
teardown() { rm -rf "$T"; }

x() { plutil -extract "$1" raw -o - "$T/p.mobileconfig"; }

@test "macOS 實機:wifi-mac-macos.command 用系統 bash 和真的 networksetup/ifconfig 列出每張網卡" {
    [ "$(uname -s)" = Darwin ] || skip "只在 macOS 跑"
    cp "$D/templates/wifi-mac-macos.command" "$T/"
    chmod +x "$T/wifi-mac-macos.command"
    mkdir "$T/home"
    networksetup -listallhardwareports | grep -E '^Hardware Port: (Wi-Fi|AirPort)' > "$T/radios" || true
    ioreg -r -k "BSD Name" -d 1 -l | grep -q '"BSD Name" = '
    ioreg -r -k "BSD Name" -d 1 -l | grep -q '"IOBuiltin" = '
    run env HOME="$T/home" PATH=/usr/bin:/bin:/usr/sbin:/sbin "$T/wifi-mac-macos.command" --lang en
    if [ ! -s "$T/radios" ]; then
        echo "# 這台沒有無線網卡" >&3
        [ "$status" -eq 1 ]
        [ "$output" = "Contact the lab administrator." ]
        return 0
    fi
    [ "$status" -eq 0 ] || { echo "$output"; false; }

    report="$T/mac-$(hostname).txt"
    [ -f "$report" ]
    [ "$(head -n 1 "$report")" = "Hostname: $(hostname)" ]
    cp "$report" "$T/english"

    networksetup -listallhardwareports > "$T/hardware"
    awk '
        /^Hardware Port: / { sub(/^Hardware Port: /, ""); port = $0 }
        /^Device: / { dev = $2 }
        /^Ethernet Address: / { printf "%s\t%s\t%s\n", port, dev, $3 }
    ' "$T/hardware" > "$T/ports"

    count=0
    wifi_count=0
    mac_pattern='(^|[[:space:]])(([[:xdigit:]]{2}:){5}[[:xdigit:]]{2})($|[[:space:]])'
    while IFS=$'\t' read -r port dev address; do
        cur="$(ifconfig "$dev" 2>/dev/null | awk '$1=="ether"{print $2}')" || cur=""
        expected="${cur:-$address}"
        line="$(awk -v prefix="$port ($dev) (" 'index($0, prefix) == 1 { print }' "$report")"
        [ -n "$line" ]
        [ "$(printf '%s\n' "$line" | wc -l)" -eq 1 ]
        [[ "$line " == *") MAC: $expected "* ]] || false
        case "$port" in
            Wi-Fi*|AirPort*)
                echo "# 網卡:$port ($dev) Wi-Fi" >&3
                wifi_count=$((wifi_count + 1))
                [[ "$line" == *" (Wi-Fi) MAC: "* ]] || false
                ;;
            *)
                echo "# 網卡:$port ($dev) Wired" >&3
                [[ "$line" == *" (Wired) MAC: "* ]] || false
                [[ "$line" != *"<== Wi-Fi" ]] || false
                ;;
        esac
        result="$(networksetup -getmacaddress "$dev")"
        [[ "$result" =~ $mac_pattern ]] || false
        permanent="${BASH_REMATCH[2]}"
        if [ "$permanent" != "$expected" ]; then
            [[ "$line " == *"  Permanent MAC: $permanent "* ]] || false
        else
            [[ "$line" != *"Permanent MAC:"* ]] || false
        fi
        count=$((count + 1))
    done < "$T/ports"
    echo "# Wi-Fi: $wifi_count 張" >&3
    [ "$count" -ge 1 ]
    [ "$(wc -l < "$report")" -eq "$((count + 2))" ]
    [ "$(grep -c '  <== Wi-Fi$' "$report")" -eq 1 ]

    pattern='^.+ \(.+\) \((Wi-Fi|Wired)\) MAC: [^ ]+(  Permanent MAC: [^ ]+)?(  <== Wi-Fi)?$'
    while IFS= read -r line; do
        [[ "$line" =~ $pattern ]] || false
    done < <(grep -F ' MAC: ' "$report")

    run env HOME="$T/home" PATH=/usr/bin:/bin:/usr/sbin:/sbin "$T/wifi-mac-macos.command" --lang zh
    [ "$status" -eq 0 ]
    [[ "$output" == *主機名稱* ]] || false
    [[ "$output" == *把這個檔案交給管理者* ]] || false
    cmp "$T/english" "$report"
}

@test "macOS 實機:描述檔通過 plutil -lint,plutil 讀出的結構和 CA 正確" {
    [ "$(uname -s)" = Darwin ] || skip "只在 macOS 跑"
    python3 -I "$D/make-mobileconfig.py" --ssid LabWiFi --ca "$CA" --out "$T/p.mobileconfig"
    plutil -lint "$T/p.mobileconfig"

    [ "$(x PayloadType)" = Configuration ]
    [ "$(x PayloadContent.0.PayloadType)" = com.apple.security.root ]
    [ "$(x PayloadContent.1.PayloadType)" = com.apple.wifi.managed ]
    [ "$(x PayloadContent.1.SSID_STR)" = LabWiFi ]
    [ "$(x PayloadContent.1.EncryptionType)" = WPA2 ]
    [ "$(x PayloadContent.1.DisableAssociationMACRandomization)" = true ]
    eap=PayloadContent.1.EAPClientConfiguration
    [ "$(x "$eap.AcceptEAPTypes.0")" = 21 ]
    [ "$(x "$eap.TTLSInnerAuthentication")" = PAP ]
    [ "$(x "$eap.OuterIdentity")" = anonymous ]
    [ "$(x "$eap.TLSTrustedServerNames.0")" = radius.wifi.lan ]
    uuid="$(x PayloadContent.0.PayloadUUID)"
    [ -n "$uuid" ]
    [ "$(x "$eap.PayloadCertificateAnchorUUID.0")" = "$uuid" ]
    run x "$eap.UserPassword"
    [ "$status" -ne 0 ]

    x PayloadContent.0.PayloadContent | base64 -D > "$T/ca.der"
    openssl x509 -in "$CA" -outform DER -out "$T/want.der"
    cmp "$T/want.der" "$T/ca.der"
    openssl x509 -inform DER -in "$T/ca.der" -noout
}
