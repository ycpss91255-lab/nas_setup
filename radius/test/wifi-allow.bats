#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"
    L="$T/wifi-macs.txt"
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
macs() { grep -v -e '^#' -e '^mode ' -e '^$' "$L" | cut -f1 | cut -d' ' -f1; }
has() { grep -qxF "$(printf '%s\t%s\t%s\t%s' "$@")" "$L"; }

@test "--help 是中文，列出所有指令" {
    run w --help
    [ "$status" -eq 0 ]
    for c in list add remove mode sync-to-notion import-csv --nas --file --category; do [[ "$output" == *"$c"* ]]; done
    [[ "$output" == *"白名單"* ]]
    [[ "$output" == *"密碼"* ]]
}

@test "沒有 --file、--nas,設定檔也沒有 NAS 時停止" {
    run w list
    [ "$status" -ne 0 ]
    [[ "$output" == *"--nas"* ]]
    [[ "$output" == *"$WIFI_ALLOW_CONF"* ]]
}

@test "add:各種寫法的 MAC 統一成大寫加減號，用 tab 分隔，重複 add 不會多一行" {
    w add --file "$L" aa:bb:cc:dd:ee:01 筆電
    w add --file "$L" AA-BB-CC-DD-EE-01 筆電
    w add --file "$L" aabb.ccdd.ee02 手機 member
    [ "$(macs | tr '\n' ' ')" = "AA-BB-CC-DD-EE-01 AA-BB-CC-DD-EE-02 " ]
    has AA-BB-CC-DD-EE-01 筆電 - 個人裝置
    has AA-BB-CC-DD-EE-02 手機 member 個人裝置
    run w list --file "$L"
    [[ "$output" == *"AA-BB-CC-DD-EE-02"*"手機"*"member"*"個人裝置"* ]]
}

@test "add:使用者可以不給，只是紀錄;MAC 在名單就能連線" {
    w add --file "$L" 02:00:00:00:00:01 印表機
    has 02-00-00-00-00-01 印表機 - 個人裝置
    run w --help
    [[ "$output" == *"使用者只是紀錄"* ]]
}

@test "add:名稱可以有空白，tab 和控制字元換成空白" {
    w add --file "$L" 02:00:00:00:00:01 "ws-a 工作站 內建 Wi-Fi" usera
    has 02-00-00-00-00-01 "ws-a 工作站 內建 Wi-Fi" usera 個人裝置
    w add --file "$L" 02:00:00:00:00:02 "$(printf 'a\tb\nc')"
    has 02-00-00-00-00-02 "a b c" - 個人裝置
    w add --file "$L" 02:00:00:00:00:03 ""
    has 02-00-00-00-00-03 - - 個人裝置
}

