#!/usr/bin/env bats

load guide-helper.bash

B=/repo/radius/client/build-kit.sh
P=/repo/radius/client/publish-kit.sh
CA=/repo/radius/client/test/fixtures/test-ca.pem

setup_file() {
    export KIT="$BATS_FILE_TMPDIR/kit"
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$KIT" >/dev/null
}

setup() {
    T="$(mktemp -d)"
    mkdir -p "$T/a/Linux" "$T/a/Android" "$T/b/Android" "$T/bin" "$T/home" "$T/remote-bin" "$T/bk"
    export T HOME="$T/home" DAY="$(date +%Y%m%d)"
    cat > "$T/bin/ssh" <<'SH'
#!/bin/bash
[ "$1" = -- ] && shift
printf '%s\n' "$1" >> "$T/ssh-hosts"
shift
PATH="$T/remote-bin:$PATH" exec sh -c "$*"
SH
    cat > "$T/remote-bin/sha256sum" <<'SH'
#!/bin/sh
for a in "$@"; do case "$a" in --quiet) echo "sha256sum: unrecognized option '--quiet'" >&2; exit 1 ;; esac; done
exec /usr/bin/sha256sum "$@"
SH
    chmod +x "$T/bin/ssh" "$T/remote-bin/sha256sum"
}
teardown() { rm -rf "$T"; }

@test "publish-kit.sh 沒有註解,--help 顯示用法" {
    ! grep -nE '^[[:space:]]*#([^!]|$)|[[:space:]]#[[:space:]]' "$P"
    run bash "$P" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *.SHA256SUMS* ]]
}

@test "複製 .SHA256SUMS 列的檔案到每個資料夾，並核對" {
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/a" "$T/b"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    for d in a b; do
        (cd "$T/$d" && sha256sum -c --quiet .SHA256SUMS)
        [ -s "$T/$d/.SHA256SUMS" ]
    done
}

@test "內容不同的舊檔備份到 --backup 的 <位置>-<日期>/,目的地不留 .bak,相同的不備份" {
    echo old > "$T/a/Linux/wifi-setup-linux.sh"
    cp "$KIT/Android/wifi-ca.pem" "$T/a/Android/wifi-ca.pem"
    echo keep > "$T/a/other.txt"
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/a"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(cat "$T/bk/old-$DAY/Linux/wifi-setup-linux.sh")" = old ]
    [ ! -e "$T/bk/old-$DAY/Android/wifi-ca.pem" ]
    ! find "$T/a" -name '*.bak*' | grep .
    [ "$(cat "$T/a/other.txt")" = keep ]
}

@test "沒給備份位置時停止，什麼都不改" {
    echo old > "$T/a/Linux/wifi-setup-linux.sh"
    run bash "$P" "$KIT" "$T/a"
    [ "$status" -ne 0 ]
    [ "$(cat "$T/a/Linux/wifi-setup-linux.sh")" = old ]
}

@test "備份位置的上一層不存在時，發佈前就停止" {
    echo old > "$T/a/Linux/wifi-setup-linux.sh"
    run bash "$P" --backup "$T/nope/old" "$KIT" "$T/a"
    [ "$status" -ne 0 ]
    [ "$(cat "$T/a/Linux/wifi-setup-linux.sh")" = old ]
}

@test "資料夾不存在時停止(隨身碟沒插、NAS 沒掛上)" {
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/a" "$T/nope"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$T/nope"* ]]
}

@test "成品的 .SHA256SUMS 對不上時停止，不發佈" {
    cp -r "$KIT" "$T/kit"
    echo x >> "$T/kit/Linux/wifi-setup-linux.sh"
    run bash "$P" --backup "$T/bk/old" "$T/kit" "$T/a"
    [ "$status" -ne 0 ]
    [ -z "$(find "$T/a" -type f)" ]
}

@test "主機:路徑 用 ssh 發佈，路徑可以有中文和空白" {
    mkdir -p "$T/共用 資源/Android"
    echo old > "$T/共用 資源/Android/wifi-ca.pem"
    PATH="$T/bin:$PATH" run bash "$P" --backup "$T/bk/old" "$KIT" "nas-host:$T/共用 資源"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -qx nas-host "$T/ssh-hosts"
    (cd "$T/共用 資源" && sha256sum -c --quiet .SHA256SUMS)
    [ "$(cat "$T/bk/old-$DAY/Android/wifi-ca.pem")" = old ]
    ! find "$T/共用 資源" -name '*.bak*' | grep .
}

