#!/usr/bin/env bats

B=/repo/radius/client/build-kit.sh
CA=/repo/radius/client/test/fixtures/test-ca.pem
load guide-helper.bash
CHAPTERS="Windows Linux macOS Android iPhone"

setup() { T="$(mktemp -d)"; export HOME="$T/home"; mkdir -p "$HOME"; }
teardown() { rm -rf "$T"; }
fp() { openssl x509 -in "$CA" -noout -fingerprint "-$1" | sed 's/.*=//'; }

links() { grep -oE '\]\([^)#][^)]*\)' "$1" | sed -E 's/^\]\((.*)\)$/\1/' | grep -v '://' || true; }

@test "--guide 只產生最上層一份說明，加進 管理員用/SHA256SUMS，各系統資料夾裡沒有說明" {
    test_guide
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(cd "$T/kit" && find . -name '*.md')" = ./README.md ]
    grep -q ' README.md$' "$T/kit/管理員用/SHA256SUMS"
    run grep -n 'YOUR_SSID' "$T/kit/README.md"
    [ "$status" -eq 1 ]
    grep -Fxq '| Wi-Fi 名稱 | 固定 | `LabWiFi` |' "$T/kit/README.md"
    grep -qF '`LabWiFi.mobileconfig`' "$T/kit/README.md"
    (cd "$T/kit" && sha256sum -c --quiet 管理員用/SHA256SUMS)
}

@test "說明副本除了 Wi-Fi 名稱以外，和 repo 的說明一樣" {
    test_guide
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" >/dev/null
    diff <(sed 's/YOUR_SSID/LabWiFi/g' "$T/guide/README.md") "$T/kit/README.md"
}

@test "--server-name 也填進說明" {
    test_guide
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" --server-name radius.example.org
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    run grep -rn 'radius.wifi.lan' "$T/kit" --include='*.md'
    [ "$status" -eq 1 ]
    for os in Android Windows Linux; do
        grep '^|' "$(chapter "$os" "$T/kit/README.md")" | grep -qF '`radius.example.org`' || { echo "$os"; false; }
    done
}

@test "--guide-name 改說明的檔名" {
    test_guide
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" --guide-name guide.md
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ -s "$T/kit/guide.md" ]
    [ ! -e "$T/kit/README.md" ]
    run grep -rnF '](../README.md' "$T/kit"
    [ "$status" -eq 1 ]
}

@test "說明裡的 CA 指紋和 --ca 不同時停止，不產生任何檔案" {
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$GUIDE"
    [ "$status" -ne 0 ]
    [[ "$output" == *指紋* ]]
    [ ! -e "$T/kit" ]
}

@test "說明還有「管理員告訴你」(沒填到 Wi-Fi 名稱)時停止" {
    test_guide
    echo 'Wi-Fi 名稱(管理員告訴你)' >> "$T/guide/README.md"
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -ne 0 ]
    [[ "$output" == *管理員告訴你* ]]
    [ ! -e "$T/kit" ]
}

@test "--config 從設定檔讀 SSID、CA、指紋、說明、輸出位置" {
    test_guide
    mkdir -p "$T/conf"
    cp "$CA" "$T/conf/ca.pem"
    cat > "$T/conf/kit.conf" <<CONF
SSID=LabWiFi
CA=ca.pem
CA_SHA256=$(fp sha256)
GUIDE=$T/guide
OUT=$T/kit
CONF
    run bash "$B" --config "$T/conf/kit.conf"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ -s "$T/kit/macOS與iPhone/LabWiFi.mobileconfig" ]
    [ -s "$T/kit/README.md" ]
}

@test "--config 的指紋不符時停止" {
    mkdir -p "$T/conf"
    printf 'SSID=LabWiFi\nCA=%s\nCA_SHA256=%064d\nOUT=%s\n' "$CA" 0 "$T/kit" > "$T/conf/kit.conf"
    run bash "$B" --config "$T/conf/kit.conf"
    [ "$status" -ne 0 ]
    [ ! -e "$T/kit" ]
}

@test "--config 不執行設定檔裡的指令" {
    mkdir -p "$T/conf"
    printf 'SSID=LabWiFi\nCA=%s\nOUT=%s\n$(touch %s/pwned)\nX=`touch %s/pwned2`\n' "$CA" "$T/kit" "$T" "$T" > "$T/conf/kit.conf"
    run bash "$B" --config "$T/conf/kit.conf"
    [ ! -e "$T/pwned" ] && [ ! -e "$T/pwned2" ]
    [ "$status" -ne 0 ]
}

@test "--config 的 ~/ 換成家目錄，指令參數可以蓋過設定檔" {
    mkdir -p "$T/home/c"
    cp "$CA" "$T/home/c/ca.pem"
    printf 'SSID=Other\nCA=~/c/ca.pem\nOUT=~/kit\n' > "$T/home/c/kit.conf"
    run bash "$B" --config "$T/home/c/kit.conf" --ssid LabWiFi
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ -s "$T/home/kit/macOS與iPhone/LabWiFi.mobileconfig" ]
}