@test "add:--category 只能是個人裝置或網路孔，重新 add 沒給類別時沿用原本的" {
    w add --file "$L" 02:00:00:00:00:01 a --category 網路孔
    has 02-00-00-00-00-01 a - 網路孔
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

@test "mode 切換 report / enforce,預設 enforce" {
    w add --file "$L" 02:00:00:00:00:01 a
    run w list --file "$L"
    [[ "$output" == *"enforce"* ]]
    w mode --file "$L" report
    grep -qx 'mode report' "$L"
    w mode --file "$L" report
    [ "$(grep -c '^mode ' "$L")" = 1 ]
    w mode --file "$L" enforce
    grep -qx 'mode enforce' "$L"
    run w mode --file "$L" off
    [ "$status" -ne 0 ]
}

@test "舊格式(空白分隔)讀得懂，下次寫入換成 tab 格式，類別寫 -" {
    printf 'mode report\n02-00-00-00-00-01 a member\n02-00-00-00-00-02 b\n' > "$L"
    w add --file "$L" 02:00:00:00:00:03 c
    has 02-00-00-00-00-01 a member -
    has 02-00-00-00-00-02 b - -
    has 02-00-00-00-00-03 c - 個人裝置
    grep -qx 'mode report' "$L"
}

@test "白名單檔裡同一個 MAC 寫兩行時停止" {
    printf 'mode enforce\n02-00-00-00-00-01 a member\n02:00:00:00:00:01\tb\t-\t-\n' > "$L"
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
    has 02-00-00-00-00-0A "nuc-a wlan0" - 網路孔
    has 02-00-00-00-00-0B phone-b userb 個人裝置
    has 02-00-00-00-00-0C "laptop c" - 個人裝置
}

@test "import-csv 保留 mode,再跑一次檔案不變" {
    w mode --file "$L" report
    w import-csv --file "$L" --csv "$F/export.csv"
    cp "$L" "$T/before"
    run w import-csv --file "$L" --csv "$F/export.csv"
    [ "$status" -eq 0 ]
    cmp "$L" "$T/before"
    grep -qx 'mode report' "$L"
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
    printf 'mode report\n02-00-00-00-00-09 old\n' > "$T/nas/wifi-macs.txt"
    run w add 02:00:00:00:00:01 a member
    [ "$status" -eq 0 ]
    grep -qx 'mode report' "$T/nas/wifi-macs.txt"
    grep -qxF "$(printf '02-00-00-00-00-09\told\t-\t-')" "$T/nas/wifi-macs.txt"
    grep -qxF "$(printf '02-00-00-00-00-01\ta\tmember\t個人裝置')" "$T/nas/wifi-macs.txt"
    ls "$T/nas/backup/" | grep -q '^wifi-macs.txt.'
    grep -qx 'restart wifi-radius' "$T/docker.log"
    grep -q 'BatchMode=yes' "$T/ssh.log"
    [[ "$output" == *"Notion 未同步"* ]]
    [ ! -e "$HOME/wifi-macs.txt" ]
}

@test "NAS:list 只讀不寫、不重啟" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-09 old\n' > "$T/nas/wifi-macs.txt"
    cp "$T/nas/wifi-macs.txt" "$T/before"
    run w list
    [ "$status" -eq 0 ]
    [[ "$output" == *"02-00-00-00-00-09"*"old"* ]]
    cmp "$T/nas/wifi-macs.txt" "$T/before"
    [ ! -e "$T/docker.log" ]
}

@test "NAS:讀不到名單(連不上或檔案不存在)時停止，不會寫出只剩一台的名單" {
    fake_nas
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    [ ! -e "$T/nas/wifi-macs.txt" ]
    printf 'mode enforce\n02-00-00-00-00-09 old\n' > "$T/nas/wifi-macs.txt"
    cp "$T/nas/wifi-macs.txt" "$T/before"
    touch "$T/ssh.fail"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    cmp "$T/nas/wifi-macs.txt" "$T/before"
}

@test "NAS:讀取之後名單被別人改過時停止，不覆蓋" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-09 old\n' > "$T/nas/wifi-macs.txt"
    printf 'printf "02-00-00-00-00-08 other\\n" >> "%s/nas/wifi-macs.txt"\n' "$T" > "$T/ssh.before.2"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    [[ "$output" == *"改過"* ]]
    grep -q '02-00-00-00-00-08 other' "$T/nas/wifi-macs.txt"
    ! grep -q '02-00-00-00-00-01' "$T/nas/wifi-macs.txt"
    [ ! -e "$T/docker.log" ]
}

@test "NAS:內容相同時不寫、不重啟" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-01\ta\t-\t個人裝置\n' > "$T/nas/wifi-macs.txt"
    run w add 02:00:00:00:00:01 a
    [ "$status" -eq 0 ]
    [ ! -e "$T/docker.log" ]
    [ ! -e "$T/nas/backup" ]
}

@test "NAS:重啟後沒有正常啟動時還原舊檔再重啟，回傳失敗" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-09 old\n' > "$T/nas/wifi-macs.txt"
    cp "$T/nas/wifi-macs.txt" "$T/old"
    touch "$T/break"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    [[ "$output" == *"還原"* ]]
    cmp "$T/nas/wifi-macs.txt" "$T/old"
    [ "$(grep -c '^restart' "$T/docker.log")" = 2 ]
}

