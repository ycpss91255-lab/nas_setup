#!/usr/bin/env bash
set -euo pipefail
UI_LANG=en
t() { if [ "$UI_LANG" = zh ]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }
say() { t "$1" "$2"; echo; }
scan_lang() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --lang ]; then
            case "${2-}" in
                en|zh) UI_LANG="$2" ;;
                *) t "Error: --lang requires en or zh" "錯誤：--lang 要接 en 或 zh" >&2; echo >&2; exit 2 ;;
            esac
        fi
        shift
    done
}
detect_lang() {
    local lang="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
    case "$lang" in
        ''|C|C.*|POSIX) ;;
        *) [ -z "${LANGUAGE:-}" ] || lang="${LANGUAGE%%:*}" ;;
    esac
    case "$lang" in [zZ][hH]*) UI_LANG=zh ;; esac
}
detect_lang
scan_lang "$@"

usage() {
    if [ "$UI_LANG" = en ]; then
        cat <<'USAGE'
Set up lab Wi-Fi (__WIFI_SSID__, WPA2-Enterprise AES, EAP-TTLS + PAP) with NetworkManager.

  bash wifi-setup-linux.sh [--user <LDAP account>] [options]
  bash wifi-setup-linux.sh --remove [--name <name>] [--lang en|zh]

Options:
  --lang en|zh       English or Traditional Chinese (default: system language)
  --user <account>   LDAP account (prompt if omitted)
  --name <name>      NetworkManager connection name (default __WIFI_SSID__)
  --ifname <device>  Bind the connection to this Wi-Fi device
  --ask-every-time   Ask for the password on each connection without saving it
  --no-connect       Create the connection only; do not connect or enable autoconnect. Run again without --no-connect to connect.
  --remove           Remove the connection and CA created by this script

The password is read from the keyboard or stdin and saved in the login keyring
(GNOME Keyring / KWallet). It is never passed as a command argument.
USAGE
        return
    fi
    cat <<'USAGE'
設定實驗室 Wi-Fi（__WIFI_SSID__，WPA2-Enterprise AES，EAP-TTLS + PAP）。用 NetworkManager。

  bash wifi-setup-linux.sh [--user <LDAP 帳號>] [選項]
  bash wifi-setup-linux.sh --remove [--name <連線名稱>] [--lang en|zh]

選項：
  --lang en|zh       英文或繁體中文（預設跟系統語言相同，其他語言用英文）
  --user <帳號>      LDAP 帳號；沒給就詢問
  --name <名稱>      NetworkManager 連線名稱（預設 __WIFI_SSID__）
  --ifname <網卡>    只用這張無線網卡
  --ask-every-time   不存密碼，每次連線時詢問
  --no-connect       只建立設定，不連線也不啟用自動連線。要連線時拿掉 --no-connect 重跑
  --remove           刪除這個腳本建立的連線和 CA

密碼只從鍵盤（或 stdin）讀，不放在指令參數。存在登入金鑰圈（GNOME Keyring / KWallet）。
USAGE
}

SSID="__WIFI_SSID__"
SERVER_NAME="__WIFI_SERVER_NAME__"
OUTER_ID="anonymous"
CA_SHA256="__WIFI_CA_SHA256__"
STATE_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/lab-wifi"
CERT_DIR="$HOME/.cert"
CA_FILE="$CERT_DIR/lab-wifi-ca.pem"

die() { t "Error: " "錯誤：" >&2; say "$1" "$2" >&2; exit 1; }
unset PASSWORD stored

ca_pem() {
    cat <<'PEM'
__WIFI_CA_PEM__
PEM
}

USER_NAME=""; CON_NAME="$SSID"; IFNAME=""; ASK=0; CONNECT=1; REMOVE=0
while [ $# -gt 0 ]; do
    case "$1" in
        --lang) shift 2 ;;
        --user) [ -n "${2-}" ] || die "--user requires an account" "--user 要接帳號"; USER_NAME="$2"; shift 2 ;;
        --name) [ -n "${2-}" ] || die "--name requires a connection name" "--name 要接名稱"; CON_NAME="$2"; shift 2 ;;
        --ifname) [ -n "${2-}" ] || die "--ifname requires a device" "--ifname 要接網卡"; IFNAME="$2"; shift 2 ;;
        --ask-every-time) ASK=1; shift ;;
        --no-connect) CONNECT=0; shift ;;
        --remove) REMOVE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done

