#!/usr/bin/env bash
set -euo pipefail
usage() {
    cat <<'USAGE'
設定實驗室 Wi-Fi(__WIFI_SSID__,WPA2/WPA3-Enterprise,EAP-TTLS + PAP)。用 NetworkManager。

  bash wifi-setup-linux.sh [--user <LDAP 帳號>] [選項]
  bash wifi-setup-linux.sh --remove [--name <連線名稱>]

選項:
  --user <帳號>      LDAP 帳號;沒給就詢問
  --name <名稱>      NetworkManager 連線名稱(預設 __WIFI_SSID__)
  --ifname <網卡>    只用這張無線網卡
  --ask-every-time   不存密碼，每次連線時詢問
  --no-connect       只建立設定，不馬上連線(之後在訊號範圍內會自動連)
  --remove           刪除這個腳本建立的連線和 CA

密碼只從鍵盤(或 stdin)讀，不放在指令參數。存在登入金鑰圈(GNOME Keyring / KWallet)。
USAGE
}

SSID="__WIFI_SSID__"
SERVER_NAME="__WIFI_SERVER_NAME__"
OUTER_ID="anonymous"
CA_SHA256="__WIFI_CA_SHA256__"
STATE_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/lab-wifi"
CERT_DIR="$HOME/.cert"
CA_FILE="$CERT_DIR/lab-wifi-ca.pem"

die() { echo "錯誤:$*" >&2; exit 1; }
unset PASSWORD stored

ca_pem() {
    cat <<'PEM'
__WIFI_CA_PEM__
PEM
}

USER_NAME=""; CON_NAME="$SSID"; IFNAME=""; ASK=0; CONNECT=1; REMOVE=0
while [ $# -gt 0 ]; do
    case "$1" in
        --user) [ $# -ge 2 ] || die "--user 要接帳號"; USER_NAME="$2"; shift 2 ;;
        --name) [ $# -ge 2 ] || die "--name 要接名稱"; CON_NAME="$2"; shift 2 ;;
        --ifname) [ $# -ge 2 ] || die "--ifname 要接網卡"; IFNAME="$2"; shift 2 ;;
        --ask-every-time) ASK=1; shift ;;
        --no-connect) CONNECT=0; shift ;;
        --remove) REMOVE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done

[ "$(id -u)" != 0 ] || die "不要用 root 或 sudo 執行，用自己的帳號執行"
command -v nmcli >/dev/null 2>&1 || die "找不到 nmcli,這台電腦要用 NetworkManager 管理網路"
[[ "$CON_NAME" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || die "連線名稱只能有英數字、點、底線、減號"
RECORD="$STATE_DIR/$CON_NAME.uuid"

current_uuid() { nmcli -g connection.uuid connection show "$CON_NAME" 2>/dev/null; }

check_own() {
    local uuid rc=0
    uuid="$(current_uuid)" || rc=$?
    if [ "$rc" = 10 ]; then OWN_UUID=""; return 0; fi
    [ "$rc" = 0 ] || die "NetworkManager 沒有回應(nmcli 結束代碼 $rc),什麼都沒改"
    if [ ! -f "$RECORD" ] || [ "$(cat "$RECORD")" != "$uuid" ]; then
        die "已經有一個叫「$CON_NAME」的連線，不是這個腳本建立的，不動它。要換成這個腳本的設定，先執行 nmcli connection delete '$CON_NAME' 再重跑;或用 --name 換名稱"
    fi
    OWN_UUID="$uuid"
}

delete_own() {
    [ -n "$OWN_UUID" ] || return 0
    nmcli connection delete "$OWN_UUID" >/dev/null
    echo "已刪除舊的連線「$CON_NAME」"
}

if [ "$REMOVE" = 1 ]; then
    if [ -f "$RECORD" ]; then
        rc=0
        nmcli connection delete "$(cat "$RECORD")" >/dev/null 2>&1 || rc=$?
        case "$rc" in
            0) echo "已刪除連線「$CON_NAME」" ;;
            10) ;;
            *) die "NetworkManager 沒有回應(nmcli 結束代碼 $rc),什麼都沒改" ;;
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
[[ "$nm_ver" =~ ^([0-9]+)\.([0-9]+) ]] || die "看不懂 NetworkManager 的版本"
if [ "${BASH_REMATCH[1]}" -gt 1 ] || { [ "${BASH_REMATCH[1]}" -eq 1 ] && [ "${BASH_REMATCH[2]}" -ge 24 ]; }; then
    MATCH_PROP=802-1x.domain-match
else
    MATCH_PROP=802-1x.domain-suffix-match