@test "--nas 和 --dir 可以蓋過設定檔" {
    fake_nas
    mkdir -p "$T/nas2"
    printf 'mode enforce\n' > "$T/nas2/wifi-macs.txt"
    w add 02:00:00:00:00:01 a --nas nas --dir "$T/nas2"
    grep -q '02-00-00-00-00-01' "$T/nas2/wifi-macs.txt"
    [ ! -e "$T/nas/wifi-macs.txt" ]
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
    printf 'mode enforce\n02-00-00-00-00-0A\tnuc-a_wlan0\t-\t-\n02-00-00-00-00-0B\tphone-b\tuserb\t個人裝置\n02-00-00-00-00-0C\t筆電 新\tusera\t個人裝置\n' > "$T/nas/wifi-macs.txt"
    fake_notion
    run w sync-to-notion
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(notion_page p-nic)" = "nuc-a_wlan0|網路孔|02:00:00:00:00:0a||Wi-Fi|True|keep|False" ]
    [ "$(notion_page p-phone)" = "phone-b|個人裝置|02-00-00-00-00-0b|userb|Wi-Fi|True|keep|False" ]
    [ "$(notion_page p-laptop)" = "筆電 新|個人裝置|02:00:00:00:00:0c|usera|Wi-Fi|True|keep|False" ]
    [ "$(notion_page p-eth)" = "nuc-a eth0|網路孔|02:00:00:00:00:0e||Ethernet|False|keep|False" ]
    [ "$(notion_page p-host)" = "host-a|設備||||False|keep|False" ]
    ! grep -q '"/v1/pages"' "$T/notion.log"
    grep -q '"version": "2025-09-03"' "$T/notion.log"
}

@test "sync-to-notion:不在 Notion 的裝置新增一列(Wi-Fi、勾選),不在名單的取消勾選、不刪除" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-0B\tphone-b\tuserb\t個人裝置\n02-00-00-00-00-F1\tws-a 工作站 內建 Wi-Fi\tusera\t個人裝置\n02-00-00-00-00-F2\t印表機\t-\t-\n' > "$T/nas/wifi-macs.txt"
    fake_notion
    w sync-to-notion
    [ "$(notion_page 02-00-00-00-00-F1)" = "ws-a 工作站 內建 Wi-Fi|個人裝置|02-00-00-00-00-F1|usera|Wi-Fi|True||False" ]
    [ "$(notion_page 02-00-00-00-00-F2)" = "印表機|個人裝置|02-00-00-00-00-F2||Wi-Fi|True||False" ]
    [ "$(notion_page p-nic)" = "nuc-a_wlan0|網路孔|02:00:00:00:00:0a||Wi-Fi|False|keep|False" ]
    ! grep -q '"in_trash": true' "$T/notion.log"
}

@test "sync-to-notion:第二次同步沒有任何寫入;遇到 429 會等一下再試" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-0B\tphone-b\tuserb\t個人裝置\n02-00-00-00-00-F1\tnew\tusera\t個人裝置\n' > "$T/nas/wifi-macs.txt"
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
    printf 'mode enforce\n02-00-00-00-00-0E\tx\tusera\t個人裝置\n' > "$T/nas/wifi-macs.txt"
    fake_notion
    run w sync-to-notion
    [ "$status" -ne 0 ]
    [[ "$output" == *"02-00-00-00-00-0E"*"Ethernet"* ]]
    [ "$(notion_page p-eth)" = "nuc-a eth0|網路孔|02:00:00:00:00:0e||Ethernet|False|keep|False" ]
}

@test "sync-to-notion:送出的內容沒有密碼，token 不在命令列" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-F1\tnew\tusera\t個人裝置\n' > "$T/nas/wifi-macs.txt"
    fake_notion
    w sync-to-notion
    ! grep -iE 'password|passwd|密碼' "$T/notion.log"
    ! grep -q fake-token "$T/ssh.log"
}

