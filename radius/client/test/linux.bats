#!/usr/bin/env bats

TPL=/repo/radius/client/templates/wifi-setup-linux.sh

setup_file() {
    export KIT="$BATS_FILE_TMPDIR/kit"
    bash /repo/radius/client/build-kit.sh --ssid LabWiFi --ca /repo/radius/client/test/fixtures/test-ca.pem --out "$KIT" >/dev/null
}

setup() {
    unset LC_ALL LC_MESSAGES LANG LANGUAGE
    S="$KIT/Linux/wifi-setup-linux.sh"
    T="$(mktemp -d)"
    mkdir -p "$T/bin" "$T/home"
    export LAB_WIFI_SYSFS="$T/sys"
    for dev in wlan0 wlan1 wlan9; do
        mkdir -p "$LAB_WIFI_SYSFS/$dev" "$T/devices/$dev/if" "$T/bus/pci"
        ln -s "$T/devices/$dev/if" "$LAB_WIFI_SYSFS/$dev/device"
        ln -s "$T/bus/pci" "$T/devices/$dev/if/subsystem"
        echo 0 > "$LAB_WIFI_SYSFS/$dev/addr_assign_type"
    done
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
    "connection add "*)
        if [ -n "${ADD_ERR:-}" ]; then
            echo "Warning: ignored" >&2
            echo "Error: $ADD_ERR" >&2
            exit 4
        fi
        touch "$T/added" ;;
    "device wifi rescan ifname "*) exit 0 ;;
    "-t -e no -f SSID device wifi list ifname "*) printf '%s\n' "${FAKE_SSIDS-LabWiFi}" ;;
    "connection delete "*)
        [ -n "${NM_DOWN:-}" ] && exit 8
        if [ -n "${DELETE_ERR:-}" ]; then
            echo "Warning: ignored" >&2
            echo "Error: $DELETE_ERR" >&2
            exit 7
        fi
        rm -f "$T/added"; unset EXIST_UUID ;;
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
    "-t -f DEVICE,TYPE,STATE device") printf '%s\n' "${FAKE_DEVS:-wlan0:wifi:disconnected}" ;;
    "--wait 60 connection up "*|"--ask --wait 120 connection up "*)
        if [ "${UP_RC:-0}" != 0 ]; then
            echo "Warning: password for '802-1x.identity' not given in 'passwd-file' and nmcli cannot ask without '--ask' option." >&2
            echo "Error: Connection activation failed: ${UP_ERR:-fake}" >&2
        fi
        exit "${UP_RC:-0}" ;;
    "connection modify "*) exit "${MOD_RC:-0}" ;;
esac
exit 0
EOF
    cat > "$T/bin/ethtool" <<'EOF'
#!/bin/bash
[ -z "${FAKE_NO_ETHTOOL:-}" ] || exit 1
case "$2" in
    wlan0) suffix=01 ;;
    wlan1) suffix=02 ;;
    *) suffix=03 ;;
esac
printf '%s\n' "${FAKE_ETHTOOL_OUT-Permanent address: 02:00:00:00:00:$suffix}"
EOF
    cat > "$T/bin/ip" <<'EOF'
#!/bin/bash
case "$4" in
    wlan0) suffix=01 ;;
    wlan1) suffix=02 ;;
    *) suffix=03 ;;
esac
printf '%s\n' "${FAKE_IP_OUT-3: $4: <BROADCAST> mtu 1500 link/ether 02:00:00:00:00:09 brd ff:ff:ff:ff:ff:ff permaddr 02:00:00:00:00:$suffix}"
EOF
    chmod +x "$T/bin/nmcli" "$T/bin/ethtool" "$T/bin/ip"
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
    printf '#!/bin/bash\nexit 0\n' > "$T/bin/sleep"
    chmod +x "$T/bin/restorecon" "$T/bin/sleep"
}
teardown() { rm -rf "$T"; }

on_usb() {
    mkdir -p "$T/bus/usb"
    ln -sfn "$T/bus/usb" "$T/devices/$1/if/subsystem"
    echo "$2" > "$T/devices/$1/removable"
}

calls() { cat "$T/calls" 2>/dev/null || true; }
add_call() { grep '^connection add ' "$T/calls"; }
ca_path() { echo "$HOME/.cert/lab-wifi-ca.pem"; }
record() { mkdir -p "$XDG_DATA_HOME/lab-wifi"; echo "$2" > "$XDG_DATA_HOME/lab-wifi/$1.uuid"; }

