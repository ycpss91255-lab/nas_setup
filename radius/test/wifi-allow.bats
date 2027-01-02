#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"
    L="$T/wifi-macs.csv"
    M="$T/wifi-mode.conf"
    S=/repo/radius/wifi-allow.sh
    F=/repo/radius/test/wifi-allow
    export HOME="$T/home" WIFI_ALLOW_CONF="$T/wifi-allow.conf"
    mkdir -p "$HOME"
}

teardown() {
    [ ! -f "$T/notion.pid" ] || kill "$(cat "$T/notion.pid")" 2>/dev/null || true
    [ ! -f "$T/share" ] || rm -rf "$(cat "$T/share")"
    rm -rf "$T"
}

w() { bash "$S" "$@"; }
csv_rows() {
    python3 - "$L" "$@" <<'PYCSV'
import csv, sys
with open(sys.argv[1], encoding="utf-8-sig", newline="") as f:
    rows = csv.reader(f, strict=True)
    assert next(rows) == ["MAC", "名稱", "使用者", "類別"]
    if len(sys.argv) > 2:
        assert sys.argv[2:] in rows
    else:
        for row in rows:
            print(row[0])
PYCSV
}
macs() { csv_rows; }
has() { csv_rows "$@"; }

@test "--help 是中文，列出所有指令" {
    run w --help
    [ "$status" -eq 0 ]
    for c in list add import-file remove mode migrate sync-to-notion import-csv --nas --file --category; do [[ "$output" == *"$c"* ]]; done
    [[ "$output" == *"白名單"* ]]
    [[ "$output" == *"密碼"* ]]
}

@test "沒有 --file、--nas,設定檔也沒有 NAS 時停止" {
    run w list
    [ "$status" -ne 0 ]
    [[ "$output" == *"--nas"* ]]
    [[ "$output" == *"$WIFI_ALLOW_CONF"* ]]
}

@test "import-file:Linux 只加 Wi-Fi 的永久 MAC，沿用 add 的使用者與類別規則" {
    cat > "$T/mac-linux.txt" <<'TXT'
Hostname: linux
eth0 (Wired) MAC: 00:00:5e:00:53:01
wlan0 (Wi-Fi) MAC: 02:00:00:00:00:01  Permanent MAC: 00:00:5e:00:53:0a  <== Wi-Fi
TXT
    run w import-file --file "$L" "$T/mac-linux.txt" member --category 網路孔
    [ "$status" -eq 0 ]
    [[ "$output" == "讀到"*linux*00-00-5E-00-53-0A* ]]
    [ "$(macs)" = 00-00-5E-00-53-0A ]
    has 00-00-5E-00-53-0A linux member 網路孔
    run w import-file --file "$L" "$T/mac-linux.txt"
    [ "$status" -eq 0 ]
    [[ "$output" == *名單沒有變動* ]]
}

@test "import-file:macOS 沒有 Permanent MAC 時用 MAC" {
    cat > "$T/mac-macbook.txt" <<'TXT'
Hostname: macbook
Wi-Fi (en0) (Wi-Fi) MAC: 00:00:5e:00:53:0b  <== Wi-Fi
USB LAN (en1) (Wired) MAC: 00:00:5e:00:53:02
TXT
    w import-file --file "$L" "$T/mac-macbook.txt"
    [ "$(macs)" = 00-00-5E-00-53-0B ]
    has 00-00-5E-00-53-0B macbook "" 個人裝置
}

@test "import-file:Windows 的 BOM、CRLF，網卡名稱含中文、空白、括號和 MAC 欄位" {
    printf '\357\273\277%s\r\n' 'Hostname: PC' > "$T/mac-PC.txt"
    printf '%s\r\n' '無線 網路 (家用) (Wi-Fi) MAC: 00-00-5E-00-53-01  Permanent MAC: unknown (Wi-Fi) MAC: 02-00-00-00-00-02  Permanent MAC: 00-00-5E-00-53-0C  <== Wi-Fi' \
        '乙太網路 (Wired) MAC: 00-00-5E-00-53-02' >> "$T/mac-PC.txt"
    w import-file --file "$L" "$T/mac-PC.txt" member
    [ "$(macs)" = 00-00-5E-00-53-0C ]
    has 00-00-5E-00-53-0C PC member 個人裝置
}

reject_import() {
    run w import-file "$1"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$2"* ]]
    [ ! -e "$T/ssh.log" ]
    cmp "$L" "$T/before"
}

@test "import-file:檔案或內容不對時不連 NAS，名單不變" {
    fake_nas
    L="$T/nas/wifi-macs.csv"
    w add --file "$L" 00-00-5E-00-53-01 old
    cp "$L" "$T/before"
    local f="$T/mac-host.txt"
    reject_import "$f" 不存在
    reject_import "$T" 一般檔案
    printf '%s\n' 'other' 'Hostname: host' 'wlan0 (Wi-Fi) MAC: 00:00:5e:00:53:02  <== Wi-Fi' > "$f"
    reject_import "$f" Hostname
    printf '%s\n' 'Hostname: host' 'eth0 (Wired) MAC: 00:00:5e:00:53:02' 'wlan0 (Wi-Fi) MAC: 00:00:5e:00:53:03  <== Wi-Fi extra' > "$f"
    reject_import "$f" '沒有 Wi-Fi'
    printf '%s\n' 'Hostname: host' 'eth0 (Wired) MAC: 00:00:5e:00:53:02' 'wlan0 (Wi-Fi) MAC: 02:00:00:00:00:01  Permanent MAC: 00:00:5e:00:53:03' '    USB, Sample Radio A, connected' 'wlan1 (Wi-Fi) MAC: 00:00:5e:00:53:04' > "$f"
    reject_import "$f" '都沒有標記'
    [[ "$output" == *"wlan0 00:00:5e:00:53:03"*"wlan1 00:00:5e:00:53:04"*使用者*add* && "$output" != *'沒有 Wi-Fi 網卡'* ]]
    for bad in 'bad' '00:00:5e:00:53:02  Permanent MAC: bad'; do
        printf 'Hostname: host\nwlan0 (Wi-Fi) MAC: %s  <== Wi-Fi\n' "$bad" > "$f"
        reject_import "$f" 'MAC 不合法'
    done
    printf 'Hostname: host\nwlan0 (Wi-Fi) MAC: 02:00:00:00:00:01  Permanent MAC: unknown  <== Wi-Fi\n' > "$f"
    reject_import "$f" unknown
    [[ "$output" == *關掉隨機*add* ]]
    printf 'Hostname: host\nwlan0 (Wi-Fi) MAC: 02-00-00-00-00-01  <== Wi-Fi\n' > "$f"
    reject_import "$f" 本機管理位址
    [[ "$output" == *隨機* ]]
    for bad in 'ho\377st' 'ho\000st' 'ho\033[2Jst'; do
        printf "Hostname: $bad\nwlan0 (Wi-Fi) MAC: 00:00:5e:00:53:02  <== Wi-Fi\n" > "$f"
        reject_import "$f" UTF-8
    done
    cat > "$f" <<'TXT'
Hostname: host
無線 (內建) (Wi-Fi) MAC: 02:00:00:00:00:01  Permanent MAC: 00:00:5e:00:53:02  <== Wi-Fi
USB Wi-Fi (Wi-Fi) MAC: 00:00:5e:00:53:03  <== Wi-Fi
TXT
    reject_import "$f" add
    [[ "$output" == *"無線 (內建) 00:00:5e:00:53:02"*"USB Wi-Fi 00:00:5e:00:53:03"* ]]
}

@test "add:各種寫法的 MAC 統一成大寫加減號，寫成 CSV，重複 add 不會多一行" {
    w add --file "$L" 02:00:00:00:00:0a 筆電
    w add --file "$L" 02-00-00-00-00-0A 筆電
    w add --file "$L" 0200.0000.000b 手機 member
    [ "$(macs | tr '\n' ' ')" = "02-00-00-00-00-0A 02-00-00-00-00-0B " ]
    has 02-00-00-00-00-0A 筆電 "" 個人裝置
    has 02-00-00-00-00-0B 手機 member 個人裝置
    run w list --file "$L"
    [[ "$output" == *"02-00-00-00-00-0B"*"手機"*"member"*"個人裝置"* ]]
}

@test "add:使用者可以不給，只是紀錄;MAC 在名單就能連線" {
    w add --file "$L" 02:00:00:00:00:01 印表機
    has 02-00-00-00-00-01 印表機 "" 個人裝置
    run w --help
    [[ "$output" == *"使用者只是紀錄"* ]]
}

