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
    mkdir -p "$T/a" "$T/b" "$T/bin" "$T/home" "$T/remote-bin"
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

@test "publish-kit.sh 沒有註解,--help 顯示用法" {
    ! grep -nE '^[[:space:]]*#([^!]|$)|[[:space:]]#[[:space:]]' "$P"
    run bash "$P" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *SHA256SUMS* ]]
}

@test "複製 SHA256SUMS 列的檔案到每個資料夾，並核對" {
    run bash "$P" "$KIT" "$T/a" "$T/b"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    for d in a b; do
        (cd "$T/$d" && sha256sum -c --quiet SHA256SUMS)
        [ -s "$T/$d/SHA256SUMS" ]
    done
}

@test "內容不同的舊檔先備份成 .bak-<時間>,相同的不備份" {
    echo old > "$T/a/wifi-setup-linux.sh"
    cp "$KIT/wifi-ca.pem" "$T/a/wifi-ca.pem"
    echo keep > "$T/a/other.txt"
    run bash "$P" "$KIT" "$T/a"
    [ "$status" -eq 0 ]
    b=("$T"/a/wifi-setup-linux.sh.bak-*)
    [ -f "${b[0]}" ] && [ "$(cat "${b[0]}")" = old ]
    ! ls "$T"/a/wifi-ca.pem.bak-* 2>/dev/null
    [ "$(cat "$T/a/other.txt")" = keep ]
}

@test "資料夾不存在時停止(隨身碟沒插、NAS 沒掛上)" {
    run bash "$P" "$KIT" "$T/a" "$T/nope"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$T/nope"* ]]
}

@test "成品的 SHA256SUMS 對不上時停止，不發佈" {
    cp -r "$KIT" "$T/kit"
    echo x >> "$T/kit/wifi-setup-linux.sh"
    run bash "$P" "$T/kit" "$T/a"
    [ "$status" -ne 0 ]
    [ ! -e "$T/a/wifi-setup-linux.sh" ]
}

@test "主機:路徑 用 ssh 發佈，路徑可以有中文和空白" {
    mkdir -p "$T/共用 資源"
    echo old > "$T/共用 資源/wifi-ca.pem"
    PATH="$T/bin:$PATH" run bash "$P" "$KIT" "nas-host:$T/共用 資源"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -qx nas-host "$T/ssh-hosts"
    (cd "$T/共用 資源" && sha256sum -c --quiet SHA256SUMS)
    ls "$T/共用 資源"/wifi-ca.pem.bak-* >/dev/null
}

@test "--config 的 PUBLISH 列出發佈位置,OUT 是成品" {
    printf 'OUT=%s\nPUBLISH=%s\nPUBLISH=%s\n' "$KIT" "$T/a" "$T/b" > "$T/kit.conf"
    run bash "$P" --config "$T/kit.conf"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ -s "$T/a/SHA256SUMS" ] && [ -s "$T/b/SHA256SUMS" ]
}

@test "內容相同的檔案不重寫,SHA256SUMS 不留備份" {
    bash "$P" "$KIT" "$T/a" >/dev/null
    touch -d '2000-01-01' "$T/a/wifi-ca.pem"
    echo old > "$T/a/SHA256SUMS"
    run bash "$P" "$KIT" "$T/a"
    [ "$status" -eq 0 ]
    [ "$(stat -c %Y "$T/a/wifi-ca.pem")" = "$(date -d 2000-01-01 +%s)" ]
    ! ls "$T"/a/SHA256SUMS.bak-* 2>/dev/null
}

@test "已經有同名的備份時不覆蓋" {
    echo old > "$T/a/wifi-setup-linux.sh"
    ts="$(date +%Y%m%d-%H%M)"
    for s in 00 01 02 03 04 05 06 07 08 09 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59; do
        echo keep > "$T/a/wifi-setup-linux.sh.bak-$ts$s"
    done
    run bash "$P" "$KIT" "$T/a"
    [ "$status" -eq 0 ]
    [ "$(grep -lx keep "$T"/a/wifi-setup-linux.sh.bak-* | wc -l)" -eq 60 ]
    grep -lx old "$T"/a/wifi-setup-linux.sh.bak-* >/dev/null
}

@test "目的地的檔案是符號連結時停止，不寫到別的地方" {
    echo secret > "$T/other"
    ln -s "$T/other" "$T/a/wifi-ca.pem"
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
    for f in "$T"/a/*; do [ "$(( 0$(stat -c %a "$f") & 044 ))" -eq 36 ] || { stat -c '%a %n' "$f"; false; }; done
}

@test "有說明副本、中文檔名的成品也能發佈到遠端" {
    t="$(grep -oE '([0-9A-F]{2}:){31}[0-9A-F]{2}' /repo/radius/CONNECT.md | head -n1)"
    s1="$(grep -oE '`[0-9A-F]{40}`' /repo/radius/CONNECT.md | head -n1 | tr -d '`')"
    sed -e "s/$t/$(openssl x509 -in "$CA" -noout -fingerprint -sha256 | sed 's/.*=//')/g" \
        -e "s/$s1/$(openssl x509 -in "$CA" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')/g" /repo/radius/CONNECT.md > "$T/g.md"
    bash "$B" --ssid LabWiFi --ca "$CA" --out "$T/kit" --guide "$T/g.md" >/dev/null
    mkdir -p "$T/共用 資源"
    PATH="$T/bin:$PATH" run bash "$P" "$T/kit" "nas:$T/共用 資源"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ -s "$T/共用 資源/連線說明.md" ]
}
