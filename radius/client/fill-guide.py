import os
import re
import sys

src, dst, ssid, sha256, sha1, top, server = sys.argv[1:]
HINT = "。說明(radius/guide/)改版了的話，要更新 radius/client/fill-guide.py"
TOP = "README.md"
docs = {}
images = {}
for root, dirs, names in os.walk(src):
    dirs[:] = sorted(d for d in dirs if not d.startswith("."))
    for n in sorted(names):
        rel = os.path.relpath(os.path.join(root, n), src)
        if n.endswith(".md"):
            docs[rel] = open(os.path.join(root, n), encoding="utf-8").read()
        elif n.endswith(".png"):
            images[rel] = open(os.path.join(root, n), "rb").read()
if TOP not in docs:
    sys.exit("錯誤:說明資料夾裡沒有 " + TOP + HINT)
everything = "\n".join(docs.values())
want256 = ":".join(sha256[i:i + 2] for i in range(0, 64, 2))
found = set(re.findall(r"\b(?:[0-9A-Fa-f]{2}:){31}[0-9A-Fa-f]{2}\b", everything))
found1 = set(re.findall(r"`([0-9A-Fa-f]{40})`", everything))
if not found and not found1:
    sys.exit("錯誤:說明裡找不到 CA 指紋，是不是給錯資料夾了?" + HINT)
for f in sorted(found):
    if f.upper() != want256:
        sys.exit("錯誤:說明裡的 CA 指紋 " + f + " 和 --ca 的不同(" + want256 + ")")
for f in sorted(found1):
    if f.upper() != sha1:
        sys.exit("錯誤:說明裡的 CA 指紋(sha1)" + f + " 和 --ca 的不同(" + sha1 + ")")
if "YOUR_SSID" not in everything:
    sys.exit("錯誤:說明裡找不到要填 Wi-Fi 名稱的 YOUR_SSID" + HINT)
out = {}
headings = {}
for rel, text in docs.items():
    text = text.replace("YOUR_SSID", ssid).replace("radius.wifi.lan", server)
    if top != TOP:
        for suffix in (")", "#"):
            text = text.replace("](../" + TOP + suffix, "](../" + top + suffix)
    name = top if rel == TOP else rel
    found = [h.lower() for h in re.findall(r"^#+ (.+?)\s*$", text, re.M)]
    headings[name] = {h for h in found if found.count(h) == 1}
    for anchor in re.findall(r"\]\(#([^)]*)\)", text):
        if anchor not in headings[name] or not re.fullmatch(r"\w+", anchor) or anchor != anchor.lower():
            sys.exit("錯誤:" + rel + " 的大綱連結 #" + anchor + " 要連到同一份說明裡不重複、只有中文或英數字的標題，連結用小寫(GitHub 和 Obsidian 才都跳得過去)" + HINT)
    if "管理員告訴你" in text:
        sys.exit("錯誤:" + rel + " 還有沒填到的 Wi-Fi 名稱:管理員告訴你" + HINT)
    out[name] = text
for rel, text in out.items():
    base = os.path.dirname(rel)
    for link in re.findall(r"\]\(([^)#][^)]*)\)", text):
        if "://" in link:
            continue
        path, separator, anchor = link.partition("#")
        target = os.path.normpath(os.path.join(base, path))
        if target.startswith("..") or (target not in out and target not in images and target != "Android/wifi-ca.crt"):
            sys.exit("錯誤:" + rel + " 的連結 " + link + " 不是說明裡的檔案" + HINT)
        if separator and anchor not in headings.get(target, ()):
            sys.exit("錯誤:" + rel + " 的連結 " + link + " 找不到對應標題" + HINT)
for rel, text in out.items():
    os.makedirs(os.path.join(dst, os.path.dirname(rel)), exist_ok=True)
    open(os.path.join(dst, rel), "w", encoding="utf-8").write(text)
for rel, data in images.items():
    os.makedirs(os.path.join(dst, os.path.dirname(rel)), exist_ok=True)
    open(os.path.join(dst, rel), "wb").write(data)