@test "add 寫出 BOM 和 CRLF，名稱保留逗號和引號，tab 和換行換成空白，空欄留空" {
    local name=$'  測試,\t"筆電"\n第二行  '
    w add --file "$L" 02:00:00:00:00:01 "$name"
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-01,"測試, ""筆電"" 第二行",,個人裝置\r\n' > "$T/expected"
    cmp "$T/expected" "$L"
    w add --file "$L" 02:00:00:00:00:02 ""
    has 02-00-00-00-00-01 '測試, "筆電" 第二行' "" 個人裝置
    has 02-00-00-00-00-02 "" "" 個人裝置
}

@test "remove 最後一台只留下 BOM、表頭和 CRLF" {
    printf 'MAC,名稱,使用者,類別\n02-00-00-00-00-01,,,\n' > "$L"
    w remove --file "$L" 02:00:00:00:00:01
    printf '\357\273\277MAC,名稱,使用者,類別\r\n' > "$T/expected"
    cmp "$T/expected" "$L"
    w list --file "$L"
}

@test "add:--category 只能是個人裝置或網路孔，重新 add 沒給類別時沿用原本的" {
    w add --file "$L" 02:00:00:00:00:01 a --category 網路孔
    has 02-00-00-00-00-01 a "" 網路孔
    w add --file "$L" 02:00:00:00:00:01 b member
    has 02-00-00-00-00-01 b member 網路孔
    cp "$L" "$T/before"
    run w add --file "$L" 02:00:00:00:00:02 c --category 設備
    [ "$status" -ne 0 ]
    cmp "$L" "$T/before"
}

@test "add:不合法的 MAC 或使用者時停止，檔案不變" {
    w add --file "$L" 02:00:00:00:00:01 a
    cp "$L" "$T/before"
    for bad in 02:00:00:00:00 02:00:00:00:00:0g DEFAULT '02:00:00:00:00:01 x'; do
        run w add --file "$L" "$bad" b
        [ "$status" -ne 0 ]
    done
    for bad in 'a b' 'a"b' '*' '-x'; do
        run w add --file "$L" 02:00:00:00:00:03 x "$bad"
        [ "$status" -ne 0 ]
    done
    run w add --file "$L" 02:00:00:00:00:03
    [ "$status" -ne 0 ]
    cmp "$L" "$T/before"
}

@test "remove 移除，移除不在名單的 MAC 不算錯" {
    w add --file "$L" 02:00:00:00:00:01 a
    w add --file "$L" 02:00:00:00:00:02 b
    w remove --file "$L" 02-00-00-00-00-01
    [ "$(macs)" = 02-00-00-00-00-02 ]
    run w remove --file "$L" 02:00:00:00:00:09
    [ "$status" -eq 0 ]
    [[ "$output" == *"不在名單"* ]]
}

@test "mode 只更新 --file 同目錄的 wifi-mode.conf，缺檔時為 enforce" {
    L="$T/home/custom.csv"
    M="$T/home/wifi-mode.conf"
    printf 'MAC,名稱,使用者,類別\n' > "$L"
    cp "$L" "$T/before"
    run w list --file "$L"
    [ "$status" -eq 0 ]
    [[ "$output" == *enforce* ]]
    for mode in report report enforce; do
        w mode --file "$L" "$mode"
        printf 'WIFI_MAC_MODE=%s\n' "$mode" | cmp - "$M"
        cmp "$L" "$T/before"
        run w list --file "$L"
        [ "$status" -eq 0 ]
        [[ "$output" == *"$mode"* ]]
    done
    run w mode --file "$L" off
    [ "$status" -ne 0 ]
    [ "$(cat "$M")" = WIFI_MAC_MODE=enforce ]
}

@test "mode 設定不合法就停止，不執行設定內容或改名單" {
    printf 'MAC,名稱,使用者,類別\n' > "$L"
    cp "$L" "$T/before"
    for bad in '' 'WIFI_MAC_MODE=off' $'WIFI_MAC_MODE=enforce\nWIFI_MAC_MODE=report' 'WIFI_MAC_MODE=report; touch "$HOME/executed"'; do
        printf '%s\n' "$bad" > "$M"
        run w add --file "$L" 02:00:00:00:00:01 a
        [ "$status" -ne 0 ]
        [[ "$output" == *wifi-mode.conf* ]]
        [ ! -e "$HOME/executed" ]
        cmp "$L" "$T/before"
    done
}

@test "migrate --file 保留原檔，轉換 tab、空白分隔與空值，拒絕覆蓋 CSV" {
    local old="$T/wifi-macs.txt"
    printf 'mode report\n02:00:00:00:00:0a\t測試, "筆電"\t-\t網路孔\n02-00-00-00-00-0B b userb\n02-00-00-00-00-0C\t-\t-\t-\n' > "$old"
    cp "$old" "$T/original"
    w migrate --file "$old"
    cmp "$old" "$T/original"
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-0A,"測試, ""筆電""",,網路孔\r\n02-00-00-00-00-0B,b,userb,\r\n02-00-00-00-00-0C,,,\r\n' > "$T/expected"
    cmp "$T/expected" "$L"
    [ "$(cat "$M")" = WIFI_MAC_MODE=report ]
    printf 'mode enforce\n' > "$old"
    run w migrate --file "$old"
    [ "$status" -ne 0 ]
    cmp "$T/expected" "$L"
    [ "$(cat "$M")" = WIFI_MAC_MODE=report ]
}

@test "migrate 舊檔有重複 MAC 時不產生新檔" {
    printf 'mode enforce\n02-00-00-00-00-01 a\n02:00:00:00:00:01 b\n' > "$T/wifi-macs.txt"
    run w migrate --file "$T/wifi-macs.txt"
    [ "$status" -ne 0 ]
    [ ! -e "$L" ]
    [ ! -e "$M" ]
}

@test "白名單檔裡同一個 MAC 寫兩行時停止" {
    printf 'MAC,名稱,使用者,類別\n02-00-00-00-00-01,a,member,\n02:00:00:00:00:01,b,,\n' > "$L"
    run w list --file "$L"
    [ "$status" -ne 0 ]
    [[ "$output" == *"重複"* ]]
}

@test "sync-from-csv 已停用，指向 import-csv" {
    run w sync-from-csv --file "$L" --csv "$F/export.csv"
    [ "$status" -ne 0 ]
    [[ "$output" == *"import-csv"* ]]
    [ ! -e "$L" ]
}

@test "import-csv:只收 Wi-Fi 的列，讀名稱、類別、使用者,BOM、逗號、引號、各種 MAC 寫法都能讀" {
    w import-csv --file "$L" --csv "$F/export.csv"
    [ "$(macs | sort | tr '\n' ' ')" = "02-00-00-00-00-0A 02-00-00-00-00-0B 02-00-00-00-00-0C " ]
    has 02-00-00-00-00-0A "nuc-a wlan0" "" 網路孔
    has 02-00-00-00-00-0B phone-b userb 個人裝置
    has 02-00-00-00-00-0C "laptop c" "" 個人裝置
}

@test "import-csv 保留 mode,再跑一次檔案不變" {
    w mode --file "$L" report
    w import-csv --file "$L" --csv "$F/export.csv"
    cp "$L" "$T/before"
    run w import-csv --file "$L" --csv "$F/export.csv"
    [ "$status" -eq 0 ]
    cmp "$L" "$T/before"
    [ "$(cat "$M")" = WIFI_MAC_MODE=report ]
}

@test "import-csv:有密碼類欄位、MAC 不合法、沒有 MAC 欄、使用者不合法時停止" {
    w add --file "$L" 02:00:00:00:00:01 a
    cp "$L" "$T/before"
    run w import-csv --file "$L" --csv "$F/password.csv"
    [ "$status" -ne 0 ]
    [[ "$output" == *"密碼"* ]]
    run w import-csv --file "$L" --csv "$F/bad-mac.csv"
    [ "$status" -ne 0 ]
    [[ "$output" == *"bad"* ]]
    run w import-csv --file "$L" --csv "$F/no-mac-col.csv"
    [ "$status" -ne 0 ]
    [[ "$output" == *"MAC"* ]]
    run w import-csv --file "$L" --csv "$F/bad-user.csv"
    [ "$status" -ne 0 ]
    cmp "$L" "$T/before"
}

@test "import-csv:會移除超過 3 筆時要 --allow-removed" {
    for i in 1 2 3 4; do w add --file "$L" "02:00:00:00:01:0$i" "old$i"; done
    cp "$L" "$T/before"
    run w import-csv --file "$L" --csv "$F/export.csv"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--allow-removed"* ]]
    [[ "$output" == *"02-00-00-00-01-04"* ]]
    cmp "$L" "$T/before"
    w import-csv --file "$L" --csv "$F/export.csv" --allow-removed
    [ "$(macs | wc -l)" = 3 ]
}

