#!/usr/bin/env bats

TPL=/repo/radius/client/templates/wifi-setup-linux.sh

setup_file() {
    export KIT="$BATS_FILE_TMPDIR/kit"
    bash /repo/radius/client/build-kit.sh --ssid LabWiFi --ca /repo/radius/client/test/fixtures/test-ca.pem --out "$KIT" >/dev/null
}

setup() {
    S="$KIT/wifi-setup-linux.sh"
    T="$(mktemp -d)"
    mkdir -p "$T/bin" "$T/home"
    export T HOME="$T/home" XDG_DATA_HOME="$T/home/.local/share" PATH="$T/bin:$PATH" USER=alice
    cat > "$T/bin/nmcli" <<'EOF'
#!/bin/bash
n=$(( $(cat "$T/n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$T/n"
printf '%s\n' "$*" >> "$T/calls"
if [ ! -t 0 ]; then cat > "$T/stdin.$n"; fi
case "$*" in
    "-g 802-11-wireless.ssid connection show "*)
        [ -n "${EXIST_SSID:-}" ] || exit 10
        echo "$EXIST_SSID" ;;
    "connection up "*) exit "${UP_RC:-0}" ;;
esac
exit 0
EOF
    chmod +x "$T/bin/nmcli"
}
teardown() { rm -rf "$T"; }

calls() { cat "$T/calls" 2>/dev/null || true; }
add_call() { grep '^connection add ' "$T/calls"; }
ca_path() { echo "$XDG_DATA_HOME/lab-wifi/wifi-ca.pem"; }

@test "--help 顯示用法" {
    run bash "$S" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *--user* ]]
    [[ "$output" == *--remove* ]]
}

@test "範本沒有註解，也沒有寫死 SSID 或 CA" {
    ! grep -nE '^[[:space:]]*#([^!]|$)|[[:space:]]#[[:space:]]' "$TPL"
    ! grep -n 'BEGIN CERTIFICATE' "$TPL"
    grep -q '^SSID="__WIFI_SSID__"$' "$TPL"
}

@test "內嵌的 CA 是產生時給的 CA" {
    sed -n '/^-----BEGIN CERTIFICATE-----$/,/^-----END CERTIFICATE-----$/p' "$S" > "$T/embedded.pem"
    cmp "$T/embedded.pem" "$KIT/wifi-ca.pem"
    [ "$(openssl x509 -in "$T/embedded.pem" -noout -fingerprint -sha256)" = "$(openssl x509 -in /repo/radius/client/test/fixtures/test-ca.pem -noout -fingerprint -sha256)" ]
}

@test "建立連線:TTLS + PAP、匿名身分、CA、伺服器名稱、WPA2/WPA3 Enterprise、PMF" {
    run bash "$S" --user alice <<< 'pw-secret'
    [ "$status" -eq 0 ]
    a="$(add_call)"
    for want in "type wifi" "con-name LabWiFi" "ssid LabWiFi" "wifi-sec.key-mgmt wpa-eap" "wifi-sec.pmf optional" \
        "802-1x.eap ttls" "802-1x.phase2-auth pap" "802-1x.identity alice" "802-1x.anonymous-identity anonymous" \
        "802-1x.ca-cert $(ca_path)" "802-1x.domain-suffix-match radius.wifi.lan" "802-1x.password-flags 1" \
        "connection.permissions user:$(id -un)"; do
        [[ "$a" == *"$want"* ]] || { echo "少了:$want"; echo "$a"; false; }
    done
}

@test "CA 寫到使用者目錄，內容和 repo 一樣" {
    run bash "$S" --user alice <<< 'pw'
    [ "$status" -eq 0 ]
    cmp "$(ca_path)" "$KIT/wifi-ca.pem"
}

@test "密碼不出現在任何 nmcli 參數，從 stdin 交給 nmcli connection edit" {
    run bash "$S" --user alice <<< 'pw-secret'
    [ "$status" -eq 0 ]
    ! grep -F pw-secret "$T/calls"
    grep -qx 'connection edit LabWiFi' "$T/calls"
    n="$(grep -nx 'connection edit LabWiFi' "$T/calls" | cut -d: -f1)"
    grep -qx 'set 802-1x.password pw-secret' "$T/stdin.$n"
    grep -qx 'save persistent' "$T/stdin.$n"
    [[ "$output" != *pw-secret* ]]
}

