#!/usr/bin/env bats

D="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
CA="$BATS_TEST_DIRNAME/fixtures/test-ca.pem"

setup_file() {
    export KIT="$BATS_FILE_TMPDIR/kit"
    bash "$D/build-kit.sh" --ssid LabWiFi --ca "$CA" --out "$KIT" >/dev/null
}
setup() { T="$(mktemp -d)"; }
teardown() { rm -rf "$T"; }

py() { python3 -I - "$KIT/macOS與iPhone/LabWiFi.mobileconfig" "$CA" "$@"; }

@test "產生器沒有註解，也沒有寫死 SSID" {
    ! grep -nE '^[[:space:]]*#([^!]|$)|[[:space:]]#[[:space:]]' "$D/make-mobileconfig.py" || false
    ! grep -n 'SSID = "' "$D/make-mobileconfig.py"
}

@test "同樣的輸入產生一樣的描述檔" {
    python3 -I "$D/make-mobileconfig.py" --ssid LabWiFi --ca "$KIT/Android/wifi-ca.pem" --out "$T/out.mobileconfig"
    cmp "$T/out.mobileconfig" "$KIT/macOS與iPhone/LabWiFi.mobileconfig"
}

@test "CA 不是 PEM 憑證時產生器停止" {
    echo nope > "$T/bad.pem"
    run python3 -I "$D/make-mobileconfig.py" --ssid LabWiFi --ca "$T/bad.pem" --out "$T/out.mobileconfig"
    [ "$status" -ne 0 ]
    [ ! -e "$T/out.mobileconfig" ]
}

@test "描述檔:CA payload 是給的 CA" {
    py <<'PY'
import plistlib, ssl, sys
p = plistlib.load(open(sys.argv[1], "rb"))
assert p["PayloadType"] == "Configuration", p["PayloadType"]
ca = [x for x in p["PayloadContent"] if x["PayloadType"] == "com.apple.security.root"]
assert len(ca) == 1
der = ssl.PEM_cert_to_DER_cert(open(sys.argv[2]).read())
assert ca[0]["PayloadContent"] == der
PY
}

@test "描述檔:SSID、WPA2 Enterprise、未廣播也連線、TTLS + PAP、匿名身分、伺服器名稱、只信任這張 CA、不含帳密" {
    py <<'PY'
import plistlib, sys
p = plistlib.load(open(sys.argv[1], "rb"))
ca = [x for x in p["PayloadContent"] if x["PayloadType"] == "com.apple.security.root"][0]
w = [x for x in p["PayloadContent"] if x["PayloadType"] == "com.apple.wifi.managed"]
assert len(w) == 1
w = w[0]
assert w["SSID_STR"] == "LabWiFi"
assert w["EncryptionType"] == "WPA2", w["EncryptionType"]
assert w["HIDDEN_NETWORK"] is True
assert "WPA2-Enterprise" in p["PayloadDescription"]
assert w["AutoJoin"] is True
assert w["DisableAssociationMACRandomization"] is True
e = w["EAPClientConfiguration"]
assert e["AcceptEAPTypes"] == [21]
assert e["TTLSInnerAuthentication"] == "PAP"
assert e["OuterIdentity"] == "anonymous"
assert e["TLSTrustedServerNames"] == ["radius.wifi.lan"]
assert "TLSAllowTrustExceptions" not in e
assert e["PayloadCertificateAnchorUUID"] == [ca["PayloadUUID"]]
assert "PayloadCertificateAnchorUUID" not in w
assert e["TLSMinimumVersion"] == "1.2"
assert "UserName" not in e and "UserPassword" not in e
assert len({x["PayloadUUID"] for x in p["PayloadContent"]} | {p["PayloadUUID"]}) == 3
PY
}

@test "plutil 能讀(有 plutil 時)" {
    command -v plutil >/dev/null || skip "沒有 plutil"
    plutil -lint "$KIT/macOS與iPhone/LabWiFi.mobileconfig"
}