@test "add 改完 NAS 後自動同步 Notion;Notion 失敗時 NAS 仍算成功但提示要重跑" {
    fake_nas
    printf 'mode enforce\n' > "$T/nas/wifi-macs.txt"
    fake_notion
    run w add 02:00:00:00:00:f1 new usera
    [ "$status" -eq 0 ]
    [ "$(notion_page 02-00-00-00-00-F1)" = "new|個人裝置|02-00-00-00-00-F1|usera|Wi-Fi|True||False" ]
    kill "$(cat "$T/notion.pid")"
    rm "$T/notion.pid"
    run w add 02:00:00:00:00:f2 other
    [ "$status" -eq 0 ]
    grep -q '02-00-00-00-00-F2' "$T/nas/wifi-macs.txt"
    [[ "$output" == *"Notion 未同步"*"sync-to-notion"* ]]
}

@test "sync-to-notion:token 檔權限太寬或 Notion 沒有「Wi-Fi 白名單」欄時停止" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-F1\tnew\tusera\t個人裝置\n' > "$T/nas/wifi-macs.txt"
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
    has 02-00-00-00-00-01 b - 個人裝置
}

@test "NAS:docker 只從 PATH 或 Container Station 套件設定找，不搜尋共用資料夾" {
    fake_nas
    unset WIFI_ALLOW_DOCKER
    mv "$T/bin/docker" "$T/docker.real"
    printf 'mode enforce\n02-00-00-00-00-09\told\t-\t-\n' > "$T/nas/wifi-macs.txt"
    cp "$T/nas/wifi-macs.txt" "$T/before"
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
    cmp "$T/nas/wifi-macs.txt" "$T/before"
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
    printf 'mode enforce\n' > "$T/nas/wifi-macs.txt"
    run w add 02:00:00:00:00:01 a
    [ "$status" -eq 0 ]
    grep -q '02-00-00-00-00-01' "$T/nas/wifi-macs.txt"
    grep -qx 'restart wifi-radius' "$T/docker.log"
    cp "$T/nas/wifi-macs.txt" "$T/before"
    chmod 777 "$T/qpkg/container-station/bin"
    run w add 02:00:00:00:00:02 b
    [ "$status" -ne 0 ]
    cmp "$T/nas/wifi-macs.txt" "$T/before"
}

@test "NAS:寫入不跟隨預先放好的符號連結，備份檔權限 600" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-09\told\t-\t-\n' > "$T/nas/wifi-macs.txt"
    chmod 644 "$T/nas/wifi-macs.txt"
    printf 'victim\n' > "$T/victim"
    chmod 644 "$T/victim"
    ln -s "$T/victim" "$T/nas/.wifi-macs.txt.new"
    run w add 02:00:00:00:00:01 a
    [ "$status" -eq 0 ]
    [ "$(cat "$T/victim")" = victim ]
    [ "$(stat -c %a "$T/victim")" = 644 ]
    grep -q '02-00-00-00-00-01' "$T/nas/wifi-macs.txt"
    [ "$(stat -c %a "$T/nas/wifi-macs.txt")" = 600 ]
    for b in "$T/nas/backup/"*; do [ "$(stat -c %a "$b")" = 600 ]; done
    [ "$(stat -c %a "$T/nas/backup")" = 700 ]
}

@test "NAS:backup 是符號連結、設定資料夾其他人可寫時停止，不寫入" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-09\told\t-\t-\n' > "$T/nas/wifi-macs.txt"
    cp "$T/nas/wifi-macs.txt" "$T/before"
    mkdir "$T/elsewhere"
    ln -s "$T/elsewhere" "$T/nas/backup"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    [ -z "$(ls -A "$T/elsewhere")" ]
    cmp "$T/nas/wifi-macs.txt" "$T/before"
    rm "$T/nas/backup"
    chmod 777 "$T/nas"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    [[ "$output" == *"$T/nas"* ]]
    cmp "$T/nas/wifi-macs.txt" "$T/before"
    [ ! -e "$T/docker.log" ]
}