@test "設定完會連線" {
    run bash "$S" --user alice <<< 'pw'
    [ "$status" -eq 0 ]
    grep -qx 'connection up LabWiFi' "$T/calls"
}

@test "--ifname 綁定網卡" {
    run bash "$S" --user alice --ifname wlan9 <<< 'pw'
    [ "$status" -eq 0 ]
    [[ "$(add_call)" == *"ifname wlan9"* ]]
    grep -qx 'connection up LabWiFi ifname wlan9' "$T/calls"
}

@test "--name 改連線名稱" {
    run bash "$S" --user alice --name wifi-tmp <<< 'pw'
    [ "$status" -eq 0 ]
    [[ "$(add_call)" == *"con-name wifi-tmp"* ]]
    grep -qx 'connection up wifi-tmp' "$T/calls"
}

@test "--ask-every-time 不存密碼，也不讀密碼" {
    run bash "$S" --user alice --ask-every-time --no-connect < /dev/null
    [ "$status" -eq 0 ]
    [[ "$(add_call)" == *"802-1x.password-flags 2"* ]]
    ! grep -q '^connection edit' "$T/calls"
    ! grep -q '^connection up' "$T/calls"
}

@test "沒給 --user 時從輸入讀帳號" {
    run bash "$S" <<< $'bob\npw'
    [ "$status" -eq 0 ]
    [[ "$(add_call)" == *"802-1x.identity bob"* ]]
}

@test "帳號含空白或特殊字元時停止，不建立連線" {
    for u in 'a b' 'a;b' '' '-x' 'a"b'; do
        run bash "$S" --user "$u" <<< 'pw'
        [ "$status" -ne 0 ] || { echo "沒擋:$u"; false; }
    done
    ! grep -q '^connection add' "$T/calls"
}

@test "空密碼時停止" {
    run bash "$S" --user alice <<< ''
    [ "$status" -ne 0 ]
    ! grep -q '^connection add' "$T/calls"
}

@test "重跑:同名而且是 LabWiFi 的連線先刪掉再建" {
    EXIST_SSID=LabWiFi run bash "$S" --user alice <<< 'pw'
    [ "$status" -eq 0 ]
    d="$(grep -nx 'connection delete LabWiFi' "$T/calls" | cut -d: -f1)"
    a="$(grep -n '^connection add ' "$T/calls" | cut -d: -f1)"
    [ -n "$d" ] && [ "$d" -lt "$a" ]
}

@test "同名但不是 LabWiFi 的連線不動，停止" {
    EXIST_SSID=Other run bash "$S" --user alice <<< 'pw'
    [ "$status" -ne 0 ]
    ! grep -q '^connection delete' "$T/calls"
    ! grep -q '^connection add' "$T/calls"
}

@test "連線失敗時回傳非 0" {
    UP_RC=4 run bash "$S" --user alice <<< 'pw'
    [ "$status" -ne 0 ]
}

@test "--remove 刪掉自己的連線和 CA" {
    bash "$S" --user alice --no-connect <<< 'pw'
    EXIST_SSID=LabWiFi run bash "$S" --remove
    [ "$status" -eq 0 ]
    grep -qx 'connection delete LabWiFi' "$T/calls"
    [ ! -e "$(ca_path)" ]
}

@test "--remove 不刪 SSID 不同的同名連線" {
    EXIST_SSID=Other run bash "$S" --remove
    [ "$status" -ne 0 ]
    ! grep -q '^connection delete' "$T/calls"
}

@test "--remove 時沒有連線也不算錯" {
    run bash "$S" --remove
    [ "$status" -eq 0 ]
}

@test "CA 檔案被改過時停止" {
    mkdir -p "$T/fake"
    sed '0,/^MII/s/^MII/MIJ/' "$S" > "$T/fake/wifi-setup-linux.sh"
    run bash "$T/fake/wifi-setup-linux.sh" --user alice <<< 'pw'
    [ "$status" -ne 0 ]
    ! grep -q '^connection add' "$T/calls"
}

@test "沒有 nmcli 時停止並說明" {
    rm "$T/bin/nmcli"
    PATH="$T/bin:/usr/bin:/bin" run bash "$S" --user alice <<< 'pw'
    [ "$status" -ne 0 ]
    [[ "$output" == *NetworkManager* ]]
}

@test "shellcheck 沒有警告" {
    shellcheck "$S"
}
