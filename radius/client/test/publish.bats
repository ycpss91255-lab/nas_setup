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
    mkdir -p "$T/a/Linux" "$T/a/Android" "$T/b/Android" "$T/bin" "$T/home" "$T/remote-bin"
    export T HOME="$T/home"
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

save_parent_paths() {
    parent_paths="$(find "$T" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort)"
}

check_paths() {
    local kit="$1" dest="$2"
    shift 2
    diff -u <( { find "$kit" -mindepth 1 -printf '%P\n'; printf '%s\n' "$@"; } | sed '/^$/d' | sort) \
        <(find "$dest" -mindepth 1 -printf '%P\n' | sort)
    diff -u <(printf '%s\n' "$parent_paths") <(find "$T" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort)
}

@test "publish-kit.sh 沒有註解,--help 顯示用法" {
    ! grep -nE '^[[:space:]]*#([^!]|$)|[[:space:]]#[[:space:]]' "$P" || false
    run bash "$P" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *管理員用/SHA256SUMS* ]]
    [[ "$output" == *"publish-kit.sh --config <設定檔>"* ]]
    [[ "$output" == *PUBLISH_NO_SUMS* ]]
    [[ "$output" == *"publish-kit.sh <成品資料夾> <目的地>..."* ]]
    [[ "$output" != *--backup* ]]
    [[ "$output" != *PUBLISH_BACKUP* ]]
}

@test "複製 管理員用/SHA256SUMS 列的檔案到每個資料夾，並核對" {
    run bash "$P" "$KIT" "$T/a" "$T/b"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    for d in a b; do
        (cd "$T/$d" && sha256sum -c --quiet 管理員用/SHA256SUMS)
        [ -s "$T/$d/管理員用/SHA256SUMS" ]
    done
}

@test "內容不同的舊檔直接換新，目的地及上一層不留備份" {
    echo old > "$T/a/Linux/wifi-setup-linux.sh"
    cp "$KIT/Android/wifi-ca.pem" "$T/a/Android/wifi-ca.pem"
    echo keep > "$T/a/other.txt"
    save_parent_paths
    run bash "$P" "$KIT" "$T/a"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    cmp "$KIT/Linux/wifi-setup-linux.sh" "$T/a/Linux/wifi-setup-linux.sh"
    [ "$(cat "$T/a/other.txt")" = keep ]
    check_paths "$KIT" "$T/a" other.txt
}

@test "--backup 已停用，提示不再備份且不發佈" {
    echo old > "$T/a/Linux/wifi-setup-linux.sh"
    run bash "$P" --backup "$T/old" "$KIT" "$T/a"
    [ "$status" -ne 0 ]
    [[ "$output" == *不再備份* ]]
    [ "$(cat "$T/a/Linux/wifi-setup-linux.sh")" = old ]
    [ ! -e "$T/a/管理員用/SHA256SUMS" ]
}

@test "設定檔含 PUBLISH_BACKUP 時提示刪掉且不發佈" {
    printf 'OUT=%s\nPUBLISH=%s\nPUBLISH_BACKUP=%s\n' "$KIT" "$T/a" "$T/old" > "$T/kit.conf"
    run bash "$P" --config "$T/kit.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *PUBLISH_BACKUP* ]]
    [[ "$output" == *刪掉* ]]
    [ ! -e "$T/a/管理員用/SHA256SUMS" ]
}

@test "資料夾不存在時停止(隨身碟沒插、NAS 沒掛上)" {
    run bash "$P" "$KIT" "$T/a" "$T/nope"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$T/nope"* ]]
}

@test "成品的 管理員用/SHA256SUMS 對不上時停止，不發佈" {
    cp -r "$KIT" "$T/kit"
    echo x >> "$T/kit/Linux/wifi-setup-linux.sh"
    run bash "$P" "$T/kit" "$T/a"
    [ "$status" -ne 0 ]
    [ -z "$(find "$T/a" -type f)" ]
}

