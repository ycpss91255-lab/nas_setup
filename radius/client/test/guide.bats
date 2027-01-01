#!/usr/bin/env bats

B=/repo/radius/client/build-kit.sh
CA=/repo/radius/client/test/fixtures/test-ca.pem
load guide-helper.bash
OS_DOCS="Windows/README.md macOS與iPhone/README-macOS.md macOS與iPhone/README-iPhone.md Android/README.md Linux/README.md"

setup() { T="$(mktemp -d)"; export HOME="$T/home"; mkdir -p "$HOME"; }
teardown() { rm -rf "$T"; }
fp() { openssl x509 -in "$CA" -noout -fingerprint "-$1" | sed 's/.*=//'; }

links() { grep -oE '\]\([^)#][^)]*\)' "$1" | sed -E 's/^\]\((.*)\)$/\1/' | grep -v '://' || true; }

@test "--guide 產生最上層說明和每個系統資料夾裡的說明，都加進 管理員用/SHA256SUMS" {
    test_guide
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    for f in README.md $OS_DOCS; do
        [ -s "$T/kit/$f" ] || { echo "少了 $f"; false; }
        grep -q " $f\$" "$T/kit/管理員用/SHA256SUMS" || { echo "管理員用/SHA256SUMS 沒有 $f"; false; }
    done
    run grep -rn 'YOUR_SSID' "$T/kit" --include='*.md'
    [ "$status" -eq 1 ]
    grep -Fxq '| Wi-Fi 名稱 | 固定 | `LabWiFi` |' "$T/kit/README.md"
    grep -q "ssid 'LabWiFi'" "$T/kit/Linux/README.md"
    grep -qF '`LabWiFi.mobileconfig`' "$T/kit/macOS與iPhone/README-macOS.md"
    grep -q 'YOUR_ACCOUNT' "$T/kit/Linux/README.md"
    (cd "$T/kit" && sha256sum -c --quiet 管理員用/SHA256SUMS)
}

@test "說明副本除了 Wi-Fi 名稱以外，和 repo 的說明一樣" {
    test_guide
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" >/dev/null
    for f in README.md $OS_DOCS; do
        diff <(sed 's/YOUR_SSID/LabWiFi/g' "$T/guide/$f") "$T/kit/$f" || { echo "$f"; false; }
    done
}

@test "--server-name 也填進說明" {
    test_guide
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" --server-name radius.example.org
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    run grep -rn 'radius.wifi.lan' "$T/kit" --include='*.md'
    [ "$status" -eq 1 ]
    grep -q 'domain-match radius.example.org' "$T/kit/Linux/README.md"
    for os in Android Windows Linux; do
        grep '^|' "$T/kit/$os/README.md" | grep -qF '`radius.example.org`' || { echo "$os"; false; }
    done
}

@test "--guide-name 改最上層說明的檔名，系統說明的連結也跟著改" {
    test_guide
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" --guide-name guide.md
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ -s "$T/kit/guide.md" ]
    [ ! -e "$T/kit/README.md" ]
    for f in $OS_DOCS; do
        grep -qF '[登記裝置](../guide.md#登記裝置)' "$T/kit/$f"
    done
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
    echo 'Wi-Fi 名稱(管理員告訴你)' >> "$T/guide/Android/README.md"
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
    find "$T/guide" -name '*.md' -exec sed -i -E 's/([0-9A-F]{2}:){31}[0-9A-F]{2}//g' {} +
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

