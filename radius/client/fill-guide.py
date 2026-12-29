import re
import sys

src, dst, ssid, sha256, sha1 = sys.argv[1:]
text = open(src, encoding="utf-8").read()
want256 = ":".join(sha256[i:i + 2] for i in range(0, 64, 2))
for f in sorted(set(re.findall(r"\b(?:[0-9A-Fa-f]{2}:){31}[0-9A-Fa-f]{2}\b", text))):
    if f.upper() != want256:
        sys.exit("錯誤:說明裡的 CA 指紋 " + f + " 和 --ca 的不同(" + want256 + ")")
for f in sorted(set(re.findall(r"`([0-9A-Fa-f]{40})`", text))):
    if f.upper() != sha1:
        sys.exit("錯誤:說明裡的 CA 指紋(sha1)" + f + " 和 --ca 的不同(" + sha1 + ")")
code = "`" + ssid + "`"
for old, new in (
    ("1. 向管理員拿 CA 憑證檔 `wifi-ca.pem`(", "1. CA 憑證檔 `wifi-ca.pem` 就在這份說明同一個資料夾("),
    ("| Wi-Fi 名稱(管理員告訴你) |", "| Wi-Fi 名稱 " + code + " |"),
    ("向管理員拿描述檔，並問清楚 Wi-Fi 名稱。", "向管理員拿描述檔(Wi-Fi 名稱是 " + code + ")。"),
    ("(Wi-Fi 名稱管理員告訴你)", "(Wi-Fi 名稱 " + code + ")"),
    ("把 `YOUR_SSID` 換成 Wi-Fi 名稱(管理員告訴你)、`YOUR_ACCOUNT`", "把 `YOUR_ACCOUNT`"),
    ("ssid 'YOUR_SSID'", "ssid '" + ssid + "'"),
):
    text = text.replace(old, new)
left = sorted(set(re.findall(r"YOUR_SSID|管理員告訴你|問清楚 Wi-Fi 名稱|向管理員拿 CA", text)))
if left:
    sys.exit("錯誤:說明改版了，還有沒填到的地方:" + "、".join(left) + "。要更新 radius/client/fill-guide.py")
open(dst, "w", encoding="utf-8").write(text)