@test "主機:路徑 用 ssh 發佈，路徑可以有中文和空白" {
    mkdir -p "$T/共用 資源/Android"
    echo old > "$T/共用 資源/Android/wifi-ca.pem"
    PATH="$T/bin:$PATH" run bash "$P" "$KIT" "nas-host:$T/共用 資源"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -qx nas-host "$T/ssh-hosts"
    (cd "$T/共用 資源" && sha256sum -c --quiet 管理員用/SHA256SUMS)
}

@test "--config 的 PUBLISH 列出發佈位置,OUT 是成品" {
    echo olda > "$T/a/Android/wifi-ca.pem"; echo oldb > "$T/b/Android/wifi-ca.pem"
    printf 'OUT=%s\nPUBLISH=%s\nPUBLISH=%s\n' "$KIT" "$T/a" "$T/b" > "$T/kit.conf"
    run bash "$P" --config "$T/kit.conf"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    for d in a b; do
        cmp "$KIT/管理員用/SHA256SUMS" "$T/$d/管理員用/SHA256SUMS"
        cmp "$KIT/Android/wifi-ca.pem" "$T/$d/Android/wifi-ca.pem"
    done
}

@test "本機 PUBLISH_NO_SUMS 指向 OUT 或等價路徑時，發佈前就拒絕" {
    cp -r "$KIT" "$T/kit"
    ln -s "$T/kit" "$T/link"
    for dest in kit kit/Linux/.. link/.; do
        printf 'OUT=kit\nPUBLISH=a\nPUBLISH_NO_SUMS=%s\n' "$dest" > "$T/kit.conf"
        run bash "$P" --config "$T/kit.conf"
        [ "$status" -ne 0 ]
        [[ "$output" == *錯誤*成品資料夾* ]]
        [ -z "$(find "$T/a" -type f)" ]
        cmp "$KIT/管理員用/SHA256SUMS" "$T/kit/管理員用/SHA256SUMS"
    done
}

@test "PUBLISH_NO_SUMS 的 kit/link/.. 發佈到連結目標的上層，保留 OUT 清單" {
    cp -r "$KIT" "$T/kit"
    ln -s "$T/a/Android" "$T/kit/link"
    printf 'OUT=kit\nPUBLISH_NO_SUMS=kit/link/..\n' > "$T/kit.conf"
    run bash "$P" --config "$T/kit.conf"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    cmp "$KIT/管理員用/SHA256SUMS" "$T/kit/管理員用/SHA256SUMS"
    (cd "$T/a" && sha256sum -c --quiet "$KIT/管理員用/SHA256SUMS")
    [ ! -e "$T/a/管理員用/SHA256SUMS" ]
}

check_publish_conflict() {
    local first="PUBLISH=$1" second="PUBLISH_NO_SUMS=$2" order
    for order in 1 2; do
        printf 'OUT=%s\nPUBLISH=b\n%s\n%s\n' "$KIT" "$first" "$second" > "$T/kit.conf"
        PATH="$T/bin:$PATH" run bash "$P" --config "$T/kit.conf"
        [ "$status" -ne 0 ]
        [ -z "$(find "$T/a" "$T/b" -type f)" ]
        first="PUBLISH_NO_SUMS=$2"
        second="PUBLISH=$1"
    done
}

@test "PUBLISH 和 PUBLISH_NO_SUMS 指向同一本機實體路徑時，兩種順序都在發佈前拒絕" {
    ln -s "$T/a/Android" "$T/link"
    check_publish_conflict a link/..
}

@test "PUBLISH 和 PUBLISH_NO_SUMS 的遠端目的地只差結尾斜線時，兩種順序都在發佈前拒絕" {
    check_publish_conflict "YOUR_NAS_HOST:$T/a" "YOUR_NAS_HOST:$T/a///"
}

fail_rmdir() {
    printf '%s\n' '#!/bin/sh' 'touch "$T/rmdir-called"' 'echo "rmdir 失敗" >&2' 'exit 1' > "$T/bin/rmdir"
    chmod +x "$T/bin/rmdir"
}

@test "PUBLISH_NO_SUMS 刪除清單後移除空的管理員用失敗時報錯" {
    fail_rmdir
    printf 'OUT=%s\nPUBLISH_NO_SUMS=a\n' "$KIT" > "$T/kit.conf"
    PATH="$T/bin:$PATH" run bash "$P" --config "$T/kit.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *"rmdir 失敗"* ]]
    [ -d "$T/a/管理員用" ]
    [ ! -e "$T/a/管理員用/SHA256SUMS" ]
}