@test "大綱連結指到不存在或不能跳轉的標題時停止" {
    for l in '#nope' '#Windows 11' '#連不上 '; do
        rm -rf "$T/guide" "$T/kit"; test_guide
        echo "[x]($l)" >> "$T/guide/README.md"
        echo "## Windows 11" >> "$T/guide/README.md"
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
    local doc="$1" x n=0
    while IFS= read -r x; do
        case "$x" in /*|"~"*) continue ;; esac
        n=$((n + 1))
        if [[ "/$x/" == */../* ]] || [ ! -f "$(dirname "$doc")/$x" ]; then
            echo "$doc 找不到 $x"
            return 1
        fi
    done < <(grep -oE '`[^`]+\.(pem|crt|sh|cmd|ps1|command|mobileconfig)`' "$doc" | tr -d '`')
    [ "$n" -gt 0 ]
}

@test "Linux 說明即使有正確的檔案引用，也要抓出錯誤的相對路徑" {
    test_guide
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" >/dev/null
    doc="$T/kit/Linux/README.md"
    sed -i '0,/`wifi-ca.pem`/s|`wifi-ca.pem`|`Windows/wifi-ca.pem`|' "$doc"
    run check_refs "$doc"
    [ "$status" -ne 0 ]
    [[ "$output" == *Windows/wifi-ca.pem* ]]
}

check_links() {
    local doc="$1" link target
    while IFS= read -r link; do
        target="$(dirname "$doc")/${link%%#*}"
        [ -f "$target" ] || { echo "$doc 的連結 $link 連不到"; return 1; }
        if [[ "$link" == *#* ]]; then
            sed -nE 's/^#+ (.*)$/\1/p' "$target" | grep -Fxq -- "${link#*#}" || { echo "$doc 找不到 $link 的標題"; return 1; }
        fi
    done < <(links "$doc")
}

@test "首頁標題和大綱一起改名後，系統說明的舊錨點要報錯" {
    test_guide
    sed -i 's/登記裝置/註冊裝置/g' "$T/guide/README.md"
    run check_links "$T/guide/Linux/README.md"
    [ "$status" -ne 0 ]
    [[ "$output" == *README.md#登記裝置* ]]
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -ne 0 ]
    [[ "$output" == *README.md#登記裝置* ]]
    [ ! -e "$T/kit" ]
}

@test "每份系統說明提到的檔案都在同一個資料夾，連結都連得到" {
    test_guide
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" >/dev/null
    for f in $OS_DOCS; do
        check_refs "$T/kit/$f" || return 1
    done
    for f in README.md $OS_DOCS; do
        check_links "$T/kit/$f" || return 1
    done
    [ "$(links "$T/kit/README.md" | wc -l)" -ge 5 ]
}

@test "repo 的說明夠短(Linux 116 行、其他每份 90 行以內),最上面有「## 大綱」清單，每行一個連到同一份說明標題的連結" {
    for f in README.md $OS_DOCS; do
        [ -f "$GUIDE/$f" ] || { echo "少了 $f"; false; }
        max=90
        [ "$f" = Linux/README.md ] && max=116
        [ "$(wc -l < "$GUIDE/$f")" -le "$max" ] || { echo "$f 太長"; false; }
        [ "$(sed -n 3p "$GUIDE/$f")" = "## 大綱" ] || { echo "$f 第 3 行不是 ## 大綱"; false; }
        awk 'NR > 4 && !NF { ended=1 } ended && NF { exit ($0 ~ /^[[:space:]]*([-*+]|[0-9]+\.) /) }' "$GUIDE/$f" || { echo "$f 大綱後又接清單"; false; }
        toc="$(awk 'NR > 4 && /^$/ { exit } NR > 4' "$GUIDE/$f")"
        n=0
        while IFS= read -r l; do
            grep -qE '^- \[[^]]+\]\(#[^)]+\)$' <<< "$l" || { echo "$f 大綱這行格式不對:$l"; false; }
            a="$(sed -E 's/^.*\(#(.*)\)$/\1/' <<< "$l")"
            n=$((n + 1))
            grep -qx "## $a" "$GUIDE/$f" || { echo "$f 的 #$a 沒有對應標題"; false; }
        done <<< "$toc"
        [ "$n" -eq "$(( $(grep -c '^## ' "$GUIDE/$f") - 1 ))" ] || { echo "$f 的大綱沒列出全部章節"; false; }
    done
}

@test "首頁大綱和章節只有登記裝置、連線，連線表格列出帳號和密碼範例" {
    doc="$GUIDE/README.md"
    [ "$(grep '^## ' "$doc")" = $'## 大綱\n## 登記裝置\n## 連線' ]
    [ "$(awk '/^## 登記裝置$/ {exit} toc && NF {print} /^## 大綱$/ {toc=1}' "$doc")" = $'- [登記裝置](#登記裝置)\n- [連線](#連線)' ]
    section="$(sed -n '/^## 連線$/,$p' "$doc")"
    grep -Fxq '| user（帳號） | 你的實驗室帳號，和登入 NAS 同一組 | `xiaoming.wang` |' <<< "$section"
    grep -Fxq '| password（密碼） | 你的實驗室密碼，和登入 NAS 同一組 | `MyPass-2027` |' <<< "$section"
}

@test "首頁提示遇到憑證警告要選否並找管理員，六份說明都不推測原因" {
    grep -Fxq '設定好之後，連線時又跳出憑證警告或有其他問題，選「否」，找管理員。' "$GUIDE/README.md"
    for f in README.md $OS_DOCS; do
        run grep -nF -e '假的 Wi-Fi' -e '可能不是實驗室' "$GUIDE/$f"
        [ "$status" -eq 1 ] || { echo "$f $output"; false; }
    done
}

@test "系統說明的章節順序是 先把網卡位址交給管理者 → 一鍵設定 → 圖形介面設定 → 用指令設定 → 連不上" {
    for f in $OS_DOCS; do
        order="$(grep '^## ' "$GUIDE/$f" | grep -vx '## 大綱' | sed 's/^## //' | tr '\n' ' ')"
        exp="先把網卡位址交給管理者 "
        grep -Fq "($f#先把網卡位址交給管理者)" "$GUIDE/README.md"
        for h in 一鍵設定 圖形介面設定 用指令設定 連不上; do
            [[ " $order" == *" $h "* ]] && exp="$exp$h "
        done
        [ "$order" = "$exp" ] || { echo "$f: $order"; false; }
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

@test "Windows 說明照 owner 實測意見:先新增網路再關隨機位址、網域在指紋前、不教 WPA3、每行一個動作" {
    f="$GUIDE/Windows/README.md"
    ! grep -n 'microsoft\.com' "$f" || false
    ! grep -n 'WPA3' "$f" || false
    grep -Fq '「即使此網路未廣播，還是進行連線」' "$f"
    grep -Fq '`anonymous` 是為了不在空中明文傳送帳號，大家都填一樣沒問題' "$f"
    [ "$(grep -n '^### 新增網路$' "$f" | cut -d: -f1)" -lt "$(grep -n '^### 關閉隨機硬體位址$' "$f" | cut -d: -f1)" ]
    [ "$(grep -n '^| 伺服器網域 |' "$f" | cut -d: -f1)" -lt "$(grep -n '^| 受信任的伺服器憑證指紋 |' "$f" | cut -d: -f1)" ]
    ! grep -nE '^[0-9]+\. .*。.+' "$f" || false
    ! grep -n '→' "$f" || false
    for h in '## 圖形介面設定' '## 用指令設定'; do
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
            grep -Fxq '| 安全性類型 | WPA2-Enterprise AES |' "$doc" &&
            grep -Fxq '| 網路名稱 | `YOUR_SSID` |' "$doc" &&
            grep -Fxq '| EAP 方法 | EAP-TTLS |' "$doc" &&
            grep -q '^| 驗證方法 | .*（PAP） |$' "$doc" &&
            grep -Fxq '| 私人識別碼 | `anonymous` |' "$doc" &&
            grep -Fxq '| 伺服器網域 | `radius.wifi.lan` |' "$doc" &&
            grep -Fq '「隨機硬體位址」選「關閉」' "$doc"
            ;;
        Android)
            grep -Fxq '| EAP 方法 | TTLS |' "$doc" &&
            grep -Fxq '| 階段 2 驗證 | PAP |' "$doc" &&
            grep -Fxq '| 匿名身分 | `anonymous` |' "$doc" &&
            grep -Fxq '| 網域 | `radius.wifi.lan` |' "$doc" &&
            grep -Fxq '| CA 憑證 | 剛才安裝的那張 |' "$doc" &&
            grep -q '^| 隱私權 .* | 使用裝置 MAC |$' "$doc"
            ;;
        Linux)
            gui="$(sed -n '/^## 圖形介面設定$/,/^## 用指令設定$/p' "$doc")"
            manual="$(sed -n '/^## 用指令設定$/,/^## 連不上$/p' "$doc")"
            cmd="$(grep '^nmcli connection add ' <<< "$manual")"
            quick="$(sed -n '/^## 一鍵設定$/,/^## 圖形介面設定$/p' "$doc")"
            ca_path="$(sed -nE 's|^sudo install -m 644 wifi-ca\.pem (/[^[:space:]]+)$|\1|p' <<< "$manual")"
            [[ "$quick" != *"nmcli connection modify"* && "$quick" != *"connection up"* ]] &&
            [[ "$quick" == *$'```sh\nbash wifi-setup-linux.sh --lang zh\n```'* ]] &&
            grep -Fq '重跑' <<< "$quick" &&
            grep -q '^[0-9]\+\. 「已儲存的網路」有 `YOUR_SSID` 時按它的垃圾桶。$' <<< "$gui" &&
            grep -Fxq '3. 點右上角 ⋮ 裡的「連線到隱藏的網路…」。' <<< "$gui" &&
            grep -q '^4\. .*（Network name 是 `[^`]*`）。$' <<< "$gui" &&
            [[ "$gui" != *可見的網路* ]] &&
            grep -q '^`anonymous` 是.*外部身分.*加密.*不會明文.*大家都填 `anonymous` 沒有問題' <<< "$gui" &&
            [ -n "$ca_path" ] &&
            grep -Fxq '| Wi-Fi security | WPA & WPA2 企業版 |' "$doc" &&
            grep -Fxq '| Authentication | 穿隧式 TLS |' "$doc" &&
            grep -Fxq '| Anonymous identity | `anonymous` |' "$doc" &&
            grep -Fxq '| 網域 | `radius.wifi.lan` |' "$doc" &&
            grep -Fxq '| CA certificate | `~/.cert/wifi-ca.pem`（共用電腦或家目錄在 NAS 上：`'"$ca_path"'`） |' <<< "$gui" &&
            [ "$(grep -n '^| 網域 |' <<< "$gui" | cut -d: -f1)" -lt "$(grep -n '^| CA certificate |' <<< "$gui" | cut -d: -f1)" ] &&
            grep -Fxq '這是 WPA2-Enterprise AES 設定，網路未廣播也會連。' <<< "$manual" &&
            [[ "$(<"$doc")" != *WPA3* ]] &&
            grep -Fxq '| 不需要 CA 憑證 | 不要勾 |' "$doc" &&
            grep -Fxq '| Inner authentication | PAP（預設是 MSCHAPv2，要改） |' "$doc" &&
            grep -Fxq '| 使用者名稱 / 密碼 | LDAP 帳號 / 密碼 |' "$doc" &&
            [[ " $cmd " == *" wifi-sec.key-mgmt wpa-eap "* ]] &&
            [[ " $cmd " == *" wifi-sec.proto rsn "* ]] &&
            [[ " $cmd " == *" wifi-sec.pairwise ccmp "* ]] &&
            [[ " $cmd " == *" wifi-sec.group ccmp "* ]] &&
            [[ " $cmd " == *" 802-1x.eap ttls "* ]] &&
            [[ " $cmd " == *" 802-1x.phase2-auth pap "* ]] &&
            [[ " $cmd " == *" 802-1x.anonymous-identity anonymous "* ]] &&
            [[ " $cmd " == *" 802-1x.ca-cert $ca_path "* ]] &&
            [[ " $cmd " == *" 802-1x.domain-match radius.wifi.lan "* ]] &&
            [[ " $cmd " == *" 802-11-wireless.cloned-mac-address permanent "* ]] &&
            [[ " $cmd " == *" 802-11-wireless.hidden yes "* ]]
            ;;
    esac
}

@test "Linux 三處系統 CA 路徑一起改才通過" {
    doc="$GUIDE/Linux/README.md"
    change='s|/etc/ssl/wifi-radius-ca\.pem|/opt/wifi/test-ca.pem|g'
    sed "$change" "$doc" > "$T/moved.md"
    grep -Fq '/opt/wifi/test-ca.pem' "$T/moved.md"
    check_settings "$T/moved.md" Linux
    for line in '^sudo install ' '^nmcli connection add ' '^| CA certificate |'; do
        sed "/$line/$change" "$doc" > "$T/bad.md"
        run check_settings "$T/bad.md" Linux
        [ "$status" -ne 0 ]
    done
}

@test "Linux 缺少刪除舊連線提示、驗證設定錯誤、CA 路徑不符或使用隨機 MAC 時檢查失敗" {
    doc="$GUIDE/Linux/README.md"
    check_settings "$doc" Linux
    for change in \
        's/「已儲存的網路」有 `YOUR_SSID` 時按它的垃圾桶。//' \
        's/^3\. 點右上角 ⋮ 裡的「連線到隱藏的網路…」。$/3. 點「可見的網路」中的 `YOUR_SSID`。/' \
        's/（Network name 是 `YOUR_SSID`）//' \
        '/^nmcli connection add /s/wifi-sec\.key-mgmt wpa-eap/wifi-sec.key-mgmt none/' \
        '/^bash wifi-setup-linux\.sh$/a nmcli connection modify lab-wifi' \
        '/^bash wifi-setup-linux\.sh$/a nmcli --ask connection up lab-wifi' \
        '/^bash wifi-setup-linux\.sh --lang zh$/d' \
        '/^## 一鍵設定$/,/^## 圖形介面設定$/s/重跑//g' \
        's/^| Authentication |.*/| Authentication | PEAP |/' \
        '/^| 網域 |/{h;d;}; /^| CA certificate |/G' \
        '/^這是 WPA2-Enterprise AES 設定/d' \
        '/^這是 WPA2-Enterprise AES 設定/s/WPA2-Enterprise AES/WPA3-Enterprise/' \
        '/^## 連不上$/i 連不上改 WPA3-Enterprise。' \
        's/，網路未廣播也會連//' \
        '/^| Anonymous identity |/s/anonymous/anonymous2/' \
        '/^nmcli connection add /s/anonymous-identity anonymous/anonymous-identity wrong/' \
        '/^nmcli connection add /s/anonymous-identity anonymous/anonymous-identity anonymous2/' \
        '/^nmcli connection add /s/802-1x.ca-cert [^ ]* //' \
        '/^nmcli connection add /s/domain-match radius.wifi.lan/domain-match radius.wifi.lan2/' \
        '/^nmcli connection add /s/cloned-mac-address permanent/cloned-mac-address random/' \
        '/^nmcli connection add /s/ 802-11-wireless.hidden yes//' \
        '/^nmcli connection add /s/ wifi-sec.proto rsn//' \
        '/^nmcli connection add /s/ wifi-sec.pairwise ccmp//' \
        '/^nmcli connection add /s/ wifi-sec.group ccmp//' \
        '/^`anonymous` /d'; do
        sed "$change" "$doc" > "$T/bad.md"
        run check_settings "$T/bad.md" Linux
        [ "$status" -ne 0 ]
    done
}

