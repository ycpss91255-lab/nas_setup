import re
import sys

src, dst, ssid, sha256, sha1 = sys.argv[1:]
HINT = "。CONNECT.md 改版了的話，要更新 radius/client/fill-guide.py"
text = open(src, encoding="utf-8").read()
want256 = ":".join(sha256[i:i + 2] for i in range(0, 64, 2))
found256 = set(re.findall(r"\b(?:[0-9A-Fa-f]{2}:){31}[0-9A-Fa-f]{2}\b", text))
if not found256:
    sys.exit("錯誤:說明裡找不到 CA 的 SHA-256 指紋，是不是給錯檔案了?" + HINT)
for f in sorted(found256):
    if f.upper() != want256:
        sys.exit("錯誤:說明裡的 CA 指紋 " + f + " 和 --ca 的不同(" + want256 + ")")
for f in sorted(set(re.findall(r"`([0-9A-Fa-f]{40})`", text))):
    if f.upper() != sha1:
        sys.exit("錯誤:說明裡的 CA 指紋(sha1)" + f + " 和 --ca 的不同(" + sha1 + ")")
code = "`" + ssid + "`"
for old, new in (
    ("1. 向管理員拿 CA 憑證檔 `Windows/wifi-ca.pem`(", "1. CA 憑證檔 `Windows/wifi-ca.pem` 就在這份說明旁邊("),
    ("1. 向管理員拿 CA 憑證檔 `Android/wifi-ca.pem`(", "1. CA 憑證檔 `Android/wifi-ca.pem` 就在這份說明旁邊("),
    ("1. 向管理員拿 CA 憑證檔 `Linux/wifi-ca.pem`(", "1. CA 憑證檔 `Linux/wifi-ca.pem` 就在這份說明旁邊("),
    ("| Wi-Fi 名稱(管理員告訴你) |", "| Wi-Fi 名稱 " + code + " |"),
    ("1. 向管理員拿描述檔(`macOS與iPhone` 資料夾裡副檔名 `.mobileconfig` 的檔案),並問清楚 Wi-Fi 名稱。", "1. 描述檔 `macOS與iPhone/" + ssid + ".mobileconfig` 就在這份說明旁邊(Wi-Fi 名稱是 " + code + ")。"),
    ("(Wi-Fi 名稱管理員告訴你)", "(Wi-Fi 名稱 " + code + ")"),
    ("把 `YOUR_SSID` 換成 Wi-Fi 名稱(管理員告訴你)、`YOUR_ACCOUNT`", "把 `YOUR_ACCOUNT`"),
    ("ssid 'YOUR_SSID'", "ssid '" + ssid + "'"),
):
    if old not in text:
        sys.exit("錯誤:說明裡找不到要替換的「" + old + "」" + HINT)
    text = text.replace(old, new)
left = sorted(set(re.findall(r"YOUR_SSID|管理員告訴你|問清楚 Wi-Fi 名稱|向管理員拿 CA|向管理員拿描述檔", text)))
if left:
    sys.exit("錯誤:說明裡還有沒填到的地方:" + "、".join(left) + HINT)
open(dst, "w", encoding="utf-8").write(text)
