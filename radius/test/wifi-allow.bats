#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"
    L="$T/wifi-macs.txt"
    S=/repo/radius/wifi-allow.sh
    F=/repo/radius/test/wifi-allow
}

teardown() { rm -rf "$T"; }

w() { bash "$S" "$@"; }
macs() { grep -v -e '^#' -e '^mode ' -e '^$' "$L" | cut -d' ' -f1; }

@test "--help 是中文，列出所有指令" {
    run w --help
    [ "$status" -eq 0 ]
    for c in list add remove sync-from-csv mode --file --nas; do [[ "$output" == *"$c"* ]]; done
    [[ "$output" == *"白名單"* ]]
}

@test "沒有給 --file 時停止" {
    run w list
    [ "$status" -ne 0 ]
    [[ "$output" == *"--file"* ]]
}

@test "add 把各種寫法的 MAC 統一成大寫加減號，重複 add 不會多一行" {
    w add --file "$L" aa:bb:cc:dd:ee:01 筆電
    w add --file "$L" AA-BB-CC-DD-EE-01 筆電
    w add --file "$L" aabb.ccdd.ee02 手機
    [ "$(macs | tr '\n' ' ')" = "AA-BB-CC-DD-EE-01 AA-BB-CC-DD-EE-02 " ]
    run w list --file "$L"
    [[ "$output" == *"AA-BB-CC-DD-EE-01 筆電"* ]]
}

@test "add 不合法的 MAC 時停止，檔案不變" {
    w add --file "$L" 02:00:00:00:00:01 a
    cp "$L" "$T/before"
    for bad in 02:00:00:00:00 02:00:00:00:00:0g DEFAULT '02:00:00:00:00:01 x'; do
        run w add --file "$L" "$bad" b
        [ "$status" -ne 0 ]
    done
    cmp "$L" "$T/before"
}

@test "名稱裡的空白、#、控制字元換成底線" {
    w add --file "$L" 02:00:00:00:00:01 "$(printf 'a b#c\td')"
    grep -qx '02-00-00-00-00-01 a_b_c_d' "$L"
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

@test "sync-from-csv:只收 Wi-Fi 的列，跳過沒有 MAC 的列，BOM、逗號、引號、各種 MAC 寫法都能讀" {
    w sync-from-csv --file "$L" --csv "$F/export.csv"
    [ "$(macs | sort | tr '\n' ' ')" = "02-00-00-00-00-0A 02-00-00-00-00-0B 02-00-00-00-00-0C " ]
    grep -qx '02-00-00-00-00-0C laptop_c' "$L"
}

@test "sync-from-csv 保留 mode,再跑一次檔案不變" {
    w mode --file "$L" report
    w sync-from-csv --file "$L" --csv "$F/export.csv"
    cp "$L" "$T/before"
    run w sync-from-csv --file "$L" --csv "$F/export.csv"
    [ "$status" -eq 0 ]
    cmp "$L" "$T/before"
    grep -qx 'mode report' "$L"
}

@test "sync-from-csv:有密碼類欄位時停止，檔案不變" {
    w add --file "$L" 02:00:00:00:00:01 a
    cp "$L" "$T/before"
    run w sync-from-csv --file "$L" --csv "$F/password.csv"
    [ "$status" -ne 0 ]
    [[ "$output" == *"密碼"* ]]
    cmp "$L" "$T/before"
}

@test "sync-from-csv:MAC 不合法或沒有 MAC 欄時停止" {
    run w sync-from-csv --file "$L" --csv "$F/bad-mac.csv"
    [ "$status" -ne 0 ]
    [[ "$output" == *"bad"* ]]
    run w sync-from-csv --file "$L" --csv "$F/no-mac-col.csv"
    [ "$status" -ne 0 ]
    [[ "$output" == *"MAC"* ]]
}

@test "sync-from-csv:會移除超過 3 筆時要 --allow-removed" {
    for i in 1 2 3 4; do w add --file "$L" "02:00:00:00:01:0$i" "old$i"; done
    cp "$L" "$T/before"
    run w sync-from-csv --file "$L" --csv "$F/export.csv"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--allow-removed"* ]]
    [[ "$output" == *"02-00-00-00-01-04"* ]]
    cmp "$L" "$T/before"
    w sync-from-csv --file "$L" --csv "$F/export.csv" --allow-removed
    [ "$(macs | wc -l)" = 3 ]
}

@test "sync-from-csv:移除 3 筆以內直接套用並列出" {
    for i in 1 2 3; do w add --file "$L" "02:00:00:00:01:0$i" "old$i"; done
    run w sync-from-csv --file "$L" --csv "$F/export.csv"
    [ "$status" -eq 0 ]
    [[ "$output" == *"移除"*"02-00-00-00-01-03"* ]]
}

fake_nas() {
    mkdir -p "$T/bin" "$T/nas"
    cat > "$T/bin/ssh" <<SH
#!/bin/sh
[ "\$1" != -n ] || shift
[ "\$1" != -- ] || shift
shift
cd "$T/nas" && exec sh -c "\$*"
SH
    cat > "$T/bin/docker" <<SH
#!/bin/sh
echo "\$*" >> "$T/docker.log"
case "\$1" in
    restart) [ ! -f "$T/break" ] || : > "$T/broken"; exit 0 ;;
    logs) [ -f "$T/broken" ] && echo "缺少白名單" || echo "Ready to process requests" ;;
    inspect) [ -f "$T/broken" ] && echo exited || echo running ;;