@test "PUBLISH_NO_SUMS 的管理員用只剩隱藏檔時不呼叫 rmdir" {
    fail_rmdir
    mkdir "$T/a/管理員用"
    echo keep > "$T/a/管理員用/.keep"
    printf 'OUT=%s\nPUBLISH_NO_SUMS=a\n' "$KIT" > "$T/kit.conf"
    PATH="$T/bin:$PATH" run bash "$P" --config "$T/kit.conf"
    [ "$status" -eq 0 ]
    [ ! -e "$T/rmdir-called" ]
    [ ! -e "$T/a/管理員用/SHA256SUMS" ]
    grep -qx keep "$T/a/管理員用/.keep"
}

@test "--config 混用時只有 PUBLISH 保留清單，PUBLISH_NO_SUMS 保留管理員用裡的其他檔案" {
    mkdir "$T/b/管理員用"
    echo keep > "$T/b/管理員用/other.txt"
    printf 'OUT=%s\nPUBLISH=a\nPUBLISH_NO_SUMS=b\n' "$KIT" > "$T/kit.conf"
    run bash "$P" --config "$T/kit.conf"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    cmp "$KIT/管理員用/SHA256SUMS" "$T/a/管理員用/SHA256SUMS"
    [ ! -e "$T/b/管理員用/SHA256SUMS" ]
    grep -qx keep "$T/b/管理員用/other.txt"
    (cd "$T/b" && sha256sum -c --quiet "$KIT/管理員用/SHA256SUMS")
}

@test "只有多行 PUBLISH_NO_SUMS 時本機和遠端都能重複發佈，核對後移除空的管理員用" {
    printf 'OUT=%s\nPUBLISH_NO_SUMS=~/新人資料\nPUBLISH_NO_SUMS=YOUR_NAS_HOST:%s\n' "$KIT" "$T/b" > "$T/kit.conf"
    mkdir "$HOME/新人資料"
    for i in 1 2; do
        PATH="$T/bin:$PATH" run bash "$P" --config "$T/kit.conf"
        [ "$status" -eq 0 ] || { echo "$output"; false; }
        for d in "$HOME/新人資料" "$T/b"; do
            [ ! -e "$d/管理員用" ]
            (cd "$d" && sha256sum -c --quiet "$KIT/管理員用/SHA256SUMS")
        done
    done
}

@test "PUBLISH_NO_SUMS 在目的地核對時檔案損毀會失敗並保留清單" {
    printf 'OUT=%s\nPUBLISH_NO_SUMS=a\n' "$KIT" > "$T/kit.conf"
    cat > "$T/bin/sha256sum" <<'SH'
#!/bin/sh
if [ "$PWD" = "$T/a" ]; then echo broken > Android/wifi-ca.pem; fi
exec /usr/bin/sha256sum "$@"
SH
    chmod +x "$T/bin/sha256sum"
    PATH="$T/bin:$PATH" run bash "$P" --config "$T/kit.conf"
    [ "$status" -ne 0 ]
    grep -qx broken "$T/a/Android/wifi-ca.pem" || { echo "$output"; false; }
    cmp "$KIT/管理員用/SHA256SUMS" "$T/a/管理員用/SHA256SUMS"
}

@test "內容相同的檔案不重寫,管理員用/SHA256SUMS 不留備份" {
    save_parent_paths
    bash "$P" "$KIT" "$T/a" >/dev/null
    touch -d '2000-01-01' "$T/a/Android/wifi-ca.pem"
    echo old > "$T/a/管理員用/SHA256SUMS"
    run bash "$P" "$KIT" "$T/a"
    [ "$status" -eq 0 ]
    [ "$(stat -c %Y "$T/a/Android/wifi-ca.pem")" = "$(date -d 2000-01-01 +%s)" ]
    cmp "$KIT/管理員用/SHA256SUMS" "$T/a/管理員用/SHA256SUMS"
    check_paths "$KIT" "$T/a"
}

add_signature() {
    printf '\r\n# SIG # Begin signature block\r\n# test\r\n# SIG # End signature block\r\n' >> "$1"
}