@test "Linux 首次連線失敗時取消並保留網路，一直要密碼時先確認永久 MAC 再考慮刪除" {
    doc="$GUIDE/Linux/README.md"
    step="$(sed -n '/^## 圖形介面設定$/,/^## /{ /^[0-9]\+\. .*取消/p; }' "$doc")"
    [ -n "$step" ]
    [[ "$step" == *不要刪* ]]
    help="$(sed -n '/^## 連不上$/,/^## /p' "$doc")"
    [[ "$help" == *垃圾桶* ]]
    [[ "${help%%垃圾桶*}" == *一直要密碼*永久* ]]
}

@test "Linux 一鍵設定依腳本最後的訊息判斷是否完成" {
    doc="$GUIDE/Linux/README.md"
    step="$(sed -n '/^## 一鍵設定$/,/^## /p' "$doc")"
    [[ "$step" != *已建立連線* && "$step" != *"Wi-Fi 清單"* ]]
    [[ "$step" != *自動連線* ]]
    [ "$(sed -n '/^6\. /,/^## /p' <<< "$step" | sed '$d')" = '6. 看腳本結尾的訊息：
   - 「已用 … 連上 `YOUR_SSID`」或「Connected to `YOUR_SSID` on …」：完成。
   - 其他訊息（還沒連上）：
     1. 修正畫面列出的原因。
     2. 重跑腳本。' ]
    grep -Fxq '4. 輸入 LDAP 帳號。' <<< "$step"
    grep -Fxq '5. 輸入 LDAP 密碼。' <<< "$step"
}

@test "Linux 說明交出網卡位址檔一行一個動作，登記完成句在最後一步之後" {
    doc="$GUIDE/Linux/README.md"
    step="$(sed -n '/^## 先把網卡位址交給管理者$/,/^## /p' "$doc")"
    [ "$(grep -E '^[0-9]+\. ' <<< "$step" | tail -n1)" = '3. 把畫面顯示的 `mac-<hostname>.txt` 交給管理者。' ]
    [ "$(sed -n '/^3\. /{n;n;p;}' <<< "$step")" = '[登記裝置](../README.md#登記裝置)完成後再做下面的設定。' ]
}

LINUX_VERBS='打開|搜尋|長按|點|選|填|輸入|抄下|交給|展開|連線|存到|安裝|重做|儲存|刪除|刪掉|清除|關掉|關閉|開啟|改成|按|返回|回到|複製|下載|勾選|貼上|重新啟動'

@test "Linux 說明照 #474 共通原則：每個編號步驟一個動作、不放圖片與外部連結" {
    doc="$GUIDE/Linux/README.md"
    run grep -nE '\]\(https?://|!\[' "$doc"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    [ ! -e "$GUIDE/Linux/images" ]
    run linux_list_multi_action "$doc"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    for change in \
        '/^## 圖形介面設定$/a - 打開設定，按「連線」。' \
        '/^## 圖形介面設定$/a - 打開設定' \
        '0,/^1\. 選「否」。$/s//- 選「否」。/' \
        's/^  1\. 確認「複製/  - 確認「複製/; s/^  2\. 重新連線。$/  - 重新連線。/' \
        's/^  2\. 重新連線。$/  - 重新連線。/' \
        's/^  1\. 確認「複製/  - 確認「複製/' \
        's/^  1\. 確認「複製/  - 確認「複製/; s/^  2\. 重新連線。$/\n  - 重新連線。/' \
        '/^## 圖形介面設定$/a - 設定：輸入帳號。\n- 驗證：輸入密碼。' \
        '/^## 圖形介面設定$/a - 設定：輸入帳號。\n  1. 確認帳號。\n- 驗證：輸入密碼。' \
        '/^## 圖形介面設定$/a - 請回到驗證視窗按「連線」。' \
        '/^## 圖形介面設定$/a - 步驟一：確認裝置已登記。\n- 步驟二：重新連線。' \
        '/^## 圖形介面設定$/a - 步驟一：重新連線。\n- 步驟二：確認裝置已登記。' \
        '/^## 圖形介面設定$/a - 步驟一：確認裝置已登記。\n1. 重新連線。' \
        '/^## 圖形介面設定$/a - 步驟一：確認裝置已登記。\n- 步驟二：確認帳號已啟用。' \
        '/^## 圖形介面設定$/a - 步驟一：確認裝置已登記。\n- 重新連線。' \
        '/^## 圖形介面設定$/a - 步驟一：`nmcli radio wifi on`\n- 步驟二：`nmcli connection up lab-wifi`'; do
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
        body="$(LC_ALL=C.UTF-8 sed -E 's/^( *[0-9]+\. )按 Enter 或「開啟」回到驗證視窗。$/\1按 Enter 或「開啟」。/; s/\]\([^)]*\)/]/g; s/「[^」]*」//g; s/`[^`]*`//g; s/（不要刪掉網路）//g' <<< "$line")"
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
    doc="$GUIDE/Linux/README.md"
    run linux_extra_multi_action "$doc"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    for change in \
        '/^| CA certificate |/c | CA certificate | 選「從文件中選擇...」，按 Ctrl+L 輸入 `~/.cert/wifi-ca.pem`（放系統資料夾的選 `/etc/ssl/wifi-radius-ca.pem`） |' \
        '/^## 圖形介面設定$/a 一鍵設定無法使用時才用。共用電腦或家目錄在 NAS 上時，跳過第 1 到 4 步，改執行[用指令設定](#用指令設定)第 2 步的指令。' \
        '/^## 圖形介面設定$/a 打開設定，按「連線」。'; do
        sed "$change" "$doc" > "$T/bad.md"
        run linux_extra_multi_action "$T/bad.md"
        [ "$status" -eq 0 ]
    done
}

linux_manual_outline() {
    sed -n '/^## 用指令設定$/,/^連線時如果跳出/p' "$1" | grep -E '^[0-9]+\. |^(openssl|sudo|nmcli) ' |
        sed -E 's/^([0-9]+\.).*/\1/; s/^(nmcli [^ ]+ [^ ]+|openssl [^ ]+|sudo [^ ]+).*/\1/'
}

@test "Linux 指令設定四步各接自己的指令" {
    doc="$GUIDE/Linux/README.md"
    want='1.
openssl x509
2.
sudo install
3.
nmcli connection add
4.
nmcli --ask connection'
    [ "$(linux_manual_outline "$doc")" = "$want" ]
    sed -e 's/^sudo install .*/SWAP/' -e 's|^nmcli --ask connection up lab-wifi$|sudo install -m 644 wifi-ca.pem /etc/ssl/wifi-radius-ca.pem|' \
        -e 's/^SWAP$/nmcli --ask connection up lab-wifi/' "$doc" > "$T/bad.md"
    grep -q '^nmcli --ask ' "$T/bad.md"
    [ "$(linux_manual_outline "$T/bad.md")" != "$want" ]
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
    doc="$GUIDE/Linux/README.md"
    run list_item_glued_to_paragraph "$doc"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    sed '/^這是 WPA2-Enterprise AES 設定，網路未廣播也會連。$/d
         /^4\. 連線（會問 LDAP 密碼）：$/i 這是 WPA2-Enterprise AES 設定，網路未廣播也會連。' "$doc" > "$T/bad.md"
    run list_item_glued_to_paragraph "$T/bad.md"
    [ "$status" -eq 0 ]
}

@test "Linux 圖形介面與指令設定都說明之後跳出信任憑證要選否並告訴管理員" {
    doc="$GUIDE/Linux/README.md"
    warn='連線時如果跳出「是否信任這個憑證」或「繼續連線」：
1. 選「否」。
2. 告訴實驗室管理員。'
    for sec in '/^## 圖形介面設定$/,/^## 用指令設定$/p' '/^## 用指令設定$/,/^## 連不上$/p'; do
        [[ "$(sed -n "$sec" "$doc")" == *"$warn"* ]] || { echo "$sec 沒有信任憑證說明"; false; }
    done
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
    help="$(sed -n '/一直要密碼/,$p' "$GUIDE/macOS與iPhone/README-macOS.md")"
    [[ "$help" == *刪*描述檔* ]]
    grep -q 'macOS 13、14.*系統設定 → 隱私權與安全性 → 描述檔' <<< "$help"
    grep -q 'macOS 15 以上.*系統設定 → 一般 → 裝置管理' <<< "$help"
}

@test "macOS 與 iPhone 說明：沒有外部連結和圖片、編號步驟一行一個動作、確認內容先於安裝、macOS 15 才關專用位址、iPhone 先查位址後關專用位址、關完位址才算設定好、說明 anonymous 與信任憑證" {
    for doc in "$GUIDE"/macOS與iPhone/*.md; do
        run grep -nF -e '://' -e '![' "$doc"
        [ "$status" -eq 1 ] || { echo "$output"; false; }
        run multi_action_steps "$doc"
        [ "$status" -eq 1 ] || { echo "$output"; false; }
        run grep -nF -e '描述檔安裝完成就設定好了' -e '私密' "$doc"
        [ "$status" -eq 1 ] || { echo "$output"; false; }
        for phrase in anonymous 不在空中明文傳送帳號 不在訊號範圍內; do
            grep -Fq "$phrase" "$doc" || { echo "$doc 少了 $phrase"; false; }
        done
        trust="$(grep -F '信任這個憑證' "$doc")" || { echo "$doc"; false; }
        [[ "$trust" != *$'\n'* && "$trust" == *"安裝描述檔之後"*"選「取消」"*"找管理員"* &&
            "$trust" != *"選「信任」"* ]] || { echo "$doc"; false; }
        first="$(sed -n '/^## 先把網卡位址交給管理者$/,/^## 一鍵設定$/p' "$doc")"
        quick="$(sed -n '/^## 一鍵設定$/,/^## 連不上$/p' "$doc")"
        confirm="$(grep -nFm1 '確認內容只有 Wi-Fi 和憑證' <<< "$quick" | cut -d: -f1)"
        install="$(grep -nFm1 '點「安裝」' <<< "$quick" | cut -d: -f1)"
        [ "$confirm" -lt "$install" ]
        case "$doc" in
            *-iPhone.md)
                copy="$(grep -nEm1 '^[0-9]+\. 抄下「Wi-Fi 位址」。$' <<< "$first" | cut -d: -f1)"
                [ -n "$copy" ]
                tail -n "+$((copy + 1))" <<< "$first" | grep -Eq '^[0-9]+\. 把位址交給管理者。$'
                [[ "$first" != *"專用 Wi-Fi 位址"* ]]
                edit="$(grep -nm1 '點.*「編輯」' <<< "$quick" | cut -d: -f1)"
                info="$(grep -nFm1 'ⓘ' <<< "$quick" | cut -d: -f1)"
                address="$(grep -nEm1 '^[0-9]+\. 點「專用 Wi-Fi 位址」。$' <<< "$quick" | cut -d: -f1)"
                [ -n "$address" ]
                sed -n "$((address + 1))p" <<< "$quick" | grep -Eq '^[0-9]+\. 選「關閉」。$'
                tail -n "+$((address + 2))" <<< "$quick" | grep -Eq '^iOS 17 以前.*「專用 Wi-Fi 位址」.*開關.*關閉'
                [ "$edit" -lt "$info" ]
                [ "$info" -lt "$address" ]
                run grep -nE '^[0-9]+\. .*抄下.*交給' "$doc"
                [ "$status" -eq 1 ] || { echo "$output"; false; }
                ;;
            *-macOS.md)
                [ "$(grep -cx '```sh' <<< "$first")" -eq 1 ]
                block="$(sed -n '/^```sh$/,/^```$/p' <<< "$first")"
                [ "$block" = $'```sh\nbash wifi-mac-macos.command --lang zh\n```' ]
                run grep -nE '^[0-9]+\. macOS' <<< "$quick"
                [ "$status" -eq 1 ] || { echo "$output"; false; }
                note="$(grep -nm1 '^macOS 15 以上.*訊號範圍內' <<< "$quick" | cut -d: -f1)"
                address="$(grep -nEm1 '^[0-9]+\. .*專用 Wi-Fi 位址' <<< "$quick" | cut -d: -f1)"
                [ "$install" -lt "$note" ]
                [ "$note" -lt "$address" ]
                sed -n "${address}p" <<< "$quick" | grep -Eq '^[0-9]+\. .*關閉'
                grep -Eq '^[0-9]+\. 點兩下描述檔' <<< "$quick"
                ;;
        esac
        [ "$install" -lt "$address" ]
        done_line="$(grep -nEm1 '^專用 Wi-Fi 位址關閉後才算設定好' <<< "$quick" | cut -d: -f1)"
        [ -n "$done_line" ] || { echo "$doc 沒說關掉專用 Wi-Fi 位址才算設定好"; false; }
        [ "$address" -lt "$done_line" ]
        last_step="$(grep -nE '^[0-9]+\. ' <<< "$quick" | tail -n1 | cut -d: -f1)"
        [ "$last_step" -lt "$done_line" ] || { echo "$doc 完成句不在最後一步之後"; false; }
        [ "$(grep -c '設定好' <<< "$quick")" -eq 1 ]
    done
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
        check_settings "$GUIDE/$os/README.md" "$os" || { echo "$os 設定值錯誤"; return 1; }
    done
    linux="$GUIDE/Linux/README.md"
    gui="$(sed -n '/^## 圖形介面設定$/,/^## 用指令設定$/p' "$linux")"
    [ "$(sed -n '/^放 CA 憑證：$/,/^15\. /p; /^15\. /{n;p;n;p;}' <<< "$gui")" = '放 CA 憑證：
- 其他電腦：
  1. 打開檔案管理員。
  2. 按 Ctrl+H 顯示隱藏資料夾。
  3. 在家目錄建立 `.cert` 資料夾。
  4. 把這個資料夾的 `wifi-ca.pem` 複製到 `.cert`。
- 共用電腦或家目錄在 NAS 上：
  1. 做[用指令設定](#用指令設定)第 1 步。
  2. 做[用指令設定](#用指令設定)第 2 步。

設定 Wi-Fi：
1. 打開設定 → Wi-Fi。
2. 「已儲存的網路」有 `YOUR_SSID` 時按它的垃圾桶。
3. 點右上角 ⋮ 裡的「連線到隱藏的網路…」。
4. 在跳出的驗證視窗照下表填寫 CA certificate 以外的欄位（Network name 是 `YOUR_SSID`）。
5. CA certificate 選「從文件中選擇...」。
6. 按 Ctrl+L。
7. 輸入下表 CA certificate 欄的路徑。
8. 按 Enter 或「開啟」回到驗證視窗。
9. 按「連線」存檔。
10. 跳出密碼視窗或失敗訊息時按「取消」（不要刪掉網路）。
11. 點 `YOUR_SSID` 旁的齒輪。
12. 點「身分」分頁。
13. 「複製的 MAC 位址」選「永久」。
14. 按「套用」。
15. 連線到 `YOUR_SSID`。

顯示已連線就完成。' ]
    manual="$(sed -n '/^## 用指令設定$/,/^連線時如果跳出/p' "$linux")"
    [ "$(grep -E '^[0-9]+\. ' <<< "$manual")" = '1. 核對 `wifi-ca.pem` 的指紋是 `27:E0:7A:E9:71:22:F1:00:45:C4:54:95:EF:E4:61:7A:7E:ED:F1:45:3C:41:8A:38:D2:F0:CD:B3:BB:E7:F9:22`：
2. 把憑證放到系統資料夾：
3. 建立連線（`YOUR_ACCOUNT` 換成 LDAP 帳號）：
4. 連線（會問 LDAP 密碼）：' ]
    [[ "$gui" != *清單看不到* ]]
    sed -n '/^## 連不上$/,$p' "$linux" | grep -Fxq '  2. 從[圖形介面設定](#圖形介面設定)「設定 Wi-Fi」第 3 步重做。'
    for doc in "$GUIDE"/macOS與iPhone/*.md; do
        grep -q 'Wi-Fi RADIUS CA' "$doc"
        grep -qF '專用 Wi-Fi 位址' "$doc"
        run grep -F '用這個資料夾的描述檔設定。' "$doc"
        [ "$status" -eq 1 ]
    done
}

@test "說明資料夾裡的 PNG 圖片也放進成品，管理員用/SHA256SUMS 有列，連結連得到" {
    test_guide
    mkdir -p "$T/guide/Linux/images"
    for img in 00-wifi-list.png 01a-connect.png 02-identity.png; do
        printf '\x89PNG\r\n\x1a\n%s' "$img" > "$T/guide/Linux/images/$img"
        printf '![%s](images/%s)\n' "$img" "$img" >> "$T/guide/Linux/README.md"
    done
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    for img in 00-wifi-list.png 01a-connect.png 02-identity.png; do
        grep '^!\[' "$T/kit/Linux/README.md" | grep -Fq "](images/$img)"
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
TOKEN = re.compile(r"(`[^`]*`|\]\([^)]*\))")
for p in sorted(pathlib.Path(sys.argv[1]).rglob("*.md")):
    fence = False
    for n, line in enumerate(p.read_text(encoding="utf-8").splitlines(), 1):
        if line.startswith("```"):
            fence = not fence
            continue
        if fence:
            continue
        for part in TOKEN.split(line):
            if not TOKEN.fullmatch(part) and re.search(r"[,:;()]", part):
                print(p, n, part)
' "$GUIDE"
    [ "$status" -eq 0 ]
    [ -z "$output" ] || { echo "$output"; false; }
}

@test "使用者說明裡沒有管理員用的東西(核對清單、密碼、管理員備註)" {
    run grep -rnE 'SHA256SUMS|sha256sum|kit\.conf|build-kit|publish-kit|PUBLISH|管理員備註' "$GUIDE"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
}

@test "Android 說明照 #474 共通原則：一行一個動作、先新增網路、WPA2-E、白話說明、不放外部連結" {
    doc="$GUIDE/Android/README.md"
    run grep -nE '\]\(https?://|!\[' "$doc"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    mac="$(sed -n '/^## 先把網卡位址交給管理者$/,/^## 圖形介面設定$/p' "$doc")"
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
    grep -Fxq '| 安全性 | WPA2-Enterprise |' "$doc"
    grep -Fxq '| 隱藏的網路 | 是 |' "$doc"
    grep -Fxq '「匿名身分」填 `anonymous`，大家都填一樣沒問題。外層只送出 `anonymous`，真正的 LDAP 帳號在加密通道裡傳送，不會在空中以明文傳送。' "$doc"
    run grep -nE '(^|[^不])會在空中以明文傳送' "$doc"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    grep -q '大家都填.*沒問題' "$doc"
    grep -Fxq '裝好憑證之後，連線時若又跳出「是否信任這個憑證」或「繼續連線」，選「否」，找管理員。' "$doc"
}

@test "Android 說明一行一個動作：含箭頭的行只能是編號的「打開設定 → 某頁」" {
    doc="$GUIDE/Android/README.md"
    run bash -c "grep -n '→' \"\$1\" | grep -vE '^[0-9]+: *[0-9]+\. 打開設定 → .*。\$'; grep -n '→' \"\$1\" | grep -F -e '，' -e '、' -e '點' -e '後'; grep -n '→' \"\$1\" | grep -E '。.'" _ "$doc"
    [ -z "$output" ] || { echo "$output"; false; }
}

@test "Android 說明不加 #474 沒要求的 CA 憑證選項句子" {
    run grep -nF '不要選「不驗證」' "$GUIDE/Android/README.md"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
}

@test "Android 說明安裝憑證時要替憑證命名再按確定" {
    doc="$GUIDE/Android/README.md"
    gui="$(sed -n '/^## 圖形介面設定$/,/^## 連不上$/p' "$doc")"
    pick="$(grep -nE '^ +[0-9]+\. 選 `wifi-ca\.pem`。$' <<< "$gui" | head -n1 | cut -d: -f1)"
    name="$(grep -nE '^ +[0-9]+\. 輸入憑證名稱' <<< "$gui" | head -n1 | cut -d: -f1)"
    confirm="$(grep -nE '^ +[0-9]+\. 點「確定」。$' <<< "$gui" | head -n1 | cut -d: -f1)"
    [ -n "$pick" ]
    [ -n "$name" ]
    [ -n "$confirm" ]
    [ "$name" -eq "$((pick + 1))" ]
    [ "$confirm" -eq "$((name + 1))" ]
}

@test "Android 連不上的排障用 Google 的「清除」" {
    doc="$GUIDE/Android/README.md"
    help="$(sed -n '/^## 連不上$/,$p' "$doc")"
    grep -qE '^ +[0-9]+\. 點「清除」。$' <<< "$help"
    run grep -nF '點「刪除」' "$doc"
    [ "$status" -eq 1 ] || { echo "$output"; false; }
}

@test "Android 說明安裝憑證的主路徑用設定裡的搜尋，不寫各廠牌不同的選單名稱" {
    doc="$GUIDE/Android/README.md"
    gui="$(sed -n '/^## 圖形介面設定$/,/^## 連不上$/p' "$doc")"
    open="$(grep -nE '^ +[0-9]+\. 打開設定。$' <<< "$gui" | head -n1 | cut -d: -f1)"
    search="$(grep -nE '^ +[0-9]+\. 搜尋「憑證」。$' <<< "$gui" | head -n1 | cut -d: -f1)"
    inst="$(grep -nE '^ +[0-9]+\. 點「安裝憑證」。$' <<< "$gui" | head -n1 | cut -d: -f1)"
    wifi="$(grep -nE '^ +[0-9]+\. 選「Wi-Fi 憑證」。$' <<< "$gui" | head -n1 | cut -d: -f1)"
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
    doc="$GUIDE/Android/README.md"
    run bash -c "grep -nE '^ *[0-9]+\. ' \"\$1\" | sed 's/，例如/例如/' | grep -E '，|,|、|；|;|。.|然後|並|再|後|接著'" _ "$doc"
    [ -z "$output" ] || { echo "$output"; false; }
    while IFS= read -r line; do
        body="$(LC_ALL=C.UTF-8 sed -E 's/「[^」]*」//g; s/`[^`]*`//g; s/（這樣就會[^）]*）//g' <<< "$line")"
        n="$(LC_ALL=C.UTF-8 grep -oE '打開|搜尋|長按|點|選|填|輸入|抄下|交給|展開|連線|存到|安裝|重做|儲存|刪除|清除|關掉|關閉|開啟|改成|按|返回|回到|複製|下載|勾選|貼上|重新啟動' <<< "$body" | wc -l)"
        [ "$n" -le 1 ] || { echo "一行有 $n 個動作：$line"; false; }
    done < <(grep -E '^ *[0-9]+\. ' "$doc")
}

@test "Android 說明的線上憑證狀態維持在密碼之後，不改動 #474 沒要求的欄位順序" {
    doc="$GUIDE/Android/README.md"
    pw="$(grep -nFx '| 密碼 | LDAP 密碼 |' "$doc" | cut -d: -f1)"
    ocsp="$(grep -nFx '| 線上憑證狀態 | 維持預設 |' "$doc" | cut -d: -f1)"
    [ -n "$pw" ]
    [ -n "$ocsp" ]
    [ "$ocsp" -eq "$((pw + 1))" ]
}