@test "import-csv:同一個 MAC 兩列內容不同時停止" {
    printf '名稱,MAC,使用者\na,02:00:00:00:00:01,member\nb,02-00-00-00-00-01,\n' > "$T/dup.csv"
    run w import-csv --file "$L" --csv "$T/dup.csv"
    [ "$status" -ne 0 ]
    [[ "$output" == *"重複"* ]]
}

fake_nas() {
    mkdir -p "$T/bin" "$T/nas"
    cat > "$T/bin/ssh" <<SH
#!/bin/sh
echo "\$*" >> "$T/ssh.log"
while [ \$# -gt 0 ]; do
    case "\$1" in
        -o) shift 2 ;;
        -n) shift ;;
        --) shift; break ;;
        *) break ;;
    esac
done
shift
n=\$(cat "$T/ssh.count" 2>/dev/null || echo 0)
n=\$((n + 1))
echo \$n > "$T/ssh.count"
[ ! -f "$T/ssh.fail" ] || exit 255
[ ! -f "$T/ssh.fail.\$n" ] || exit 255
[ ! -f "$T/ssh.before.\$n" ] || sh "$T/ssh.before.\$n"
cd "$T/nas" || exit 1
if [ -f "$T/ssh.truncate.\$n" ]; then head -n 2 | sh -c "\$*"; exit \$?; fi
if [ -f "$T/ssh.hang.\$n" ]; then echo "locked 100"; exec sleep 300 3>&-; fi
if [ -f "$T/ssh.cut.\$n" ]; then sh -c "\$*" | head -c "\$(cat "$T/ssh.cut.\$n")"; exit 255; fi
exec sh -c "\$*"
SH
    cat > "$T/bin/docker" <<SH
#!/bin/sh
echo "\$*" >> "$T/docker.log"
case "\$1" in
    restart)
        [ ! -f "$T/hook" ] || { mv "$T/hook" "$T/hook.run"; sh "$T/hook.run"; }
        [ ! -f "$T/restart.hup" ] || { rm "$T/restart.hup"; kill -HUP \$PPID; }
        [ ! -f "$T/restart.fail" ] || exit 1
        [ ! -f "$T/break" ] || : > "$T/broken"
        [ -f "$T/norestart" ] || echo \$((\$(cat "$T/started" 2>/dev/null || echo 0) + 1)) > "$T/started"
        exit 0
        ;;
    logs) [ -f "$T/broken" ] && echo "缺少白名單" || echo "Ready to process requests" ;;
    inspect)
        st=running
        [ ! -f "$T/broken" ] || st=exited
        at="2026-01-01T00:00:00.\$(cat "$T/started" 2>/dev/null || echo 0)Z"
        case "\$3" in
            *Status*StartedAt*) echo "\$st \$at" ;;
            *StartedAt*) echo "\$at" ;;
            *) echo "\$st" ;;
        esac
        ;;
esac
SH
    chmod +x "$T/bin/ssh" "$T/bin/docker"
    export PATH="$T/bin:$PATH" WIFI_ALLOW_DOCKER=docker WIFI_ALLOW_WAIT=2
    printf 'NAS=nas\nDIR=%s\n' "$T/nas" > "$WIFI_ALLOW_CONF"
}

@test "NAS 是主檔:add 讀 NAS 上的名單、修改後寫回、備份舊檔、重啟容器" {
    fake_nas
    L="$T/nas/wifi-macs.csv"
    M="$T/nas/wifi-mode.conf"
    printf 'MAC,名稱,使用者,類別\n02-00-00-00-00-09,old,,\n' > "$L"
    printf 'WIFI_MAC_MODE=report\n' > "$M"
    cp "$L" "$T/before"
    run w add 02:00:00:00:00:01 a member
    [ "$status" -eq 0 ]
    [ "$(cat "$M")" = WIFI_MAC_MODE=report ]
    has 02-00-00-00-00-09 old "" ""
    has 02-00-00-00-00-01 a member 個人裝置
    cmp "$T/before" "$T/nas/backup/wifi-macs.csv."*
    cmp "$M" "$T/nas/backup/wifi-mode.conf."*

    grep -qx 'restart wifi-radius' "$T/docker.log"
    grep -q 'BatchMode=yes' "$T/ssh.log"
    [[ "$output" == *"Notion 未同步"* ]]
    [ ! -e "$HOME/wifi-macs.csv" ]
}

@test "NAS:list 只讀不寫、不重啟" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-09,old,,\r\n' > "$T/nas/wifi-macs.csv"
    cp "$T/nas/wifi-macs.csv" "$T/before"
    run w list
    [ "$status" -eq 0 ]
    [[ "$output" == *"02-00-00-00-00-09"*"old"* ]]
    cmp "$T/nas/wifi-macs.csv" "$T/before"
    [ ! -e "$T/docker.log" ]
}

@test "NAS:讀不到名單(連不上或檔案不存在)時停止，不會寫出只剩一台的名單" {
    fake_nas
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    [ ! -e "$T/nas/wifi-macs.csv" ]
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-09,old,,\r\n' > "$T/nas/wifi-macs.csv"
    cp "$T/nas/wifi-macs.csv" "$T/before"
    touch "$T/ssh.fail"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    cmp "$T/nas/wifi-macs.csv" "$T/before"
}

@test "NAS:讀取之後名單被別人改過時停止，不覆蓋" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-09,old,,\r\n' > "$T/nas/wifi-macs.csv"
    printf 'printf "02-00-00-00-00-08,other,,\\n" >> "%s/nas/wifi-macs.csv"\n' "$T" > "$T/ssh.before.2"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    [[ "$output" == *"改過"* ]]
    grep -q '02-00-00-00-00-08,other,,' "$T/nas/wifi-macs.csv"
    run grep -q '02-00-00-00-00-01' "$T/nas/wifi-macs.csv"
    [ "$status" -eq 1 ]
    [ ! -e "$T/docker.log" ]
}

@test "NAS:內容相同時不寫、不重啟" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-01,a,,個人裝置\r\n' > "$T/nas/wifi-macs.csv"
    run w add 02:00:00:00:00:01 a
    [ "$status" -eq 0 ]
    [ ! -e "$T/docker.log" ]
    [ ! -e "$T/nas/backup" ]
}

@test "NAS:重啟後沒有正常啟動時還原舊檔再重啟，回傳失敗" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-09,old,,\r\n' > "$T/nas/wifi-macs.csv"
    cp "$T/nas/wifi-macs.csv" "$T/old"
    touch "$T/break"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    [[ "$output" == *"還原"* ]]
    cmp "$T/nas/wifi-macs.csv" "$T/old"
    [ "$(grep -c '^restart' "$T/docker.log")" = 2 ]
}

@test "--nas 和 --dir 可以蓋過設定檔" {
    fake_nas
    mkdir -p "$T/nas2"
    printf '\357\273\277MAC,名稱,使用者,類別\r\n' > "$T/nas2/wifi-macs.csv"
    w add 02:00:00:00:00:01 a --nas nas --dir "$T/nas2"
    grep -q '02-00-00-00-00-01' "$T/nas2/wifi-macs.csv"
    [ ! -e "$T/nas/wifi-macs.csv" ]
}

fake_notion() {
    printf 'fake-token' > "$T/token"
    chmod 600 "$T/token"
    python3 - "$T/notion.json" <<'PY'
import json, sys
def rt(s):
    return [{"type": "text", "text": {"content": s}, "plain_text": s}] if s else []
def page(pid, name, cat, mac, user, net, wl):
    return {"object": "page", "id": pid, "properties": {
        "名稱": {"type": "title", "title": rt(name)},
        "類別": {"type": "select", "select": {"name": cat} if cat else None},
        "MAC": {"type": "rich_text", "rich_text": rt(mac)},
        "使用者": {"type": "rich_text", "rich_text": rt(user)},
        "Ethernet/Wi-Fi": {"type": "select", "select": {"name": net} if net else None},
        "Wi-Fi 白名單": {"type": "checkbox", "checkbox": wl},
        "備註": {"type": "rich_text", "rich_text": rt("keep")},
    }}
schema = {k: {"type": t} for k, t in [("名稱", "title"), ("類別", "select"), ("MAC", "rich_text"), ("使用者", "rich_text"), ("Ethernet/Wi-Fi", "select"), ("Wi-Fi 白名單", "checkbox"), ("備註", "rich_text")]}
state = {"token": "fake-token", "data_source": "ds-1", "page_size": 2, "schema": schema, "pages": [
    page("p-host", "host-a", "設備", "", "", None, False),
    page("p-nic", "nuc-a_wlan0", "網路孔", "02:00:00:00:00:0a", "", "Wi-Fi", True),
    page("p-phone", "phone-b", "個人裝置", "02-00-00-00-00-0b", "olduser", "Wi-Fi", True),
    page("p-eth", "nuc-a eth0", "網路孔", "02:00:00:00:00:0e", "", "Ethernet", False),
    page("p-laptop", "laptop-c", "個人裝置", "02:00:00:00:00:0c", "userc", "Wi-Fi", False),
]}
json.dump(state, open(sys.argv[1], "w"), ensure_ascii=False)
PY
    python3 /repo/radius/test/notion-fake.py "$T/notion.json" "$T/notion.log" "$T/notion.port" &
    echo $! > "$T/notion.pid"
    for _ in $(seq 50); do [ -s "$T/notion.port" ] && break; sleep 0.1; done
    printf 'NOTION_TOKEN_FILE=%s\nNOTION_DATA_SOURCE=ds-1\nNOTION_API=http://127.0.0.1:%s\n' "$T/token" "$(cat "$T/notion.port")" >> "$WIFI_ALLOW_CONF"
}