esac
SH
    chmod +x "$T/bin/ssh" "$T/bin/docker"
    export PATH="$T/bin:$PATH" WIFI_ALLOW_DOCKER=docker WIFI_ALLOW_WAIT=2
}

@test "--nas:上傳到 NAS、備份舊檔、重啟容器並確認啟動" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-09 old\n' > "$T/nas/wifi-macs.txt"
    w add --file "$L" 02:00:00:00:00:01 a --nas nas --dir "$T/nas"
    cmp "$L" "$T/nas/wifi-macs.txt"
    ls "$T/nas/backup/" | grep -q '^wifi-macs.txt.'
    grep -qx 'restart wifi-radius' "$T/docker.log"
}

@test "--nas:內容相同時不重啟" {
    fake_nas
    w add --file "$L" 02:00:00:00:00:01 a --nas nas --dir "$T/nas"
    : > "$T/docker.log"
    w add --file "$L" 02:00:00:00:00:01 a --nas nas --dir "$T/nas"
    ! grep -q restart "$T/docker.log"
}

@test "--nas:重啟後沒有正常啟動時還原舊檔再重啟，回傳失敗" {
    fake_nas
    printf 'mode enforce\n02-00-00-00-00-09 old\n' > "$T/nas/wifi-macs.txt"
    cp "$T/nas/wifi-macs.txt" "$T/old"
    touch "$T/break"
    run w add --file "$L" 02:00:00:00:00:01 a --nas nas --dir "$T/nas"
    [ "$status" -ne 0 ]
    [[ "$output" == *"還原"* ]]
    cmp "$T/nas/wifi-macs.txt" "$T/old"
    [ "$(grep -c '^restart' "$T/docker.log")" = 2 ]
}

@test "add 可以綁 LDAP 帳號，不合法的帳號停止" {
    w add --file "$L" 02:00:00:00:00:01 筆電 member
    grep -qx '02-00-00-00-00-01 筆電 member' "$L"
    w add --file "$L" 02:00:00:00:00:02 '' member
    grep -qx '02-00-00-00-00-02 - member' "$L"
    for bad in 'a b' 'a"b' '*' '-x'; do
        run w add --file "$L" 02:00:00:00:00:03 x "$bad"
        [ "$status" -ne 0 ]
    done
    run w list --file "$L"
    [[ "$output" == *"02-00-00-00-00-01 筆電 member"* ]]
}

@test "sync-from-csv:讀「使用者」欄綁帳號，沒有使用者就只看 MAC" {
    w sync-from-csv --file "$L" --csv "$F/export.csv"
    grep -qx '02-00-00-00-00-0B phone-b userb' "$L"
    grep -qx '02-00-00-00-00-0A nuc-a_wlan0' "$L"
    run w sync-from-csv --file "$L" --csv "$F/bad-user.csv"
    [ "$status" -ne 0 ]
}

@test "白名單檔裡同一個 MAC 寫兩行時停止" {
    printf 'mode enforce\n02-00-00-00-00-01 a member\n02:00:00:00:00:01 b\n' > "$L"
    run w list --file "$L"
    [ "$status" -ne 0 ]
    [[ "$output" == *"重複"* ]]
}

@test "sync-from-csv:同一個 MAC 兩列內容不同時停止" {
    printf '名稱,MAC,使用者\na,02:00:00:00:00:01,member\nb,02-00-00-00-00-01,\n' > "$T/dup.csv"
    run w sync-from-csv --file "$L" --csv "$T/dup.csv"
    [ "$status" -ne 0 ]
    [[ "$output" == *"重複"* ]]
}