ps1_kit() {
    export PATH="$T/bin:$PATH"
    mkdir -p "$T/kit/管理員用"
    echo new > "$T/kit/說明.txt"
    echo setup > "$T/kit/設定.ps1"
    echo mac > "$T/kit/mac.ps1"
    (cd "$T/kit" && sha256sum 說明.txt) > "$T/kit/管理員用/SHA256SUMS"
    (cd "$T/kit" && sha256sum -b 設定.ps1) >> "$T/kit/管理員用/SHA256SUMS"
    (cd "$T/kit" && sha256sum mac.ps1) >> "$T/kit/管理員用/SHA256SUMS"
}

@test "本機和遠端兩種發佈模式都保留內容相同的已簽章腳本，更新其他檔案，重跑不變" {
    ps1_kit
    cp "$T/kit/設定.ps1" "$T/signed"
    add_signature "$T/signed"
    for d in a b; do
        cp "$T/signed" "$T/$d/設定.ps1"
        touch -d 2000-01-01 "$T/$d/設定.ps1"
        stat -c '%i %y' "$T/$d/設定.ps1" > "$T/$d.stat"
    done
    for mode in PUBLISH PUBLISH_NO_SUMS; do
        printf 'OUT=kit\n%s=a\n%s=nas:%s/b\n' "$mode" "$mode" "$T" > "$T/kit.conf"
        for d in a b; do echo old > "$T/$d/說明.txt"; done
        for i in 1 2; do
            run bash "$P" --config "$T/kit.conf"
            [ "$status" -eq 0 ] || { echo "$output"; false; }
            for d in a b; do
                cmp "$T/signed" "$T/$d/設定.ps1"
                diff "$T/$d.stat" <(stat -c '%i %y' "$T/$d/設定.ps1")
                cmp "$T/kit/說明.txt" "$T/$d/說明.txt"
                if [ "$i" = 1 ]; then
                    cp -a "$T/$d" "$T/$mode-$d"
                else
                    diff -r "$T/$mode-$d" "$T/$d"
                fi
                if [ "$mode" = PUBLISH ]; then
                    (cd "$T/$d" && sha256sum -c 管理員用/SHA256SUMS)
                    grep -Fq ' *設定.ps1' "$T/$d/管理員用/SHA256SUMS"
                else
                    [ ! -e "$T/$d/管理員用/SHA256SUMS" ]
                fi
            done
        done
    done
}

@test "本機和遠端列出所有需要重新簽章的腳本，目的地保持原樣" {
    ps1_kit
    for dest in "$T/a" "nas:$T/b"; do
        d="${dest#*:}"
        echo old > "$d/說明.txt"
        for f in 設定.ps1 mac.ps1; do
            echo old > "$d/$f"
            add_signature "$d/$f"
        done
        cp -a "$d" "$d.before"
        run bash -c 'bash "$@" 2>&1 >/dev/null' _ "$P" "$T/kit" "$dest"
        [ "$status" -ne 0 ]
        for f in 設定.ps1 mac.ps1; do
            grep -Fx "錯誤:$f 已簽章，內容有更新，請先重新簽章再發佈" <<< "$output"
        done
        diff -r "$d.before" "$d"
    done
}

@test "本機和遠端照常換上已簽章的新成品，也更新未簽章的舊腳本" {
    ps1_kit
    add_signature "$T/kit/設定.ps1"
    (cd "$T/kit" && sha256sum 說明.txt 設定.ps1 mac.ps1 > 管理員用/SHA256SUMS)
    for d in a b; do
        echo old > "$T/$d/設定.ps1"
        add_signature "$T/$d/設定.ps1"
        echo old > "$T/$d/mac.ps1"
    done
    bash "$P" "$T/kit" "$T/a" "nas:$T/b"
    for d in a b; do
        cmp "$T/kit/設定.ps1" "$T/$d/設定.ps1"
        cmp "$T/kit/mac.ps1" "$T/$d/mac.ps1"
    done
}

