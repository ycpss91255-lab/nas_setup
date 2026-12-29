#!/usr/bin/env bats

TPL=/repo/radius/client/templates/wifi-setup-linux.sh

setup_file() {
    export KIT="$BATS_FILE_TMPDIR/kit"
    bash /repo/radius/client/build-kit.sh --ssid LabWiFi --ca /repo/radius/client/test/fixtures/test-ca.pem --out "$KIT" >/dev/null
}

setup() {
    S="$KIT/Linux/wifi-setup-linux.sh"
    T="$(mktemp -d)"
    mkdir -p "$T/bin" "$T/home"
    export T HOME="$T/home" XDG_DATA_HOME="$T/home/.local/share" PATH="$T/bin:$PATH" USER=alice
    cat > "$T/bin/nmcli" <<'EOF'
#!/bin/bash
n=$(( $(cat "$T/n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$T/n"
printf '%s\n' "$*" >> "$T/calls"
printf '%s\n' "${PASSWORD-}" "${stored-}" >> "$T/env-seen"
if [ ! -t 0 ]; then cat > "$T/stdin.$n"; fi
case "$*" in
    "-g connection.uuid connection show "*)
        [ -n "${NM_DOWN:-}" ] && exit 8
        if [ -e "$T/added" ]; then echo uuid-new
        elif [ -n "${EXIST_UUID:-}" ]; then echo "$EXIST_UUID"
        else exit 10; fi ;;
    "connection add "*) touch "$T/added" ;;
    "connection delete "*) [ -n "${NM_DOWN:-}" ] && exit 8; rm -f "$T/added"; unset EXIST_UUID ;;
    "connection edit "*)
        printf '%s\n' "${XDG_CACHE_HOME:-}" > "$T/edit-cache"
        [ -n "${INTERRUPT:-}" ] && { kill -TERM "$PPID"; exit 1; }
        [ -d "${XDG_CACHE_HOME:-/nonexistent}" ] && echo yes > "$T/edit-cache-existed"
        sed -n 's/^set 802-1x.password //p' "$T/stdin.$n" > "$T/stored" ;;
    "-s -g 802-1x.password connection show "*)
        [ -z "${BROKEN_STORE:-}" ] && sed 's/\\/\\\\/g; s/:/\\:/g' "$T/stored" 2>/dev/null ;;
    "-s -t -f 802-1x.password connection show "*)
        [ -z "${BROKEN_STORE:-}" ] && sed 's/^/802-1x.password:/' "$T/stored" 2>/dev/null ;;
    "--version") echo "nmcli tool, version ${NM_VERSION:-1.46.0}" ;;
    "connection up "*) exit "${UP_RC:-0}" ;;
esac
exit 0
EOF
    chmod +x "$T/bin/nmcli"
    cat > "$T/bin/id" <<'EOF'
#!/bin/bash
case "$*" in
    -u) echo "${FAKE_UID:-1000}" ;;
    -un) echo alice ;;
    *) exec /usr/bin/id "$@" ;;
esac
EOF
    chmod +x "$T/bin/id"
    cat > "$T/bin/stat" <<'EOF'
#!/bin/bash
if [ "$1 $2" = "-f -c" ] && [ "$3" = "%T" ]; then echo "${FAKE_FSTYPE:-ext2/ext3}"; exit 0; fi
exec /usr/bin/stat "$@"
EOF
    chmod +x "$T/bin/stat"
    printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$T/restorecon"\n' > "$T/bin/restorecon"
    chmod +x "$T/bin/restorecon"
}
teardown() { rm -rf "$T"; }

calls() { cat "$T/calls" 2>/dev/null || true; }
add_call() { grep '^connection add ' "$T/calls"; }
ca_path() { echo "$HOME/.cert/lab-wifi-ca.pem"; }
record() { mkdir -p "$XDG_DATA_HOME/lab-wifi"; echo "$2" > "$XDG_DATA_HOME/lab-wifi/$1.uuid"; }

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
    cmp "$T/embedded.pem" "$KIT/Linux/wifi-ca.pem"
    [ "$(openssl x509 -in "$T/embedded.pem" -noout -fingerprint -sha256)" = "$(openssl x509 -in /repo/radius/client/test/fixtures/test-ca.pem -noout -fingerprint -sha256)" ]
}

