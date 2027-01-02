#!/usr/bin/env bats

load guide-helper.bash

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

@test "產生全部檔案，依系統分資料夾，沒有留下未填的值，管理員用/SHA256SUMS 對得上" {
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit"
    [ "$status" -eq 0 ]
    for f in Linux/wifi-setup-linux.sh Linux/wifi-ca.pem Windows/scripts/wifi-setup-windows.ps1 Windows/wifi-windows.cmd Windows/wifi-ca.crt macOS與iPhone/LabWiFi.mobileconfig Android/wifi-ca.crt 管理員用/SHA256SUMS; do
        [ -s "$T/kit/$f" ] || { echo "少了 $f"; false; }
    done
    run grep -rl '__WIFI_' "$T/kit"
    [ "$status" -eq 1 ]
    (cd "$T/kit" && sha256sum -c --quiet 管理員用/SHA256SUMS)
    [ -x "$T/kit/Linux/wifi-setup-linux.sh" ]
}

@test "最上層只有管理員用和系統資料夾,管理員用/SHA256SUMS 列出全部檔案(相對路徑)" {
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" >/dev/null
    [ "$(cd "$T/kit" && ls -A | LC_ALL=C sort | tr '\n' ' ')" = "Android Linux Windows macOS與iPhone 管理員用 " ]
    expected="$(printf '%s\n' Android/wifi-ca.crt Linux/wifi-ca.pem Linux/wifi-setup-linux.sh Linux/wifi-mac-linux.sh macOS與iPhone/wifi-mac-macos.command Windows/scripts/wifi-windows.ps1 Windows/scripts/wifi-mac-windows.ps1 Windows/wifi-ca.crt Windows/wifi-windows.cmd Windows/scripts/wifi-setup-windows.ps1 macOS與iPhone/LabWiFi.mobileconfig | sort)"
    [ "$(cd "$T/kit" && find . -mindepth 2 -type f ! -path ./管理員用/SHA256SUMS -printf '%P\n' | sort)" = "$expected" ]
    [ "$(cut -c67- "$T/kit/管理員用/SHA256SUMS" | sort)" = "$expected" ]
}

@test "需要 CA 的資料夾各有一份一樣的 CA,Apple 的資料夾有描述檔和 MAC 腳本" {
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" >/dev/null
    [ "$(openssl x509 -in "$T/kit/Linux/wifi-ca.pem" -noout -fingerprint -sha256)" = "$(openssl x509 -in "$CA" -noout -fingerprint -sha256)" ]
    [ ! -e "$T/kit/Android/wifi-ca.pem" ]
    cmp "$T/kit/Android/wifi-ca.crt" "$T/kit/Windows/wifi-ca.crt"
    [ "$(openssl x509 -inform DER -in "$T/kit/Windows/wifi-ca.crt" -noout -fingerprint -sha256)" = "$(openssl x509 -in "$CA" -noout -fingerprint -sha256)" ]
    [ ! -e "$T/kit/Windows/wifi-ca.pem" ]
    [ -s "$T/kit/macOS與iPhone/LabWiFi.mobileconfig" ]
    [ "$(stat -c %a "$T/kit/macOS與iPhone/wifi-mac-macos.command")" = 755 ]
    [ "$(stat -c %a "$T/kit/Linux/wifi-mac-linux.sh")" = 755 ]
}