@test "--config 的 PUBLISH 列出發佈位置,OUT 是成品" {
    mkdir -p "$T/bk2"
    echo olda > "$T/a/Android/wifi-ca.pem"; echo oldb > "$T/b/Android/wifi-ca.pem"
    printf 'OUT=%s\nPUBLISH=%s\nPUBLISH_BACKUP=%s\nPUBLISH=%s\nPUBLISH_BACKUP=%s\n' "$KIT" "$T/a" "$T/bk/a" "$T/b" "$T/bk2/b" > "$T/kit.conf"
    run bash "$P" --config "$T/kit.conf"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ -s "$T/a/.SHA256SUMS" ] && [ -s "$T/b/.SHA256SUMS" ]
    [ "$(cat "$T/bk/a-$DAY/Android/wifi-ca.pem")" = olda ]
    [ "$(cat "$T/bk2/b-$DAY/Android/wifi-ca.pem")" = oldb ]
}

@test "內容相同的檔案不重寫,.SHA256SUMS 不留備份" {
    bash "$P" --backup "$T/bk/old" "$KIT" "$T/a" >/dev/null
    touch -d '2000-01-01' "$T/a/Android/wifi-ca.pem"
    echo old > "$T/a/.SHA256SUMS"
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/a"
    [ "$status" -eq 0 ]
    [ "$(stat -c %Y "$T/a/Android/wifi-ca.pem")" = "$(date -d 2000-01-01 +%s)" ]
    [ ! -e "$T/bk/old-$DAY/.SHA256SUMS" ]
}

@test "同一天再發佈，已經有的備份不覆蓋" {
    mkdir -p "$T/bk/old-$DAY/Linux"
    echo keep > "$T/bk/old-$DAY/Linux/wifi-setup-linux.sh"
    echo old > "$T/a/Linux/wifi-setup-linux.sh"
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/a"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(cat "$T/bk/old-$DAY/Linux/wifi-setup-linux.sh")" = keep ]
    grep -lx old "$T/bk/old-$DAY"/Linux/wifi-setup-linux.sh.* >/dev/null
}

@test "目的地的檔案是符號連結時停止，不寫到別的地方" {
    echo secret > "$T/other"
    ln -s "$T/other" "$T/a/Android/wifi-ca.pem"
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/a"
    [ "$status" -ne 0 ]
    [ "$(cat "$T/other")" = secret ]
}

@test "主機名稱不能是 - 開頭(ssh 選項)" {
    PATH="$T/bin:$PATH" run bash "$P" --backup "$T/bk/old" "$KIT" "-oProxyCommand=x:$T/a"
    [ "$status" -ne 0 ]
    [ ! -e "$T/ssh-hosts" ]
}