@test "NAS:另一個修改還在進行(重啟中)時停止，不會被對方的還原蓋掉" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-09\told\t-\t-\n' > "$T/nas/wifi-macs.txt"
    cp "$T/nas/wifi-macs.txt" "$T/old"
    printf 'bash %s add 02:00:00:00:00:02 b > %s/b.out 2>&1; echo $? > %s/b.status; : > %s/broken\n' "$S" "$T" "$T" "$T" > "$T/hook"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    [ "$(cat "$T/b.status")" -ne 0 ]
    grep -q '正在進行' "$T/b.out"
    cmp "$T/nas/wifi-macs.txt" "$T/old"
}

@test "NAS:傳送新名單時中斷(只收到一部分)時不寫入" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-09\told\t-\t-\n02-00-00-00-00-08\told2\t-\t-\n' > "$T/nas/wifi-macs.txt"
    cp "$T/nas/wifi-macs.txt" "$T/before"
    touch "$T/ssh.truncate.2"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    cmp "$T/nas/wifi-macs.txt" "$T/before"
    [ ! -e "$T/docker.log" ]
}

@test "NAS:docker restart 失敗時不算成功，還原舊檔" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-09\told\t-\t-\n' > "$T/nas/wifi-macs.txt"
    cp "$T/nas/wifi-macs.txt" "$T/old"
    touch "$T/restart.fail"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    [[ "$output" == *"還原"* ]]
    cmp "$T/nas/wifi-macs.txt" "$T/old"
}

@test "NAS:restart 回成功但容器沒有重新啟動(只有舊的 Ready 紀錄)時不算成功" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-09\told\t-\t-\n' > "$T/nas/wifi-macs.txt"
    cp "$T/nas/wifi-macs.txt" "$T/old"
    touch "$T/norestart"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    cmp "$T/nas/wifi-macs.txt" "$T/old"
}

@test "NAS:寫入後、確認重啟前中斷，重跑同一個指令會重新啟動並完成" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-09\told\t-\t-\n' > "$T/nas/wifi-macs.txt"
    touch "$T/restart.hup"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    grep -q '02-00-00-00-00-01' "$T/nas/wifi-macs.txt"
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
    printf 'mode enforce\n02-00-00-00-00-0B\tphone-b\tuserb\t個人裝置\n' > "$T/nas/wifi-macs.txt"
    fake_notion
    run w sync-to-notion --file "$T/missing.txt"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--file"* ]]
    [ "$(writes)" = 0 ]
    [ "$(notion_page p-phone)" = "phone-b|個人裝置|02-00-00-00-00-0b|olduser|Wi-Fi|True|keep|False" ]
}

@test "sync-to-notion:要送出的名單不完整時不寫 Notion" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-0B\tphone-b\tuserb\t個人裝置\n02-00-00-00-00-0A\tnuc-a_wlan0\t-\t-\n' > "$T/nas/wifi-macs.txt"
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
    printf 'mode enforce\n02-00-00-00-00-0E\tx\tusera\t個人裝置\n' > "$T/nas/wifi-macs.txt"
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
    printf 'mode enforce\n02-00-00-00-00-0B\tphone-b\tuserb\t個人裝置\n' > "$T/nas/wifi-macs.txt"
    fake_notion
    printf 'printf "02-00-00-00-00-F1\\tnew\\tusera\\t個人裝置\\n" >> "%s/nas/wifi-macs.txt"\n' "$T" > "$T/ssh.before.1"
    run w sync-to-notion
    [ "$status" -eq 0 ]
    [ "$(notion_page 02-00-00-00-00-F1)" = "new|個人裝置|02-00-00-00-00-F1|usera|Wi-Fi|True||False" ]
    : > "$T/notion.log"
    rm -f "$T/ssh.count" "$T/ssh.before.1"
    printf 'mode enforce\n' > "$T/nas/wifi-macs.txt"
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