@test "資料夾大家都能進去、檔案大家都讀得到" {
    mkdir -p "$T/guide/Linux/images"
    printf 'YOUR_SSID %s\n' "$(fp)" > "$T/guide/README.md"
    echo Linux > "$T/guide/Linux/README.md"
    printf '\x89PNG\r\n\x1a\n' > "$T/guide/Linux/images/x.png"
    (umask 077; bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" >/dev/null)
    for f in README.md Linux/README.md Linux/images/x.png; do
        [ -s "$T/kit/$f" ]
    done
    run find "$T/kit" \( -type d ! -perm -0555 \) -o \( -type f ! -perm -0444 \)
    [ "$status" -eq 0 ]
    [ -z "$output" ] || { echo "$output"; false; }
}

@test "Windows 腳本保留 UTF-8 BOM(Windows PowerShell 5.1 才讀得懂中文)" {
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" >/dev/null
    [ "$(head -c3 "$T/kit/Windows/scripts/wifi-setup-windows.ps1" | od -An -tx1 | tr -d ' ')" = efbbbf ]
    [ "$(head -c3 "$T/kit/Windows/scripts/wifi-windows.ps1" | od -An -tx1 | tr -d ' ')" = efbbbf ]
}

@test "--expect-sha256 相符時產生(大小寫、冒號都可以)" {
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --expect-sha256 "$(fp | tr A-F a-f)"
    [ "$status" -eq 0 ]
}

@test "--expect-sha256 不符時停止，不產生檔案" {
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --expect-sha256 "$(printf '%064d' 0)"
    [ "$status" -ne 0 ]
    [ ! -e "$T/kit" ]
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

@test "OUT 裡有不屬於這次成品的檔案(舊平放版)時，什麼都不寫就停止" {
    mkdir -p "$T/kit"
    echo old > "$T/kit/wifi-setup-linux.sh"
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit"
    [ "$status" -ne 0 ]
    [[ "$output" == *wifi-setup-linux.sh* ]]
    [ "$(ls -A "$T/kit")" = wifi-setup-linux.sh ]
}

@test "同一個 OUT 重新產生可以覆蓋自己上次的成品" {
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" >/dev/null
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    (cd "$T/kit" && sha256sum -c --quiet 管理員用/SHA256SUMS)
}

@test "OUT 裡要寫的檔案是符號連結時停止，不改到外面的檔案" {
    echo keep > "$T/outside"
    for f in Linux/wifi-setup-linux.sh Linux/wifi-mac-linux.sh macOS與iPhone/wifi-mac-macos.command Windows/scripts/wifi-windows.ps1 Windows/scripts/wifi-mac-windows.ps1 Windows/wifi-windows.cmd macOS與iPhone/LabWiFi.mobileconfig 管理員用/SHA256SUMS; do
        rm -rf "$T/kit"; bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" >/dev/null
        rm -f "$T/kit/$f"; ln -s "$T/outside" "$T/kit/$f"
        run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit"
        [ "$status" -ne 0 ] || { echo "沒擋:$f"; false; }
        [ "$(cat "$T/outside")" = keep ]
    done
}

@test "OUT 裡的系統資料夾是符號連結或一般檔案時，什麼都不寫就停止" {
    mkdir -p "$T/kit" "$T/elsewhere"
    ln -s "$T/elsewhere" "$T/kit/Linux"
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit"
    [ "$status" -ne 0 ]
    [ -z "$(ls -A "$T/elsewhere")" ]
    [ "$(ls -A "$T/kit")" = Linux ]
    rm "$T/kit/Linux"; echo x > "$T/kit/Linux"
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit"
    [ "$status" -ne 0 ]
    [ "$(ls -A "$T/kit")" = Linux ]
}

@test "核對清單放在管理員用資料夾，最上層沒有新舊清單" {
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" >/dev/null
    [ -s "$T/kit/管理員用/SHA256SUMS" ]
    [ ! -e "$T/kit/.SHA256SUMS" ]
    [ ! -e "$T/kit/SHA256SUMS" ]
    run grep -rln 'SHA256SUMS' /repo/radius/guide
    [ "$status" -eq 1 ]
}

@test "OUT 是結尾帶斜線的符號連結時拒絕寫入" {
    mkdir "$T/target"
    ln -s "$T/target" "$T/link"
    for suffix in / // ///; do
        run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/link$suffix"
        [ "$status" -ne 0 ]
        [ -z "$(ls -A "$T/target")" ]
    done
}

@test "--guide 完整成品的檔案集合和預期清單完全相同" {
    test_guide
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    cat > "$T/expected" <<'FILES'
管理員用/SHA256SUMS
README.md
Android/wifi-ca.crt
Linux/wifi-ca.pem
Linux/wifi-mac-linux.sh
Windows/scripts/wifi-windows.ps1
Windows/scripts/wifi-mac-windows.ps1
macOS與iPhone/wifi-mac-macos.command
Linux/wifi-setup-linux.sh
Windows/wifi-ca.crt
Windows/wifi-windows.cmd
Windows/scripts/wifi-setup-windows.ps1
macOS與iPhone/LabWiFi.mobileconfig
README.pdf
FILES
    diff -u <(sort "$T/expected") <(find "$T/kit" -type f -printf '%P\n' | sort)
}

@test "--guide 說明旁邊有同名 PDF,列在 SHA256SUMS,抽得出各章和填好的 Wi-Fi 名稱" {
    export KIT_REAL_PDF=1
    test_guide
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -q ' README.pdf$' "$T/kit/管理員用/SHA256SUMS"
    text="$(pdf_text "$T/kit/README.pdf")"
    [[ "$text" == *連實驗室Wi-Fi* ]]
    [[ "$text" == *Wi-Fi名稱固定LabWiFi* ]]
    [[ "$text" != *YOUR_SSID* ]]
    [[ "$text" == *"3.把畫面顯示的mac-<hostname>.txt交給管理員"* ]] || { echo "編號沒有接續成 3."; false; }
    [ "$(pdftohtml -xml -i -stdout "$T/kit/README.pdf" | grep -oE 'href="README.html#[0-9]+"|href="[^"]*#[0-9]+"' | wc -l)" -ge 24 ] || { echo "大綱連結不能點"; false; }
}

@test "PDF 的錨點名稱只用英數字，Edge 等照排序查名稱的閱讀器才跳得到" {
    export KIT_REAL_PDF=1
    test_guide
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" >/dev/null
    names="$(pdfinfo -dests "$T/kit/README.pdf" | sed -n 's/^[^"]*"\(.*\)"$/\1/p')"
    [ "$(grep -c . <<< "$names")" -ge 19 ] || { echo "讀不到錨點名稱"; false; }
    ! LC_ALL=C grep '[^ -~]' <<< "$names"
}

small_guide() {
    mkdir -p "$T/guide/macOS與iPhone"
    printf '# 總覽\n\nYOUR_SSID %s\n\n[Mac 說明](macOS與iPhone/note.md#x)、[macOS與iPhone/note.md](macOS與iPhone/note.md)、[本頁](#總覽)、[網站](https://example.org/)。\n' "$(fp)" > "$T/guide/README.md"
    printf '# 補充\n\n## x\n\n回[總覽](../README.md#總覽)。\n' > "$T/guide/macOS與iPhone/note.md"
}

@test "--guide 的 PDF 跨檔連結：文字可點，後面附打不開時用的檔案路徑" {
    export KIT_REAL_PDF=1
    small_guide
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    top="$(pdf_text "$T/kit/README.pdf")"
    note="$(pdf_text "$T/kit/macOS與iPhone/note.pdf")"
    [[ "$top" == *"Mac說明（檔案：macOS與iPhone/note.pdf）、macOS與iPhone/note.pdf、本頁、網站。"* ]] || { echo "$top"; false; }
    [[ "$note" == *"回總覽（檔案：上一層資料夾的README.pdf）。"* ]] || { echo "$note"; false; }
    [[ "$top" != *.md* && "$note" != *.md* ]]
}

pdf_links() {
    python3 -I - "$1" <<'PY2'
import re, sys, zlib
data = open(sys.argv[1], "rb").read()
chunks = [data]
for m in re.finditer(rb"stream\r?\n(.*?)endstream", data, re.S):
    try:
        chunks.append(zlib.decompress(m.group(1)))
    except zlib.error:
        pass
def text(b):
    return b[2:].decode("utf-16-be") if b.startswith(b"\xfe\xff") else b.decode("utf-8", "replace")
for c in chunks:
    for m in re.finditer(rb"/URI\s*\(((?:\\.|[^\\)])*)\)", c):
        print(text(re.sub(rb"\\(.)", rb"\1", m.group(1))))
    for m in re.finditer(rb"/URI\s*<([0-9A-Fa-f\s]*)>", c):
        print(text(bytes.fromhex(m.group(1).decode())))
PY2
}

@test "--guide 的 PDF 跨檔連結點得到：相對路徑、副檔名 .pdf、指向的檔案存在" {
    export KIT_REAL_PDF=1
    small_guide
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    n=0
    while IFS= read -r pdf; do
        dir="$(dirname "$T/kit/$pdf")"
        while IFS= read -r href; do
            [ -n "$href" ] || continue
            case "$href" in "#"*|http://*|https://*) continue ;; esac
            [[ "$href" != /* && "$href" != *:* && "$href" == *.pdf* ]] || { echo "$pdf 的連結不是相對 PDF 路徑:$href"; false; }
            target="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.unquote(sys.argv[1].split("#")[0]))' "$href")"
            [ -f "$dir/$target" ] || { echo "$pdf 的連結指向不存在的檔案:$href"; false; }
            n=$((n + 1))
        done < <(pdf_links "$T/kit/$pdf")
    done < <(cd "$T/kit" && find . -name '*.pdf' -printf '%P\n')
    [ "$n" -ge 3 ] || { echo "只找到 $n 個跨檔連結"; false; }
    pdf_links "$T/kit/README.pdf" | grep -q '^macOS.*/note.pdf$'
    pdf_links "$T/kit/macOS與iPhone/note.pdf" | grep -Fxq '../README.pdf'
}

@test "--guide 的 PDF 照內容順序排，不為了章節完整而主動換頁" {
    export KIT_REAL_PDF=1
    mkdir -p "$T/guide/Linux"
    printf '# 總覽\n\nYOUR_SSID %s\n' "$(fp)" > "$T/guide/README.md"
    {
        echo '# 分頁'
        for k in 1 2 3; do
            printf '\n## 第%s節\n\n' "$k"
            for j in $(seq 1 25); do printf '第%s節第%s行\n\n' "$k" "$j"; done
        done
    } > "$T/guide/Linux/README.md"
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    pdftotext -f 1 -l 1 "$T/kit/Linux/README.pdf" - | grep -q '第2節第1行' || { echo "第 2 節被推到下一頁"; false; }
    ! grep -nE 'break-(before|after|inside)|page-break' /repo/radius/client/pdf/style.css | grep -vx '[0-9]*:h1, h2, h3, h4 { break-after: avoid; }' || false
}

@test "--guide 的 PDF 連結是藍色，行內程式碼有底色" {
    export KIT_REAL_PDF=1
    mkdir -p "$T/guide/Linux"
    printf '# 總覽\n\nYOUR_SSID %s\n' "$(fp)" > "$T/guide/README.md"
    pixels() { pdftoppm -r 100 -f 1 -l 1 "$T/kit/Linux/README.pdf" | python3 -c 'import sys; d=sys.stdin.buffer.read(); px=d.split(b"\n",3)[3]; c=bytes.fromhex(sys.argv[1]); print(sum(1 for i in range(0,len(px),3) if px[i:i+3]==c))' "$1"; }
    printf '# 連結\n\n[到標題的長連結文字到標題的長連結文字](#連結)\n' > "$T/guide/Linux/README.md"
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" >/dev/null
    [ "$(pixels 0969da)" -ge 50 ] || { echo "連結不是藍色"; false; }
    printf '# 程式碼\n\n檔案 `wifi-ca.pem` 在這裡。\n' > "$T/guide/Linux/README.md"
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" >/dev/null
    [ "$(pixels eff1f3)" -ge 200 ] || { echo "行內程式碼沒有底色"; false; }
}

@test "to-pdf.sh 把資料夾裡每份 md 轉成旁邊的同名 PDF" {
    export KIT_REAL_PDF=1
    mkdir -p "$T/docs/子 資料夾"
    printf '# 甲\n' > "$T/docs/a.md"
    printf '# 乙\n' > "$T/docs/子 資料夾/b.md"
    run bash /repo/radius/client/pdf/to-pdf.sh "$T/docs"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [[ "$(pdf_text "$T/docs/a.pdf")" == *甲* ]]
    [[ "$(pdf_text "$T/docs/子 資料夾/b.pdf")" == *乙* ]]
    run bash /repo/radius/client/pdf/to-pdf.sh "$T/nope"
    [ "$status" -ne 0 ]
}

@test "--guide 的 PDF 程式碼區塊有灰底" {
    export KIT_REAL_PDF=1
    mkdir -p "$T/guide/Linux"
    printf '# 總覽\n\nYOUR_SSID %s\n' "$(fp)" > "$T/guide/README.md"
    printf '# 程式碼\n\n```sh\nbash wifi-setup-linux.sh\n```\n' > "$T/guide/Linux/README.md"
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    gray="$(pdftoppm -r 50 -f 1 -l 1 "$T/kit/Linux/README.pdf" | python3 -c 'import sys; d=sys.stdin.buffer.read(); h=d.split(b"\n",3); px=h[3]; print(sum(1 for i in range(0,len(px),3) if px[i:i+3]==b"\xf5\xf5\xf5"))')"
    [ "$gray" -ge 1000 ] || { echo "灰底像素只有 $gray"; false; }
}

@test "--guide 的 PDF 程式碼區塊第一行不多縮排" {
    export KIT_REAL_PDF=1
    mkdir -p "$T/guide/Linux"
    printf '# 總覽\n\nYOUR_SSID %s\n' "$(fp)" > "$T/guide/README.md"
    printf '# 程式碼\n\n```sh\nbash wifi-setup-linux.sh\n```\n' > "$T/guide/Linux/README.md"
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    x() { pdftotext -bbox "$T/kit/Linux/README.pdf" - | sed -n "s/.*xMin=\"\([0-9.]*\)\".*>$1<.*/\1/p" | head -n1; }
    title="$(x 程式碼)"
    code="$(x bash)"
    [ -n "$title" ] && [ -n "$code" ]
    awk -v t="$title" -v c="$code" 'BEGIN { exit !(c - t < 20) }' || { echo "程式碼第一行比標題右移 $title -> $code"; false; }
}

@test "--guide 的 PDF 長指令折行後不縮排" {
    export KIT_REAL_PDF=1
    mkdir -p "$T/guide/Linux"
    printf '# 總覽\n\nYOUR_SSID %s\n' "$(fp)" > "$T/guide/README.md"
    { printf '# 程式碼\n\n```sh\n'; printf 'word%s ' $(seq 60); printf '\n```\n'; } > "$T/guide/Linux/README.md"
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    starts="$(pdftotext -bbox "$T/kit/Linux/README.pdf" - | sed -n 's/.*xMin="\([0-9.]*\)" yMin="\([0-9]*\).*>[word0-9]*<.*/\2 \1/p' | awk '!($1 in s) {s[$1]=$2; print int($2)}')"
    [ "$(wc -l <<< "$starts")" -ge 3 ]
    [ "$(sort -u <<< "$starts" | wc -l)" = 1 ] || { echo "$starts"; false; }
}

@test "to-pdf.sh 沒有 md 或資料夾是符號連結時不回報成功" {
    mkdir -p "$T/empty" "$T/real"
    printf '# 甲\n' > "$T/real/a.md"
    ln -s real "$T/link"
    run bash /repo/radius/client/pdf/to-pdf.sh "$T/empty"
    [ "$status" -ne 0 ]
    KIT_REAL_PDF=1 run bash /repo/radius/client/pdf/to-pdf.sh "$T/link"
    [ "$status" -ne 0 ] || [ -s "$T/real/a.pdf" ]
}

@test "--guide 的說明有圖片時,PDF 也產生" {
    export KIT_REAL_PDF=1
    mkdir -p "$T/guide/Linux/images"
    printf '# 總覽\n\nYOUR_SSID %s\n' "$(fp)" > "$T/guide/README.md"
    printf '# 圖片說明\n\n![圖](images/x.png)\n' > "$T/guide/Linux/README.md"
    base64 -d > "$T/guide/Linux/images/x.png" <<<'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=='
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [[ "$(pdf_text "$T/kit/Linux/README.pdf")" == *圖片說明* ]]
    [ "$(pdfimages -list "$T/kit/Linux/README.pdf" | tail -n +3 | wc -l)" -ge 1 ]
}

@test "說明改了再產生一次,PDF 也跟著換新" {
    export KIT_REAL_PDF=1
    test_guide
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" >/dev/null
    printf '\n新增的一行說明\n' >> "$T/guide/README.md"
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [[ "$(pdf_text "$T/kit/README.pdf")" == *新增的一行說明* ]]
    (cd "$T/kit" && sha256sum -c --quiet 管理員用/SHA256SUMS)
}

@test "轉 PDF 失敗時停止,不寫任何檔案" {
    test_guide
    mkdir -p "$T/bin"
    printf '#!/bin/sh\nexit 1\n' > "$T/bin/docker"
    chmod +x "$T/bin/docker"
    PATH="$T/bin:$PATH" run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -ne 0 ]
    [[ "$output" == *PDF* ]]
    [ ! -e "$T/kit" ]
}

@test "沒有 --guide 時不需要 docker" {
    mkdir -p "$T/bin"
    printf '#!/bin/sh\nexit 1\n' > "$T/bin/docker"
    chmod +x "$T/bin/docker"
    PATH="$T/bin:$PATH" run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    run find "$T/kit" -name '*.pdf'
    [ -z "$output" ]
}

@test "md2pdf.sh 不沿用 tar 裡的擁有者(rootless docker 對應不到大 uid)" {
    mkdir -p "$T/in/子資料夾"
    printf '# 標題\n' > "$T/in/子資料夾/a.md"
    (cd "$T/in" && tar --owner=1000000 --group=1000000 -cf - .) | bash /repo/radius/client/pdf/md2pdf.sh > "$T/out.tar"
    [ "$(tar --quoting-style=literal -tf "$T/out.tar" | sed 's|^\./||')" = 子資料夾/a.pdf ]
}