@test "沒給 --config 時不讀家目錄裡的任何設定檔" {
    mkdir -p "$T/home/.config/lab-wifi"
    printf 'SSID=LabWiFi\nCA=%s\nOUT=%s\n' "$CA" "$T/kit" > "$T/home/.config/lab-wifi/kit.conf"
    run bash "$B"
    [ "$status" -ne 0 ]
    [ ! -e "$T/kit" ]
    ! grep -rn 'config/lab-wifi' /repo/radius/client/*.sh /repo/radius/client/kit.conf.example /repo/radius/README.md
}

@test "設定檔範例沒有 PUBLISH_BACKUP" {
    grep -q '^PUBLISH=' /repo/radius/client/kit.conf.example
    ! grep -q 'PUBLISH_BACKUP' /repo/radius/client/kit.conf.example
}

@test "repo 裡只有設定檔範例，沒有真的設定檔" {
    [ -f /repo/radius/client/kit.conf.example ]
    ! find /repo -name 'kit.conf' -not -path '*/.git/*' | grep . || false
    grep -q '^SSID=YOUR_SSID$' /repo/radius/client/kit.conf.example
}

@test "kit-conf.sh、fill-guide.py 沒有註解" {
    ! grep -nE '^[[:space:]]*#([^!]|$)|[[:space:]]#[[:space:]]' /repo/radius/client/kit-conf.sh /repo/radius/client/fill-guide.py
}

@test "--guide-name 不能有空白、萬用字元、- 開頭" {
    test_guide
    for n in 'a b.md' 'a*.md' '-x.md' '.x.md' 'a:b.md' 'a\b.md' 'a#b.md' 'a?b.md' 'a%b.md' 'a(b.md' 'a)b.md' 'a[b.md' 'a]b.md'; do
        run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" --guide-name "$n"
        [ "$status" -ne 0 ] || { echo "沒擋:$n"; false; }
    done
}

@test "設定檔的值是空的時停止" {
    for k in OUT CA PUBLISH SSID; do
        printf 'SSID=LabWiFi\nCA=%s\nOUT=%s\n%s=\n' "$CA" "$T/kit" "$k" > "$T/kit.conf"
        run bash "$B" --config "$T/kit.conf"
        [ "$status" -ne 0 ] || { echo "沒擋:$k"; false; }
    done
}

@test "CA_SHA256 可以直接貼 openssl 的整行輸出，前後空白也可以" {
    printf 'SSID=LabWiFi\nCA=%s\nOUT=%s\nCA_SHA256= sha256 Fingerprint=%s \n' "$CA" "$T/kit" "$(fp sha256)" > "$T/kit.conf"
    run bash "$B" --config "$T/kit.conf"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "成品不能放在 git repo 裡(避免真的 SSID 被 commit)" {
    mkdir -p "$T/repo/.git"
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/repo/kit"
    [ "$status" -ne 0 ]
    [[ "$output" == *git* ]]
    [ ! -e "$T/repo/kit" ]
}

@test ".gitignore 排除任何位置的 kit.conf" {
    grep -qx 'kit.conf' /repo/.gitignore
}

@test "設定檔有 PUBLISH_BACKUP 時停止並提示刪掉" {
    printf 'SSID=LabWiFi\nCA=%s\nOUT=%s\nPUBLISH=%s\nSSID=LabWiFi\nPUBLISH_BACKUP=/x\n' "$CA" "$T/kit" "$T/a" > "$T/kit.conf"
    run bash "$B" --config "$T/kit.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *PUBLISH_BACKUP* ]]
    [[ "$output" == *刪掉* ]]
}


@test "說明裡沒有 YOUR_SSID(改版)時停止" {
    test_guide
    find "$T/guide" -name '*.md' -exec sed -i 's/YOUR_SSID/x/g' {} +
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -ne 0 ]
    [[ "$output" == *fill-guide.py* ]]
    [ ! -e "$T/kit" ]
}

@test "說明裡沒有 CA 指紋時停止(可能給錯資料夾)" {
    test_guide
    find "$T/guide" -name '*.md' -exec sed -i -E 's/`[0-9A-F]{40}`//g' {} +
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -ne 0 ]
    [ ! -e "$T/kit" ]
}

@test "GUIDE=repo 用 repo 裡的 radius/guide" {
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide repo
    [ "$status" -ne 0 ]
    [[ "$output" == *指紋* ]]
    [[ "$output" != *找不到說明* ]]
}

@test "大綱連結指到不存在、不能跳轉或重複的標題時停止" {
    for l in '#nope' '#Windows 11' '#Windows' '#疑難雜症 ' '#一鍵設定'; do
        rm -rf "$T/guide" "$T/kit"; test_guide
        echo "[x]($l)" >> "$T/guide/README.md"
        run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
        [ "$status" -ne 0 ] || { echo "沒擋:$l"; false; }
        [[ "$output" == *大綱連結* ]]
        [ ! -e "$T/kit" ]
    done
}

@test "說明的連結指到不存在的檔案或說明資料夾外面時停止" {
    for l in 'Windows/nope.md' '../x.md' '/etc/hosts'; do
        rm -rf "$T/guide" "$T/kit"; test_guide
        echo "[x]($l)" >> "$T/guide/README.md"
        run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
        [ "$status" -ne 0 ] || { echo "沒擋:$l"; false; }
        [[ "$output" == *連結* ]]
    done
}

@test "說明放在不認得的資料夾時停止" {
    test_guide
    mkdir -p "$T/guide/Other"
    echo x > "$T/guide/Other/x.md"
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -ne 0 ]
    [[ "$output" == *不認得的資料夾* ]]
}

check_refs() {
    local doc="$1" dir="$2" x n=0
    while IFS= read -r x; do
        case "$x" in /*|"~"*) continue ;; esac
        n=$((n + 1))
        if [[ "/$x/" == */../* ]] || [ ! -f "$dir/$x" ]; then
            echo "$doc 找不到 $x"
            return 1
        fi
    done < <(grep -oE '`[^`]+\.(pem|crt|sh|cmd|ps1|command|mobileconfig)`' "$doc" | tr -d '`')
    [ "$n" -gt 0 ]
}

@test "Linux 說明即使有正確的檔案引用，也要抓出錯誤的相對路徑" {
    test_guide
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" >/dev/null
    doc="$(chapter Linux "$T/kit/README.md")"
    check_refs "$doc" "$T/kit/Linux"
    sed -i '0,/`wifi-ca.pem`/s|`wifi-ca.pem`|`Windows/wifi-ca.pem`|' "$doc"
    run check_refs "$doc" "$T/kit/Linux"
    [ "$status" -ne 0 ]
    [[ "$output" == *Windows/wifi-ca.pem* ]]
}

@test "標題改名後，大綱和章節裡的舊錨點要報錯" {
    test_guide
    sed -i 's/^## 登記裝置$/## 註冊裝置/' "$T/guide/README.md"
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -ne 0 ]
    [[ "$output" == *#登記裝置* ]]
    [ ! -e "$T/kit" ]
}

@test "每章提到的檔案都在那一章寫的資料夾裡" {
    test_guide
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" >/dev/null
    for c in $CHAPTERS; do
        doc="$(chapter "$c" "$T/kit/README.md")"
        d="$(chapter_dir "$c")"
        cat "$(chapter 登記裝置 "$T/kit/README.md")" | awk -v h="## 查 $c 的網卡位址" '$0 == h { on = 1; next } /^## / { on = 0 } on' > "$T/lookup.md"
        [ -s "$T/lookup.md" ] || { echo "$c 沒寫怎麼查網卡位址"; false; }
        case "$c" in
            Windows|macOS) check_refs "$T/lookup.md" "$T/kit/$d" || return 1 ;;
            Linux) grep -Fxq 'bash wifi-mac-linux.sh' "$T/lookup.md" && [ -f "$T/kit/$d/wifi-mac-linux.sh" ] ;;
        esac
        sed -n 1,4p "$doc" | grep -Fq "\`$d\` 資料夾" || { echo "$c 沒寫檔案在哪個資料夾"; false; }
        check_refs "$doc" "$T/kit/$d" || return 1
    done
    [ "$(links "$T/kit/README.md")" = Android/wifi-ca.crt ]
}

@test "只有一份說明，依序是 大綱、登記裝置、連線、各系統一章，大綱列出全部章節" {
    [ "$(cd "$GUIDE" && find . -name '*.md')" = ./README.md ]
    doc="$GUIDE/README.md"
    [ "$(grep '^## ' "$doc")" = $'## 大綱\n## 登記裝置\n## 連線\n## Windows\n## Linux\n## macOS\n## Android\n## iPhone' ]
    [ "$(sed -n 3p "$doc")" = "## 大綱" ]
    [ "$(awk 'NR > 4 && /^$/ { exit } NR > 4' "$doc")" = '- [登記裝置](#登記裝置)
- [連線](#連線)
- [Windows](#windows)
  - [一鍵設定](#windows一鍵設定)
  - [手動設定](#windows手動設定)
  - [疑難雜症](#windows疑難雜症)
- [Linux](#linux)
  - [一鍵設定](#linux一鍵設定)
  - [手動設定](#linux手動設定)
  - [疑難雜症](#linux疑難雜症)
- [macOS](#macos)
  - [一鍵設定](#macos一鍵設定)
  - [疑難雜症](#macos疑難雜症)
- [Android](#android)
  - [手動設定](#android手動設定)
  - [疑難雜症](#android疑難雜症)
- [iPhone](#iphone)
  - [手動設定](#iphone手動設定)
  - [疑難雜症](#iphone疑難雜症)' ]
}

@test "大綱每個小節各自一行，連到該章的標題" {
    doc="$GUIDE/README.md"
    for os in Windows Linux macOS Android iPhone; do
        lines="$(awk -v h="- [$os](#${os,,})" '$0 == h { on = 1; next } !/^  / { on = 0 } on' "$doc")"
        want="$(sed -n "/^## $os\$/,/^## /s/^### $os//p" "$doc" | while read -r n; do echo "  - [$n](#${os,,}$n)"; done)"
        [ -n "$want" ] && [ "$lines" = "$want" ] || { echo "$os: $lines / $want"; false; }
    done
}

@test "登記裝置依序寫每個系統怎麼查位址，連線連到每個系統的章節，表格列出帳號和密碼範例" {
    doc="$GUIDE/README.md"
    section="$(sed -n '/^## 登記裝置$/,/^## 連線$/p' "$doc")"
    [ "$(grep '^### ' <<< "$section")" = "$(for c in $CHAPTERS; do echo "### 查 $c 的網卡位址"; done)" ]
    section="$(sed -n '/^## 連線$/,/^## Windows$/p' "$doc")"
    for a in windows linux macos android iphone; do
        grep -Fq "](#$a)" <<< "$section"
    done
    grep -Fxq '| 帳號 (user) | 你的實驗室帳號 | `xiaoming.wang` |' <<< "$section"
    grep -Fxq '| 密碼 (password) | 你的實驗室密碼 | `MyPass-2027` |' <<< "$section"
}

@test "說明不提 USB 網卡、多張網卡或自己選網卡" {
    run grep -nE 'USB|多張|外接|用這張|自己選一張|編號' "$GUIDE/README.md"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
}

@test "英文括號前後留空白" {
    for f in "$GUIDE/README.md" /repo/radius/newcomer/README.md; do
        run python3 -I -c '
import re, sys
code = False
for n, line in enumerate(open(sys.argv[1], encoding="utf-8"), 1):
    if line.startswith("```"):
        code = not code
        continue
    line = re.sub(r"\]\([^)]*\)", "]", line.rstrip("\n"))
    if not code and re.search(r"[^\s(]\((?=[A-Za-z0-9])|[A-Za-z0-9]\)[一-鿿]", line):
        print(n, line)
' "$f"
        [ "$status" -eq 0 ]
        [ -z "$output" ] || { echo "$f $output"; false; }
    done
}

@test "提示遇到憑證警告要選否並找管理員，不推測原因" {
    grep -Fxq '設定好之後，連線時又跳出憑證警告，選「否 (No)」，找管理員。' "$GUIDE/README.md"
    run grep -nF -e '假的 Wi-Fi' -e '可能不是實驗室' "$GUIDE/README.md"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
}

@test "說明不寫 owner 不要的內容：匿名身分的解釋、共用電腦、舊網路的垃圾桶、--lang" {
    run grep -nE '明文|填一樣|外部身分|外層|共用電腦|其他電腦|家目錄在 NAS|垃圾桶|--lang' "$GUIDE/README.md"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    run grep -n 'anonymous' "$GUIDE/README.md"
    while IFS= read -r line; do
        [[ "$line" =~ ^[0-9]+:(\|\ .*\ \|\ \`anonymous\`\ \|$|nmcli\ ) ]] || { echo "$line"; false; }
    done <<< "$output"
}

@test "Windows 選單的選項附英文，和腳本畫面相同" {
    doc="$GUIDE/README.md"
    grep -Fxq '2. 輸入 `1`，也就是「查網卡位址 (Show the network adapter address)」。' "$doc"
    grep -Fxq '2. 輸入 `2`，也就是「設定 Wi-Fi (Set up Wi-Fi)」。' "$doc"
    for s in '1 = 查網卡位址 (MAC)' '2 = 設定 Wi-Fi' '1 = Show the network adapter address' '2 = Set up Wi-Fi'; do
        grep -Fq "$s" /repo/radius/client/templates/wifi-windows.ps1
    done
}

@test "表格欄位和引號裡的中文畫面文字都附英文" {
    run python3 -I -c '
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
text = re.sub(r"^```.*?^```$", "", text, flags=re.M | re.S)
own = {"連線", "新增網路", "安裝憑證", "手動設定", "設定 Wi-Fi", "實驗室 Wi-Fi"}
han = re.compile(r"[一-鿿]")
for q in re.findall(r"「([^」]*)」", text):
    if han.search(q) and q not in own and not re.search(r"\([A-Z][^()]*(\([^()]*\))?[^()]*\)$|\(certificate\)$", q) and not q.startswith("已用 "):
        print(q)
for c in re.split(r"^## ", text, flags=re.M):
    if c.split("\n")[0] not in ("Windows", "Android", "Linux"):
        continue
    for row in re.findall(r"^\| ([^|]*) \|", c, re.M):
        if row != "欄位" and not re.search(r"\([A-Z][^()]*\)$", row):
            print(row)
' "$GUIDE/README.md"
    [ "$status" -eq 0 ]
    [ -z "$output" ] || { echo "$output"; false; }
}

@test "各系統底下的順序是 一鍵設定 → 手動設定 → 疑難雜症，Android 與 iPhone 只有手動設定" {
    for c in $CHAPTERS; do
        order="$(grep '^## ' "$(chapter "$c")" | sed 's/^## //' | tr '\n' ' ')"
        case "$c" in
            Windows|Linux) exp="一鍵設定 手動設定 疑難雜症 " ;;
            macOS) exp="一鍵設定 疑難雜症 " ;;
            iPhone) exp="手動設定 疑難雜症 " ;;
            Android) exp="手動設定 疑難雜症 " ;;
        esac
        [ "$order" = "$exp" ] || { echo "$c: $order"; false; }
    done
}

@test "指令都放在獨立的程式碼區塊，不夾在句子裡" {
    run grep -rnE '`(sudo |bash |nmcli |openssl |certutil |ethtool |Get-NetAdapter)' "$GUIDE"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
}

@test "說明的表格不縮排在清單裡(Obsidian 等編輯器才顯示得出表格),前後有空行" {
    run grep -rnE '^[[:space:]]+\|' "$GUIDE"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    for f in $(find "$GUIDE" -name '*.md'); do
        run awk 'prev !~ /^\|/ && /^\|/ && prev != "" { print FILENAME":"NR": 表格前沒有空行" } prev ~ /^\|/ && !/^\|/ && $0 != "" { print FILENAME":"NR": 表格後沒有空行" } { prev = $0 }' "$f"
        [ -z "$output" ] || { echo "$output"; false; }
    done
}

@test "說明表格裡的程式碼沒有 |(Obsidian 會當成欄位分隔)" {
    run python3 -I -c '
import re, sys, pathlib
for p in sorted(pathlib.Path(sys.argv[1]).rglob("*.md")):
    for n, line in enumerate(p.read_text(encoding="utf-8").splitlines(), 1):
        if line.startswith("|"):
            for code in re.findall(r"`([^`]*)`", line):
                if "|" in code:
                    print(p, n, code)
' "$GUIDE"
    [ "$status" -eq 0 ]
    [ -z "$output" ] || { echo "$output"; false; }
}

@test "Windows 說明照 owner 實測意見:隨機位址只在疑難雜症檢查、網域在指紋前、不教 WPA3、每行一個動作" {
    f="$(chapter Windows)"
    ! grep -n 'microsoft\.com' "$f" || false
    ! grep -n 'WPA3' "$f" || false
    grep -Fq '「即使此網路未廣播，還是進行連線 (Connect even if this network is not broadcasting)」' "$f"
    grep -Fxq '### 新增網路' "$f"
    ! sed '/^## 疑難雜症$/,$d' "$f" | grep -n '隨機硬體位址' || false
    [ "$(grep -n '^| 伺服器網域 (Trusted servers) |' "$f" | cut -d: -f1)" -lt "$(grep -n '^| 受信任的伺服器憑證指紋 (Trusted certificate thumbprints) |' "$f" | cut -d: -f1)" ]
    ! grep -nE '^[0-9]+\. .*。.+' "$f" || false
    ! grep -n '→' "$f" || false
    for h in '## 一鍵設定' '## 手動設定'; do
        n=$(awk -v h="$h" '
            $0 == h { s = 1; prev = $0; next }
            s && /^## / { s = 0 }
            s && /^[0-9]+\. / { k = $0 + 0; if (!inlist) { ok = (prev == "" && k == 1); e = 1 } else if (k != ++e) ok = 0; if (ok) c++; else bad = 1; inlist = 1; prev = $0; next }
            { inlist = 0; prev = $0 }
            END { print bad ? 0 : c + 0 }
        ' "$f")
        [ "$n" -ge 3 ] || { echo "$h 的手動步驟只有 $n 行是編號清單"; false; }
    done
}

@test "README 的 Windows 移除指令用 Bypass 執行，不教 -Security Auto/WPA3ENT" {
    r=/repo/radius/README.md
    grep -Fq 'powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\wifi-setup-windows.ps1 -Remove' "$r"
    ! grep -nE -- '-Security (Auto|WPA3ENT)' "$r" || false
}

check_settings() {
    local doc="$1" cmd quick manual gui ca_path
    case "$2" in
        Windows)
            grep -Fq '`wifi-windows.cmd`' "$doc" &&
            grep -Fxq '| 安全性類型 (Security type) | WPA2-Enterprise AES |' "$doc" &&
            grep -Fxq '| 網路名稱 (Network name) | `YOUR_SSID` |' "$doc" &&
            grep -Fxq '| EAP 方法 (EAP method) | EAP-TTLS |' "$doc" &&
            grep -Fxq '| 驗證方法 (Authentication method) | 未加密的密碼 (PAP) (Unencrypted password (PAP)) |' "$doc" &&
            grep -Fxq '| 私人識別碼 (Identity privacy) | `anonymous` |' "$doc" &&
            grep -Fxq '| 伺服器網域 (Trusted servers) | `radius.wifi.lan` |' "$doc" &&
            grep -Fxq -- '- 確認「管理已知的網路 (Manage known networks)」裡 `YOUR_SSID` 的「隨機硬體位址 (Random hardware addresses)」是「關閉 (Off)」。' "$doc"
            ;;
        Android)
            grep -Fxq '| EAP 方法 (EAP method) | TTLS |' "$doc" &&
            grep -Fxq '| 階段 2 驗證 (Phase 2 authentication) | PAP |' "$doc" &&
            grep -Fxq '| 匿名身分 (Anonymous identity) | `anonymous` |' "$doc" &&
            grep -Fxq '| 網域 (Domain) | `radius.wifi.lan` |' "$doc" &&
            grep -Fxq '| CA 憑證 (CA certificate) | 剛才安裝的那張 |' "$doc" &&
            grep -Fxq '| 隱私 (Privacy) | 使用裝置 MAC (Use device MAC) |' "$doc"
            ;;
        Linux)
            gui="$(sed -n '/^## 手動設定$/,/^## 疑難雜症$/p' "$doc")"
            quick="$(sed -n '/^## 一鍵設定$/,/^## 手動設定$/p' "$doc")"
            [[ "$quick" != *nmcli* && "$gui" != *nmcli* ]] &&
            [[ "$quick" == *$'```sh\nbash wifi-setup-linux.sh\n```'* ]] &&
            grep -Fq '重跑' <<< "$quick" &&
            grep -Fxq '2. 點右上角 ⋮ 裡的「連線到隱藏的網路… (Connect to Hidden Network…)」。' <<< "$gui" &&
            grep -Fxq '| 網路名稱 (Network name) | `YOUR_SSID` |' <<< "$gui" &&
            [[ "$gui" != *可見的網路* && "$gui" != *複製的* ]] &&
            grep -Fxq '| Wi-Fi 安全性 (Wi-Fi security) | WPA & WPA2 企業版 (WPA & WPA2 Enterprise) |' <<< "$gui" &&
            grep -Fxq '| 驗證 (Authentication) | 穿隧式 TLS (Tunneled TLS) |' <<< "$gui" &&
            grep -Fxq '| 匿名識別 (Anonymous identity) | `anonymous` |' <<< "$gui" &&
            grep -Fxq '| 網域 (Domain) | `radius.wifi.lan` |' <<< "$gui" &&
            grep -Fxq '| CA 憑證 (CA certificate) | `~/.cert/wifi-ca.pem` |' <<< "$gui" &&
            [ "$(grep -n '^| 網域 (Domain) |' <<< "$gui" | cut -d: -f1)" -lt "$(grep -n '^| CA 憑證 (CA certificate) |' <<< "$gui" | cut -d: -f1)" ] &&
            [[ "$(<"$doc")" != *WPA3* ]] &&
            grep -Fxq '| 不需要 CA 憑證 (No CA certificate is required) | 不要勾 |' <<< "$gui" &&
            grep -Fxq '| 內部驗證 (Inner authentication) | PAP（預設是 MSCHAPv2，要改） |' <<< "$gui" &&
            grep -Fxq '| 使用者名稱 (Username) | 實驗室帳號 |' <<< "$gui" &&
            grep -Fxq '| 密碼 (Password) | 實驗室密碼 |' <<< "$gui"
            ;;
    esac
}


@test "Linux 手動設定的值錯誤時檢查失敗" {
    doc="$(chapter Linux)"
    check_settings "$doc" Linux
    for change in \
        's/^2\. 點右上角 ⋮ 裡的.*$/2. 點「可見的網路」中的 `YOUR_SSID`。/' \
        '/^| 網路名稱 (Network name) |/d' \
        '/^bash wifi-setup-linux\.sh$/a nmcli connection modify lab-wifi' \
        '/^bash wifi-setup-linux\.sh$/d' \
        '/^## 一鍵設定$/,/^## 手動設定$/s/重跑//g' \
        's/^| 驗證 (Authentication) |.*/| 驗證 (Authentication) | PEAP |/' \
        '/^| 網域 (Domain) |/{h;d;}; /^| CA 憑證 (CA certificate) |/G' \
        '/^## 疑難雜症$/i 連不上改 WPA3-Enterprise。' \
        '/^| 匿名識別 (Anonymous identity) |/s/`anonymous`/`anonymous2`/' \
        '/^| 網域 (Domain) |/s/radius.wifi.lan/radius.wifi.lan2/'; do
        sed "$change" "$doc" > "$T/bad.md"
        cmp -s "$doc" "$T/bad.md" && { echo "沒改到：$change"; false; }
        run check_settings "$T/bad.md" Linux
        [ "$status" -ne 0 ] || { echo "沒擋：$change"; false; }
    done
}