@test "名單檔用 tab 分隔的行有空欄(連續 tab、開頭或結尾 tab)時停止;mode 行用 tab 分隔也讀得懂" {
    for bad in '02-00-00-00-00-01\t\tusera\t-' '02-00-00-00-00-01\ta\tusera\t' '\t02-00-00-00-00-01\ta\t-\t-'; do
        printf "mode enforce\\n$bad\\n" > "$L"
        run w list --file "$L"
        [ "$status" -ne 0 ]
        [[ "$output" == *"第 2 行"* ]]
        [[ "$output" == *"-"* ]]
    done
    printf 'mode\treport\n02-00-00-00-00-01\ta\t-\t-\n' > "$L"
    run w list --file "$L"
    [ "$status" -eq 0 ]
    [[ "$output" == *"report"* ]]
}

@test "sync-to-notion:Retry-After 不是秒數(日期或負數)時照樣等一下再試" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-0B\tphone-b\tuserb\t個人裝置\n' > "$T/nas/wifi-macs.txt"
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
    printf 'mode enforce\n02-00-00-00-00-09\told\t-\t-\n' > "$T/nas/wifi-macs.txt"
    cp "$T/nas/wifi-macs.txt" "$T/before"
    chgrp 100 "$T/nas"
    chmod 770 "$T/nas"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    cmp "$T/nas/wifi-macs.txt" "$T/before"
    chmod 700 "$T/nas"
    chmod 666 "$T/nas/wifi-macs.txt"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    [[ "$output" == *"wifi-macs.txt"* ]]
    cmp "$T/nas/wifi-macs.txt" "$T/before"
    chmod 600 "$T/nas/wifi-macs.txt"
    mkdir "$T/nas/backup"
    chown 1234 "$T/nas/backup"
    chmod 755 "$T/nas/backup"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    [ "$(stat -c %a "$T/nas/backup")" = 755 ]
    cmp "$T/nas/wifi-macs.txt" "$T/before"
    [ ! -e "$T/docker.log" ]
}

@test "sync-to-notion:讀名單時有人正在修改(還沒確認套用)就不讀，等候逾時停止" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-0B\tphone-b\tuserb\t個人裝置\n' > "$T/nas/wifi-macs.txt"
    fake_notion
    printf 'mkdir "%s/nas/.wifi-macs.lock"; printf "02-00-00-00-00-F1\\tunconfirmed\\t-\\t-\\n" >> "%s/nas/wifi-macs.txt"\n' "$T" "$T" > "$T/ssh.before.1"
    WIFI_ALLOW_LOCK_WAIT=1 run w sync-to-notion
    [ "$status" -ne 0 ]
    [ "$(writes)" = 0 ]
    [ ! -d "$T/nas/.wifi-notion.lock" ]
}

@test "sync-to-notion:NAS 名單是空的但 Notion 有勾選、或要取消勾選超過 3 列時停止，加 --allow-removed 才取消" {
    fake_nas
    printf 'mode enforce\n' > "$T/nas/wifi-macs.txt"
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
    printf 'mode enforce\n02-00-00-00-00-09\told\t-\t-\n' > "$T/nas/wifi-macs.txt"
    cp "$T/nas/wifi-macs.txt" "$T/before"
    mkdir -m 700 "$T/nas/backup"
    printf 'mode enforce\n02-00-00-00-00-EE\tevil\t-\t-\n' > "$T/evil"
    ln -s "$T/evil" "$T/nas/backup/wifi-macs.txt.20260101-000000.1"
    printf '%s\n' "$T/nas/backup/wifi-macs.txt.20260101-000000.1" > "$T/nas/.wifi-macs.pending"
    chmod 600 "$T/nas/.wifi-macs.pending"
    touch "$T/break"
    run w add 02:00:00:00:00:01 a
    [ "$status" -ne 0 ]
    ! grep -q 'evil' "$T/nas/wifi-macs.txt"
    cmp "$T/nas/wifi-macs.txt" "$T/before"
}

