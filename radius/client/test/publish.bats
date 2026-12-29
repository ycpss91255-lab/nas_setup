#!/usr/bin/env bats

B=/repo/radius/client/build-kit.sh
P=/repo/radius/client/publish-kit.sh
CA=/repo/radius/client/test/fixtures/test-ca.pem

setup_file() {
    export KIT="$BATS_FILE_TMPDIR/kit"
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$KIT" >/dev/null
}

setup() {
    T="$(mktemp -d)"
    mkdir -p "$T/a" "$T/b" "$T/bin" "$T/home" "$T/remote-bin" "$T/bk"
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
    [[ "$output" == *SHA256SUMS* ]]
}

@test "複製 SHA256SUMS 列的檔案到每個資料夾，並核對" {
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/a" "$T/b"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    for d in a b; do
        (cd "$T/$d" && sha256sum -c --quiet SHA256SUMS)
        [ -s "$T/$d/SHA256SUMS" ]
    done
}

@test "內容不同的舊檔備份到 --backup 的 <位置>-<日期>/,目的地不留 .bak,相同的不備份" {
    echo old > "$T/a/wifi-setup-linux.sh"
    cp "$KIT/wifi-ca.pem" "$T/a/wifi-ca.pem"
    echo keep > "$T/a/other.txt"
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/a"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(cat "$T/bk/old-$DAY/wifi-setup-linux.sh")" = old ]
    [ ! -e "$T/bk/old-$DAY/wifi-ca.pem" ]
    ! find "$T/a" -name '*.bak*' | grep .
    [ "$(cat "$T/a/other.txt")" = keep ]
}

@test "沒給備份位置時停止，什麼都不改" {
    echo old > "$T/a/wifi-setup-linux.sh"
    run bash "$P" "$KIT" "$T/a"
    [ "$status" -ne 0 ]
    [ "$(cat "$T/a/wifi-setup-linux.sh")" = old ]
}

@test "備份位置的上一層不存在時，發佈前就停止" {
    echo old > "$T/a/wifi-setup-linux.sh"
    run bash "$P" --backup "$T/nope/old" "$KIT" "$T/a"
    [ "$status" -ne 0 ]
    [ "$(cat "$T/a/wifi-setup-linux.sh")" = old ]
}

@test "資料夾不存在時停止(隨身碟沒插、NAS 沒掛上)" {
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/a" "$T/nope"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$T/nope"* ]]
}

@test "成品的 SHA256SUMS 對不上時停止，不發佈" {
    cp -r "$KIT" "$T/kit"
    echo x >> "$T/kit/wifi-setup-linux.sh"
    run bash "$P" --backup "$T/bk/old" "$T/kit" "$T/a"
    [ "$status" -ne 0 ]
    [ ! -e "$T/a/wifi-setup-linux.sh" ]
}

@test "主機:路徑 用 ssh 發佈，路徑可以有中文和空白" {
    mkdir -p "$T/共用 資源"
    echo old > "$T/共用 資源/wifi-ca.pem"
    PATH="$T/bin:$PATH" run bash "$P" --backup "$T/bk/old" "$KIT" "nas-host:$T/共用 資源"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -qx nas-host "$T/ssh-hosts"
    (cd "$T/共用 資源" && sha256sum -c --quiet SHA256SUMS)
    [ "$(cat "$T/bk/old-$DAY/wifi-ca.pem")" = old ]
    ! find "$T/共用 資源" -name '*.bak*' | grep .
}

@test "--config 的 PUBLISH 列出發佈位置,OUT 是成品" {
    mkdir -p "$T/bk2"
    echo olda > "$T/a/wifi-ca.pem"; echo oldb > "$T/b/wifi-ca.pem"
    printf 'OUT=%s\nPUBLISH=%s\nPUBLISH_BACKUP=%s\nPUBLISH=%s\nPUBLISH_BACKUP=%s\n' "$KIT" "$T/a" "$T/bk/a" "$T/b" "$T/bk2/b" > "$T/kit.conf"
    run bash "$P" --config "$T/kit.conf"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ -s "$T/a/SHA256SUMS" ] && [ -s "$T/b/SHA256SUMS" ]
    [ "$(cat "$T/bk/a-$DAY/wifi-ca.pem")" = olda ]
    [ "$(cat "$T/bk2/b-$DAY/wifi-ca.pem")" = oldb ]
}

