#!/usr/bin/env bats

N=/repo/radius/client/build-newcomer.sh
CA=/repo/radius/client/test/fixtures/test-ca.pem
DOC=/repo/radius/newcomer/README.md
load guide-helper.bash

setup() { T="$(mktemp -d)"; }
teardown() { rm -rf "$T"; }

@test "新人須知填好 NAS 名稱、憑證名稱與指紋，附上憑證和 PDF" {
    run bash "$N" --nas-host nas.example.org --nas-ca "$CA" --out "$T/out"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(cd "$T/out" && find . -type f | sort)" = $'./README.md\n./README.pdf\n./nas/nas-ca.crt' ]
    run grep -n 'YOUR_' "$T/out/README.md"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    grep -Fxq '| 名稱 | nas.example.org |' "$T/out/README.md"
    [ "$(grep -cF '<https://nas.example.org>' "$T/out/README.md")" -eq 2 ]
    [ "$(grep -nF '`nas.example.org`' "$T/out/README.md" | grep -vc '確認網址列是')" -eq 0 ]
    grep -Fq "\`$(openssl x509 -in "$CA" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')\`" "$T/out/README.md"
    grep -Fq "\`$(openssl x509 -in "$CA" -noout -subject -nameopt multiline | sed -n 's/^ *commonName *= //p')\`" "$T/out/README.md"
    cmp <(openssl x509 -in "$CA" -outform DER) <(openssl x509 -in "$T/out/nas/nas-ca.crt" -outform DER)
}

@test "新人須知缺少參數、名稱格式不對、憑證不對或輸出在 repo 裡時停止" {
    run bash "$N" --nas-host nas.example.org --out "$T/out"
    [ "$status" -ne 0 ]
    run bash "$N" --nas-host 'a b' --nas-ca "$CA" --out "$T/out"
    [ "$status" -ne 0 ]
    echo x > "$T/bad.crt"
    run bash "$N" --nas-host nas.example.org --nas-ca "$T/bad.crt" --out "$T/out"
    [ "$status" -ne 0 ]
    mkdir -p "$T/repo/.git"
    run bash "$N" --nas-host nas.example.org --nas-ca "$CA" --out "$T/repo/out"
    [ "$status" -ne 0 ]
    [ ! -e "$T/out" ]
    [ ! -e "$T/repo/out" ]
}

@test "新人須知只放憑證，來源檔帶私鑰時不帶出去；不是 CA 憑證就停止" {
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=Sample CA' -addext basicConstraints=critical,CA:TRUE -keyout "$T/k" -out "$T/c" 2>/dev/null
    cat "$T/k" "$T/c" > "$T/both.pem"
    run bash "$N" --nas-host nas.example.org --nas-ca "$T/both.pem" --out "$T/out"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    run grep -c 'PRIVATE KEY' "$T/out/nas/nas-ca.crt"
    [ "$output" = 0 ]
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/O=CA:TRUE/CN=Sample Leaf' -addext basicConstraints=critical,CA:FALSE -keyout "$T/k" -out "$T/leaf" 2>/dev/null
    run bash "$N" --nas-host nas.example.org --nas-ca "$T/leaf" --out "$T/out2"
    [ "$status" -ne 0 ]
    [ ! -e "$T/out2" ]
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=Sample Bad' -addext basicConstraints=DER:43:41:3A:54:52:55:45 -keyout "$T/k" -out "$T/bad" 2>/dev/null
    run bash "$N" --nas-host nas.example.org --nas-ca "$T/bad" --out "$T/out3"
    [ "$status" -ne 0 ]
    [ ! -e "$T/out3" ]
}

@test "新人須知：使用規範最前面、不提供 VPN、不寫輪值、不暗示管理員會看資料" {
    [ "$(grep '^## ' "$DOC" | sed -n 2p)" = '## 使用規範' ]
    run grep -nE 'VPN 遠端連線|輪值|管理員讀得到' "$DOC"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    grep -q '提出討論' "$DOC"
}

@test "新人須知：SMB 不寫作業系統、個資那句、選做粗體、憑證附錄依固定順序" {
    grep -Fxq -- '- NAS 不支援用 SMB 登入，請用 File Station。' "$DOC"
    run grep -nE '網路芳鄰|smb://|密碼管理工具' "$DOC"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    grep -Fxq -- '- 密碼、私鑰和個資請存放在自己的裝置，不要放在 NAS 上。' "$DOC"
    grep -q '^\*\*不做也能用 NAS\*\*，' "$DOC"
    [ "$(sed -nE 's/^- \*\*(Windows|Linux|macOS|Android|iPhone \/ iPad)\*\*.*/\1/p' "$DOC")" = $'Windows\nLinux\nmacOS\nAndroid\niPhone / iPad' ]
}

@test "新人須知的目錄列出全部章節，repo 裡不寫實際主機名稱與指紋" {
    [ "$(sed -n 's/^- \[\(.*\)\](#.*)$/\1/p' "$DOC")" = "$(grep '^## ' "$DOC" | sed 1d | sed 's/^## //')" ]
    run grep -nE '[0-9A-F]{40}|https://[a-z]' "$DOC"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
}

@test "新人須知 PDF 的目錄連結都對得到標題" {
    export KIT_REAL_PDF=1
    run bash "$N" --nas-host nas.example.org --nas-ca "$CA" --out "$T/out"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [[ "$output" != *"No anchor"* ]] || { echo "$output"; false; }
    [[ "$(pdf_text "$T/out/README.pdf")" == *Wi-Fi/README.pdf* ]]
    [ "$(pdftohtml -xml -i -stdout "$T/out/README.pdf" | grep -oE 'href="https?://[^"]*"' | sort | uniq -c | tr -s ' ')" = ' 2 href="https://nas.example.org"' ]
}