@test "建立連線:TTLS + PAP、匿名身分、CA、伺服器名稱、WPA2/WPA3 Enterprise、PMF" {
    run bash "$S" --user alice <<< 'pw-secret'
    [ "$status" -eq 0 ]
    a="$(add_call)"
    for want in "type wifi" "con-name LabWiFi" "ssid LabWiFi" "wifi-sec.key-mgmt wpa-eap" "wifi-sec.pmf optional" \
        "802-1x.eap ttls" "802-1x.phase2-auth pap" "802-1x.identity alice" "802-1x.anonymous-identity anonymous" \
        "802-1x.ca-cert $(ca_path)" "802-1x.domain-match radius.wifi.lan" "802-1x.password-flags 1" \
        "connection.permissions user:$(id -un)"; do
        [[ "$a" == *"$want"* ]] || { echo "少了:$want"; echo "$a"; false; }
    done
}

@test "CA 寫到使用者目錄，內容和 repo 一樣" {
    run bash "$S" --user alice <<< 'pw'
    [ "$status" -eq 0 ]
    cmp "$(ca_path)" "$KIT/Linux/wifi-ca.pem"
}

@test "密碼不出現在任何 nmcli 參數，從 stdin 交給 nmcli connection edit" {
    run bash "$S" --user alice <<< 'pw-secret'
    [ "$status" -eq 0 ]
    ! grep -F pw-secret "$T/calls"
    grep -qx 'connection edit uuid uuid-new' "$T/calls"
    n="$(grep -nx 'connection edit uuid uuid-new' "$T/calls" | cut -d: -f1)"
    grep -qx 'set 802-1x.password pw-secret' "$T/stdin.$n"
    grep -qx 'save persistent' "$T/stdin.$n"
    [[ "$output" != *pw-secret* ]]
}

@test "nmcli connection edit 的指令紀錄寫到暫存目錄，用完刪掉，不留在 ~/.cache" {
    run bash "$S" --user alice <<< 'pw-secret'
    [ "$status" -eq 0 ]
    c="$(cat "$T/edit-cache")"
    [ -n "$c" ] && [[ "$c" != "$HOME/.cache"* ]]
    [ "$(cat "$T/edit-cache-existed")" = yes ]
    [ ! -e "$c" ]
    ! grep -rF pw-secret "$HOME" 2>/dev/null
}

@test "存完密碼會讀回確認，不一樣就刪掉連線並停止" {
    BROKEN_STORE=1 run bash "$S" --user alice <<< 'pw-secret'
    [ "$status" -ne 0 ]
    grep -qx 'connection delete uuid-new' "$T/calls"
    ! grep -q '^connection up' "$T/calls"
    [[ "$output" != *pw-secret* ]]
}

@test "密碼有冒號和反斜線時照樣存好、讀回比對成功" {
    pw='a:b\c:\\d'
    run bash "$S" --user alice <<< "$pw"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(cat "$T/stored")" = "$pw" ]
    ! grep -q '^connection delete' "$T/calls"
    grep -qx 'connection up uuid uuid-new' "$T/calls"
}

@test "NetworkManager 1.24 以上用 domain-match,較舊的用 domain-suffix-match" {
    for row in "1.22.10 domain-suffix-match domain-match" "1.23.90 domain-suffix-match domain-match" \
        "1.24.0 domain-match domain-suffix-match" "1.54.3 domain-match domain-suffix-match" "2.0.0 domain-match domain-suffix-match"; do
        read -r ver want not <<< "$row"
        rm -f "$T/calls" "$T/added"
        NM_VERSION="$ver" run bash "$S" --user alice --no-connect <<< 'pw'
        [ "$status" -eq 0 ] || { echo "$ver: $output"; false; }
        a="$(add_call)"
        [[ "$a" == *" 802-1x.$want radius.wifi.lan"* ]] || { echo "$ver 少了 $want"; echo "$a"; false; }
        [[ "$a" != *" 802-1x.$not "* ]] || { echo "$ver 多了 $not"; echo "$a"; false; }
    done
}