@test "目的地的檔案是非一般檔案時停止，不改動目的地" {
    mkdir "$T/a/Android/wifi-ca.pem"
    run bash "$P" "$KIT" "$T/a"
    [ "$status" -ne 0 ]
    [[ "$output" == *wifi-ca.pem*不是一般檔案* ]]
    [ -d "$T/a/Android/wifi-ca.pem" ]
    [ ! -e "$T/a/管理員用/SHA256SUMS" ]
}

@test "目的地的檔案是符號連結時停止，不寫到別的地方" {
    echo secret > "$T/other"
    ln -s "$T/other" "$T/a/Android/wifi-ca.pem"
    run bash "$P" "$KIT" "$T/a"
    [ "$status" -ne 0 ]
    [ "$(cat "$T/other")" = secret ]
}

@test "主機名稱不能是 - 開頭(ssh 選項)" {
    PATH="$T/bin:$PATH" run bash "$P" "$KIT" "-oProxyCommand=x:$T/a"
    [ "$status" -ne 0 ]
    [ ! -e "$T/ssh-hosts" ]
}

@test "發佈後檔案大家都讀得到" {
    (umask 077; bash "$P" "$KIT" "$T/a" >/dev/null)
    rm -rf "$T/a"/*
    (umask 077; bash "$P" "$KIT" "$T/a" >/dev/null)
    [ -n "$(find "$T/a" -mindepth 2 -type f)" ]
    run find "$T/a" -mindepth 1 \( -type d ! -perm -0555 \) -o \( -type f ! -perm -0444 \)
    [ "$status" -eq 0 ]
    [ -z "$output" ] || { echo "$output"; false; }
}

@test "發佈新增的資料夾和檔案，擁有群組沒有寫入權限" {
    chmod -R g+w "$KIT"
    umask 000
    for d in "$T/c" "nas:$T/c"; do
        rm -rf "$T/c"
        mkdir "$T/c"
        run env PATH="$T/bin:$PATH" bash "$P" "$KIT" "$d"
        [ "$status" -eq 0 ] || { echo "$output"; false; }
        run find "$T/c" -mindepth 1 -perm /020
        [ -z "$output" ] || { echo "$output"; false; }
        run find "$T/c" -mindepth 1 ! -perm -444
        [ -z "$output" ] || { echo "$output"; false; }
    done
}

@test "有說明副本、中文檔名的成品也能發佈到遠端" {
    test_guide
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" >/dev/null
    mkdir -p "$T/共用 資源"
    PATH="$T/bin:$PATH" run bash "$P" "$T/kit" "nas:$T/共用 資源"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ -s "$T/共用 資源/README.md" ]
}

@test "沒給參數也沒給 --config 時停止，不讀家目錄的設定檔" {
    mkdir -p "$T/home/.config/lab-wifi"
    printf 'OUT=%s\nPUBLISH=%s\n' "$KIT" "$T/a" > "$T/home/.config/lab-wifi/kit.conf"
    run bash "$P"
    [ "$status" -ne 0 ]
    [ ! -e "$T/a/管理員用/SHA256SUMS" ]
}

@test "--config 和 --backup 一起給、沒有目的地參數時停止" {
    printf 'OUT=%s\nPUBLISH=%s\n' "$KIT" "$T/a" > "$T/kit.conf"
    run bash "$P" --config "$T/kit.conf" --backup "$T/old"
    [ "$status" -ne 0 ]
    [[ "$output" == *不再備份* ]]
    [ ! -e "$T/a/管理員用/SHA256SUMS" ]
}

@test "目的地還沒有系統資料夾時自動建立，管理員用/SHA256SUMS 列的檔案都放進去" {
    mkdir -p "$T/c"
    run bash "$P" "$KIT" "$T/c"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    for d in Windows macOS與iPhone Android Linux; do [ -d "$T/c/$d" ] || { echo "$d"; false; }; done
    (cd "$T/c" && sha256sum -c --quiet 管理員用/SHA256SUMS)
    [ "$(cd "$T/c" && find . -type f ! -path ./管理員用/SHA256SUMS | sed 's|^\./||' | sort)" = "$(sed -E 's/^[0-9a-f]{64}  //' "$KIT/管理員用/SHA256SUMS" | sort)" ]
}

@test "遠端子資料夾的舊檔直接換新，不留備份" {
    mkdir -p "$T/共用 資源/Windows/scripts"
    echo old > "$T/共用 資源/Windows/scripts/wifi-setup-windows.ps1"
    touch "$T/ssh-hosts"
    save_parent_paths
    PATH="$T/bin:$PATH" run bash "$P" "$KIT" "nas:$T/共用 資源"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    cmp "$KIT/Windows/scripts/wifi-setup-windows.ps1" "$T/共用 資源/Windows/scripts/wifi-setup-windows.ps1"
    check_paths "$KIT" "$T/共用 資源"
    (cd "$T/共用 資源" && sha256sum -c --quiet 管理員用/SHA256SUMS)
}

@test "目的地的系統資料夾是符號連結時停止，什麼都不改" {
    mkdir -p "$T/elsewhere" "$T/c"
    ln -s "$T/elsewhere" "$T/c/Linux"
    run bash "$P" "$KIT" "$T/c"
    [ "$status" -ne 0 ]
    [ -z "$(ls -A "$T/elsewhere")" ]
    [ "$(ls -A "$T/c")" = Linux ]
}

@test "目的地的系統資料夾是一般檔案時停止" {
    mkdir -p "$T/c"
    echo x > "$T/c/Linux"
    run bash "$P" "$KIT" "$T/c"
    [ "$status" -ne 0 ]
    [ "$(cat "$T/c/Linux")" = x ]
    [ "$(ls -A "$T/c")" = Linux ]
}

@test "管理員用/SHA256SUMS 的路徑有 ..、/ 開頭、空的一段時停止(檔案存在、雜湊也對)" {
    for bad in '../x' "$T/x" 'Linux//wifi-ca.pem' 'Linux/../Windows/wifi-ca.crt' './SHA256SUMS.x' 'Linux/./wifi-ca.pem'; do
        rm -rf "$T/kit" "$T/b"; mkdir -p "$T/b"; cp -r "$KIT" "$T/kit"; echo x > "$T/x"; echo y > "$T/kit/SHA256SUMS.x"
        h="$(cd "$T/kit" && sha256sum < "$bad" | cut -d' ' -f1)"
        printf '%s  %s\n' "$h" "$bad" >> "$T/kit/管理員用/SHA256SUMS"
        (cd "$T/kit" && sha256sum -c --quiet 管理員用/SHA256SUMS) || { echo "前提不成立:$bad"; false; }
        run bash "$P" "$T/kit" "$T/b"
        [ "$status" -ne 0 ] || { echo "沒擋:$bad"; false; }
        [[ "$output" == *檔名不對* ]] || { echo "$bad: $output"; false; }
        [ -z "$(ls -A "$T/b")" ]
    done
}

@test "目的地本身是符號連結時停止，不寫到別的地方" {
    mkdir -p "$T/elsewhere"
    ln -s "$T/elsewhere" "$T/c"
    run bash "$P" "$KIT" "$T/c"
    [ "$status" -ne 0 ]
    [ -z "$(ls -A "$T/elsewhere")" ]
}

@test "發佈後刪除舊版隱藏清單和 Windows 資料夾裡的舊腳本" {
    mkdir "$T/a/Windows"
    old=(.SHA256SUMS Windows/wifi-{setup,mac}-windows.{ps1,cmd})
    for f in "${old[@]}"; do echo old > "$T/a/$f"; done
    bash "$P" "$KIT" "$T/a"
    for f in "${old[@]}"; do [ ! -e "$T/a/$f" ]; done
    (cd "$T/a" && sha256sum -c --quiet 管理員用/SHA256SUMS)
}

@test "目的地還有舊版看得到的 SHA256SUMS 時，直接刪掉不備份" {
    echo old > "$T/a/SHA256SUMS"
    save_parent_paths
    run bash "$P" "$KIT" "$T/a"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ ! -e "$T/a/SHA256SUMS" ]
    check_paths "$KIT" "$T/a"
    (cd "$T/a" && sha256sum -c --quiet 管理員用/SHA256SUMS)
}

@test "目的地已有的系統資料夾不能寫入時，什麼都不改就停止" {
    [ "$(id -u)" -ne 0 ] || skip "root 不受資料夾權限限制"
    mkdir -p "$T/c/Linux"
    chmod 555 "$T/c/Linux"
    run bash "$P" "$KIT" "$T/c"
    chmod 755 "$T/c/Linux"
    [ "$status" -ne 0 ]
    [ "$(cd "$T/c" && find . -mindepth 1 | sort | tr '\n' ' ')" = "./Linux " ]
}

@test "多層子資料夾的上層是符號連結時停止，不寫到別的地方" {
    mkdir -p "$T/k2/管理員用" "$T/k2/Linux/images" "$T/elsewhere/images" "$T/c"
    echo png > "$T/k2/Linux/images/x.png"
    (cd "$T/k2" && sha256sum Linux/images/x.png > 管理員用/SHA256SUMS)
    ln -s "$T/elsewhere" "$T/c/Linux"
    run bash "$P" "$T/k2" "$T/c"
    [ "$status" -ne 0 ]
    [ -z "$(ls -A "$T/elsewhere/images")" ]
}

@test "多層子資料夾沒有時逐層建立" {
    mkdir -p "$T/k2/管理員用" "$T/k2/Linux/images" "$T/c"
    echo png > "$T/k2/Linux/images/x.png"
    (cd "$T/k2" && sha256sum Linux/images/x.png > 管理員用/SHA256SUMS)
    run bash "$P" "$T/k2" "$T/c"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(cat "$T/c/Linux/images/x.png")" = png ]
}

@test "目的地符號連結結尾有多個斜線也拒絕寫入" {
    mkdir "$T/target"
    ln -s "$T/target" "$T/link"
    for suffix in // ///; do
        run bash "$P" "$KIT" "$T/link$suffix"
        [ "$status" -ne 0 ]
        [ -z "$(ls -A "$T/target")" ]
    done
}

check_unmodified() {
    echo original > "$T/a/Linux/wifi-ca.pem"
    cp -a "$T/a" "$T/before"
    run bash "$P" "$KIT" "$T/a" "$T/b"
    [ "$status" -ne 0 ]
    diff -r "$T/before" "$T/a"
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

@test "直接移除頂層舊平放版檔案，保留清單內和其他檔案" {
    cp -r "$KIT" "$T/kit"
    echo current > "$T/kit/CONNECT.md"
    (cd "$T/kit" && sha256sum CONNECT.md >> 管理員用/SHA256SUMS)
    old=(連線說明.md wifi-mac-linux.sh wifi-mac-macos.command wifi-mac-windows.cmd wifi-mac-windows.ps1 wifi-setup-linux.sh wifi-setup-windows.cmd wifi-setup-windows.ps1 wifi-ca.pem wifi-ca.crt Old.mobileconfig Other.mobileconfig)
    for f in "${old[@]}" CONNECT.md other.md Linux/Old.mobileconfig; do echo old > "$T/a/$f"; done
    save_parent_paths
    run bash "$P" "$T/kit" "$T/a"
    [ "$status" -eq 0 ]
    grep -qx current "$T/a/CONNECT.md"
    grep -qx old "$T/a/other.md"
    grep -qx old "$T/a/Linux/Old.mobileconfig"
    for f in "${old[@]}"; do
        [ ! -e "$T/a/$f" ]
    done
    run bash "$P" "$KIT" "$T/a"
    [ "$status" -eq 0 ]
    [ ! -e "$T/a/CONNECT.md" ]
    check_paths "$KIT" "$T/a" other.md Linux/Old.mobileconfig
}

@test "新清單有 connect.md 時不備份也不移除 CONNECT.md" {
    test_guide
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" --guide-name connect.md
    echo old > "$T/a/CONNECT.md"
    save_parent_paths
    bash "$P" "$T/kit" "$T/a"
    cmp "$T/kit/connect.md" "$T/a/connect.md"
    grep -qx old "$T/a/CONNECT.md"
    check_paths "$T/kit" "$T/a" CONNECT.md
}

@test "自訂首頁檔名時直接移除舊的頂層連線說明.md" {
    test_guide
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" --guide-name guide.md
    echo old > "$T/a/連線說明.md"
    save_parent_paths
    bash "$P" "$T/kit" "$T/a"
    [ ! -e "$T/a/連線說明.md" ]
    check_paths "$T/kit" "$T/a"
    cmp "$T/kit/guide.md" "$T/a/guide.md"
}

old_system_guides=(
    Windows/連線說明-Windows.{md,pdf}
    Android/連線說明-Android.{md,pdf}
    Linux/連線說明-Linux.{md,pdf}
    macOS與iPhone/連線說明-macOS.{md,pdf}
    macOS與iPhone/連線說明-iPhone.{md,pdf}
)

@test "發佈時清掉頂層和各系統的舊連線說明，保留清單外的 README 說明" {
    old=(連線說明.{md,pdf} "${old_system_guides[@]}")
    keep=(README.{md,pdf} Windows/README.{md,pdf} Android/README.{md,pdf} Linux/README.{md,pdf}
          macOS與iPhone/README-macOS.{md,pdf} macOS與iPhone/README-iPhone.{md,pdf})
    mkdir -p "$T/a/Windows" "$T/a/macOS與iPhone"
    for f in "${old[@]}" "${keep[@]}"; do echo original > "$T/a/$f"; done
    bash "$P" "$KIT" "$T/a"
    for f in "${old[@]}"; do
        [ ! -e "$T/a/$f" ] || { echo "$f"; false; }
    done
    for f in "${keep[@]}"; do
        grep -Fxq original "$T/a/$f"
    done
}

@test "說明的 PDF 一起發佈到設定檔的每個目的地" {
    test_guide
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/guide" >/dev/null
    mkdir -p "$T/共用資源/wifi" "$T/新人資料/wifi"
    printf 'OUT=%s\nPUBLISH=%s\nPUBLISH=%s\n' "$T/kit" "$T/共用資源/wifi" "$T/新人資料/wifi" > "$T/kit.conf"
    bash "$P" --config "$T/kit.conf"
    for d in 共用資源/wifi 新人資料/wifi; do
        for f in README.pdf Windows/README.pdf macOS與iPhone/README-macOS.pdf macOS與iPhone/README-iPhone.pdf Android/README.pdf Linux/README.pdf; do
            cmp "$T/kit/$f" "$T/$d/$f" || { echo "$d/$f"; false; }
        done
    done
}

chmod_fails_for_linux() {
    cat > "$T/bin/chmod" <<'SH'
#!/bin/sh
for last; do :; done
case "$last" in Linux|*/Linux/wifi-setup-linux.sh) echo "chmod: Operation not permitted" >&2; exit 1 ;; esac
exec /bin/chmod "$@"
SH
    /bin/chmod +x "$T/bin/chmod"
}