@test "內容相同的檔案不重寫,SHA256SUMS 不留備份" {
    bash "$P" --backup "$T/bk/old" "$KIT" "$T/a" >/dev/null
    touch -d '2000-01-01' "$T/a/wifi-ca.pem"
    echo old > "$T/a/SHA256SUMS"
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/a"
    [ "$status" -eq 0 ]
    [ "$(stat -c %Y "$T/a/wifi-ca.pem")" = "$(date -d 2000-01-01 +%s)" ]
    [ ! -e "$T/bk/old-$DAY/SHA256SUMS" ]
}

@test "同一天再發佈，已經有的備份不覆蓋" {
    mkdir -p "$T/bk/old-$DAY"
    echo keep > "$T/bk/old-$DAY/wifi-setup-linux.sh"
    echo old > "$T/a/wifi-setup-linux.sh"
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/a"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(cat "$T/bk/old-$DAY/wifi-setup-linux.sh")" = keep ]
    grep -lx old "$T/bk/old-$DAY"/wifi-setup-linux.sh.* >/dev/null
}

@test "目的地的檔案是符號連結時停止，不寫到別的地方" {
    echo secret > "$T/other"
    ln -s "$T/other" "$T/a/wifi-ca.pem"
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
    for f in "$T"/a/*; do [ "$(( 0$(stat -c %a "$f") & 044 ))" -eq 36 ] || { stat -c '%a %n' "$f"; false; }; done
}

@test "有說明副本、中文檔名的成品也能發佈到遠端" {
    t="$(grep -oE '([0-9A-F]{2}:){31}[0-9A-F]{2}' /repo/radius/CONNECT.md | head -n1)"
    s1="$(grep -oE '`[0-9A-F]{40}`' /repo/radius/CONNECT.md | head -n1 | tr -d '`')"
    sed -e "s/$t/$(openssl x509 -in "$CA" -noout -fingerprint -sha256 | sed 's/.*=//')/g" \
        -e "s/$s1/$(openssl x509 -in "$CA" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')/g" /repo/radius/CONNECT.md > "$T/g.md"
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/g.md" >/dev/null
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
    [ ! -e "$T/a/SHA256SUMS" ]
}

@test "備份位置結尾有 / 也放在 <位置>-<日期>/" {
    echo old > "$T/a/wifi-ca.pem"
    run bash "$P" --backup "$T/bk/old/" "$KIT" "$T/a"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(cat "$T/bk/old-$DAY/wifi-ca.pem")" = old ]
}

@test "備份位置不能是 / 或在目的地裡面" {
    echo old > "$T/a/wifi-ca.pem"
    for b in / "$T/a/old" "$T/a/"; do
        run bash "$P" --backup "$b" "$KIT" "$T/a"
        [ "$status" -ne 0 ] || { echo "沒擋:$b"; false; }
    done
    [ "$(cat "$T/a/wifi-ca.pem")" = old ]
}

@test "日期備份資料夾是符號連結時停止" {
    mkdir -p "$T/elsewhere"
    ln -s "$T/elsewhere" "$T/bk/old-$DAY"
    echo old > "$T/a/wifi-ca.pem"
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/a"
    [ "$status" -ne 0 ]
    [ -z "$(ls -A "$T/elsewhere")" ]
    [ "$(cat "$T/a/wifi-ca.pem")" = old ]
}

@test "備份檔名被懸空的符號連結佔住時不寫進去" {
    mkdir -p "$T/bk/old-$DAY"
    ln -s "$T/nowhere" "$T/bk/old-$DAY/wifi-ca.pem"
    echo old > "$T/a/wifi-ca.pem"
    run bash "$P" --backup "$T/bk/old" "$KIT" "$T/a"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ ! -e "$T/nowhere" ]
    grep -lx old "$T/bk/old-$DAY"/wifi-ca.pem.* >/dev/null
}

@test "--config 和 --backup 一起給、沒有目的地參數時停止" {
    printf 'OUT=%s\nPUBLISH=%s\nPUBLISH_BACKUP=%s\n' "$KIT" "$T/a" "$T/bk/a" > "$T/kit.conf"
    run bash "$P" --config "$T/kit.conf" --backup "$T/bk/x"
    [ "$status" -ne 0 ]
    [ ! -e "$T/a/SHA256SUMS" ]
}