@test "發佈後檔案大家都讀得到" {
    (umask 077; bash "$P" --backup "$T/bk/old" "$KIT" "$T/a" >/dev/null)
    rm -rf "$T/a"/*
    (umask 077; bash "$P" --backup "$T/bk/old" "$KIT" "$T/a" >/dev/null)
    [ -n "$(find "$T/a" -mindepth 2 -type f)" ]
    run find "$T/a" -mindepth 1 \( -type d ! -perm -0555 \) -o \( -type f ! -perm -0444 \)
    [ "$status" -eq 0 ]
    [ -z "$output" ] || { echo "$output"; false; }
}

@test "有說明副本、中文檔名的成品也能發佈到遠端" {
    test_guide
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" >/dev/null
    mkdir -p "$T/共用 資源"
    PATH="$T/bin:$PATH" run bash "$P" --backup "$T/bk/old" "$T/kit" "nas:$T/共用 資源"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ -s "$T/共用 資源/連線說明.md" ]
}

@test "沒給參數也沒給 --config 時停止，不讀家目錄的設定檔" {
    mkdir -p "$T/home/.config/lab-wifi"
    printf 'OUT=%s\nPUBLISH=%s\nPUBLISH_BACKUP=%s\n' "$KIT" "$T/a" "$T/bk/old" > "$T/home/.config/lab-wifi/kit.conf"
    run bash "$P"
    [ "$status" -ne 0 ]
    [ ! -e "$T/a/.SHA256SUMS" ]
}

@test "備份位置結尾有 / 也放在 <位置>-<日期>/" {
    echo old > "$T/a/Android/wifi-ca.pem"
    run bash "$P" --backup "$T/bk/old/" "$KIT" "$T/a"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(cat "$T/bk/old-$DAY/Android/wifi-ca.pem")" = old ]
}

@test "備份位置不能是 / 或在目的地裡面" {
    echo old > "$T/a/Android/wifi-ca.pem"
    for b in / "$T/a/old" "$T/a/"; do
        run bash "$P" --backup "$b" "$KIT" "$T/a"
        [ "$status" -ne 0 ] || { echo "沒擋:$b"; false; }
    done
    [ "$(cat "$T/a/Android/wifi-ca.pem")" = old ]
}

@test "日期備份資料夾是符號連結時停止" {
    mkdir -p "$T/elsewhere"
    ln -s "$T/elsewhere" "$T/bk/old-$DAY"
    echo old > "$T/a/Android/wifi-ca.pem"
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/a"
    [ "$status" -ne 0 ]
    [ -z "$(ls -A "$T/elsewhere")" ]
    [ "$(cat "$T/a/Android/wifi-ca.pem")" = old ]
}

@test "備份檔名被懸空的符號連結佔住時不寫進去" {
    mkdir -p "$T/bk/old-$DAY/Android"
    ln -s "$T/nowhere" "$T/bk/old-$DAY/Android/wifi-ca.pem"
    echo old > "$T/a/Android/wifi-ca.pem"
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/a"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ ! -e "$T/nowhere" ]
    grep -lx old "$T/bk/old-$DAY"/Android/wifi-ca.pem.* >/dev/null
}

@test "--config 和 --backup 一起給、沒有目的地參數時停止" {
    printf 'OUT=%s\nPUBLISH=%s\nPUBLISH_BACKUP=%s\n' "$KIT" "$T/a" "$T/bk/a" > "$T/kit.conf"
    run bash "$P" --config "$T/kit.conf" --backup "$T/bk/x"
    [ "$status" -ne 0 ]
    [ ! -e "$T/a/.SHA256SUMS" ]
}

@test "目的地還沒有系統資料夾時自動建立，.SHA256SUMS 列的檔案都放進去" {
    mkdir -p "$T/c"
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/c"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    for d in Windows macOS與iPhone Android Linux; do [ -d "$T/c/$d" ] || { echo "$d"; false; }; done
    (cd "$T/c" && sha256sum -c --quiet .SHA256SUMS)
    [ "$(cd "$T/c" && find . -type f ! -name .SHA256SUMS | sed 's|^\./||' | sort)" = "$(sed -E 's/^[0-9a-f]{64}  //' "$KIT/.SHA256SUMS" | sort)" ]
}

@test "子資料夾裡內容不同的舊檔備份到 <位置>-<日期>/<資料夾>/,遠端也一樣" {
    mkdir -p "$T/共用 資源/Windows"
    echo old > "$T/共用 資源/Windows/wifi-setup-windows.ps1"
    PATH="$T/bin:$PATH" run bash "$P" --backup "$T/bk/old" "$KIT" "nas:$T/共用 資源"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(cat "$T/bk/old-$DAY/Windows/wifi-setup-windows.ps1")" = old ]
    (cd "$T/共用 資源" && sha256sum -c --quiet .SHA256SUMS)
}

@test "目的地的系統資料夾是符號連結時停止，什麼都不改" {
    mkdir -p "$T/elsewhere" "$T/c"
    ln -s "$T/elsewhere" "$T/c/Linux"
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/c"
    [ "$status" -ne 0 ]
    [ -z "$(ls -A "$T/elsewhere")" ]
    [ "$(ls -A "$T/c")" = Linux ]
}

@test "目的地的系統資料夾是一般檔案時停止" {
    mkdir -p "$T/c"
    echo x > "$T/c/Linux"
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/c"
    [ "$status" -ne 0 ]
    [ "$(cat "$T/c/Linux")" = x ]
    [ "$(ls -A "$T/c")" = Linux ]
}

@test "備份位置裡的系統資料夾是符號連結時停止，不寫到別的地方" {
    mkdir -p "$T/elsewhere" "$T/bk/old-$DAY"
    ln -s "$T/elsewhere" "$T/bk/old-$DAY/Android"
    echo old > "$T/a/Android/wifi-ca.pem"
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/a"
    [ "$status" -ne 0 ]
    [ -z "$(ls -A "$T/elsewhere")" ]
    [ "$(cat "$T/a/Android/wifi-ca.pem")" = old ]
    [ "$(cd "$T/a" && find . -mindepth 1 | sort | tr '\n' ' ')" = "./Android ./Android/wifi-ca.pem ./Linux " ]
}

@test ".SHA256SUMS 的路徑有 ..、/ 開頭、空的一段時停止(檔案存在、雜湊也對)" {
    for bad in '../x' "$T/x" 'Linux//wifi-ca.pem' 'Linux/../Windows/wifi-ca.crt' './SHA256SUMS.x' 'Linux/./wifi-ca.pem'; do
        rm -rf "$T/kit" "$T/b"; mkdir -p "$T/b"; cp -r "$KIT" "$T/kit"; echo x > "$T/x"; echo y > "$T/kit/SHA256SUMS.x"
        h="$(cd "$T/kit" && sha256sum < "$bad" | cut -d' ' -f1)"
        printf '%s  %s\n' "$h" "$bad" >> "$T/kit/.SHA256SUMS"
        (cd "$T/kit" && sha256sum -c --quiet .SHA256SUMS) || { echo "前提不成立:$bad"; false; }
        run bash "$P" --backup "$T/bk/old" "$T/kit" "$T/b"
        [ "$status" -ne 0 ] || { echo "沒擋:$bad"; false; }
        [[ "$output" == *檔名不對* ]] || { echo "$bad: $output"; false; }
        [ -z "$(ls -A "$T/b")" ]
    done
}

@test "目的地本身是符號連結時停止，不寫到別的地方" {
    mkdir -p "$T/elsewhere"
    ln -s "$T/elsewhere" "$T/c"
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/c"
    [ "$status" -ne 0 ]
    [ -z "$(ls -A "$T/elsewhere")" ]
}

@test "目的地還有舊版看得到的 SHA256SUMS 時，備份後刪掉" {
    echo old > "$T/a/SHA256SUMS"
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/a"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ ! -e "$T/a/SHA256SUMS" ]
    grep -lx old "$T/bk/old-$DAY"/SHA256SUMS.* >/dev/null
    (cd "$T/a" && sha256sum -c --quiet .SHA256SUMS)
}

@test "目的地已有的系統資料夾不能寫入時，什麼都不改就停止" {
    [ "$(id -u)" -ne 0 ] || skip "root 不受資料夾權限限制"
    mkdir -p "$T/c/Linux"
    chmod 555 "$T/c/Linux"
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/c"
    chmod 755 "$T/c/Linux"
    [ "$status" -ne 0 ]
    [ "$(cd "$T/c" && find . -mindepth 1 | sort | tr '\n' ' ')" = "./Linux " ]
}

@test "多層子資料夾的上層是符號連結時停止，不寫到別的地方" {
    mkdir -p "$T/k2/Linux/images" "$T/elsewhere/images" "$T/c"
    echo png > "$T/k2/Linux/images/x.png"
    (cd "$T/k2" && sha256sum Linux/images/x.png > .SHA256SUMS)
    ln -s "$T/elsewhere" "$T/c/Linux"
    run bash "$P" --backup "$T/bk/old" "$T/k2" "$T/c"
    [ "$status" -ne 0 ]
    [ -z "$(ls -A "$T/elsewhere/images")" ]
}

@test "多層子資料夾沒有時逐層建立" {
    mkdir -p "$T/k2/Linux/images" "$T/c"
    echo png > "$T/k2/Linux/images/x.png"
    (cd "$T/k2" && sha256sum Linux/images/x.png > .SHA256SUMS)
    run bash "$P" --backup "$T/bk/old" "$T/k2" "$T/c"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(cat "$T/c/Linux/images/x.png")" = png ]
}

@test "舊 SHA256SUMS 同秒備份不覆蓋原檔也不寫穿符號連結" {
    printf '#!/bin/sh\nif [ "$1" = +%%H%%M%%S ]; then echo 123456; else exec /bin/date "$@"; fi\n' > "$T/bin/date"
    chmod +x "$T/bin/date"
    dir="$T/bk/old-$DAY"
    mkdir "$dir"
    echo keep > "$dir/SHA256SUMS.123456"
    echo secret > "$T/other"
    ln -s "$T/other" "$dir/SHA256SUMS.123456-1"
    echo old > "$T/a/SHA256SUMS"
    PATH="$T/bin:$PATH" run bash "$P" --backup "$T/bk/old" "$KIT" "$T/a"
    [ "$status" -eq 0 ]
    grep -qx keep "$dir/SHA256SUMS.123456"
    grep -qx secret "$T/other"
    [ -L "$dir/SHA256SUMS.123456-1" ]
    grep -qx old "$dir/SHA256SUMS.123456-2"
}

@test "目的地符號連結結尾有多個斜線也拒絕寫入" {
    mkdir "$T/target"
    ln -s "$T/target" "$T/link"
    for suffix in // ///; do
        run bash "$P" --backup "$T/bk/old" "$KIT" "$T/link$suffix"
        [ "$status" -ne 0 ]
        [ -z "$(ls -A "$T/target")" ]
    done
}

check_unmodified() {
    echo original > "$T/a/Linux/wifi-ca.pem"
    cp -a "$T/a" "$T/before"
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/a" "$T/b"
    [ "$status" -ne 0 ]
    diff -r "$T/before" "$T/a"
    [ -z "$(ls -A "$T/bk")" ]
}

@test "第二個目的地的 Linux 是符號連結時第一個目的地保持原樣" {
    ln -s "$T/home" "$T/b/Linux"
    check_unmodified
}

@test "第二個目的地的 Linux 不可寫時第一個目的地保持原樣" {
    mkdir -m 555 "$T/b/Linux"
    [ ! -w "$T/b/Linux" ] || skip "目前帳號仍能寫入"
    check_unmodified
}

@test "備份並移除頂層舊平放版檔案，保留清單內和其他檔案" {
    cp -r "$KIT" "$T/kit"
    echo current > "$T/kit/CONNECT.md"
    (cd "$T/kit" && sha256sum CONNECT.md >> .SHA256SUMS)
    old=(wifi-setup-linux.sh wifi-setup-windows.cmd wifi-setup-windows.ps1 wifi-ca.pem wifi-ca.crt Old.mobileconfig Other.mobileconfig)
    for f in "${old[@]}" CONNECT.md other.md Linux/Old.mobileconfig; do echo old > "$T/a/$f"; done
    run bash "$P" --backup "$T/bk/old" "$T/kit" "$T/a"
    [ "$status" -eq 0 ]
    grep -qx current "$T/a/CONNECT.md"
    grep -qx old "$T/a/other.md"
    grep -qx old "$T/a/Linux/Old.mobileconfig"
    for f in "${old[@]}"; do
        [ ! -e "$T/a/$f" ]
        grep -qx old "$T/bk/old-$DAY/$f"
    done
    run bash "$P" --backup "$T/bk/next" "$KIT" "$T/a"
    [ "$status" -eq 0 ]
    [ ! -e "$T/a/CONNECT.md" ]
    grep -qx current "$T/bk/next-$DAY/CONNECT.md"
}

@test "備份位置上一層可為指向共用資料夾的符號連結" {
    ln -s "$T/bk" "$T/share"
    echo old > "$T/a/Linux/wifi-setup-linux.sh"
    bash "$P" --backup "$T/share/old" "$KIT" "$T/a"
    grep -qx old "$T/bk/old-$DAY/Linux/wifi-setup-linux.sh"
    cmp "$KIT/Linux/wifi-setup-linux.sh" "$T/a/Linux/wifi-setup-linux.sh"
}

@test "新清單有 connect.md 時不備份也不移除 CONNECT.md" {
    test_guide
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" --guide-name connect.md
    echo old > "$T/a/CONNECT.md"
    bash "$P" --backup "$T/bk/old" "$T/kit" "$T/a"
    cmp "$T/kit/connect.md" "$T/a/connect.md"
    grep -qx old "$T/a/CONNECT.md"
    [ ! -e "$T/bk/old-$DAY/CONNECT.md" ]
}

@test "自訂首頁檔名時先備份再移除舊的頂層連線說明.md" {
    test_guide
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" --guide-name guide.md
    echo old > "$T/a/連線說明.md"
    bash "$P" --backup "$T/bk/old" "$T/kit" "$T/a"
    grep -qx old "$T/bk/old-$DAY/連線說明.md"
    [ ! -e "$T/a/連線說明.md" ]
    cmp "$T/kit/guide.md" "$T/a/guide.md"
}

restore_repo() {
    repo="$T/repo"
    B="$repo/radius/client/build-kit.sh"
    P="$repo/radius/client/publish-kit.sh"
    conf="$T/kit.conf"
    git init -q "$repo"
    cp -r /repo/radius "$repo/"
    git -C "$repo" add radius
    git -C "$repo" -c user.name=t -c user.email=t@t commit -qm v1
    first="$(git -C "$repo" rev-parse HEAD)"
    printf 'SSID=LabWiFi\nCA=%s\nOUT=%s\nPUBLISH=%s\nPUBLISH_BACKUP=%s\nPUBLISH=%s\nPUBLISH_BACKUP=%s\n' "$CA" "$T/out" "$T/a" "$T/bk/a" "$T/b" "$T/bk/b" > "$conf"
    bash "$B" --config "$conf" --out "$T/first"
    echo 'echo v2' >> "$repo/radius/client/templates/wifi-setup-linux.sh"
    git -C "$repo" -c user.name=t -c user.email=t@t commit -qam v2
    bash "$B" --config "$conf"
    bash "$P" --config "$conf"
    cp -r "$T/out" "$T/second"
    for d in a b; do
        diff -r "$T/second" "$T/$d"
        grep -qx 'echo v2' "$T/$d/Linux/wifi-setup-linux.sh"
    done
    sed -i '$d' "$conf"
}

@test "restore:用第一版重新產生並發佈到每個目的地，不備份、不改 OUT" {
    restore_repo
    echo old > "$T/a/wifi-setup-linux.sh"
    run bash "$P" restore --config "$conf" "$first"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    for d in a b; do
        diff -r "$T/first" "$T/$d"
        (cd "$T/$d" && sha256sum -c --quiet .SHA256SUMS)
    done
    [ -z "$(ls -A "$T/bk")" ]
    diff -r "$T/second" "$T/out"
}

@test "restore:舊版產生器只產生 SHA256SUMS 時也能還原" {
    restore_repo
    sed -i 's/\.SHA256SUMS/SHA256SUMS/g' "$B"
    git -C "$repo" -c user.name=t -c user.email=t@t commit -qam legacy
    legacy="$(git -C "$repo" rev-parse HEAD)"
    git -C "$repo" checkout -q HEAD~1 -- radius/client/build-kit.sh
    run bash "$P" restore --config "$conf" "$legacy"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    for d in a b; do
        (cd "$T/$d" && sha256sum -c --quiet .SHA256SUMS)
        grep -qx 'echo v2' "$T/$d/Linux/wifi-setup-linux.sh"
    done
}

@test "restore:還原到目錄結構不同的舊版時，不留下新版的受管檔案" {
    restore_repo
    cat > "$B" <<'SH'
#!/bin/bash
set -e
while [ $# -gt 0 ]; do case "$1" in --out) OUT="$2"; shift 2 ;; *) shift ;; esac; done
mkdir -p "$OUT"
echo legacy-linux > "$OUT/wifi-setup-linux.sh"
echo legacy-ca > "$OUT/wifi-ca.pem"
(cd "$OUT" && sha256sum wifi-setup-linux.sh wifi-ca.pem > SHA256SUMS)
SH
    git -C "$repo" -c user.name=t -c user.email=t@t commit -qam flat
    flat="$(git -C "$repo" rev-parse HEAD)"
    git -C "$repo" checkout -q HEAD~1 -- radius/client/build-kit.sh
    run bash "$P" restore --config "$conf" "$flat"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    for d in a b; do
        [ "$(cd "$T/$d" && find . -type f | sort | tr '\n' ' ')" = "./.SHA256SUMS ./wifi-ca.pem ./wifi-setup-linux.sh " ]
        grep -qx legacy-linux "$T/$d/wifi-setup-linux.sh"
        (cd "$T/$d" && sha256sum -c --quiet .SHA256SUMS)
    done
}

@test "一般發佈保留舊清單有、新清單沒有的檔案" {
    bash "$P" --backup "$T/bk/a" "$KIT" "$T/a"
    echo extra > "$T/a/Linux/extra.sh"
    (cd "$T/a" && sha256sum Linux/extra.sh >> .SHA256SUMS)
    bash "$P" --backup "$T/bk/a" "$KIT" "$T/a"
    grep -qx extra "$T/a/Linux/extra.sh"
}

@test "restore:舊清單格式不對或上層是符號連結時，不刪目的地以外與未列入的檔案" {
    restore_repo
    cat > "$B" <<'SH'
#!/bin/bash
set -e
while [ $# -gt 0 ]; do case "$1" in --out) OUT="$2"; shift 2 ;; *) shift ;; esac; done
mkdir -p "$OUT"
echo legacy-linux > "$OUT/wifi-setup-linux.sh"
(cd "$OUT" && sha256sum wifi-setup-linux.sh > SHA256SUMS)
SH
    git -C "$repo" -c user.name=t -c user.email=t@t commit -qam flat
    flat="$(git -C "$repo" rev-parse HEAD)"
    git -C "$repo" checkout -q HEAD~1 -- radius/client/build-kit.sh
    mkdir -p "$T/outside"
    cp "$T/a/Linux/wifi-setup-linux.sh" "$T/outside/"
    rm -rf "$T/a/Linux"
    ln -s "$T/outside" "$T/a/Linux"
    echo keep > "$T/a/keep.txt"
    echo keep.txt >> "$T/a/.SHA256SUMS"
    run bash "$P" restore --config "$conf" "$flat"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ -f "$T/outside/wifi-setup-linux.sh" ]
    grep -qx keep "$T/a/keep.txt"
}

@test "restore:設定檔有 PUBLISH_BACKUP 時，不認得它的舊版產生器也能還原" {
    restore_repo
    grep -q PUBLISH_BACKUP "$conf"
    sed -i 's/^            SSID) /            PUBLISH_BACKUP) die "設定檔第 $n 行:不認得 $key" ;;\n            SSID) /' "$repo/radius/client/kit-conf.sh"
    git -C "$repo" -c user.name=t -c user.email=t@t commit -qam old-conf
    old="$(git -C "$repo" rev-parse HEAD)"
    git -C "$repo" checkout -q HEAD~1 -- radius/client/kit-conf.sh
    run bash "$P" restore --config "$conf" "$old"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ -z "$(find "$T" -maxdepth 1 -name '.restore.*')" ]
}

@test "restore:git 版本不存在時停止，目的地不變" {
    restore_repo
    echo old > "$T/a/wifi-setup-linux.sh"
    cp -r "$T/a" "$T/before"
    run bash "$P" restore --config "$conf" no-such-version
    [ "$status" -ne 0 ]
    [[ "$output" == *"找不到 git 版本"* ]]
    diff -r "$T/before" "$T/a"
    diff -r "$T/second" "$T/b"
    [ -z "$(ls -A "$T/bk")" ]
}

@test "restore:GUIDE=repo 用該版本的 radius/guide,遠端「主機:/資料夾」也能還原" {
    restore_repo
    test_guide
    rm -rf "$repo/radius/guide"
    cp -r "$T/guide" "$repo/radius/guide"
    git -C "$repo" add -A radius/guide
    git -C "$repo" -c user.name=t -c user.email=t@t commit -qm guide
    printf 'SSID=LabWiFi\nCA=%s\nOUT=%s\nGUIDE=repo\nPUBLISH=nas-host:%s\n' "$CA" "$T/out" "$T/b" > "$conf"
    bash "$B" --config "$conf" --out "$T/first-guide"
    first="$(git -C "$repo" rev-parse HEAD)"
    echo 'v2 guide' >> "$repo/radius/guide/連線說明.md"
    git -C "$repo" -c user.name=t -c user.email=t@t commit -qam v3
    bash "$B" --config "$conf"
    PATH="$T/bin:$PATH" bash "$P" --backup "$T/bk/b" "$T/out" "nas-host:$T/b"
    rm -rf "$T/bk"/*
    grep -q 'v2 guide' "$T/b/連線說明.md"
    PATH="$T/bin:$PATH" run bash "$P" restore --config "$conf" "$first"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -qx nas-host "$T/ssh-hosts"
    ! grep -q 'v2 guide' "$T/b/連線說明.md"
    for f in $(cd "$T/first-guide" && find . -type f); do cmp "$T/first-guide/$f" "$T/b/$f"; done
    (cd "$T/b" && sha256sum -c --quiet .SHA256SUMS)
    [ -z "$(ls -A "$T/bk")" ]
}

@test "publish-kit.sh --help 列出 restore" {
    run bash "$P" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *restore* ]]
}