@test "權限改不了時照常發佈，列出改不了的檔案" {
    chmod_fails_for_linux
    PATH="$T/bin:$PATH" LC_ALL=C run bash "$P" "$KIT" "$T/b"
    echo "$output"
    [ "$status" -eq 0 ]
    cmp "$KIT/Linux/wifi-setup-linux.sh" "$T/b/Linux/wifi-setup-linux.sh"
    grep -qx '  Linux' <<< "$output"
    grep -qx '  Linux/wifi-setup-linux.sh' <<< "$output"
    ! grep -q '^  管理員用' <<< "$output" || false
    [[ "$output" == *"could not change permissions"* ]]
}

@test "經 ssh 發佈時權限改不了也照常發佈並依系統語言列出" {
    chmod_fails_for_linux
    PATH="$T/bin:$PATH" LC_ALL= LC_MESSAGES= LANG=zh_TW.UTF-8 run bash "$P" "$KIT" "nas:$T/b"
    echo "$output"
    [ "$status" -eq 0 ]
    cmp "$KIT/Linux/wifi-setup-linux.sh" "$T/b/Linux/wifi-setup-linux.sh"
    grep -qx '  Linux/wifi-setup-linux.sh' <<< "$output"
    [[ "$output" == *"權限改不了"* ]]
}

@test "權限都改得了時不列清單" {
    run bash "$P" "$KIT" "$T/b"
    [ "$status" -eq 0 ]
    [[ "$output" != *"could not change permissions"* ]]
    [[ "$output" != *"權限改不了"* ]]
}