@test "Linux 手動設定不用改 MAC，一直要密碼時才改成永久 MAC" {
    help="$(sed -n '/^## 疑難雜症$/,$p' "$(chapter Linux)")"
    [[ "$help" == *一直要密碼*'`YOUR_SSID` 旁的齒輪'*'「複製的 MAC 位址 (Cloned Address)」選「永久 (Permanent)」'*重新連線* ]]
}

@test "Linux 一鍵設定依腳本最後的訊息判斷是否完成" {
    doc="$(chapter Linux)"
    step="$(sed -n '/^## 一鍵設定$/,/^## /p' "$doc")"
    [[ "$step" != *已建立連線* && "$step" != *"Wi-Fi 清單"* ]]
    [[ "$step" != *自動連線* ]]
    [ "$(sed -n '/^5\. /,/^## /p' <<< "$step" | sed '$d')" = '5. 看腳本結尾的訊息：
   - 「已用 … 連上 `YOUR_SSID` (Connected to `YOUR_SSID` on …)」：完成。
   - 其他訊息（還沒連上）：
     1. 修正畫面列出的原因。
     2. 重跑腳本。' ]
    grep -Fxq '3. 輸入實驗室帳號。' <<< "$step"
    grep -Fxq '4. 輸入實驗室密碼。' <<< "$step"
}

@test "Linux 說明交出網卡位址檔一行一個動作" {
    step="$(sed -n '/^### 查 Linux 的網卡位址$/,/^### 查 macOS/p' "$GUIDE/README.md")"
    [ "$(grep -E '^[0-9]+\. ' <<< "$step" | tail -n1)" = '3. 把畫面顯示的 `mac-<hostname>.txt` 交給管理員。' ]
}

LINUX_VERBS='打開|搜尋|長按|點|選|填|輸入|抄下|交給|展開|連線|存到|安裝|重做|儲存|刪除|刪掉|清除|關掉|關閉|開啟|改成|按|返回|回到|複製|下載|勾選|貼上|重新啟動'

@test "Linux 說明照 #474 共通原則：每個編號步驟一個動作、不放圖片與外部連結" {
    doc="$(chapter Linux)"
    run grep -nE '\]\(https?://|!\[' "$doc"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    run linux_list_multi_action "$doc"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    for change in \
        '/^## 手動設定$/a - 打開設定，按「連線」。' \
        '/^## 手動設定$/a - 打開設定' \
        '0,/^1\. 選「否 (No)」。$/s//- 選「否 (No)」。/' \
        's/^  5\. 重新連線。$/  - 重新連線。/' \
        's/^  1\. 點 `YOUR_SSID`/  - 點 `YOUR_SSID`/' \
        '/^## 手動設定$/a - 設定：輸入帳號。\n- 驗證：輸入密碼。' \
        '/^## 手動設定$/a - 設定：輸入帳號。\n  1. 確認帳號。\n- 驗證：輸入密碼。' \
        '/^## 手動設定$/a - 請回到驗證視窗按「連線」。' \
        '/^## 手動設定$/a - 步驟一：確認裝置已登記。\n- 步驟二：重新連線。' \
        '/^## 手動設定$/a - 步驟一：重新連線。\n- 步驟二：確認裝置已登記。' \
        '/^## 手動設定$/a - 步驟一：確認裝置已登記。\n1. 重新連線。' \
        '/^## 手動設定$/a - 步驟一：確認裝置已登記。\n- 步驟二：確認帳號已啟用。' \
        '/^## 手動設定$/a - 步驟一：確認裝置已登記。\n- 重新連線。' \
        '/^## 手動設定$/a - 步驟一：`nmcli radio wifi on`\n- 步驟二：`nmcli connection up lab-wifi`'; do
        sed "$change" "$doc" > "$T/bad.md"
        run linux_list_multi_action "$T/bad.md"
        [ "$status" -eq 0 ] || { echo "沒抓到：$change"; false; }
    done
}

linux_list_multi_action() {
    local line body n bad=1 indent marker level
    local -A pending=() seen=()
    local item='^( *)([0-9]+\.|[-*+]) ' toc='^ *[-*+] \[[^]]*\]\(#[^)]*\)$'
    while IFS= read -r line || [[ -n $line ]]; do
        [[ $line =~ ^[[:space:]]*$ ]] && continue
        if [[ ! $line =~ $item ]]; then
            if [[ $line != " "* ]]; then
                pending=()
                seen=()
            fi
            continue
        fi
        indent=${#BASH_REMATCH[1]} marker=${BASH_REMATCH[2]}
        for level in "${!seen[@]}"; do
            if (( level > indent )); then
                unset "pending[$level]" "seen[$level]"
            fi
        done
        body="$(LC_ALL=C.UTF-8 sed -E 's/^( *[0-9]+\. )按 Enter 或「開啟」回到驗證視窗。$/\1按 Enter 或「開啟」。/; s/\]\([^)]*\)/]/g; s/「[^」]*」//g; s/`[^`]*`//g' <<< "$line")"
        if sed 's/最後//g' <<< "$body" | grep -qE '，|,|、|；|;|。.|然後|並|再|後|接著|→.*→'; then
            echo "一行串接多個動作：$line"; bad=0
        fi
        n="$(LC_ALL=C.UTF-8 grep -oE "$LINUX_VERBS" <<< "$body" | wc -l)"
        [ "$n" -le 1 ] || { echo "一行有 $n 個動作：$line"; bad=0; }
        if LC_ALL=C.UTF-8 grep -qE "^ *[-*+] ($LINUX_VERBS)" <<< "$body"; then
            echo "步驟要用編號清單：$line"; bad=0
        fi
        if [[ $marker == *. ]]; then
            if [[ -v pending[$indent] ]]; then
                echo "步驟要用編號清單：${pending[$indent]}"; bad=0
            fi
            unset "pending[$indent]"
            seen[$indent]=$line
            continue
        fi
        [[ $line =~ $toc || $line == *： ]] && continue
        if [[ -v seen[$indent] ]]; then
            if [[ -v pending[$indent] ]]; then
                echo "步驟要用編號清單：${pending[$indent]}"
            fi
            echo "步驟要用編號清單：$line"; bad=0
        fi
        pending[$indent]=$line
        seen[$indent]=$line
    done < "$1"
    return "$bad"
}

linux_extra_multi_action() {
    python3 -I - "$1" "$LINUX_VERBS" <<'PY'
import re, sys
verbs = re.compile(sys.argv[2])
try:
    lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
except (OSError, UnicodeDecodeError):
    sys.exit(2)
code = bad = False
for line in lines:
    if line.lstrip().startswith("```"):
        code = not code
        continue
    if code:
        continue
    if line.startswith("| ") and not line.startswith("| 欄位 |") and line.count("|") >= 2:
        value = re.sub(r"「[^」]*」|`[^`]*`|（[^）]*）", "", line.split("|")[2])
        if not re.search(r"[，,、；;]", value) and len(verbs.findall(value)) <= 1:
            continue
    elif re.match(r"^ *(#|\||([0-9]+\.|[-*+]) )", line) or not line.strip():
        continue
    elif not re.search("跳過第|改執行", line) and len(verbs.findall(re.sub(r"「[^」]*」|`[^`]*`|（[^）]*）", "", line))) <= 1:
        continue
    print(line)
    bad = True
sys.exit(0 if bad else 1)
PY
}

@test "Linux 表格和段落不把多個動作寫在一起" {
    doc="$(chapter Linux)"
    run linux_extra_multi_action "$doc"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    for change in \
        '/^| CA 憑證 (CA certificate) |/c | CA 憑證 (CA certificate) | 選「從文件中選擇...」，按 Ctrl+L 輸入 `~/.cert/wifi-ca.pem`（放系統資料夾的選 `/etc/ssl/wifi-radius-ca.pem`） |' \
        '/^## 手動設定$/a 一鍵設定無法使用時才用。跳過第 1 到 4 步，改執行第 2 步的指令。' \
        '/^## 手動設定$/a 打開設定，按「連線」。'; do
        sed "$change" "$doc" > "$T/bad.md"
        run linux_extra_multi_action "$T/bad.md"
        [ "$status" -eq 0 ]
    done
}

list_item_glued_to_paragraph() {
    awk '
        /^ *```/ { code = !code; paragraph = 0; next }
        code { next }
        paragraph && /^ *[0-9]+\. / && $1 + 0 != 1 { print; bad = 1 }
        { paragraph = /^[^[:space:]]/ && !/^ *([0-9]+\.|[-*+]) / }
        END { exit !bad }
    ' "$1"
}

@test "Linux 非第 1 步的編號清單和前一段之間要空一行" {
    doc="$(chapter Linux)"
    run list_item_glued_to_paragraph "$doc"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    sed '/^3\. 輸入實驗室帳號。$/i 段落。' "$doc" > "$T/bad.md"
    run list_item_glued_to_paragraph "$T/bad.md"
    [ "$status" -eq 0 ]
}

@test "Linux 手動設定說明跳出信任憑證要選否並告訴管理員" {
    doc="$(chapter Linux)"
    [[ "$(sed -n '/^## 手動設定$/,/^## 疑難雜症$/p' "$doc")" == *'連線時如果跳出詢問憑證的視窗：

1. 選「否 (No)」。
2. 告訴實驗室管理員。'* ]]
    run grep -n '並告訴' "$doc"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
}

multi_action_steps() {
    python3 -I - "$1" <<'PY'
import re, sys
try:
    lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
except (OSError, UnicodeDecodeError):
    sys.exit(2)
bad = [l for l in lines
       if re.match(r"\d+\. ", l) and re.search(r"[，,、；→]|再|然後|並|接著|還沒|。.|點.*點",
                                              re.sub(r"`[^`]*`|（[^）]*）", "", l))]
print("\n".join(bad))
sys.exit(0 if bad else 1)
PY
}

@test "macOS 一直要密碼時依版本指引刪除描述檔" {
    help="$(sed -n '/一直要密碼/,$p' "$(chapter macOS)")"
    [[ "$help" == *刪*描述檔* ]]
    grep -q 'macOS 13、14.*系統設定 (System Settings) → 隱私權與安全性 (Privacy & Security) → 描述檔 (Profiles)' <<< "$help"
    grep -q 'macOS 15 以上.*系統設定 (System Settings) → 一般 (General) → 裝置管理 (Device Management)' <<< "$help"
}

@test "macOS 與 iPhone 說明：沒有外部連結和圖片、編號步驟一行一個動作、只有 macOS 叫一鍵設定並說明沒有手動設定、不用手動關專用位址、提到隱私警告與信任憑證" {
    for c in macOS iPhone; do
        doc="$(chapter "$c")"
        run grep -nF -e '://' -e '![' "$doc"
        [ "$status" -eq 1 ] || { echo "$output"; false; }
        run multi_action_steps "$doc"
        [ "$status" -eq 1 ] || { echo "$output"; false; }
        trust="$(grep -F '要你信任或驗證憑證' "$doc")"
        [[ "$trust" != *$'\n'* && "$trust" == *"安裝描述檔之後"*"選「取消 (Cancel)」"*"找管理員"* ]] || { echo "$doc"; false; }
        case "$c" in macOS) n=8 head=一鍵設定 ;; *) n=6 head=手動設定 ;; esac
        quick="$(sed -n "/^## $head\$/,/^## 疑難雜症\$/p" "$doc")"
        case "$c" in
            macOS) grep -Fxq '憑證和連線設定都在描述檔裡，所以沒有手動設定。' <<< "$quick" ;;
            *)
                run grep -F -e '一鍵' -e '沒有手動設定' "$doc"
                [ "$status" -eq 1 ] || { echo "$output"; false; } ;;
        esac
        [ "$(grep -cE '^[0-9]+\. ' <<< "$quick")" -eq "$n" ]
        grep -Fxq "$((n - 1)). 點「安裝 (Install)」。" <<< "$quick"
        grep -Fxq "$n. 輸入實驗室帳號和密碼。" <<< "$quick"
        [[ "$quick" != *"專用 Wi-Fi 位址"* ]]
        grep -Fxq '出現隱私警告是正常的。' <<< "$quick"
        sed -n '/^## 疑難雜症$/,$p' "$doc" | grep -q '專用 Wi-Fi 位址 (Private Wi-Fi Address).*關閉 (Off)'
    done
    grep -Fxq '4. 抄下「Wi-Fi 位址 (Wi-Fi Address)」。' "$GUIDE/README.md"
    grep -Fq '要交的是「關於本機 (About)」裡的位址，不是' "$GUIDE/README.md"
    grep -Fxq 'bash wifi-mac-macos.command' "$GUIDE/README.md"
}