@test "--help 顯示用法" {
    run bash "$S" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *--user* ]]
    [[ "$output" == *--remove* ]]
    [[ "$output" == *"WPA2-Enterprise AES"* && "$output" != *WPA3* ]]
    run bash "$S" --help --lang zh
    [[ "$output" == *"WPA2-Enterprise AES"* && "$output" != *WPA3* ]]
}

@test "範本沒有註解，也沒有寫死 SSID 或 CA" {
    ! grep -nE '^[[:space:]]*#([^!]|$)|[[:space:]]#[[:space:]]' "$TPL" || false
    ! grep -n 'BEGIN CERTIFICATE' "$TPL" || false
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
    [[ "$(calls)" != *"device wifi"* ]]
    a="$(add_call)"
    for want in "type wifi" "con-name LabWiFi" "ssid LabWiFi" "wifi-sec.key-mgmt wpa-eap" "wifi-sec.pmf optional" \
        "802-1x.eap ttls" "802-1x.phase2-auth pap" "802-1x.identity alice" "802-1x.anonymous-identity anonymous" \
        "802-1x.ca-cert $(ca_path)" "802-1x.domain-match radius.wifi.lan" "802-1x.password-flags 1" \
        "connection.permissions user:$(id -un)"; do
        [[ "$a" == *"$want"* ]] || { echo "少了:$want"; echo "$a"; false; }
    done
}

@test "新增連線權限不足時提示桌面登入並清掉新建的 CA 和目錄" {
    for lang in en zh; do
        ADD_ERR="Failed to add connection: Insufficient privileges" run bash "$S" --lang "$lang" --user alice <<< pw
        [ "$status" -eq 1 ]
        if [ "$lang" = zh ]; then
            [[ "$output" == *"沒有權限新增網路連線，請在這台電腦的桌面登入後，開終端機重跑，不要從 SSH 執行。"* ]]
        else
            [[ "$output" == *"permission to add a network connection"*"desktop on this computer"*"terminal"*"without SSH"* ]]
        fi
        [[ "$output" != *"Insufficient privileges"* ]]
        [ ! -e "$(ca_path)" ]
        [ ! -e "$HOME/.cert" ]
        [ ! -e "$XDG_DATA_HOME/lab-wifi" ]
    done
}

@test "新增連線未授權時保留其他連線紀錄、原有 CA 和其他檔案" {
    record other uuid-other
    mkdir "$HOME/.cert"
    cp "$KIT/Linux/wifi-ca.pem" "$(ca_path)"
    echo manual > "$HOME/.cert/other.pem"
    ADD_ERR="NOT AUTHORIZED" run bash "$S" --lang zh --user alice <<< pw
    [ "$status" -eq 1 ]
    [[ "$output" == *沒有權限新增網路連線* ]]
    [ "$(cat "$XDG_DATA_HOME/lab-wifi/other.uuid")" = uuid-other ]
    [ ! -e "$XDG_DATA_HOME/lab-wifi/LabWiFi.uuid" ]
    cmp "$KIT/Linux/wifi-ca.pem" "$(ca_path)"
    [ "$(cat "$HOME/.cert/other.pem")" = manual ]
    [ "$(find "$HOME/.cert" -type f | wc -l)" -eq 2 ]
}

@test "新增連線的其他錯誤只附上 nmcli 的 Error 行，保留原有空目錄" {
    mkdir -p "$HOME/.cert" "$XDG_DATA_HOME/lab-wifi"
    ADD_ERR="Invalid property" run bash "$S" --lang zh --user alice <<< pw
    [ "$status" -eq 1 ]
    [[ "$output" == *建立連線失敗*"Error: Invalid property"* && "$output" != *Warning:* ]]
    [ ! -e "$(ca_path)" ]
    [ -d "$HOME/.cert" ]
    [ -d "$XDG_DATA_HOME/lab-wifi" ]
}

@test "CA 寫到使用者目錄，內容和 repo 一樣" {
    run bash "$S" --user alice <<< 'pw'
    [ "$status" -eq 0 ]
    cmp "$(ca_path)" "$KIT/Linux/wifi-ca.pem"
}

@test "密碼不出現在任何 nmcli 參數，從 stdin 交給 nmcli connection edit" {
    run bash "$S" --user alice <<< 'pw-secret'
    [ "$status" -eq 0 ]
    ! grep -F pw-secret "$T/calls" || false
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
    ! grep -q 'connection up' "$T/calls" || false
    [[ "$output" != *pw-secret* ]]
}

@test "密碼有冒號和反斜線時照樣存好、讀回比對成功" {
    pw='a:b\c:\\d'
    run bash "$S" --user alice <<< "$pw"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(cat "$T/stored")" = "$pw" ]
    ! grep -q '^connection delete' "$T/calls" || false
    grep -qx -- '--wait 60 connection up uuid uuid-new' "$T/calls"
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
    ! grep -q '^connection add' "$T/calls" || false
    FAKE_UID=0 run bash "$S" --remove
    [ "$status" -ne 0 ]
}