@test "看不懂 nmcli 版本時停止" {
    NM_VERSION=garbage run bash "$S" --user alice <<< 'pw'
    [ "$status" -ne 0 ]
    ! grep -q '^connection add' "$T/calls"
}

@test "用 root 執行時停止" {
    FAKE_UID=0 run bash "$S" --user alice <<< 'pw'
    [ "$status" -ne 0 ]
    [[ "$output" == *root* ]]
    ! grep -q '^connection add' "$T/calls"
    FAKE_UID=0 run bash "$S" --remove
    [ "$status" -ne 0 ]
}

@test "家目錄在網路磁碟時停止，不建立連線" {
    for fs in nfs nfs4 cifs smb2; do
        rm -f "$T/calls"
        FAKE_FSTYPE="$fs" run bash "$S" --user alice <<< 'pw'
        [ "$status" -ne 0 ] || { echo "沒擋:$fs"; false; }
        [[ "$output" == */etc* ]]
        ! grep -q '^connection add' "$T/calls"
        [ ! -e "$(ca_path)" ]
    done
}

@test "存密碼時被中斷，指令紀錄的暫存目錄也會刪掉" {
    INTERRUPT=1 run bash "$S" --user alice <<< 'pw-secret'
    [ "$status" -ne 0 ]
    c="$(cat "$T/edit-cache")"
    [ -n "$c" ]
    [ ! -e "$c" ]
    grep -qx 'connection delete uuid-new' "$T/calls"
    [ ! -e "$XDG_DATA_HOME/lab-wifi/LabWiFi.uuid" ]
}

@test "密碼前後有空白時停止(nmcli 會把空白去掉)" {
    for pw in ' pw' 'pw ' $'pw\t'; do
        run bash "$S" --user alice <<< "$pw"
        [ "$status" -ne 0 ] || { echo "沒擋:[$pw]"; false; }
    done
    ! grep -q '^connection add' "$T/calls"
}

@test "設定完會連線" {
    run bash "$S" --user alice <<< 'pw'
    [ "$status" -eq 0 ]
    grep -qx 'connection up uuid uuid-new' "$T/calls"
}

@test "--ifname 綁定網卡" {
    run bash "$S" --user alice --ifname wlan9 <<< 'pw'
    [ "$status" -eq 0 ]
    [[ "$(add_call)" == *"ifname wlan9"* ]]
    grep -qx 'connection up uuid uuid-new ifname wlan9' "$T/calls"
}