@test "一行一個動作的檢查擋下一行寫兩個動作的步驟" {
    for bad in '1. 點 A，點 B。' '1. 點 A、點 B。' '1. 點 A 再點 B。' '1. 點 A 然後點 B。' '1. 點 A → B。' '1. 點 A。點 B。' '1. 點 A 點 B。' '1. 打開 A 並點 B。' '1. 打開 A, 選 B。' '1. 還沒連上時點 A。'; do
        printf '%s\n' "$bad" > "$T/bad.md"
        run multi_action_steps "$T/bad.md"
        [ "$status" -eq 0 ] || { echo "沒擋下：$bad"; false; }
    done
    printf '%s\n' '1. 點「一般」（macOS 13、14 改點「隱私權與安全性」）。' '2. 確認內容只有 Wi-Fi 和憑證 `Wi-Fi RADIUS CA`。' > "$T/good.md"
    run multi_action_steps "$T/good.md"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
}

@test "一行一個動作的檢查讀不到檔案或不是 UTF-8 時回 2，不當成通過" {
    run multi_action_steps "$T/missing.md"
    [ "$status" -eq 2 ]
    printf '1. \xff\n' > "$T/bin.md"
    run multi_action_steps "$T/bin.md"
    [ "$status" -eq 2 ]
}