[ "$(id -u)" != 0 ] || die "Run as your own user without root or sudo" "不要用 root 或 sudo 執行，用自己的帳號執行"
command -v nmcli >/dev/null 2>&1 || die "nmcli was not found. NetworkManager is required" "找不到 nmcli，這台電腦要用 NetworkManager 管理網路"
[[ "$CON_NAME" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || die "Use only letters, digits, dots, underscores and hyphens in the connection name" "連線名稱只能有英數字、點、底線、減號"
RECORD="$STATE_DIR/$CON_NAME.uuid"

current_uuid() { nmcli -g connection.uuid connection show "$CON_NAME" 2>/dev/null; }

check_own() {
    local uuid rc=0
    uuid="$(current_uuid)" || rc=$?
    if [ "$rc" = 10 ]; then OWN_UUID=""; return 0; fi
    [ "$rc" = 0 ] || die "NetworkManager did not respond (nmcli exit code $rc). Nothing changed" "NetworkManager 沒有回應（nmcli 結束代碼 $rc），什麼都沒改"
    if [ ! -f "$RECORD" ] || [ "$(cat "$RECORD")" != "$uuid" ]; then
        die "Connection '$CON_NAME' already exists and is not managed by this script. To replace it, run nmcli connection delete '$CON_NAME' and try again, or choose another name with --name" "已經有一個叫「$CON_NAME」的連線，不是這個腳本建立的，不動它。要換成這個腳本的設定，先執行 nmcli connection delete '$CON_NAME' 再重跑；或用 --name 換名稱"
    fi
    OWN_UUID="$uuid"
}

delete_own() {
    [ -n "$OWN_UUID" ] || return 0
    local detail error
    if ! detail="$(LC_ALL=C nmcli connection delete "$OWN_UUID" 2>&1 >/dev/null)"; then
        rm -f "$CA_FILE.tmp"
        case "${detail,,}" in
            *"insufficient privileges"*|*"not authorized"*)
                die "You don't have permission to delete a network connection. The old connection was not deleted. Log in to the desktop on this computer, open a terminal and run this script again without SSH." "沒有權限刪除網路連線，舊連線沒有刪除。請在這台電腦的桌面登入後，開終端機重跑，不要從 SSH 執行。" ;;
        esac
        error="$(grep -m1 '^Error:' <<< "$detail" || true)"
        die "The old connection was not deleted. Fix the problem and run this script again. $error" "舊連線沒有刪除，請排除問題後重跑這個腳本。$error"
    fi
    say "Deleted old connection '$CON_NAME'" "已刪除舊的連線「$CON_NAME」"
}

if [ "$REMOVE" = 1 ]; then
    if [ -f "$RECORD" ]; then
        rc=0
        nmcli connection delete "$(cat "$RECORD")" >/dev/null 2>&1 || rc=$?
        case "$rc" in
            0) say "Deleted connection '$CON_NAME'" "已刪除連線「$CON_NAME」" ;;
            10) ;;
            *) die "NetworkManager did not respond (nmcli exit code $rc). Nothing changed" "NetworkManager 沒有回應（nmcli 結束代碼 $rc），什麼都沒改" ;;
        esac
    else
        check_own
    fi
    rm -f "$RECORD"
    if ! compgen -G "$STATE_DIR/*.uuid" >/dev/null; then
        rm -f "$CA_FILE"
        rmdir "$STATE_DIR" "$CERT_DIR" 2>/dev/null || true
    fi
    exit 0
fi

nm_ver="$(LC_ALL=C nmcli --version </dev/null 2>/dev/null | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)*' | head -n1 || true)"
[[ "$nm_ver" =~ ^([0-9]+)\.([0-9]+) ]] || die "Could not determine the NetworkManager version" "看不懂 NetworkManager 的版本"
if [ "${BASH_REMATCH[1]}" -gt 1 ] || { [ "${BASH_REMATCH[1]}" -eq 1 ] && [ "${BASH_REMATCH[2]}" -ge 24 ]; }; then
    MATCH_PROP=802-1x.domain-match
else
    MATCH_PROP=802-1x.domain-suffix-match
fi

valid_mac() {
    [[ "$1" =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ && "$1" != 00:00:00:00:00:00 ]]
}