@test "家目錄在網路磁碟時停止，不建立連線" {
    for fs in nfs nfs4 cifs smb2; do
        rm -f "$T/calls"
        FAKE_FSTYPE="$fs" run bash "$S" --user alice <<< 'pw'
        [ "$status" -ne 0 ] || { echo "沒擋:$fs"; false; }
        [[ "$output" == *"network home directory"*"Contact the lab administrator"* ]]
        ! grep -q '^connection add' "$T/calls" || false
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
    grep -qx -- '--wait 60 connection up uuid uuid-new' "$T/calls"
}

@test "--ifname 綁定網卡" {
    on_usb wlan0 removable
    FAKE_DEVS=$'wlan0:wifi:connected\nwlan9:wifi:disconnected' run bash "$S" --user alice --ifname wlan9 <<< 'pw'
    [ "$status" -eq 0 ]
    [[ "$(add_call)" == *"connection.interface-name wlan9"* ]]
    grep -qx -- '--wait 60 connection up uuid uuid-new' "$T/calls"
}

@test "有兩張內建網卡時，加 --ifname 也要聯絡管理員" {
    FAKE_DEVS=$'wlan0:wifi:connected\nwlan9:wifi:disconnected' run bash "$S" --user alice --ifname wlan9 <<< 'pw'
    [ "$status" -ne 0 ]
    [ "$output" = "Contact the lab administrator." ]
    ! grep -q '^connection ' "$T/calls"
}

@test "--name 改連線名稱" {
    run bash "$S" --user alice --name wifi-tmp <<< 'pw'
    [ "$status" -eq 0 ]
    [[ "$(add_call)" == *"con-name wifi-tmp"* ]]
    grep -qx -- '--wait 60 connection up uuid uuid-new' "$T/calls"
}

@test "--ask-every-time 不存密碼，也不讀密碼" {
    run bash "$S" --user alice --ask-every-time --no-connect < /dev/null
    [ "$status" -eq 0 ]
    [[ "$(calls)" != *"device wifi"* ]]
    [[ "$(add_call)" == *"802-1x.password-flags 2"* ]]
    ! grep -q '^connection edit' "$T/calls" || false
    ! grep -q 'connection up' "$T/calls"
}

@test "沒給 --user 時從輸入讀帳號" {
    run bash "$S" <<< $'bob\npw'
    [ "$status" -eq 0 ]
    [[ "$(add_call)" == *"802-1x.identity bob"* ]]
}

@test "帳號含空白或特殊字元時停止，不建立連線" {
    for u in 'a b' 'a;b' '-x' 'a"b'; do
        run bash "$S" --user "$u" <<< 'pw'
        [ "$status" -ne 0 ] || { echo "沒擋:$u"; false; }
    done
    ! grep -q '^connection add' "$T/calls"
}

