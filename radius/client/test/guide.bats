#!/usr/bin/env bats

B=/repo/radius/client/build-kit.sh
CA=/repo/radius/client/test/fixtures/test-ca.pem
GUIDE=/repo/radius/CONNECT.md

setup() { T="$(mktemp -d)"; export HOME="$T/home"; mkdir -p "$HOME"; }
teardown() { rm -rf "$T"; }
fp() { openssl x509 -in "$CA" -noout -fingerprint "-$1" | sed 's/.*=//'; }

test_guide() {
    real256="$(grep -oE '([0-9A-F]{2}:){31}[0-9A-F]{2}' "$GUIDE" | head -n1)"
    real1="$(grep -oE '`[0-9A-F]{40}`' "$GUIDE" | head -n1 | tr -d '`')"
    [ -n "$real256" ] && [ -n "$real1" ]
    sed -e "s/$real256/$(fp sha256)/g" -e "s/$real1/$(fp sha1 | tr -d :)/g" "$GUIDE" > "$T/guide.md"
}

@test "--guide 產生填好 SSID 的說明副本，加進 SHA256SUMS" {
    test_guide
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide.md"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    g="$T/kit/連線說明.md"
    [ -s "$g" ]
    run grep -nE 'YOUR_SSID|管理員告訴你|問清楚 Wi-Fi 名稱|向管理員拿 CA|向管理員拿描述檔' "$g"
    [ "$status" -eq 1 ]
    grep -q "ssid 'LabWiFi'" "$g"
    grep -q '| Wi-Fi 名稱 `LabWiFi` |' "$g"
    for d in Windows Android Linux; do
        grep -qF "1. CA 憑證檔 \`$d/wifi-ca.pem\` 就在這份說明旁邊(" "$g" || { echo "$d"; false; }
    done
    [ "$(grep -Fc '1. 描述檔 `macOS與iPhone/LabWiFi.mobileconfig` 就在這份說明旁邊(Wi-Fi 名稱是 `LabWiFi`)。' "$g")" -eq 2 ]
    grep -q 'YOUR_ACCOUNT' "$g"
    (cd "$T/kit" && sha256sum -c --quiet SHA256SUMS)
    grep -q ' 連線說明.md$' "$T/kit/SHA256SUMS"
}

@test "說明副本只改這幾處，其他內容不變" {
    test_guide
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide.md" >/dev/null
    [ "$(wc -l < "$T/guide.md")" -eq "$(wc -l < "$T/kit/連線說明.md")" ]
    [ "$(diff "$T/guide.md" "$T/kit/連線說明.md" | grep -c '^>')" -le 12 ]
}

@test "--guide-name 改說明副本的檔名" {
    test_guide
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide.md" --guide-name guide.md
    [ "$status" -eq 0 ]
    [ -s "$T/kit/guide.md" ]
    [ ! -e "$T/kit/連線說明.md" ]
}

@test "說明裡的 CA 指紋和 --ca 不同時停止，不產生任何檔案" {
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$GUIDE"
    [ "$status" -ne 0 ]
    [[ "$output" == *指紋* ]]
    [ ! -e "$T/kit" ]
}

@test "說明改版、還有沒填到的 Wi-Fi 名稱時停止" {
    test_guide
    echo '連線到 YOUR_SSID' >> "$T/guide.md"
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide.md"
    [ "$status" -ne 0 ]
    [[ "$output" == *YOUR_SSID* ]]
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
GUIDE=$T/guide.md
OUT=$T/kit
CONF
    run bash "$B" --config "$T/conf/kit.conf"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ -s "$T/kit/macOS與iPhone/LabWiFi.mobileconfig" ]
    [ -s "$T/kit/連線說明.md" ]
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

@test "設定檔範例每個發佈位置都有備份位置" {
    [ "$(grep -c '^PUBLISH=' /repo/radius/client/kit.conf.example)" -eq "$(grep -c '^PUBLISH_BACKUP=' /repo/radius/client/kit.conf.example)" ]
}