@test "add:取得同步鎖的連線立刻斷掉時仍提示 Notion 未同步" {
    fake_nas
    printf 'mode enforce\n' > "$T/nas/wifi-macs.txt"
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
    printf 'mode enforce\n02-00-00-00-00-0B\tphone-b\tuserb\t個人裝置\n' > "$T/nas/sub/wifi-macs.txt"
    fake_notion
    printf 'rm -rf "%s/nas/sub"\n' "$T" > "$T/ssh.before.1"
    WIFI_ALLOW_LOCK_WAIT=5 run w sync-to-notion --dir "$T/nas/sub"
    [ "$status" -ne 0 ]
    [[ "$output" != *"正在進行"* ]]
    [ "$(writes)" = 0 ]
}

@test "sync-to-notion:開始前就有人在修改時等修改完成再同步，不改 NAS、不重啟" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-0B\tphone-b\tuserb\t個人裝置\n' > "$T/nas/wifi-macs.txt"
    cp "$T/nas/wifi-macs.txt" "$T/before"
    fake_notion
    mkdir "$T/nas/.wifi-macs.lock"
    (sleep 1; rmdir "$T/nas/.wifi-macs.lock") 3>&- &
    unlock=$!
    WIFI_ALLOW_LOCK_WAIT=10 run w sync-to-notion
    wait "$unlock"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(notion_page p-phone)" = "phone-b|個人裝置|02-00-00-00-00-0b|userb|Wi-Fi|True|keep|False" ]
    cmp "$T/nas/wifi-macs.txt" "$T/before"
    [ ! -e "$T/docker.log" ]
}

@test "sync-to-notion:有還沒確認套用的修改時停止，不改 NAS、不重啟、不寫 Notion" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-0B\tphone-b\tuserb\t個人裝置\n' > "$T/nas/wifi-macs.txt"
    cp "$T/nas/wifi-macs.txt" "$T/before"
    mkdir -m 700 "$T/nas/backup"
    cp "$T/before" "$T/nas/backup/wifi-macs.txt.20260101-000000.1"
    chmod 600 "$T/nas/backup/wifi-macs.txt.20260101-000000.1"
    printf 'wifi-macs.txt.20260101-000000.1\n' > "$T/nas/.wifi-macs.pending"
    chmod 600 "$T/nas/.wifi-macs.pending"
    fake_notion
    run w sync-to-notion
    [ "$status" -ne 0 ]
    [[ "$output" == *"還沒確認套用"* ]]
    [ ! -e "$T/docker.log" ]
    cmp "$T/nas/wifi-macs.txt" "$T/before"
    [ "$(writes)" = 0 ]
}

@test "NAS:已存在的 backup 先檢查，不改它的權限;root 擁有、群組 0 可寫可以用;其他人可寫時停止" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-09\told\t-\t-\n' > "$T/nas/wifi-macs.txt"
    mkdir "$T/nas/backup"
    chgrp 0 "$T/nas/backup"
    chmod 770 "$T/nas/backup"
    run w add 02:00:00:00:00:01 a
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$T/nas/backup")" = 770 ]
    cp "$T/nas/wifi-macs.txt" "$T/before"
    chmod 777 "$T/nas/backup"
    run w add 02:00:00:00:00:02 b
    [ "$status" -ne 0 ]
    [ "$(stat -c %a "$T/nas/backup")" = 777 ]
    cmp "$T/nas/wifi-macs.txt" "$T/before"
}

@test "sync-to-notion:NAS 上讀不到名單時說明原因" {
    fake_nas
    mkdir "$T/nas/wifi-macs.txt"
    fake_notion
    run w sync-to-notion
    [ "$status" -ne 0 ]
    [[ "$output" == *"同步失敗"*"讀不到"* ]]
    [ "$(writes)" = 0 ]
}