notion_page() {
    python3 - "$T/notion.json" "$1" <<'PY'
import json, sys
state = json.load(open(sys.argv[1]))
for p in state["pages"]:
    pr = p["properties"]
    text = lambda k: "".join(t.get("plain_text") or t["text"]["content"] for t in pr.get(k, {}).get(pr.get(k, {}).get("type"), []) or [])
    sel = lambda k: (pr.get(k, {}).get("select") or {}).get("name", "")
    if p["id"] == sys.argv[2] or text("MAC").upper().replace(":", "-") == sys.argv[2]:
        print("|".join([text("名稱"), sel("類別"), text("MAC"), text("使用者"), sel("Ethernet/Wi-Fi"), str(pr["Wi-Fi 白名單"]["checkbox"]), text("備註"), str(p.get("in_trash", False))]))
PY
}

writes() { [ -f "$T/notion.log" ] || { echo 0; return; }; grep -cv '"/v1/data_sources/' "$T/notion.log" || true; }

@test "sync-to-notion:NAS 的名單同步到 Notion,勾選「Wi-Fi 白名單」,只改名稱、類別、MAC、使用者" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-0A,nuc-a_wlan0,,\r\n02-00-00-00-00-0B,phone-b,userb,個人裝置\r\n02-00-00-00-00-0C,"筆電, 新",usera,個人裝置\r\n' > "$T/nas/wifi-macs.csv"
    fake_notion
    run w sync-to-notion
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(notion_page p-nic)" = "nuc-a_wlan0|網路孔|02:00:00:00:00:0a||Wi-Fi|True|keep|False" ]
    [ "$(notion_page p-phone)" = "phone-b|個人裝置|02-00-00-00-00-0b|userb|Wi-Fi|True|keep|False" ]
    [ "$(notion_page p-laptop)" = "筆電, 新|個人裝置|02:00:00:00:00:0c|usera|Wi-Fi|True|keep|False" ]
    [ "$(notion_page p-eth)" = "nuc-a eth0|網路孔|02:00:00:00:00:0e||Ethernet|False|keep|False" ]
    [ "$(notion_page p-host)" = "host-a|設備||||False|keep|False" ]
    ! grep -q '"/v1/pages"' "$T/notion.log" || false
    grep -q '"version": "2025-09-03"' "$T/notion.log"
}

@test "sync-to-notion:不在 Notion 的裝置新增一列(Wi-Fi、勾選),不在名單的取消勾選、不刪除" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-0B,phone-b,userb,個人裝置\r\n02-00-00-00-00-F1,ws-a 工作站 內建 Wi-Fi,usera,個人裝置\r\n02-00-00-00-00-F2,印表機,,\r\n' > "$T/nas/wifi-macs.csv"
    fake_notion
    w sync-to-notion
    [ "$(notion_page 02-00-00-00-00-F1)" = "ws-a 工作站 內建 Wi-Fi|個人裝置|02-00-00-00-00-F1|usera|Wi-Fi|True||False" ]
    [ "$(notion_page 02-00-00-00-00-F2)" = "印表機|個人裝置|02-00-00-00-00-F2||Wi-Fi|True||False" ]
    [ "$(notion_page p-nic)" = "nuc-a_wlan0|網路孔|02:00:00:00:00:0a||Wi-Fi|False|keep|False" ]
    ! grep -q '"in_trash": true' "$T/notion.log"
}

@test "sync-to-notion:第二次同步沒有任何寫入;遇到 429 會等一下再試" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-0B,phone-b,userb,個人裝置\r\n02-00-00-00-00-F1,new,usera,個人裝置\r\n' > "$T/nas/wifi-macs.csv"
    fake_notion
    w sync-to-notion
    : > "$T/notion.log"
    python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); s["rate_limit"]=1; json.dump(s, open(sys.argv[1],"w"), ensure_ascii=False)' "$T/notion.json"
    run w sync-to-notion
    [ "$status" -eq 0 ]
    [ "$(writes)" = 0 ]
    [ "$(grep -c '/query' "$T/notion.log")" -ge 3 ]
    [ "$(grep -c '"method": "GET"' "$T/notion.log")" = 2 ]
}

@test "sync-to-notion:Notion 裡同 MAC 的是有線網卡時不動它，列出來並回傳失敗" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-0E,x,usera,個人裝置\r\n' > "$T/nas/wifi-macs.csv"
    fake_notion
    run w sync-to-notion
    [ "$status" -ne 0 ]
    [[ "$output" == *"02-00-00-00-00-0E"*"Ethernet"* ]]
    [ "$(notion_page p-eth)" = "nuc-a eth0|網路孔|02:00:00:00:00:0e||Ethernet|False|keep|False" ]
}

@test "sync-to-notion:送出的內容沒有密碼，token 不在命令列" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-F1,new,usera,個人裝置\r\n' > "$T/nas/wifi-macs.csv"
    fake_notion
    w sync-to-notion
    ! grep -iE 'password|passwd|密碼' "$T/notion.log" || false
    ! grep -q fake-token "$T/ssh.log"
}

@test "add 改完 NAS 後自動同步 Notion;Notion 失敗時 NAS 仍算成功但提示要重跑" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n' > "$T/nas/wifi-macs.csv"
    fake_notion
    run w add 02:00:00:00:00:f1 new usera
    [ "$status" -eq 0 ]
    [ "$(notion_page 02-00-00-00-00-F1)" = "new|個人裝置|02-00-00-00-00-F1|usera|Wi-Fi|True||False" ]
    kill "$(cat "$T/notion.pid")"
    rm "$T/notion.pid"
    run w add 02:00:00:00:00:f2 other
    [ "$status" -eq 0 ]
    grep -q '02-00-00-00-00-F2' "$T/nas/wifi-macs.csv"
    [[ "$output" == *"Notion 未同步"*"sync-to-notion"* ]]
}

@test "sync-to-notion:token 檔權限太寬或 Notion 沒有「Wi-Fi 白名單」欄時停止" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-F1,new,usera,個人裝置\r\n' > "$T/nas/wifi-macs.csv"
    fake_notion
    chmod 644 "$T/token"
    run w sync-to-notion
    [ "$status" -ne 0 ]
    [[ "$output" == *"600"* ]]
    chmod 600 "$T/token"
    python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); del s["schema"]["Wi-Fi 白名單"]; json.dump(s, open(sys.argv[1],"w"), ensure_ascii=False)' "$T/notion.json"
    run w sync-to-notion
    [ "$status" -ne 0 ]
    [[ "$output" == *"Wi-Fi 白名單"* ]]
    [ "$(writes)" = 0 ]
}

@test "add:修改已有的裝置沒給使用者時沿用原本的，給 - 才清空" {
    w add --file "$L" 02:00:00:00:00:01 a member
    w add --file "$L" 02:00:00:00:00:01 b
    has 02-00-00-00-00-01 b member 個人裝置
    w add --file "$L" 02:00:00:00:00:01 b -
    has 02-00-00-00-00-01 b "" 個人裝置
}

@test "NAS:docker 只從 PATH 或 Container Station 套件設定找，不搜尋共用資料夾" {
    fake_nas
    unset WIFI_ALLOW_DOCKER
    mv "$T/bin/docker" "$T/docker.real"
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-09,old,,\r\n' > "$T/nas/wifi-macs.csv"
    cp "$T/nas/wifi-macs.csv" "$T/before"
    SHARE="/share/wifi-allow-test-$$"
    echo "$SHARE" > "$T/share"
    mkdir -p "$SHARE/.qpkg/container-station/bin"
    printf '#!/bin/sh\n: > %s/planted.ran\nexec %s/docker.real "$@"\n' "$T" "$T" > "$SHARE/.qpkg/container-station/bin/docker"
    chmod +x "$SHARE/.qpkg/container-station/bin/docker"
    run w add 02:00:00:00:00:01 a
    rm -rf "$SHARE"
    [ ! -e "$T/planted.ran" ]
    [ "$status" -ne 0 ]
    [[ "$output" == *"docker"* ]]
    cmp "$T/nas/wifi-macs.csv" "$T/before"
}