@test "說明沒有漏掉連線需要的設定值" {
    for os in Windows Android Linux; do
        check_settings "$(chapter "$os")" "$os" || { echo "$os 設定值錯誤"; return 1; }
    done
    [ "$(sed -n '/^放 CA 憑證：$/,/^顯示已連線就完成。$/p' "$(chapter Linux)")" = '放 CA 憑證：

1. 打開檔案管理員。
2. 按 Ctrl+H 顯示隱藏資料夾。
3. 在家目錄建立 `.cert` 資料夾。
4. 把 `wifi-ca.pem` 複製到 `.cert`。

設定 Wi-Fi：

1. 打開設定 (Settings) → Wi-Fi。
2. 點右上角 ⋮ 裡的「連線到隱藏的網路… (Connect to Hidden Network…)」。
3. 照下表填寫 CA 憑證 (CA certificate) 以外的欄位。
4. 「CA 憑證 (CA certificate)」選「從文件中選擇... (Select from file…)」。
5. 按 Ctrl+L。
6. 輸入 `~/.cert/wifi-ca.pem`。
7. 按「開啟 (Open)」。
8. 按「連線 (Connect)」。

顯示已連線就完成。' ]
}

@test "說明資料夾裡的 PNG 圖片也放進成品，管理員用/SHA256SUMS 有列，連結連得到" {
    test_guide
    mkdir -p "$T/guide/Linux/images"
    for img in 00-wifi-list.png 01a-connect.png 02-identity.png; do
        printf '\x89PNG\r\n\x1a\n%s' "$img" > "$T/guide/Linux/images/$img"
        printf '![%s](Linux/images/%s)\n' "$img" "$img" >> "$T/guide/README.md"
    done
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    for img in 00-wifi-list.png 01a-connect.png 02-identity.png; do
        grep '^!\[' "$T/kit/README.md" | grep -Fq "](Linux/images/$img)"
        cmp "$T/guide/Linux/images/$img" "$T/kit/Linux/images/$img"
        grep -Fq " Linux/images/$img" "$T/kit/管理員用/SHA256SUMS"
    done
    [ "$(stat -c %a "$T/kit/Linux/images")" = 755 ]
}

@test "說明圖片的資料夾在 OUT 裡是符號連結時停止，不寫到外面" {
    test_guide
    mkdir -p "$T/guide/Linux/images" "$T/elsewhere" "$T/kit/Linux"
    printf '\x89PNG\r\n\x1a\n' > "$T/guide/Linux/images/x.png"
    ln -s "$T/elsewhere" "$T/kit/Linux/images"
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -ne 0 ]
    [ -z "$(ls -A "$T/elsewhere")" ]
}

