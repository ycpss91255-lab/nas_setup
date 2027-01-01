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
    grep -Fq '`https://nas.example.org`' "$T/out/README.md"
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

@test "新人須知：使用規範最前面、不提供 VPN、不寫輪值、不暗示管理員會看資料" {
    [ "$(grep '^## ' "$DOC" | sed -n 2p)" = '## 使用規範' ]
    run grep -nE 'VPN 遠端連線|輪值|管理員讀得到' "$DOC"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    grep -q '提出討論' "$DOC"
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
    [[ "$(pdf_text "$T/out/README.pdf")" == *wifi/README.pdf* ]]
}