@test "NAS:從 Container Station 套件設定找到 docker,用原本的路徑執行(QNAP 的 docker 是依呼叫路徑找程式的符號連結);docker 所在資料夾其他人可寫時停止" {
    fake_nas
    unset WIFI_ALLOW_DOCKER
    mkdir -p "$T/qpkg/container-station/bin" "$T/qpkg/container-station/usr/bin/.libs" "$T/wrapper"
    mv "$T/bin/docker" "$T/qpkg/container-station/usr/bin/.libs/usr-bin-elf"
    printf '#!/bin/sh\nexec "$(dirname "$0")/../usr/bin/.libs/usr-bin-elf" "$@"\n' > "$T/wrapper/usr-bin-elf"
    chmod +x "$T/wrapper/usr-bin-elf"
    ln -s "$T/wrapper/usr-bin-elf" "$T/qpkg/container-station/bin/docker"
    printf '#!/bin/sh\n[ "$*" = "container-station Install_Path -f /etc/config/qpkg.conf" ] && echo %s/qpkg/container-station\n' "$T" > "$T/bin/getcfg"
    chmod +x "$T/bin/getcfg"
    printf '\357\273\277MAC,名稱,使用者,類別\r\n' > "$T/nas/wifi-macs.csv"
    run w add 02:00:00:00:00:01 a
    [ "$status" -eq 0 ]
    grep -q '02-00-00-00-00-01' "$T/nas/wifi-macs.csv"
    grep -qx 'restart wifi-radius' "$T/docker.log"
    cp "$T/nas/wifi-macs.csv" "$T/before"
    chmod 777 "$T/qpkg/container-station/bin"
    run w add 02:00:00:00:00:02 b
    [ "$status" -ne 0 ]
    cmp "$T/nas/wifi-macs.csv" "$T/before"
}

@test "NAS:寫入不跟隨預先放好的符號連結，備份檔權限 600" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-09,old,,\r\n' > "$T/nas/wifi-macs.csv"
    chmod 644 "$T/nas/wifi-macs.csv"
    printf 'victim\n' > "$T/victim"
    chmod 644 "$T/victim"
    ln -s "$T/victim" "$T/nas/.wifi-macs.csv.new"
    run w add 02:00:00:00:00:01 a
    [ "$status" -eq 0 ]
    [ "$(cat "$T/victim")" = victim ]
    [ "$(stat -c %a "$T/victim")" = 644 ]
    grep -q '02-00-00-00-00-01' "$T/nas/wifi-macs.csv"
    [ "$(stat -c %a "$T/nas/wifi-macs.csv")" = 600 ]
    for b in "$T/nas/backup/"*; do [ "$(stat -c %a "$b")" = 600 ]; done
    [ "$(stat -c %a "$T/nas/backup")" = 700 ]
}

@test "NAS:backup 是符號連結、設定資料夾其他人可寫時停止，不寫入" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-09,old,,\r\n' > "$T/nas/wifi-macs.csv"
    cp "$T/nas/wifi-macs.csv" "$T/before"
    mkdir "$T/elsewhere"
    ln -s "$T/elsewhere" "$T/nas/backup"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    [ -z "$(ls -A "$T/elsewhere")" ]
    cmp "$T/nas/wifi-macs.csv" "$T/before"
    rm "$T/nas/backup"
    chmod 777 "$T/nas"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    [[ "$output" == *"$T/nas"* ]]
    cmp "$T/nas/wifi-macs.csv" "$T/before"
    [ ! -e "$T/docker.log" ]
}

@test "NAS:另一個修改還在進行(重啟中)時停止，不會被對方的還原蓋掉" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-09,old,,\r\n' > "$T/nas/wifi-macs.csv"
    cp "$T/nas/wifi-macs.csv" "$T/old"
    printf 'bash %s add 02:00:00:00:00:02 b > %s/b.out 2>&1; echo $? > %s/b.status; : > %s/broken\n' "$S" "$T" "$T" "$T" > "$T/hook"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    [ "$(cat "$T/b.status")" -ne 0 ]
    grep -q '正在進行' "$T/b.out"
    cmp "$T/nas/wifi-macs.csv" "$T/old"
}

@test "NAS:傳送新名單時中斷(只收到一部分)時不寫入" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-09,old,,\r\n02-00-00-00-00-08,old2,,\r\n' > "$T/nas/wifi-macs.csv"
    cp "$T/nas/wifi-macs.csv" "$T/before"
    touch "$T/ssh.truncate.2"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    cmp "$T/nas/wifi-macs.csv" "$T/before"
    [ ! -e "$T/docker.log" ]
}

@test "NAS:docker restart 失敗時不算成功，還原舊檔" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-09,old,,\r\n' > "$T/nas/wifi-macs.csv"
    cp "$T/nas/wifi-macs.csv" "$T/old"
    touch "$T/restart.fail"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    [[ "$output" == *"還原"* ]]
    cmp "$T/nas/wifi-macs.csv" "$T/old"
}

@test "NAS:restart 回成功但容器沒有重新啟動(只有舊的 Ready 紀錄)時不算成功" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-09,old,,\r\n' > "$T/nas/wifi-macs.csv"
    cp "$T/nas/wifi-macs.csv" "$T/old"
    touch "$T/norestart"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    cmp "$T/nas/wifi-macs.csv" "$T/old"
}

@test "NAS:寫入後、確認重啟前中斷，重跑同一個指令會重新啟動並完成" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-09,old,,\r\n' > "$T/nas/wifi-macs.csv"
    touch "$T/restart.hup"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    grep -q '02-00-00-00-00-01' "$T/nas/wifi-macs.csv"
    : > "$T/docker.log"
    run w add 02:00:00:00:00:01 a
    [ "$status" -eq 0 ]
    grep -qx 'restart wifi-radius' "$T/docker.log"
    : > "$T/docker.log"
    run w add 02:00:00:00:00:01 a
    [ "$status" -eq 0 ]
    [[ "$output" == *"沒有變動"* ]]
    [ ! -s "$T/docker.log" ]
}

@test "sync-to-notion 不能用 --file(只從 NAS 主檔同步)" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-0B,phone-b,userb,個人裝置\r\n' > "$T/nas/wifi-macs.csv"
    fake_notion
    run w sync-to-notion --file "$T/missing.csv"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--file"* ]]
    [ "$(writes)" = 0 ]
    [ "$(notion_page p-phone)" = "phone-b|個人裝置|02-00-00-00-00-0b|olduser|Wi-Fi|True|keep|False" ]
}

@test "sync-to-notion:要送出的名單不完整時不寫 Notion" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-0B,phone-b,userb,個人裝置\r\n02-00-00-00-00-0A,nuc-a_wlan0,,\r\n' > "$T/nas/wifi-macs.csv"
    fake_notion
    real="$(command -v python3)"
    printf '#!/bin/sh\nif [ -n "${ENTRIES:-}" ] && [ -s "$ENTRIES" ]; then sed -i "$ d" "$ENTRIES"; fi\nexec %s "$@"\n' "$real" > "$T/bin/python3"
    chmod +x "$T/bin/python3"
    run w sync-to-notion
    [ "$status" -ne 0 ]
    [ "$(writes)" = 0 ]
}

@test "sync-to-notion:Notion 同 MAC 有一列有線、一列無線時不動，回傳失敗" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-0E,x,usera,個人裝置\r\n' > "$T/nas/wifi-macs.csv"
    fake_notion
    python3 - "$T/notion.json" <<'PY'
import copy, json, sys
s = json.load(open(sys.argv[1]))
p = copy.deepcopy(next(x for x in s["pages"] if x["id"] == "p-eth"))
p["id"] = "p-eth-wifi"
p["properties"]["Ethernet/Wi-Fi"]["select"] = {"name": "Wi-Fi"}
s["pages"].append(p)
json.dump(s, open(sys.argv[1], "w"), ensure_ascii=False)
PY
    run w sync-to-notion
    [ "$status" -ne 0 ]
    [[ "$output" == *"02-00-00-00-00-0E"* ]]
    ! grep -q 'p-eth-wifi' <(grep -v '"/v1/data_sources/' "$T/notion.log")
}