@test "--user 和 --name 缺值或給空字串時停止，不從輸入補值" {
    for opt in --user --name; do
        run bash "$S" "$opt"
        [ "$status" -ne 0 ]
        [[ "$output" == *"$opt requires"* ]]
        run bash "$S" "$opt" '' --ask-every-time --no-connect <<< 'alice'
        [ "$status" -ne 0 ]
        [[ "$output" == *"$opt requires"* ]]
    done
    [[ "$(calls)" != *"connection add"* ]]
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

check_delete_failure() {
    record LabWiFi uuid-old
    mkdir "$HOME/.cert"
    echo old-ca > "$(ca_path)"
    EXIST_UUID=uuid-old DELETE_ERR="$1" run bash "$S" --user alice "${@:2}" <<< pw
    [ "$status" -ne 0 ]
    grep -qx 'connection delete uuid-old' "$T/calls"
    [[ "$(calls)" != *"connection add "* ]]
    [ "$(cat "$XDG_DATA_HOME/lab-wifi/LabWiFi.uuid")" = uuid-old ]
    [ "$(cat "$(ca_path)")" = old-ca ]
    [ ! -e "$(ca_path).tmp" ]
}

@test "重跑時權限不足，提示舊連線未刪除並從桌面重跑" {
    check_delete_failure "Failed to delete connection: Insufficient privileges"
    [[ "$output" == *"old connection"*"not deleted"* || "$output" == *"could not delete the old connection"* ]]
    [[ "$output" == *"Log in to the desktop on this computer"*"open a terminal"*"run this script again without SSH"* ]]
}

@test "重跑時權限不足，--lang zh 提示舊連線未刪除並從桌面重跑" {
    check_delete_failure "Failed to delete connection: Insufficient privileges" --lang zh
    [[ "$output" == *舊*連線*沒有刪除* || "$output" == *沒有刪除舊*連線* ]]
    [[ "$output" == *"在這台電腦的桌面登入後，開終端機重跑，不要從 SSH 執行"* ]]
}

@test "重跑時刪除舊連線遇到其他錯誤，顯示 nmcli 的 Error 行且不提 SSH" {
    check_delete_failure "Failed to delete connection: Device busy"
    [[ "$output" == *"Fix the problem and run this script again"*"Error: Failed to delete connection: Device busy"* && "$output" != *SSH* ]]
}

@test "重跑時刪除舊連線遇到其他錯誤，--lang zh 說明原因與下一步" {
    check_delete_failure "Failed to delete connection: Device busy" --lang zh
    [[ "$output" == *舊連線沒有刪除*請排除問題後重跑這個腳本*"Error: Failed to delete connection: Device busy"* && "$output" != *SSH* ]]
}

@test "重跑時舊連線已刪除但 CA 換不掉，清掉暫存檔和記錄並說明沒有建立連線" {
    record LabWiFi uuid-old
    mkdir "$HOME/.cert"
    echo old-ca > "$(ca_path)"
    printf '#!/bin/bash\nexit 1\n' > "$T/bin/mv"
    chmod +x "$T/bin/mv"
    EXIST_UUID=uuid-old run bash "$S" --lang zh --user alice <<< pw
    [ "$status" -eq 1 ]
    [[ "$output" == *"已刪除舊的連線"*"無法寫入 CA 檔"*"沒有建立連線"* ]]
    [[ "$(calls)" != *"connection add "* ]]
    [ "$(cat "$(ca_path)")" = old-ca ]
    [ ! -e "$(ca_path).tmp" ]
    [ ! -e "$XDG_DATA_HOME/lab-wifi/LabWiFi.uuid" ]
}

@test "同名但不是這個腳本建立的連線不動，停止，也不寫 CA" {
    EXIST_UUID=someone-else run bash "$S" --user alice <<< 'pw'
    [ "$status" -ne 0 ]
    ! grep -q '^connection delete' "$T/calls" || false
    ! grep -q '^connection add' "$T/calls" || false
    [ ! -e "$(ca_path)" ]
}

@test "紀錄的 UUID 和現在的連線不同時不動" {
    record LabWiFi uuid-old
    EXIST_UUID=someone-else run bash "$S" --user alice <<< 'pw'
    [ "$status" -ne 0 ]
    ! grep -q '^connection delete' "$T/calls"
}

check_down() {
    [ "$status" -eq 0 ]
    [ "$(tail -n 2 "$T/calls")" = "$1 connection up uuid uuid-new
connection down uuid uuid-new" ]
    [[ ! "$(calls)" =~ connection\ (modify|delete) ]]
    [ "$(cat "$XDG_DATA_HOME/lab-wifi/LabWiFi.uuid")" = uuid-new ]
}

@test "連線逾時後中止連線並保留設定" {
    UP_RC=3 run bash "$S" --user alice <<< 'pw'
    check_down '--wait 60'
}

@test "--ask-every-time 連線失敗後中止連線並列出四項提示" {
    UP_RC=4 run bash "$S" --user alice --ask-every-time </dev/null
    check_down '--ask --wait 120'
    [[ "$output" == *"1. The Wi-Fi device"*allowlist*"2. Wrong account or password"*"3. Your account is not in the Wi-Fi group"*"4. You are out of range of LabWiFi."* ]]
    [[ "$output" != *nmcli:* && "$output" != *"unbound variable"* ]]
    [[ "$output" == *"Fix the problem or move into range of LabWiFi."$'\n'"Run this script again."* && "$output" != *"Wi-Fi list"* ]]
}

@test "--lang zh 連線失敗時依序顯示四項中文提示和重跑說明" {
    local mac
    mac="$(ethtool -P wlan1 | awk '{print $3}')"
    FAKE_DEVS=wlan1:wifi:disconnected UP_RC=4 run bash "$S" --lang zh --user alice <<< 'pw'
    [ "$status" -eq 0 ]
    assert_zh_punctuation
    [[ "$output" == *"已寫入 LabWiFi 的設定，但還沒連上。可能原因："*"1. 網卡 wlan1 不在 Wi-Fi 白名單"*"永久 MAC（$mac）"*"2. 帳號或密碼錯誤。"*"3. 帳號不在 Wi-Fi 群組"*"4. 不在 LabWiFi 的訊號範圍內。"*"修正問題或移到 LabWiFi 的訊號範圍內。"$'\n'"請重跑這個腳本。"* ]]
    [[ "$output" != *"範圍內後"* ]]
    [[ "$output" != *"後，請重跑"* ]]
    [[ "$output" != *"Wi-Fi 清單"* ]]
}

@test "找不到 Wi-Fi 時也只保留設定並提示，不開自動連線" {
    for err in "The Wi-Fi network could not be found" "No network with SSID 'LabWiFi' found."; do
        rm -f "$T/calls" "$T/added"
        UP_ERR="$err" UP_RC=10 run bash "$S" --user alice <<< 'pw'
        check_down '--wait 60'
        [ "$(cat "$XDG_DATA_HOME/lab-wifi/LabWiFi.uuid")" = uuid-new ]
        [[ "$output" == *"Possible causes:"*"Fix the problem or move into range of LabWiFi."$'\n'"Run this script again."* ]]
        [[ "$output" != *"connect automatically"* ]]
    done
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
    PATH="$T/bin" run /bin/bash "$S" --user alice <<< 'pw'
    [ "$status" -ne 0 ]
    [[ "$output" == *NetworkManager* ]]
}

@test "shellcheck 沒有警告" {
    shellcheck "$S"
}

@test "單張網卡綁定永久 MAC、未廣播也連線，存完密碼才連線，成功後才開啟自動連線" {
    run bash "$S" --user alice <<< 'pw'
    [ "$status" -eq 0 ]
    a="$(add_call)"
    [[ "$a" == *"connection.interface-name wlan0"* ]]
    [[ "$a" == *"connection.autoconnect no"* ]]
    [[ "$a" != *"connection.autoconnect yes"* ]]
    [[ "$a" == *"802-11-wireless.cloned-mac-address permanent"* ]]
    [[ " $a " == *" 802-11-wireless.hidden yes "* ]]
    [[ " $a " == *" wifi-sec.key-mgmt wpa-eap "* ]]
    [[ " $a " == *" wifi-sec.proto rsn "* ]]
    [[ " $a " == *" wifi-sec.pairwise ccmp "* ]]
    [[ " $a " == *" wifi-sec.group ccmp "* ]]
    [ "$(grep -E 'connection (add|edit|up|modify) ' "$T/calls")" = "$a
connection edit uuid uuid-new
--wait 60 connection up uuid uuid-new
connection modify uuid uuid-new connection.autoconnect yes" ]
    [[ "$output" == *"Connected to LabWiFi on wlan0"* ]]
}

@test "連線失敗保留設定，不開自動連線，依序提示原因並只列出 nmcli 錯誤" {
    UP_RC=4 run bash "$S" --user alice <<< 'pw'
    check_down '--wait 60'
    [ "$(grep -c 'connection up' "$T/calls")" = 1 ]
    [[ "$output" == *"Settings for LabWiFi are saved, but it is not connected yet. Possible causes:"*"1. The Wi-Fi device wlan0 is not on the Wi-Fi allowlist, or it is using a random MAC address. Ask the administrator to register its permanent MAC (02:00:00:00:00:01)."*"Wrong account or password"*"LDAP account"*"Wi-Fi group"*administrator*"out of range of LabWiFi"*"nmcli: Error: Connection activation failed: fake"*"Fix the problem or move into range of LabWiFi."$'\n'"Run this script again."* ]]
    [[ "$output" != *"Wi-Fi list"* ]]
    [[ "$output" != *Warning:* ]]
}

@test "連線成功但開啟自動連線失敗時只警告" {
    MOD_RC=1 run bash "$S" --user alice <<< 'pw'
    [ "$status" -eq 0 ]
    [[ "$output" == *Warning:*"Connected to LabWiFi on wlan0"* ]]
}

@test "多張無線網卡時自動用內建的那張，不詢問" {
    on_usb wlan0 removable
    FAKE_DEVS=$'wlan0:wifi:connected\nwlan1:wifi:disconnected' run bash "$S" --user alice <<< 'pw'
    [ "$status" -eq 0 ]
    [[ "$(add_call)" == *"connection.interface-name wlan1"* ]]
    [[ "$output" != *wlan0* ]]
    [ "$(cat "$T/stored")" = pw ]
}

@test "內建網卡走內部 USB 時依核心的 removable 判斷" {
    on_usb wlan0 removable
    on_usb wlan1 fixed
    FAKE_DEVS=$'wlan0:wifi:connected\nwlan1:wifi:disconnected' run bash "$S" --user alice <<< 'pw'
    [ "$status" -eq 0 ]
    [[ "$(add_call)" == *"connection.interface-name wlan1"* ]]
}

@test "沒有、分不出或有多張內建網卡時，只請使用者聯絡管理員，不動舊連線" {
    record LabWiFi uuid-old
    export EXIST_UUID=uuid-old
    FAKE_DEVS=$'wlan0:wifi:connected\nwlan1:wifi:disconnected' run bash "$S" --user alice <<< 'pw'
    [ "$status" -ne 0 ]
    [ "$output" = "Contact the lab administrator." ]
    for state in removable unknown; do
        on_usb wlan0 "$state"
        run bash "$S" --user alice --lang zh <<< 'pw'
        [ "$status" -ne 0 ]
        [ "$output" = "請聯絡管理員。" ]
        run bash "$S" --user alice --ifname wlan0 <<< 'pw'
        [ "$status" -ne 0 ]
        [ "$output" = "Contact the lab administrator." ]
    done
    ln -sfn "$T/bus/pci" "$T/devices/wlan0/if/subsystem"
    echo unknown > "$T/devices/wlan0/if/removable"
    run bash "$S" --user alice <<< 'pw'
    [ "$status" -ne 0 ]
    [ "$output" = "Contact the lab administrator." ]
    [[ ! "$(calls)" =~ connection\ (show|add|delete) ]]
    [ "$(cat "$XDG_DATA_HOME/lab-wifi/LabWiFi.uuid")" = uuid-old ]
}

@test "忽略 wifi-p2p，只有一張無線網卡就直接使用" {
    FAKE_DEVS=$'p2p0:wifi-p2p:disconnected\nwlan1:wifi:connected' run bash "$S" --user alice <<< 'pw'
    [ "$status" -eq 0 ]
    [[ "$(add_call)" == *"connection.interface-name wlan1"* ]]
    [[ "$output" != *p2p0* ]]
}

@test "--ifname 不是內建網卡時停止" {
    run bash "$S" --user alice --ifname wlan9 <<< 'pw'
    [ "$status" -ne 0 ]
    [ "$output" = "Contact the lab administrator." ]
    ! grep -q 'connection add' "$T/calls"
}

@test "略過未受管理的網卡，明確指定時報錯" {
    export FAKE_DEVS=$'wlan0:wifi:unmanaged\nwlan1:wifi:connected'
    run bash "$S" --user alice --ifname wlan0 <<< 'pw'
    [ "$status" -ne 0 ]
    [[ "$output" == *"wlan0 is not managed by NetworkManager"* ]]
    run bash "$S" --user alice <<< 'pw'
    [ "$status" -eq 0 ]
    [[ "$(add_call)" == *"connection.interface-name wlan1"* ]]
}

@test "所有無線網卡都未受管理時停止" {
    FAKE_DEVS=wlan0:wifi:unmanaged run bash "$S" --user alice <<< 'pw'
    [ "$status" -ne 0 ]
    [ "$output" = "Contact the lab administrator." ]
}

@test "沒有無線網卡時停止" {
    FAKE_DEVS=$'eth0:ethernet:connected\np2p0:wifi-p2p:disconnected' run bash "$S" --user alice <<< 'pw'
    [ "$status" -ne 0 ]
    [ "$output" = "Contact the lab administrator." ]
    ! grep -q 'connection add' "$T/calls"
}

@test "ethtool 不可用時先找 permaddr，再找 link/ether" {
    export FAKE_NO_ETHTOOL=1 UP_RC=4
    FAKE_IP_OUT='link/ether 02:00:00:00:00:09 permaddr 02:00:00:00:00:07' run bash "$S" --user alice <<< 'pw'
    [ "$status" -eq 0 ]
    [[ "$output" == *02:00:00:00:00:07* ]]
    FAKE_IP_OUT='link/ether 02:00:00:00:00:09' run bash "$S" --user alice <<< 'pw'
    [ "$status" -eq 0 ]
    [[ "$output" == *02:00:00:00:00:09* ]]
}

@test "目前位址非永久或無法取得位址時顯示 unknown" {
    export FAKE_NO_ETHTOOL=1 UP_RC=4
    echo 3 > "$LAB_WIFI_SYSFS/wlan0/addr_assign_type"
    FAKE_IP_OUT='link/ether 02:00:00:00:00:09' run bash "$S" --user alice <<< 'pw'
    [[ "$output" == *"permanent MAC (unknown)"* ]]
    echo 0 > "$LAB_WIFI_SYSFS/wlan0/addr_assign_type"
    FAKE_IP_OUT='' run bash "$S" --user alice <<< 'pw'
    [[ "$output" == *"permanent MAC (unknown)"* ]]
}

@test "永久 MAC 的大寫字母轉為小寫" {
    FAKE_ETHTOOL_OUT='Permanent address: 02:00:00:00:00:0A' UP_RC=4 run bash "$S" --user alice <<< 'pw'
    [[ "$output" == *"permanent MAC (02:00:00:00:00:0a)"* ]]
}

@test "ethtool 永久 MAC 未設定或全零時改用 ip" {
    for mac in 'not set' 00:00:00:00:00:00; do
        FAKE_ETHTOOL_OUT="Permanent address: $mac" UP_RC=4 run bash "$S" --user alice <<< 'pw'
        [ "$status" -eq 0 ]
        [[ "$output" == *02:00:00:00:00:01* ]]
    done
}

@test "--no-connect 不連線也不開啟自動連線" {
    run bash "$S" --user alice --no-connect <<< 'pw'
    [ "$status" -eq 0 ]
    [[ "$(add_call)" == *"connection.autoconnect no"* ]]
    ! grep -E 'connection (up|modify)' "$T/calls" || false
    [[ "$output" == *"Not connected"*"without --no-connect"* ]]
}

@test "--ask-every-time 在選定網卡掃到 SSID 後直接連線，等待 120 秒" {
    FAKE_DEVS=wlan1:wifi:disconnected run bash "$S" --ask-every-time <<< alice
    [ "$status" -eq 0 ]
    grep -qx 'device wifi rescan ifname wlan1 ssid LabWiFi' "$T/calls"
    grep -qx -- '-t -e no -f SSID device wifi list ifname wlan1 --rescan no' "$T/calls"
    [[ "$output" != *"Could not find"* && "$output" != *"[y/N]"* ]]
    grep -qx -- '--ask --wait 120 connection up uuid uuid-new' "$T/calls"
}

@test "SSID 只有部分相同時重試，非終端機提示後仍讀帳號並連線" {
    FAKE_SSIDS=$'LabWiFi2\nOtherLabWiFi' run bash "$S" --ask-every-time --lang zh <<< bob
    [ "$status" -eq 0 ]
    [ "$(grep -c 'device wifi list' "$T/calls")" -eq 8 ]
    [[ "$output" == *"找不到 Wi-Fi「LabWiFi」，可能不在訊號範圍內。"* && "$output" != *"[y/N]"* ]]
    [[ "$(add_call)" == *"802-1x.identity bob"* ]]
    grep -qx -- '--ask --wait 120 connection up uuid uuid-new' "$T/calls"
}

ask_in_tty() {
    export FAKE_SSIDS=''
    if command -v script >/dev/null; then
        run script -qec "bash '$S' --ask-every-time --lang zh" /dev/null <<< "$1"
    else
        run python3 -c '
import os, pty, subprocess, sys
master, slave = pty.openpty()
os.write(master, (sys.argv[2] + "\n").encode())
sys.exit(subprocess.call(["bash", sys.argv[1], "--ask-every-time", "--lang", "zh"], stdin=slave))
' "$S" "$1"
    fi
}

@test "終端機掃不到時輸入 n 或直接 Enter 都在問帳號前停止" {
    for answer in n ''; do
        ask_in_tty "$answer"
        [ "$status" -eq 1 ]
        [[ "$output" == *"找不到 Wi-Fi「LabWiFi」，可能不在訊號範圍內。"*"如果這個 Wi-Fi 沒有廣播名稱，仍要繼續嗎？[y/N]"* ]]
        [[ "$output" != *"LDAP 帳號"* && "$(calls)" != *"connection add"* ]]
        [ ! -e "$HOME/.cert" ]
        [ ! -e "$XDG_DATA_HOME/lab-wifi" ]
    done
}

@test "終端機掃不到時輸入 y 繼續問帳號並連線" {
    ask_in_tty $'y\nalice'
    [ "$status" -eq 0 ]
    [[ "$output" == *"[y/N]"*"LDAP 帳號："* ]]
    [[ "$(add_call)" == *"802-1x.identity alice"* ]]
    grep -qx -- '--ask --wait 120 connection up uuid uuid-new' "$T/calls"
}

@test "沒給 --lang 時依語系選語言，中文用繁體中文，其他用英文，指定英文時優先" {
    for l in zh_TW.UTF-8 zh_CN.UTF-8; do
        LANG=$l run bash "$S" --user alice <<< ''
        [ "$status" -ne 0 ]
        [[ "$output" == *密碼不能空白* ]]
    done
    for l in C en_US.UTF-8 ja_JP.UTF-8; do
        LANG=$l run bash "$S" --user alice <<< ''
        [ "$status" -ne 0 ]
        [ "$output" = "Error: Password cannot be empty" ]
    done
    LC_ALL=C LANG=zh_TW.UTF-8 LANGUAGE=zh_TW run bash "$S" --user alice <<< ''
    [[ "$output" == *"Error: Password cannot be empty"* ]]
    LANG=en_US.UTF-8 LANGUAGE=zh_TW:en run bash "$S" --user alice <<< ''
    [[ "$output" == *密碼不能空白* ]]
    LANG=zh_TW.UTF-8 run bash "$S" --lang en --user alice <<< ''
    [ "$status" -ne 0 ]
    [ "$output" = "Error: Password cannot be empty" ]
}

@test "--lang zh 讓用法和錯誤訊息顯示繁體中文" {
    run bash "$S" --help --lang zh
    [ "$status" -eq 0 ]
    [[ "$output" == *設定實驗室*--lang* ]]
    run bash "$S" --bad --lang zh
    [ "$status" -eq 2 ]
    [[ "$output" == *設定實驗室* ]]
    run bash "$S" --user alice --lang zh <<< ''
    [ "$status" -ne 0 ]
    [[ "$output" == *密碼不能空白* ]]
}

assert_zh_punctuation() {
    python3 -I -c '
import re, sys
mac = re.compile(r"\b(?:[0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}\b")
for line in sys.stdin:
    if re.search(r"[\u4e00-\u9fff]", line) and re.search(r"[,:;()?!]", mac.sub("", line)):
        sys.exit(line.rstrip())
' <<< "$output"
}

@test "Linux 範本的中文用法與提示使用全形標點" {
    output="$(python3 -I - "$TPL" <<'PYTHON'
import re, sys
from pathlib import Path
source = Path(sys.argv[1]).read_text(encoding="utf-8")
for usage in re.findall(r"<<'USAGE'\n(.*?)\nUSAGE", source, re.S):
    print(usage)
for quote in ('"', "'"):
    for message in re.findall(f"{quote}([^{quote}\\n]*){quote}", source):
        if not message.startswith("$(t "):
            print(message)
PYTHON
)"
    [[ "$output" == *設定實驗室*"LDAP 帳號："* ]]
    [[ "$output" == *"LDAP 密碼："* ]]
    assert_zh_punctuation
}

@test "--lang zh 金鑰圈讀回失敗時使用全形標點" {
    BROKEN_STORE=1 run bash "$S" --lang zh --user alice <<< "$RANDOM"
    [ "$status" -eq 1 ]
    [[ "$output" == *"金鑰圈鎖著？）"* ]]
    assert_zh_punctuation
}

@test "--lang zh 自動連線警告使用全形標點" {
    MOD_RC=1 run bash "$S" --lang zh --user alice --ask-every-time </dev/null
    [ "$status" -eq 0 ]
    [[ "$output" == *"警告：無法啟用自動連線。"* ]]
    assert_zh_punctuation
}

@test "--lang zh 網路家目錄與連線檢查錯誤使用全形標點" {
    FAKE_FSTYPE=nfs run bash "$S" --lang zh --user alice --ask-every-time </dev/null
    [ "$status" -eq 1 ]
    [[ "$output" == *家目錄在網路磁碟上* ]]
    assert_zh_punctuation

    EXIST_UUID=other run bash "$S" --lang zh --user alice --ask-every-time </dev/null
    [ "$status" -eq 1 ]
    [[ "$output" == *不是這個腳本建立的* ]]
    assert_zh_punctuation

    NM_DOWN=1 run bash "$S" --lang zh --user alice --ask-every-time </dev/null
    [ "$status" -eq 1 ]
    [[ "$output" == *"NetworkManager 沒有回應（nmcli 結束代碼 8）"* ]]
    assert_zh_punctuation
}

@test "--lang zh 的用法使用全形標點" {
    run bash "$S" --lang zh --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"設定實驗室 Wi-Fi（LabWiFi，WPA2-Enterprise AES，EAP-TTLS + PAP）。"*選項* ]]
    assert_zh_punctuation
}

@test "--lang zh 後指定無效語言的錯誤訊息使用全形標點" {
    run bash "$S" --lang zh --lang bad
    [ "$status" -eq 2 ]
    [[ "$output" == *錯誤*--lang* ]]
    assert_zh_punctuation
}

@test "--lang zh 選項缺值的錯誤訊息使用全形標點" {
    for opt in --user --name --ifname; do
        run bash "$S" --lang zh "$opt"
        [ "$status" -eq 1 ]
        [[ "$output" == *錯誤*"$opt"* ]]
        assert_zh_punctuation
    done
}

@test "--lang 無效或缺值時回傳 2" {
    run bash "$S" --help --lang bad
    [ "$status" -eq 2 ]
    run bash "$S" --lang
    [ "$status" -eq 2 ]
}
