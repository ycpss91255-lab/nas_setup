import argparse
import hashlib
import plistlib
import ssl
import sys
import uuid

OUTER_ID = "anonymous"
NS = uuid.UUID("5d0c7b54-0f8e-4f0e-9a63-6c3c1c0d2a11")


def main():
    ap = argparse.ArgumentParser(description="產生 iPhone、iPad、Mac 用的 Wi-Fi 描述檔")
    ap.add_argument("--ssid", required=True)
    ap.add_argument("--server-name", default="radius.wifi.lan")
    ap.add_argument("--ca", required=True)
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    SSID, SERVER_NAME = a.ssid, a.server_name
    try:
        der = ssl.PEM_cert_to_DER_cert(open(a.ca).read())
    except (ValueError, UnicodeDecodeError):
        sys.exit("錯誤:CA 檔案不是 PEM 憑證")
    seed = SSID + "|" + SERVER_NAME + "|" + hashlib.sha256(der).hexdigest()
    IDENT = "lan.wifi." + SSID.lower()

    def uid(name):
        return str(uuid.uuid5(NS, seed + "|" + name)).upper()

    ca_uuid = uid("ca")
    ca = {
        "PayloadType": "com.apple.security.root",
        "PayloadVersion": 1,
        "PayloadIdentifier": IDENT + ".ca",
        "PayloadUUID": ca_uuid,
        "PayloadDisplayName": "Wi-Fi RADIUS CA",
        "PayloadCertificateFileName": "wifi-ca.cer",
        "PayloadContent": der,
    }
    wifi = {
        "PayloadType": "com.apple.wifi.managed",
        "PayloadVersion": 1,
        "PayloadIdentifier": IDENT + ".wifi",
        "PayloadUUID": uid("wifi"),
        "PayloadDisplayName": SSID,
        "SSID_STR": SSID,
        "HIDDEN_NETWORK": True,
        "AutoJoin": True,
        "DisableAssociationMACRandomization": True,
        "EncryptionType": "WPA2",
        "EAPClientConfiguration": {
            "PayloadCertificateAnchorUUID": [ca_uuid],
            "TLSMinimumVersion": "1.2",
            "AcceptEAPTypes": [21],
            "TTLSInnerAuthentication": "PAP",
            "OuterIdentity": OUTER_ID,
            "TLSTrustedServerNames": [SERVER_NAME],
        },
    }
    profile = {
        "PayloadType": "Configuration",
        "PayloadVersion": 1,
        "PayloadIdentifier": IDENT,
        "PayloadUUID": uid("profile"),
        "PayloadDisplayName": "實驗室 Wi-Fi(" + SSID + ")",
        "PayloadDescription": "設定 " + SSID + "(WPA2-Enterprise,EAP-TTLS + PAP),只信任實驗室的 Wi-Fi RADIUS CA。安裝時或第一次連線時，依提示輸入自己的 LDAP 帳號密碼。",
        "PayloadOrganization": "Lab",
        "PayloadRemovalDisallowed": False,
        "PayloadContent": [ca, wifi],
    }
    data = plistlib.dumps(profile, sort_keys=True)
    with open(a.out, "wb") as f:
        f.write(data)


if __name__ == "__main__":
    main()