fi

if [ -z "$USER_NAME" ]; then
    [ -t 0 ] && printf 'LDAP 帳號:' >&2
    IFS= read -r USER_NAME || true
fi
[[ "$USER_NAME" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || die "帳號只能有英數字、點、底線、減號"

PASSWORD=""
if [ "$ASK" = 0 ]; then
    if [ -t 0 ]; then
        IFS= read -rsp 'LDAP 密碼:' PASSWORD || true
        echo >&2
    else
        IFS= read -r PASSWORD || true
    fi
    [ -n "$PASSWORD" ] || die "密碼不能空白"
    [[ "$PASSWORD" =~ ^[[:space:]]|[[:space:]]$ ]] && die "密碼前後有空白，存不進去，請改用 --ask-every-time"
    [[ "$PASSWORD" == *[[:cntrl:]]* ]] && die "密碼含控制字元，請改用 --ask-every-time"
fi

check_own

case "$(stat -f -c %T "$HOME" 2>/dev/null || true)" in
    nfs*|cifs|smb*|ceph|afs|9p)
        die "家目錄在網路磁碟上,NetworkManager 讀不到這裡的 CA。請照連線說明手動設定(CA 放 /etc/ssl/wifi-radius-ca.pem)" ;;
esac
mkdir -p "$STATE_DIR" "$CERT_DIR"
umask 022
ca_pem > "$CA_FILE.tmp"
[ "$(sha256sum "$CA_FILE.tmp" | cut -d' ' -f1)" = "$CA_SHA256" ] || { rm -f "$CA_FILE.tmp"; die "CA 憑證內容不對，腳本可能被改過，請重新下載"; }
mv -f "$CA_FILE.tmp" "$CA_FILE"
if command -v restorecon >/dev/null 2>&1; then restorecon -R "$CERT_DIR" >/dev/null 2>&1 || true; fi

delete_own
rm -f "$RECORD"

flags=1
[ "$ASK" = 1 ] && flags=2
args=(connection add type wifi con-name "$CON_NAME")
[ -n "$IFNAME" ] && args+=(ifname "$IFNAME")
args+=(ssid "$SSID"
    connection.permissions "user:$(id -un)"
    connection.autoconnect yes
    wifi-sec.key-mgmt wpa-eap
    wifi-sec.pmf optional
    802-1x.eap ttls
    802-1x.phase2-auth pap
    802-1x.identity "$USER_NAME"
    802-1x.anonymous-identity "$OUTER_ID"
    802-1x.ca-cert "$CA_FILE"
    "$MATCH_PROP" "$SERVER_NAME"
    802-1x.password-flags "$flags")
nmcli "${args[@]}" >/dev/null
NEW_UUID="$(current_uuid)" || die "建立連線失敗"
printf '%s\n' "$NEW_UUID" > "$RECORD"
echo "已建立連線「$CON_NAME」(帳號 $USER_NAME)"

fail_new() {
    nmcli connection delete "$NEW_UUID" >/dev/null 2>&1 || true
    rm -f "$RECORD"
    die "$1"
}

if [ "$ASK" = 0 ]; then
    hist="$(mktemp -d)"
    trap 'rm -rf "$hist"' EXIT
    trap 'fail_new "中斷了，已刪掉剛建立的連線"' INT TERM HUP
    printf 'set 802-1x.password %s\nsave persistent\nquit\n' "$PASSWORD" \
        | XDG_CACHE_HOME="$hist" nmcli connection edit uuid "$NEW_UUID" >/dev/null 2>&1 || fail_new "密碼存不進金鑰圈，可改用 --ask-every-time"
    rm -rf "$hist"
    stored="$(nmcli -s -t -f 802-1x.password connection show uuid "$NEW_UUID" 2>/dev/null || true)"
    stored="${stored#802-1x.password:}"
    [ "$stored" = "$PASSWORD" ] || { stored=""; fail_new "密碼沒有存進金鑰圈(沒有桌面登入或金鑰圈鎖著?),可改用 --ask-every-time"; }
    stored=""
    PASSWORD=""
    trap - INT TERM HUP
fi

[ "$CONNECT" = 1 ] || exit 0
up=(connection up uuid "$NEW_UUID")
[ -n "$IFNAME" ] && up+=(ifname "$IFNAME")
if [ "$ASK" = 1 ]; then
    nmcli --ask "${up[@]}" || die "連線失敗"
else
    nmcli "${up[@]}" >/dev/null || die "連線失敗:帳號密碼、是否在 Wi-Fi 群組、訊號範圍"
fi
echo "已連上 $SSID"