@test "程式碼區塊不縮排在清單裡" {
    run grep -rnE '^[[:space:]]+```' "$GUIDE"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
}

@test "說明文字用全形標點(程式碼和連結網址除外)" {
    run python3 -I -c '
import re, sys, pathlib
TOKEN = re.compile(r"(`[^`]*`|\]\([^)]*\)|(?<=[一-鿿） CSi`…？.])\([A-Za-z][^()，（）「」]*(?:\([^()]*\))?\))")
for p in sorted(pathlib.Path(sys.argv[1]).rglob("*.md")):
    fence = False
    for n, line in enumerate(p.read_text(encoding="utf-8").splitlines(), 1):
        if line.startswith("```"):
            fence = not fence
            continue
        if fence:
            continue
        if re.search(r"[,:;()]", TOKEN.sub("", line)):
            print(p, n, line)
' "$GUIDE"
    [ "$status" -eq 0 ]
    [ -z "$output" ] || { echo "$output"; false; }
}

@test "使用者說明裡沒有管理員用的東西(核對清單、密碼、管理員備註)" {
    run grep -rnE 'SHA256SUMS|sha256sum|kit\.conf|build-kit|publish-kit|PUBLISH|管理員備註' "$GUIDE"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
}

@test "Android 說明照 #474 共通原則：一行一個動作、先新增網路、WPA2-E、白話說明、不放外部連結" {
    doc="$(chapter Android)"
    run grep -nE '\]\(https?://|!\[' "$doc"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    mac="$(sed -n '/^### 查 Android 的網卡位址$/,/^### 查 iPhone/p' "$GUIDE/README.md")"
    run grep -F 'YOUR_SSID' <<< "$mac"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    grep -q '^1\. .*關於手機' <<< "$mac"
    run grep -nE '^ *[0-9]+\. .*→.*→' "$doc"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    add="$(grep -nE '^ *[0-9]+\. .*新增網路' "$doc" | head -n1 | cut -d: -f1)"
    adv="$(grep -nE '^ *[0-9]+\. .*進階選項' "$doc" | head -n1 | cut -d: -f1)"
    mac_step="$(grep -nE '^ *[0-9]+\. .*使用裝置 MAC' "$doc" | head -n1 | cut -d: -f1)"
    save="$(grep -nE '^ *[0-9]+\. .*儲存' "$doc" | head -n1 | cut -d: -f1)"
    [ -n "$add" ]
    [ -n "$adv" ]
    [ -n "$mac_step" ]
    [ -n "$save" ]
    [ "$add" -lt "$adv" ]
    [ "$adv" -lt "$mac_step" ]
    [ "$mac_step" -lt "$save" ]
    grep -Fxq '| 安全性 (Security) | WPA2-Enterprise |' "$doc"
    grep -Fxq '| 隱藏的網路 (Hidden network) | 是 (Yes) |' "$doc"
    grep -Fxq '裝好憑證之後，連線時若又跳出「這是受信任的網路嗎？ (Is this network trusted?)」，選「否，不要連線 (No, don'\''t connect)」，找管理員。' "$doc"
}