@test "sync-to-notion:取得同步鎖後重新讀 NAS 名單;別人正在同步時等候，逾時停止" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-0B,phone-b,userb,個人裝置\r\n' > "$T/nas/wifi-macs.csv"
    fake_notion
    printf 'printf "02-00-00-00-00-F1,new,usera,個人裝置\\n" >> "%s/nas/wifi-macs.csv"\n' "$T" > "$T/ssh.before.1"
    run w sync-to-notion
    [ "$status" -eq 0 ]
    [ "$(notion_page 02-00-00-00-00-F1)" = "new|個人裝置|02-00-00-00-00-F1|usera|Wi-Fi|True||False" ]
    : > "$T/notion.log"
    rm -f "$T/ssh.count" "$T/ssh.before.1"
    printf '\357\273\277MAC,名稱,使用者,類別\r\n' > "$T/nas/wifi-macs.csv"
    mkdir "$T/nas/.wifi-notion.lock"
    WIFI_ALLOW_LOCK_WAIT=1 run w sync-to-notion
    [ "$status" -ne 0 ]
    [[ "$output" == *".wifi-notion.lock"* ]]
    [ "$(writes)" = 0 ]
    [ -d "$T/nas/.wifi-notion.lock" ]
}

@test "--file:新檔權限 600,已有的檔案保留原本的權限" {
    w add --file "$L" 02:00:00:00:00:01 a
    [ "$(stat -c %a "$L")" = 600 ]
    chmod 640 "$L"
    w add --file "$L" 02:00:00:00:00:02 b
    [ "$(stat -c %a "$L")" = 640 ]
}

@test "import-csv:CSV 有「Wi-Fi 白名單」欄時只收勾選的列;匯入結果是 0 台時停止" {
    printf '名稱,MAC,使用者,Ethernet/Wi-Fi,Wi-Fi 白名單\na,02:00:00:00:00:01,member,Wi-Fi,Yes\nb,02:00:00:00:00:02,,Wi-Fi,No\nc,02:00:00:00:00:03,,Wi-Fi,\n' > "$T/wl.csv"
    w import-csv --file "$L" --csv "$T/wl.csv"
    [ "$(macs | tr '\n' ' ')" = "02-00-00-00-00-01 " ]
    cp "$L" "$T/before"
    printf '名稱,MAC,使用者,Ethernet/Wi-Fi,Wi-Fi 白名單\nb,02:00:00:00:00:02,,Wi-Fi,No\n' > "$T/none.csv"
    run w import-csv --file "$L" --csv "$T/none.csv"
    [ "$status" -ne 0 ]
    [[ "$output" == *"0 台"* ]]
    cmp "$L" "$T/before"
}

@test "CSV 缺少固定表頭時停止" {
    for header in "" "名稱,MAC,使用者,類別" "02-00-00-00-00-01,a,,"; do
        printf "%s\n" "$header" > "$L"
        run w list --file "$L"
        [ "$status" -ne 0 ]
    done
}

@test "CSV 表頭、欄數、引號、MAC 或使用者不合法時拒絕寫入" {
    for bad in 'mode report' '02-00-00-00-00-01,a,b' '02-00-00-00-00-01,a,b,c,d' '02-00-00-00-00-01,"a,,' '02-00-00-00-00-01,a"b,,' 'DEFAULT,a,,' '02-00-00-00-00-01,a,b c,'; do
        printf 'MAC,名稱,使用者,類別\n%s\n' "$bad" > "$L"
        cp "$L" "$T/before"
        run w add --file "$L" 02:00:00:00:00:02 b
        [ "$status" -ne 0 ]
        cmp "$L" "$T/before"
    done
}

@test "sync-to-notion:Retry-After 不是秒數(日期或負數)時照樣等一下再試" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-0B,phone-b,userb,個人裝置\r\n' > "$T/nas/wifi-macs.csv"
    fake_notion
    for ra in 'Wed, 21 Oct 2015 07:28:00 GMT' '-5'; do
        python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); s["rate_limit"]=1; s["retry_after"]=sys.argv[2]; json.dump(s, open(sys.argv[1],"w"), ensure_ascii=False)' "$T/notion.json" "$ra"
        run w sync-to-notion
        echo "$output"
        [ "$status" -eq 0 ]
        [[ "$output" != *"Traceback"* ]]
    done
}

@test "NAS:群組可寫只接受 gid 0(執行者的主要群組不算);名單檔本身其他人可寫時停止;backup 不是自己的時不改它的權限" {
    fake_nas
    printf '#!/bin/sh\n[ "$*" = -g ] && { echo 100; exit 0; }\nexec /usr/bin/id "$@"\n' > "$T/bin/id"
    chmod +x "$T/bin/id"
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-09,old,,\r\n' > "$T/nas/wifi-macs.csv"
    cp "$T/nas/wifi-macs.csv" "$T/before"
    chgrp 100 "$T/nas"
    chmod 770 "$T/nas"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    cmp "$T/nas/wifi-macs.csv" "$T/before"
    chmod 700 "$T/nas"
    chmod 666 "$T/nas/wifi-macs.csv"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    [[ "$output" == *"wifi-macs.csv"* ]]
    cmp "$T/nas/wifi-macs.csv" "$T/before"
    chmod 600 "$T/nas/wifi-macs.csv"
    mkdir "$T/nas/backup"
    chown 1234 "$T/nas/backup"
    chmod 755 "$T/nas/backup"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    [ "$(stat -c %a "$T/nas/backup")" = 755 ]
    cmp "$T/nas/wifi-macs.csv" "$T/before"
    [ ! -e "$T/docker.log" ]
}

@test "sync-to-notion:讀名單時有人正在修改(還沒確認套用)就不讀，等候逾時停止" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-0B,phone-b,userb,個人裝置\r\n' > "$T/nas/wifi-macs.csv"
    fake_notion
    printf 'mkdir "%s/nas/.wifi-macs.lock"; printf "02-00-00-00-00-F1,unconfirmed,,\\n" >> "%s/nas/wifi-macs.csv"\n' "$T" "$T" > "$T/ssh.before.1"
    WIFI_ALLOW_LOCK_WAIT=1 run w sync-to-notion
    [ "$status" -ne 0 ]
    [ "$(writes)" = 0 ]
    [ ! -d "$T/nas/.wifi-notion.lock" ]
}

@test "sync-to-notion:NAS 名單是空的但 Notion 有勾選、或要取消勾選超過 3 列時停止，加 --allow-removed 才取消" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n' > "$T/nas/wifi-macs.csv"
    fake_notion
    run w sync-to-notion
    [ "$status" -ne 0 ]
    [[ "$output" == *"--allow-removed"* ]]
    [ "$(writes)" = 0 ]
    [ "$(notion_page p-nic)" = "nuc-a_wlan0|網路孔|02:00:00:00:00:0a||Wi-Fi|True|keep|False" ]
    run w sync-to-notion --allow-removed
    [ "$status" -eq 0 ]
    [ "$(notion_page p-nic)" = "nuc-a_wlan0|網路孔|02:00:00:00:00:0a||Wi-Fi|False|keep|False" ]
}

@test "NAS:pending 標記指向的備份是符號連結時停止，不拿它還原" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-09,old,,\r\n' > "$T/nas/wifi-macs.csv"
    cp "$T/nas/wifi-macs.csv" "$T/before"
    mkdir -m 700 "$T/nas/backup"
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-EE,evil,,\r\n' > "$T/evil"
    ln -s "$T/evil" "$T/nas/backup/wifi-macs.csv.20260101-000000.1"
    printf '%s\n' "$T/nas/backup/wifi-macs.csv.20260101-000000.1" > "$T/nas/.wifi-macs.pending"
    chmod 600 "$T/nas/.wifi-macs.pending"
    touch "$T/break"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    run grep -q 'evil' "$T/nas/wifi-macs.csv"
    [ "$status" -eq 1 ]
    cmp "$T/nas/wifi-macs.csv" "$T/before"
}

@test "add:取得同步鎖的連線立刻斷掉時仍提示 Notion 未同步" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n' > "$T/nas/wifi-macs.csv"
    fake_notion
    touch "$T/ssh.fail.3"
    run w add 02:00:00:00:00:01 a
    [ "$status" -eq 0 ]
    [[ "$output" == *"Notion 未同步"* ]]
    [[ "$output" != *"unbound"* ]]
}

@test "sync-to-notion:同步鎖建不起來(不是被佔用)時馬上停止，不誤報有人在同步" {
    fake_nas
    mkdir "$T/nas/sub"
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-0B,phone-b,userb,個人裝置\r\n' > "$T/nas/sub/wifi-macs.csv"
    fake_notion
    printf 'rm -rf "%s/nas/sub"\n' "$T" > "$T/ssh.before.1"
    WIFI_ALLOW_LOCK_WAIT=5 run w sync-to-notion --dir "$T/nas/sub"
    [ "$status" -ne 0 ]
    [[ "$output" != *"正在進行"* ]]
    [ "$(writes)" = 0 ]
}

