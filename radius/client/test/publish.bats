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
    mkdir -p "$T/a" "$T/b" "$T/bin"
    export T
    cat > "$T/bin/ssh" <<'SH'
#!/bin/bash
printf '%s\n' "$1" >> "$T/ssh-hosts"
shift
exec bash -c "$*"
SH
    chmod +x "$T/bin/ssh"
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
    echo old > "$T/共用 資源/SHA256SUMS"
    PATH="$T/bin:$PATH" run bash "$P" "$KIT" "nas-host:$T/共用 資源"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -qx nas-host "$T/ssh-hosts"
    (cd "$T/共用 資源" && sha256sum -c --quiet SHA256SUMS)
    ls "$T/共用 資源"/SHA256SUMS.bak-* >/dev/null
}

@test "--config 的 PUBLISH 列出發佈位置,OUT 是成品" {
    printf 'OUT=%s\nPUBLISH=%s\nPUBLISH=%s\n' "$KIT" "$T/a" "$T/b" > "$T/kit.conf"
    run bash "$P" --config "$T/kit.conf"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ -s "$T/a/SHA256SUMS" ] && [ -s "$T/b/SHA256SUMS" ]
}