@test "repo 裡只有設定檔範例，沒有真的設定檔" {
    [ -f /repo/radius/client/kit.conf.example ]
    ! find /repo -name 'kit.conf' -not -path '*/.git/*' | grep .
    grep -q '^SSID=YOUR_SSID$' /repo/radius/client/kit.conf.example
}

@test "kit-conf.sh、fill-guide.py 沒有註解" {
    ! grep -nE '^[[:space:]]*#([^!]|$)|[[:space:]]#[[:space:]]' /repo/radius/client/kit-conf.sh /repo/radius/client/fill-guide.py
}

@test "說明裡少了要替換的段落(改版)時停止" {
    test_guide
    grep -v "ssid 'YOUR_SSID'" "$T/guide.md" > "$T/g2.md"
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/g2.md"
    [ "$status" -ne 0 ]
    [[ "$output" == *fill-guide.py* ]]
    [ ! -e "$T/kit" ]
}

@test "說明裡沒有 CA 指紋時停止(可能給錯檔案)" {
    test_guide
    sed -E 's/([0-9A-F]{2}:){31}[0-9A-F]{2}//g' "$T/guide.md" > "$T/g2.md"
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/g2.md"
    [ "$status" -ne 0 ]
    [ ! -e "$T/kit" ]
}

@test "GUIDE=repo 用 repo 裡的 CONNECT.md" {
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide repo
    [ "$status" -ne 0 ]
    [[ "$output" == *指紋* ]]
    [[ "$output" != *找不到說明檔* ]]
}

@test "--guide-name 不能有空白、萬用字元、- 開頭" {
    test_guide
    for n in 'a b.md' 'a*.md' '-x.md' '.x.md' 'a:b.md' 'a\b.md'; do
        run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide.md" --guide-name "$n"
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

@test "PUBLISH_BACKUP 要緊接在 PUBLISH 下一行" {
    printf 'SSID=LabWiFi\nCA=%s\nOUT=%s\nPUBLISH=%s\nSSID=LabWiFi\nPUBLISH_BACKUP=/x\n' "$CA" "$T/kit" "$T/a" > "$T/kit.conf"
    run bash "$B" --config "$T/kit.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *PUBLISH_BACKUP* ]]
}

@test "說明裡還留著「向管理員拿描述檔」時停止" {
    test_guide
    echo '向管理員拿描述檔。' >> "$T/guide.md"
    run bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide.md"
    [ "$status" -ne 0 ]
    [[ "$output" == *向管理員拿描述檔* ]]
    [ ! -e "$T/kit" ]
}

@test "說明副本提到的資料夾和檔案，成品裡都有" {
    test_guide
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide.md" >/dev/null
    g="$T/kit/連線說明.md"
    n=0
    while IFS= read -r p; do
        n=$((n + 1))
        [ -e "$T/kit/$p" ] || { echo "成品裡沒有:$p"; false; }
    done < <(grep -oE '`[^`/ ~:]+/[^` ]+\.[A-Za-z]+`' "$g" | tr -d '`' | grep -v '^\.' | sort -u)
    [ "$n" -ge 4 ]
    while IFS= read -r d; do
        [ -d "$T/kit/$d" ] || { echo "成品裡沒有資料夾:$d"; false; }
    done < <(grep -oE '`[^` ]+` 資料夾' "$g" | sed -E 's/^`([^`]+)`.*/\1/' | sort -u)
    for d in Windows macOS與iPhone Android Linux; do
        grep -qF "\`$d\`" "$g" || { echo "說明沒提到 $d"; false; }
    done
}

@test "repo 的 CONNECT.md 檔案位置都寫資料夾，不再說和說明在同一個資料夾" {
    run grep -nE '同一個資料夾|放在一起的有|向管理員拿 CA 憑證檔 `wifi-ca.pem`|點兩下資料夾裡|在資料夾裡開啟終端機' /repo/radius/CONNECT.md
    [ "$status" -eq 1 ] || { echo "$output"; false; }
}