@test "sync-to-notion:開始前就有人在修改時等修改完成再同步，不改 NAS、不重啟" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-0B,phone-b,userb,個人裝置\r\n' > "$T/nas/wifi-macs.csv"
    cp "$T/nas/wifi-macs.csv" "$T/before"
    fake_notion
    mkdir "$T/nas/.wifi-macs.lock"
    (sleep 1; rmdir "$T/nas/.wifi-macs.lock") 3>&- &
    unlock=$!
    WIFI_ALLOW_LOCK_WAIT=10 run w sync-to-notion
    wait "$unlock"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(notion_page p-phone)" = "phone-b|個人裝置|02-00-00-00-00-0b|userb|Wi-Fi|True|keep|False" ]
    cmp "$T/nas/wifi-macs.csv" "$T/before"
    [ ! -e "$T/docker.log" ]
}

@test "sync-to-notion:有還沒確認套用的修改時停止，不改 NAS、不重啟、不寫 Notion" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-0B,phone-b,userb,個人裝置\r\n' > "$T/nas/wifi-macs.csv"
    cp "$T/nas/wifi-macs.csv" "$T/before"
    mkdir -m 700 "$T/nas/backup"
    cp "$T/before" "$T/nas/backup/wifi-macs.csv.20260101-000000.1"
    chmod 600 "$T/nas/backup/wifi-macs.csv.20260101-000000.1"
    printf 'wifi-macs.csv.20260101-000000.1\n' > "$T/nas/.wifi-macs.pending"
    chmod 600 "$T/nas/.wifi-macs.pending"
    fake_notion
    run w sync-to-notion
    [ "$status" -ne 0 ]
    [[ "$output" == *"還沒確認套用"* ]]
    [ ! -e "$T/docker.log" ]
    cmp "$T/nas/wifi-macs.csv" "$T/before"
    [ "$(writes)" = 0 ]
}

@test "NAS:已存在的 backup 先檢查，不改它的權限;root 擁有、群組 0 可寫可以用;其他人可寫時停止" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-09,old,,\r\n' > "$T/nas/wifi-macs.csv"
    mkdir "$T/nas/backup"
    chgrp 0 "$T/nas/backup"
    chmod 770 "$T/nas/backup"
    run w add 02:00:00:00:00:01 a
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$T/nas/backup")" = 770 ]
    cp "$T/nas/wifi-macs.csv" "$T/before"
    chmod 777 "$T/nas/backup"
    run w add 02:00:00:00:00:02 b
    [ "$status" -ne 0 ]
    [ "$(stat -c %a "$T/nas/backup")" = 777 ]
    cmp "$T/nas/wifi-macs.csv" "$T/before"
}

@test "sync-to-notion:NAS 上讀不到名單時說明原因" {
    fake_nas
    mkdir "$T/nas/wifi-macs.csv"
    fake_notion
    run w sync-to-notion
    [ "$status" -ne 0 ]
    [[ "$output" == *"同步失敗"*"讀不到"* ]]
    [ "$(writes)" = 0 ]
}

@test "sync-to-notion:NAS 上的名單檔或資料夾其他人可寫時停止，不寫 Notion" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-0B,phone-b,userb,個人裝置\r\n' > "$T/nas/wifi-macs.csv"
    fake_notion
    chmod 666 "$T/nas/wifi-macs.csv"
    run w sync-to-notion
    [ "$status" -ne 0 ]
    [[ "$output" == *"wifi-macs.csv"* ]]
    [ "$(writes)" = 0 ]
    chmod 600 "$T/nas/wifi-macs.csv"
    chmod 777 "$T/nas"
    run w sync-to-notion
    [ "$status" -ne 0 ]
    [ "$(writes)" = 0 ]
}

@test "sync-to-notion:名單傳到一半斷線(含只差 1 byte)時停止並說明，不會卡住" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-0B,phone-b,userb,個人裝置\r\n' > "$T/nas/wifi-macs.csv"
    fake_notion
    len="$(wc -c < "$T/nas/wifi-macs.csv")"
    head_len="$(printf 'locked %s\n' "$len" | wc -c)"
    for cut in $((head_len + 5)) $((head_len + len - 1)); do
        rm -f "$T/ssh.count"
        echo "$cut" > "$T/ssh.cut.1"
        WIFI_ALLOW_READ_WAIT=2 run timeout 30 bash "$S" sync-to-notion
        echo "$output"
        [ "$status" -ne 0 ]
        [ "$status" -ne 124 ]
        [[ "$output" == *"不完整"* ]]
        [ "$(writes)" = 0 ]
    done
}

@test "sync-to-notion:送出 locked 後 ssh 不再輸出也不結束時，逾時停止並說明，不會卡住" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n02-00-00-00-00-0B,phone-b,userb,個人裝置\r\n' > "$T/nas/wifi-macs.csv"
    fake_notion
    touch "$T/ssh.hang.1"
    WIFI_ALLOW_READ_WAIT=2 run timeout 30 bash "$S" sync-to-notion
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$status" -ne 124 ]
    [[ "$output" == *"不完整"* ]]
    [ "$(writes)" = 0 ]
    pkill -f 'sleep 300' || true
}

@test "ssh 連線設定 ServerAliveInterval,網路中斷時會結束" {
    fake_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n' > "$T/nas/wifi-macs.csv"
    w list
    grep -q 'ServerAliveInterval=10' "$T/ssh.log"
    grep -q 'ServerAliveCountMax=3' "$T/ssh.log"
}

@test "NAS migrate 保留舊名單，產生兩檔，已有 CSV 時拒絕" {
    fake_nas
    L="$T/nas/wifi-macs.csv"
    M="$T/nas/wifi-mode.conf"
    printf 'mode enforce\n02-00-00-00-00-01\ta\t-\t-\n' > "$T/nas/wifi-macs.txt"
    cp "$T/nas/wifi-macs.txt" "$T/original"
    w migrate
    cmp "$T/original" "$T/nas/wifi-macs.txt"
    has 02-00-00-00-00-01 a "" ""
    [ "$(cat "$M")" = WIFI_MAC_MODE=enforce ]
    cp "$L" "$T/before"
    run w migrate
    [ "$status" -ne 0 ]
    cmp "$T/before" "$L"
    cmp "$T/original" "$T/nas/wifi-macs.txt"
}

@test "NAS migrate:設定資料夾不吃 umask 時，產生的 wifi-mode.conf 和 CSV 權限是 600" {
    fake_nas
    L="$T/nas/wifi-macs.csv"
    M="$T/nas/wifi-mode.conf"
    printf 'mode enforce\n02-00-00-00-00-01\ta\t-\t-\n' > "$T/nas/wifi-macs.txt"
    setfacl -d -m u::rwx,g::rwx,o::rwx "$T/nas"
    w migrate
    [ "$(cat "$M")" = WIFI_MAC_MODE=enforce ]
    [ "$(stat -c %a "$M")" = 600 ]
    [ "$(stat -c %a "$L")" = 600 ]
}

prepare_mode() {
    fake_nas
    L="$T/nas/wifi-macs.csv"
    M="$T/nas/wifi-mode.conf"
    printf '\357\273\277MAC,名稱,使用者,類別\r\n' > "$L"
    printf 'WIFI_MAC_MODE=enforce\n' > "$M"
    cp "$L" "$T/before"
    cp "$M" "$T/old-mode"
}

@test "NAS mode 使用名單鎖，重啟失敗時還原兩檔" {
    prepare_mode
    mkdir "$T/nas/.wifi-macs.lock"
    run w mode report
    [ "$status" -ne 0 ]
    cmp "$T/old-mode" "$M"
    [ ! -e "$T/docker.log" ]
    rmdir "$T/nas/.wifi-macs.lock"
    touch "$T/restart.fail"
    run w mode report
    [ "$status" -ne 0 ]
    grep -qx 'restart wifi-radius' "$T/docker.log"
    cmp "$T/old-mode" "$M"
    cmp "$T/before" "$L"
}

@test "NAS mode 備份兩檔，重啟中斷後重試清除 pending" {
    prepare_mode
    touch "$T/restart.hup"
    run w mode report
    [ "$status" -ne 0 ]
    [ -f "$T/nas/.wifi-macs.pending" ]
    cmp "$T/old-mode" "$T/nas/backup/wifi-mode.conf."*
    cmp "$T/before" "$T/nas/backup/wifi-macs.csv."*
    : > "$T/docker.log"
    w mode report
    grep -qx 'restart wifi-radius' "$T/docker.log"
    [ ! -e "$T/nas/.wifi-macs.pending" ]
    [ "$(cat "$M")" = WIFI_MAC_MODE=report ]
    cmp "$T/before" "$L"
    run w list
    [ "$status" -eq 0 ]
    [[ "$output" == *report* ]]
}