@test "Android 說明一行一個動作：含箭頭的行只能是編號的「打開設定 → 某頁」" {
    doc="$(chapter Android)"
    run bash -c "grep -n '→' \"\$1\" | grep -vE '^[0-9]+: *[0-9]+\. 打開設定 \(Settings\) → .*。\$'; grep -n '→' \"\$1\" | grep -F -e '，' -e '、' -e '點' -e '後'; grep -n '→' \"\$1\" | grep -E '。.'" _ "$doc"
    [ -z "$output" ] || { echo "$output"; false; }
}

@test "Android 說明不加 #474 沒要求的 CA 憑證選項句子" {
    run grep -nF '不要選「不驗證」' "$(chapter Android)"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
}

@test "Android 說明安裝憑證時要替憑證命名再按確定" {
    doc="$(chapter Android)"
    gui="$(sed -n '/^## 手動設定$/,/^## 疑難雜症$/p' "$doc")"
    pick="$(grep -nE '^ +[0-9]+\. 選 `wifi-ca\.crt`。$' <<< "$gui" | head -n1 | cut -d: -f1)"
    name="$(grep -nE '^ +[0-9]+\. 輸入憑證名稱' <<< "$gui" | head -n1 | cut -d: -f1)"
    confirm="$(grep -nE '^ +[0-9]+\. 點「確定 \(OK\)」。$' <<< "$gui" | head -n1 | cut -d: -f1)"
    [ -n "$pick" ]
    [ -n "$name" ]
    [ -n "$confirm" ]
    [ "$name" -eq "$((pick + 1))" ]
    [ "$confirm" -eq "$((name + 1))" ]
}