@test "--name 改連線名稱" {
    run bash "$S" --user alice --name wifi-tmp <<< 'pw'
    [ "$status" -eq 0 ]
    [[ "$(add_call)" == *"con-name wifi-tmp"* ]]
    grep -qx 'connection up uuid uuid-new' "$T/calls"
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

@test "重跑:這個腳本建立的同名連線先刪掉再建" {
    record LabWiFi uuid-old
    EXIST_UUID=uuid-old run bash "$S" --user alice <<< 'pw'
    [ "$status" -eq 0 ]
    d="$(grep -nx 'connection delete uuid-old' "$T/calls" | cut -d: -f1)"
    a="$(grep -n '^connection add ' "$T/calls" | cut -d: -f1)"
    [ -n "$d" ] && [ "$d" -lt "$a" ]
    [ "$(cat "$XDG_DATA_HOME/lab-wifi/LabWiFi.uuid")" = uuid-new ]
}

@test "同名但不是這個腳本建立的連線不動，停止，也不寫 CA" {
    EXIST_UUID=someone-else run bash "$S" --user alice <<< 'pw'
    [ "$status" -ne 0 ]
    ! grep -q '^connection delete' "$T/calls"
    ! grep -q '^connection add' "$T/calls"
    [ ! -e "$(ca_path)" ]
}

@test "紀錄的 UUID 和現在的連線不同時不動" {
    record LabWiFi uuid-old
    EXIST_UUID=someone-else run bash "$S" --user alice <<< 'pw'
    [ "$status" -ne 0 ]
    ! grep -q '^connection delete' "$T/calls"
}

@test "連線失敗時回傳非 0" {
    UP_RC=4 run bash "$S" --user alice <<< 'pw'
    [ "$status" -ne 0 ]
}

@test "--remove 刪掉自己的連線和 CA" {
    bash "$S" --user alice --no-connect <<< 'pw'
    run bash "$S" --remove
    [ "$status" -eq 0 ]
    grep -qx 'connection delete uuid-new' "$T/calls"
    [ ! -e "$(ca_path)" ]
    [ ! -e "$XDG_DATA_HOME/lab-wifi/LabWiFi.uuid" ]
}

@test "--remove 不刪不是這個腳本建立的同名連線" {
    EXIST_UUID=someone-else run bash "$S" --remove
    [ "$status" -ne 0 ]
    ! grep -q '^connection delete' "$T/calls"
}

@test "--remove 時還有其他自己建立的連線，CA 留著" {
    bash "$S" --user alice --no-connect <<< 'pw'
    record other uuid-other
    run bash "$S" --remove
    [ "$status" -eq 0 ]
    [ -e "$(ca_path)" ]
}

@test "--remove 時 NetworkManager 沒回應就停止，紀錄和 CA 都留著" {
    bash "$S" --user alice --no-connect <<< 'pw'
    NM_DOWN=1 run bash "$S" --remove
    [ "$status" -ne 0 ]
    [ -e "$XDG_DATA_HOME/lab-wifi/LabWiFi.uuid" ]
    [ -e "$(ca_path)" ]
}

@test "建立時 NetworkManager 沒回應就停止，不建立連線" {
    NM_DOWN=1 run bash "$S" --user alice <<< 'pw'
    [ "$status" -ne 0 ]
    ! grep -q '^connection add' "$T/calls"
}

@test "--remove 不動 ~/.cert 裡其他的檔案" {
    mkdir -p "$HOME/.cert" && echo manual > "$HOME/.cert/wifi-ca.pem"
    bash "$S" --user alice --no-connect <<< 'pw'
    run bash "$S" --remove
    [ "$status" -eq 0 ]
    [ ! -e "$(ca_path)" ]
    [ "$(cat "$HOME/.cert/wifi-ca.pem")" = manual ]
}

@test "CA 放在 ~/.cert(SELinux 讓 NetworkManager 讀得到的位置),有 restorecon 就重新標記" {
    run bash "$S" --user alice --no-connect <<< 'pw'
    [ "$status" -eq 0 ]
    [ -f "$HOME/.cert/lab-wifi-ca.pem" ]
    grep -qF "$HOME/.cert" "$T/restorecon"
}

@test "外面 export 的 PASSWORD 不會把密碼帶進 nmcli 的環境" {
    PASSWORD=x stored=y; export PASSWORD stored
    run bash "$S" --user alice <<< 'pw-secret'
    unset PASSWORD stored
    [ "$status" -eq 0 ]
    ! grep -qx pw-secret "$T/env-seen"
}

@test "同名連線不是這個腳本建立的時候，提示怎麼刪掉" {
    EXIST_UUID=someone-else run bash "$S" --user alice <<< 'pw'
    [ "$status" -ne 0 ]
    [[ "$output" == *"nmcli connection delete"* ]]
}

@test "--remove:連線被改名後，照紀錄的 UUID 刪掉" {
    record LabWiFi uuid-renamed
    mkdir -p "$HOME/.cert" && echo ca > "$(ca_path)"
    run bash "$S" --remove
    [ "$status" -eq 0 ]
    grep -qx 'connection delete uuid-renamed' "$T/calls"
    [ ! -e "$(ca_path)" ]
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