restore_nas() {
    prepare_mode
    backup=wifi-macs.csv.20261230-101500.1234
    mode_backup=wifi-mode.conf.20261230-101500.1234
    mkdir "$T/nas/backup"
    cp "$L" "$T/nas/backup/$backup"
    printf '02-00-00-00-00-09,current,,\r\n' >> "$L"
    cp "$L" "$T/before"
    printf '02-00-00-00-00-01,old,member,網路孔\r\n' >> "$T/nas/backup/$backup"
    printf 'WIFI_MAC_MODE=report\n' > "$T/nas/backup/$mode_backup"
}

@test "restore:還原名單和 mode,備份現行名單並重啟" {
    restore_nas
    run w restore "$backup"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    cmp "$L" "$T/nas/backup/$backup"
    cmp "$M" "$T/nas/backup/$mode_backup"
    cmp "$T/old-mode" "$(find "$T/nas/backup" -name 'wifi-mode.conf.*' ! -name "$mode_backup")"
    cmp "$T/before" "$(find "$T/nas/backup" -name 'wifi-macs.csv.*' ! -name "$backup")"
    grep -qx 'restart wifi-radius' "$T/docker.log"
    grep -q '^logs' "$T/docker.log"
    grep -q '^inspect' "$T/docker.log"
    [ ! -e "$T/nas/.wifi-macs.pending" ]
}

@test "restore:enforce 還原成 report 時第二次 mv 失敗仍維持 enforce，重跑可完成" {
    restore_nas
    cat > "$T/bin/mv" <<SH
#!/bin/sh
case "\$3" in
    "$L"|"$M")
        [ ! -e "$T/moved" ] || exit 1
        touch "$T/moved"
        ;;
esac
exec /bin/mv "\$@"
SH
    chmod +x "$T/bin/mv"
    run w restore "$backup"
    [ "$status" -ne 0 ]
    cmp "$M" "$T/old-mode"
    cmp "$L" "$T/nas/backup/$backup"
    rm "$T/bin/mv"
    w restore "$backup"
    cmp "$L" "$T/nas/backup/$backup"
    cmp "$M" "$T/nas/backup/$mode_backup"
    [ ! -e "$T/nas/.wifi-macs.pending" ]
}

@test "restore:還原後同步 Notion" {
    restore_nas
    fake_notion
    run w restore "$backup"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(notion_page 02-00-00-00-00-01)" = "old|網路孔|02-00-00-00-00-01|member|Wi-Fi|True||False" ]
}

@test "restore:備份是 0 台時照樣還原(加 --allow-removed)" {
    restore_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n' > "$T/nas/backup/$backup"
    run w restore "$backup" --allow-removed
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    cmp "$L" "$T/nas/backup/$backup"
    grep -qx 'restart wifi-radius' "$T/docker.log"
}

@test "restore:備份是 0 台但現行名單有裝置時，沒加 --allow-removed 就停止" {
    restore_nas
    printf '\357\273\277MAC,名稱,使用者,類別\r\n' > "$T/nas/backup/$backup"
    cp "$L" "$T/before-run"
    run w restore "$backup"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--allow-removed"* ]]
    cmp "$L" "$T/before-run"
    ! grep -q '^restart' "$T/docker.log"
}

@test "restore:備份的模式檔是空的時移除模式檔" {
    restore_nas
    : > "$T/nas/backup/$mode_backup"
    run w restore "$backup"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    cmp "$L" "$T/nas/backup/$backup"
    [ ! -e "$M" ]
}

@test "restore:備份檔或 backup 資料夾其他人可寫、backup 是符號連結時停止，內容相同也不寫入" {
    restore_nas
    cp "$L" "$T/nas/backup/$backup"
    chmod 700 "$T/nas/backup"
    chmod 666 "$T/nas/backup/$backup"
    run w restore "$backup"
    [ "$status" -ne 0 ]
    [[ "$output" == *"讀不到 NAS 上的備份"* ]]
    chmod 600 "$T/nas/backup/$backup"
    chmod 777 "$T/nas/backup"
    run w restore "$backup"
    [ "$status" -ne 0 ]
    [[ "$output" == *"讀不到 NAS 上的備份"* ]]
    mv "$T/nas/backup" "$T/real-backup"
    chmod 700 "$T/real-backup"
    ln -s "$T/real-backup" "$T/nas/backup"
    run w restore "$backup"
    [ "$status" -ne 0 ]
    [[ "$output" == *"讀不到 NAS 上的備份"* ]]
    run w restore
    [ "$status" -ne 0 ]
    [[ "$output" != *"$backup"* ]]
    [[ "$output" == *"讀不到 NAS 上的備份"* ]]
    cmp "$L" "$T/before"
    [ ! -e "$T/docker.log" ]
}

@test "restore:現行名單格式壞掉時要 --allow-removed 才還原" {
    restore_nas
    printf '02-00-00-00-00-09,b,,\r\nzz,bad,,\r\n' >> "$L"
    cp "$L" "$T/before"
    run w restore "$backup"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--allow-removed"* ]]
    cmp "$L" "$T/before"
    [ ! -e "$T/docker.log" ]
    run w restore "$backup" --allow-removed
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    cmp "$L" "$T/nas/backup/$backup"
    grep -qx 'restart wifi-radius' "$T/docker.log"
}

@test "restore:沒給檔名時從新到舊列出備份，不寫、不重啟" {
    restore_nas
    older=wifi-macs.csv.20261229-101500.1234
    cp "$L" "$T/nas/backup/$older"
    cp "$M" "$T/nas/backup/wifi-mode.conf.${older#wifi-macs.csv.}"
    touch -d 2026-12-29 "$T/nas/backup/$older"
    touch -d 2026-12-30 "$T/nas/backup/$backup"
    run w restore
    [ "$status" -ne 0 ]
    [[ "$output" == *"$backup"*"$older"* ]]
    cmp "$L" "$T/before"
    [ ! -e "$T/docker.log" ]
}

@test "restore:檔名不合法、備份不存在或是符號連結時不寫、不重啟" {
    restore_nas
    for bad in "../$backup" "wifi-macs.csv.bad.1" "wifi-macs.csv.20261230-101500.x"; do
        cp "$T/nas/backup/$backup" "$T/nas/backup/$bad"
        run w restore "$bad"
        [ "$status" -ne 0 ]
        [[ "$output" == *"合法的備份檔名"* ]]
    done
    missing=wifi-macs.csv.20261230-101500.5678
    run w restore "$missing"
    [ "$status" -ne 0 ]
    [[ "$output" == *"讀不到 NAS 上的備份"* ]]
    cp "$T/nas/backup/$mode_backup" "$T/nas/backup/wifi-mode.conf.${missing#wifi-macs.csv.}"
    ln -s "$backup" "$T/nas/backup/$missing"
    run w restore "$missing"
    [ "$status" -ne 0 ]
    [[ "$output" == *"讀不到 NAS 上的備份"* ]]
    cmp "$L" "$T/before"
    [ ! -e "$T/docker.log" ]
}

@test "restore:備份與現行名單相同時仍重啟並確認 Ready" {
    restore_nas
    cp "$T/nas/backup/$backup" "$L"
    cp "$T/nas/backup/$mode_backup" "$M"
    run w restore "$backup"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    cmp "$L" "$T/nas/backup/$backup"
    grep -qx 'restart wifi-radius' "$T/docker.log"
    [[ "$output" == *"Ready to process requests"* ]]
}

@test "restore:重啟後沒有 Ready 時退回還原前的名單" {
    restore_nas
    touch "$T/break"
    run w restore "$backup"
    [ "$status" -ne 0 ]
    [[ "$output" == *"新的名單啟動失敗，已還原舊檔"* ]]
    cmp "$L" "$T/before"
    cmp "$M" "$T/old-mode"
    [ "$(grep -cx 'restart wifi-radius' "$T/docker.log")" = 2 ]
}

@test "restore:會移除超過 3 台時列出裝置，要 --allow-removed 才寫入" {
    restore_nas
    for i in 2 3 4; do printf '02-00-00-00-00-0%s,old%s,,\r\n' "$i" "$i" >> "$L"; done
    cp "$L" "$T/before"
    run w restore "$backup"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--allow-removed"* ]]
    for i in 2 3 4 9; do [[ "$output" == *"02-00-00-00-00-0$i"* ]]; done
    cmp "$L" "$T/before"
    [ ! -e "$T/docker.log" ]
    w restore "$backup" --allow-removed
    cmp "$L" "$T/nas/backup/$backup"
}

@test "restore:不能和 --file 一起用" {
    restore_nas
    cp "$L" "$T/local"
    run w restore "$backup" --file "$T/local"
    [ "$status" -ne 0 ]
    [[ "$output" == *--file* ]]
    cmp "$L" "$T/before"
    cmp "$T/local" "$T/before"
    [ ! -e "$T/docker.log" ]
}

@test "--help 列出 restore" {
    run w --help
    [ "$status" -eq 0 ]
    [[ "$output" == *restore* ]]
}