@test "Android 說明連到成品裡的憑證檔，連結指到其他不存在的憑證檔時停止" {
    test_guide
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" >/dev/null
    grep -Fq '](Android/wifi-ca.crt)' "$T/kit/README.md"
    [ -f "$T/kit/Android/wifi-ca.crt" ]
    sed -i 's|](Android/wifi-ca.crt)|](Android/other.crt)|' "$T/guide/README.md"
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit2" --guide "$T/guide"
    [ "$status" -ne 0 ]
    [[ "$output" == *Android/other.crt* ]]
}

@test "Android 連不上的排障用 Google 的「清除」" {
    doc="$(chapter Android)"
    help="$(sed -n '/^## 疑難雜症$/,$p' "$doc")"
    grep -qE '^ +[0-9]+\. 點「清除 \(Forget\)」。$' <<< "$help"
    run grep -nF '點「刪除」' "$doc"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
}

@test "Android 說明安裝憑證的主路徑用設定裡的搜尋，不寫各廠牌不同的選單名稱" {
    doc="$(chapter Android)"
    gui="$(sed -n '/^## 手動設定$/,/^## 疑難雜症$/p' "$doc")"
    open="$(grep -nE '^ +[0-9]+\. 打開設定 \(Settings\)。$' <<< "$gui" | head -n1 | cut -d: -f1)"
    search="$(grep -nE '^ +[0-9]+\. 搜尋「憑證 \(certificate\)」。$' <<< "$gui" | head -n1 | cut -d: -f1)"
    inst="$(grep -nE '^ +[0-9]+\. 點「安裝憑證 \(Install a certificate\)」。$' <<< "$gui" | head -n1 | cut -d: -f1)"
    wifi="$(grep -nE '^ +[0-9]+\. 選「Wi-Fi 憑證 \(Wi-Fi certificate\)」。$' <<< "$gui" | head -n1 | cut -d: -f1)"
    [ -n "$open" ]
    [ -n "$search" ]
    [ -n "$inst" ]
    [ -n "$wifi" ]
    [ "$search" -eq "$((open + 1))" ]
    [ "$inst" -eq "$((search + 1))" ]
    [ "$wifi" -eq "$((inst + 1))" ]
    run grep -nF -e '安全性與隱私權' -e '其他安全性設定' -e '加密和憑證' -e '找不到選單' "$doc"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
}

@test "Android 說明每個編號步驟只有一個動作：不用逗號、頓號、句號或「並」串接，也不能有兩個動詞" {
    doc="$(chapter Android)"
    run bash -c "grep -nE '^ *[0-9]+\. ' \"\$1\" | sed 's/，例如/例如/' | grep -E '，|,|、|；|;|。.|然後|並|再|後|接著'" _ "$doc"
    [ -z "$output" ] || { echo "$output"; false; }
    while IFS= read -r line; do
        body="$(LC_ALL=C.UTF-8 sed -E 's/「[^」]*」//g; s/`[^`]*`//g; s/（這樣就會[^）]*）//g' <<< "$line")"
        n="$(LC_ALL=C.UTF-8 grep -oE '打開|搜尋|長按|點|選|填|輸入|抄下|交給|展開|連線|存到|安裝|重做|儲存|刪除|清除|關掉|關閉|開啟|改成|按|返回|回到|複製|下載|勾選|貼上|重新啟動' <<< "$body" | wc -l)"
        [ "$n" -le 1 ] || { echo "一行有 $n 個動作：$line"; false; }
    done < <(grep -E '^ *[0-9]+\. ' "$doc")
}

@test "Android 說明的線上憑證狀態維持在密碼之後，不改動 #474 沒要求的欄位順序" {
    doc="$(chapter Android)"
    pw="$(grep -nFx '| 密碼 (Password) | 實驗室密碼 |' "$doc" | cut -d: -f1)"
    ocsp="$(grep -nFx '| 線上憑證狀態 (Online Certificate Status) | 維持預設 |' "$doc" | cut -d: -f1)"
    [ -n "$pw" ]
    [ -n "$ocsp" ]
    [ "$ocsp" -eq "$((pw + 1))" ]
}