@test "sync-to-notion:NAS 上的名單檔或資料夾其他人可寫時停止，不寫 Notion" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-0B\tphone-b\tuserb\t個人裝置\n' > "$T/nas/wifi-macs.txt"
    fake_notion
    chmod 666 "$T/nas/wifi-macs.txt"
    run w sync-to-notion
    [ "$status" -ne 0 ]
    [[ "$output" == *"wifi-macs.txt"* ]]
    [ "$(writes)" = 0 ]
    chmod 600 "$T/nas/wifi-macs.txt"
    chmod 777 "$T/nas"
    run w sync-to-notion
    [ "$status" -ne 0 ]
    [ "$(writes)" = 0 ]
}

@test "sync-to-notion:名單傳到一半斷線(含只差 1 byte)時停止並說明，不會卡住" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-0B\tphone-b\tuserb\t個人裝置\n' > "$T/nas/wifi-macs.txt"
    fake_notion
    len="$(wc -c < "$T/nas/wifi-macs.txt")"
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
    printf 'mode enforce\n02-00-00-00-00-0B\tphone-b\tuserb\t個人裝置\n' > "$T/nas/wifi-macs.txt"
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
    printf 'mode enforce\n' > "$T/nas/wifi-macs.txt"
    w list
    grep -q 'ServerAliveInterval=10' "$T/ssh.log"
    grep -q 'ServerAliveCountMax=3' "$T/ssh.log"
}

restore_nas() {
    fake_nas
    L="$T/nas/wifi-macs.txt"
    backup=wifi-macs.txt.20261230-101500.1234
    mkdir "$T/nas/backup"
    printf 'mode enforce\n02-00-00-00-00-09\tcurrent\t-\t-\n' > "$L"
    cp "$L" "$T/before"
    printf 'mode report\n02-00-00-00-00-01\told\tmember\t網路孔\n' > "$T/nas/backup/$backup"
}

@test "restore:還原名單和 mode,備份現行名單並重啟" {
    restore_nas
    run w restore "$backup"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    cmp "$L" "$T/nas/backup/$backup"
    cmp "$T/before" "$(find "$T/nas/backup" -name 'wifi-macs.txt.*' ! -name "$backup")"
    grep -qx 'restart wifi-radius' "$T/docker.log"
    grep -q '^logs' "$T/docker.log"
    grep -q '^inspect' "$T/docker.log"
    [ ! -e "$T/nas/.wifi-macs.pending" ]
}

@test "restore:還原後同步 Notion" {
    restore_nas
    fake_notion
    run w restore "$backup"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(notion_page 02-00-00-00-00-01)" = "old|網路孔|02-00-00-00-00-01|member|Wi-Fi|True||False" ]
}

@test "restore:備份是 0 台時停止，不寫、不重啟" {
    restore_nas
    printf 'mode report\n' > "$T/nas/backup/$backup"
    run w restore "$backup"
    [ "$status" -ne 0 ]
    [[ "$output" == *"0 台"* ]]
    cmp "$L" "$T/before"
    [ ! -e "$T/docker.log" ]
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
    printf 'mode enforce\n02-00-00-00-00-09 a\n02-00-00-00-00-09 b\nzz bad\n' > "$L"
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
    older=wifi-macs.txt.20261229-101500.1234
    cp "$L" "$T/nas/backup/$older"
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
    for bad in "../$backup" "wifi-macs.txt.bad.1" "wifi-macs.txt.20261230-101500.x"; do
        cp "$T/nas/backup/$backup" "$T/nas/backup/$bad"
        run w restore "$bad"
        [ "$status" -ne 0 ]
        [[ "$output" == *"合法的備份檔名"* ]]
    done
    missing=wifi-macs.txt.20261230-101500.5678
    run w restore "$missing"
    [ "$status" -ne 0 ]
    [[ "$output" == *"讀不到 NAS 上的備份"* ]]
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
    [ "$(grep -cx 'restart wifi-radius' "$T/docker.log")" = 2 ]
}

@test "restore:會移除超過 3 台時列出裝置，要 --allow-removed 才寫入" {
    restore_nas
    for i in 2 3 4; do printf '02-00-00-00-00-0%s old%s\n' "$i" "$i" >> "$L"; done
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