perm_mac() {
    local PATH="$PATH:/usr/sbin:/sbin" mac link field
    mac="$(ethtool -P "$1" 2>/dev/null | awk '/^Permanent address:/ {print $3}' || true)"
    if valid_mac "$mac"; then
        echo "${mac,,}"
        return
    fi
    link="$(ip link show dev "$1" 2>/dev/null || true)"
    for field in permaddr link/ether; do
        if [ "$field" = link/ether ]; then
            [ "$(cat "${LAB_WIFI_SYSFS:-/sys/class/net}/$1/addr_assign_type" 2>/dev/null)" = 0 ] || break
        fi
        mac="$(awk -v key="$field" '{for (i=1; i<NF; i++) if ($i==key) {print $(i+1); exit}}' <<< "$link")"
        if valid_mac "$mac"; then
            echo "${mac,,}"
            return
        fi
    done
    echo unknown
} </dev/null

select_device() {
    local rows dev type state count i choice
    local -a devices=() states=()
    rows="$(LC_ALL=C nmcli -t -f DEVICE,TYPE,STATE device </dev/null 2>/dev/null)" ||
        die "Could not list Wi-Fi devices" "無法列出無線網卡"
    while IFS=: read -r dev type state; do
        [ "$type" = wifi ] || continue
        if [ "$state" = unmanaged ]; then
            [ "$dev" != "$IFNAME" ] || die "$dev is not managed by NetworkManager" "網卡 $dev 未由 NetworkManager 管理"
            continue
        fi
        devices+=("$dev")
        states+=("$state")
    done <<< "$rows"
    count=${#devices[@]}
    [ "$count" -gt 0 ] || die "No Wi-Fi device found" "找不到無線網卡"
    if [ -n "$IFNAME" ]; then
        for dev in "${devices[@]}"; do
            [ "$dev" != "$IFNAME" ] || return 0
        done
        die "Invalid --ifname '$IFNAME'. Available Wi-Fi devices: ${devices[*]}" "找不到網卡「$IFNAME」，可用的無線網卡有 ${devices[*]}"
    fi
    if [ "$count" = 1 ]; then
        IFNAME="${devices[0]}"
        return
    fi
    for i in "${!devices[@]}"; do
        dev="${devices[i]}"
        printf '%d) %s  %s  %s\n' "$((i+1))" "$dev" "$(perm_mac "$dev")" "${states[i]}" >&2
    done
    [ -t 0 ] && t "Choose the Wi-Fi device [1-$count]: " "請選擇無線網卡 [1-$count]：" >&2
    if IFS= read -r choice; then
        for i in "${!devices[@]}"; do
            if [ "$choice" = "$((i+1))" ]; then
                IFNAME="${devices[i]}"
                return
            fi
        done
    fi
    die "Invalid device choice. Use --ifname to specify a Wi-Fi device." "網卡選擇無效，請用 --ifname 指定無線網卡"
}

check_ssid() {
    local attempt ssids answer
    nmcli device wifi rescan ifname "$IFNAME" ssid "$SSID" </dev/null >/dev/null 2>&1 || true
    for attempt in {1..8}; do
        if ssids="$(LC_ALL=C nmcli -t -e no -f SSID device wifi list ifname "$IFNAME" --rescan no </dev/null 2>/dev/null)" &&
            grep -Fxq -- "$SSID" <<< "$ssids"; then
            return
        fi
        [ "$attempt" = 8 ] || sleep 1
    done
    say "Could not find Wi-Fi '$SSID'. You may be out of range." "找不到 Wi-Fi「$SSID」，可能不在訊號範圍內。" >&2
    if [ -t 0 ]; then
        t "If this Wi-Fi network does not broadcast its name, continue anyway? [y/N] " "如果這個 Wi-Fi 沒有廣播名稱，仍要繼續嗎？[y/N] " >&2
        IFS= read -r answer || exit 1
        [[ "$answer" == [yY] ]] || exit 1
    fi
}

select_device
if [ "$ASK" = 1 ] && [ "$CONNECT" = 1 ]; then check_ssid; fi

if [ -z "$USER_NAME" ]; then
    [ -t 0 ] && t "LDAP account: " "LDAP 帳號：" >&2
    IFS= read -r USER_NAME || true
fi
[[ "$USER_NAME" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || die "Use only letters, digits, dots, underscores and hyphens in the account name" "帳號只能有英數字、點、底線、減號"

PASSWORD=""
if [ "$ASK" = 0 ]; then
    if [ -t 0 ]; then
        IFS= read -rsp "$(t 'LDAP password: ' 'LDAP 密碼：')" PASSWORD || true
        echo >&2
    else
        IFS= read -r PASSWORD || true
    fi
    [ -n "$PASSWORD" ] || die "Password cannot be empty" "密碼不能空白"
    [[ "$PASSWORD" =~ ^[[:space:]]|[[:space:]]$ ]] && die "The password starts or ends with whitespace. Use --ask-every-time" "密碼前後有空白，存不進去，請改用 --ask-every-time"
    [[ "$PASSWORD" == *[[:cntrl:]]* ]] && die "The password contains control characters. Use --ask-every-time" "密碼含控制字元，請改用 --ask-every-time"
fi

check_own

case "$(stat -f -c %T "$HOME" 2>/dev/null || true)" in
    nfs*|cifs|smb*|ceph|afs|9p)
        die "NetworkManager cannot read the CA from a network home directory. Follow the manual setup instructions and put the CA in /etc/ssl/wifi-radius-ca.pem" "家目錄在網路磁碟上，NetworkManager 讀不到這裡的 CA。請照連線說明手動設定（CA 放 /etc/ssl/wifi-radius-ca.pem）" ;;
esac
new_state=0; new_cert=0; new_ca=0
[ -d "$STATE_DIR" ] || new_state=1
[ -d "$CERT_DIR" ] || new_cert=1
[ -e "$CA_FILE" ] || [ -L "$CA_FILE" ] || new_ca=1
mkdir -p "$STATE_DIR" "$CERT_DIR"
umask 022
ca_pem > "$CA_FILE.tmp"
[ "$(sha256sum "$CA_FILE.tmp" | cut -d' ' -f1)" = "$CA_SHA256" ] || { rm -f "$CA_FILE.tmp"; die "CA checksum mismatch. Download a fresh copy of the script" "CA 憑證內容不對，腳本可能被改過，請重新下載"; }
delete_own
if ! mv -f "$CA_FILE.tmp" "$CA_FILE"; then
    rm -f "$CA_FILE.tmp" "$RECORD"
    die "Could not write the CA file $CA_FILE. No connection was created. Check the file permissions and run this script again." "無法寫入 CA 檔 $CA_FILE，沒有建立連線。請檢查檔案權限後重跑這個腳本。"
fi
if command -v restorecon >/dev/null 2>&1; then restorecon -R "$CERT_DIR" >/dev/null 2>&1 || true; fi

rm -f "$RECORD"

flags=1
[ "$ASK" = 1 ] && flags=2
args=(connection add type wifi con-name "$CON_NAME" ssid "$SSID"
    connection.interface-name "$IFNAME"
    connection.permissions "user:$(id -un)"
    connection.autoconnect no
    802-11-wireless.cloned-mac-address permanent
    802-11-wireless.hidden yes
    wifi-sec.key-mgmt wpa-eap
    wifi-sec.proto rsn
    wifi-sec.pairwise ccmp
    wifi-sec.group ccmp
    wifi-sec.pmf optional
    802-1x.eap ttls
    802-1x.phase2-auth pap
    802-1x.identity "$USER_NAME"
    802-1x.anonymous-identity "$OUTER_ID"
    802-1x.ca-cert "$CA_FILE"
    "$MATCH_PROP" "$SERVER_NAME"
    802-1x.password-flags "$flags")
if ! detail="$(LC_ALL=C nmcli "${args[@]}" 2>&1 >/dev/null)"; then
    if [ "$new_ca" = 1 ]; then rm -f "$CA_FILE"; fi
    if [ "$new_state" = 1 ]; then rmdir "$STATE_DIR" 2>/dev/null || true; fi
    if [ "$new_cert" = 1 ]; then rmdir "$CERT_DIR" 2>/dev/null || true; fi
    case "${detail,,}" in
        *"insufficient privileges"*|*"not authorized"*)
            die "You don't have permission to add a network connection. Log in to the desktop on this computer, open a terminal and run this script again without SSH." "沒有權限新增網路連線，請在這台電腦的桌面登入後，開終端機重跑，不要從 SSH 執行。" ;;
    esac
    error="$(grep -m1 '^Error:' <<< "$detail" || true)"
    die "Failed to create the connection. $error" "建立連線失敗。$error"
fi
NEW_UUID="$(current_uuid)" || die "Failed to create the connection" "建立連線失敗"
printf '%s\n' "$NEW_UUID" > "$RECORD"
say "Created connection '$CON_NAME' for $USER_NAME on $IFNAME" "已建立連線「$CON_NAME」（帳號 $USER_NAME，網卡 $IFNAME）"

fail_new() {
    nmcli connection delete "$NEW_UUID" >/dev/null 2>&1 || true
    rm -f "$RECORD"
    die "$1" "$2"
}

if [ "$ASK" = 0 ]; then
    hist="$(mktemp -d)"
    trap 'rm -rf "$hist"' EXIT
    trap 'fail_new "Interrupted. Deleted the new connection" "中斷了，已刪掉剛建立的連線"' INT TERM HUP
    printf 'set 802-1x.password %s\nsave persistent\nquit\n' "$PASSWORD" \
        | XDG_CACHE_HOME="$hist" nmcli connection edit uuid "$NEW_UUID" >/dev/null 2>&1 || fail_new "Could not save the password in the keyring. Try --ask-every-time" "密碼存不進金鑰圈，可改用 --ask-every-time"
    rm -rf "$hist"
    stored="$(nmcli -s -t -f 802-1x.password connection show uuid "$NEW_UUID" 2>/dev/null || true)"
    stored="${stored#802-1x.password:}"
    [ "$stored" = "$PASSWORD" ] || { stored=""; fail_new "Could not verify the saved password. Check your desktop login and keyring or use --ask-every-time" "密碼沒有存進金鑰圈（沒有桌面登入或金鑰圈鎖著？），可改用 --ask-every-time"; }
    stored=""
    PASSWORD=""
    trap - INT TERM HUP
fi

if [ "$CONNECT" = 0 ]; then
    say "Not connected. Run this script again without --no-connect to connect." "尚未連線。要連線時請拿掉 --no-connect 重跑。"
    exit 0
fi

connection_failed() {
    local mac line
    nmcli connection down uuid "$NEW_UUID" >/dev/null 2>&1 || true
    say "Settings for $SSID are saved, but it is not connected yet. Possible causes:" "已寫入 $SSID 的設定，但還沒連上。可能原因："
    mac="$(perm_mac "$IFNAME")"
    say "1. The Wi-Fi device $IFNAME is not on the Wi-Fi allowlist, or it is using a random MAC address. Ask the administrator to register its permanent MAC ($mac)." "1. 網卡 $IFNAME 不在 Wi-Fi 白名單，或用了隨機 MAC。請管理員登記這張網卡的永久 MAC（$mac）。"
    say "2. Wrong account or password. Use your LDAP account, not the Wi-Fi name." "2. 帳號或密碼錯誤。請填 LDAP 帳號，不是 Wi-Fi 名稱。"
    say "3. Your account is not in the Wi-Fi group. Ask the administrator to add it." "3. 帳號不在 Wi-Fi 群組，請管理員加入。"
    say "4. You are out of range of $SSID." "4. 不在 $SSID 的訊號範圍內。"
    if [ "$ASK" = 0 ]; then
        while IFS= read -r line; do
            [[ "$line" == Error:* ]] && printf 'nmcli: %s\n' "$line"
        done <<< "$detail"
    fi
    say "Fix the problem or move into range of $SSID." "修正問題或移到 $SSID 的訊號範圍內。"
    say "Run this script again." "請重跑這個腳本。"
    exit 0
} >&2

if [ "$ASK" = 1 ]; then
    nmcli --ask --wait 120 connection up uuid "$NEW_UUID" || connection_failed
else
    detail="$(LC_ALL=C nmcli --wait 60 connection up uuid "$NEW_UUID" 2>&1)" || connection_failed
fi
if ! nmcli connection modify uuid "$NEW_UUID" connection.autoconnect yes >/dev/null 2>&1; then
    say "Warning: Could not enable autoconnect." "警告：無法啟用自動連線。" >&2
fi
say "Connected to $SSID on $IFNAME" "已用 $IFNAME 連上 $SSID"
