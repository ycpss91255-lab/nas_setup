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
  --no-connect       只建立設定，不連線
  --remove           刪除這個腳本建立的連線和 CA

密碼只從鍵盤(或 stdin)讀，不放在指令參數。存在登入金鑰圈(GNOME Keyring / KWallet)。
USAGE
}

SSID="__WIFI_SSID__"
SERVER_NAME="__WIFI_SERVER_NAME__"
OUTER_ID="anonymous"
CA_SHA256="__WIFI_CA_SHA256__"
CA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/lab-wifi"
CA_FILE="$CA_DIR/wifi-ca.pem"

die() { echo "錯誤:$*" >&2; exit 1; }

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

command -v nmcli >/dev/null 2>&1 || die "找不到 nmcli,這台電腦要用 NetworkManager 管理網路"
[ -n "$CON_NAME" ] || die "連線名稱不能空白"

existing_ssid() { nmcli -g 802-11-wireless.ssid connection show "$CON_NAME" 2>/dev/null; }

remove_own() {
    local ssid
    if ssid="$(existing_ssid)"; then
        [ "$ssid" = "$SSID" ] || die "連線「$CON_NAME」不是 $SSID 的設定，不動它"
        nmcli connection delete "$CON_NAME" >/dev/null
        echo "已刪除連線「$CON_NAME」"
    fi
}

if [ "$REMOVE" = 1 ]; then
    remove_own
    rm -f "$CA_FILE"
    rmdir "$CA_DIR" 2>/dev/null || true
    exit 0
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
    case "$PASSWORD" in *$'\r'*) die "密碼不能含換行" ;; esac
fi

mkdir -p "$CA_DIR"
umask 022
ca_pem > "$CA_FILE.tmp"
[ "$(sha256sum "$CA_FILE.tmp" | cut -d' ' -f1)" = "$CA_SHA256" ] || { rm -f "$CA_FILE.tmp"; die "CA 憑證內容不對，腳本可能被改過，請重新下載"; }
mv -f "$CA_FILE.tmp" "$CA_FILE"

remove_own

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
    802-1x.domain-suffix-match "$SERVER_NAME"
    802-1x.password-flags "$flags")
nmcli "${args[@]}" >/dev/null
echo "已建立連線「$CON_NAME」(帳號 $USER_NAME)"

if [ "$ASK" = 0 ]; then
    printf 'set 802-1x.password %s\nsave persistent\nquit\n' "$PASSWORD" | nmcli connection edit "$CON_NAME" >/dev/null 2>&1 \
        || { nmcli connection delete "$CON_NAME" >/dev/null 2>&1 || true; die "密碼存不進金鑰圈，可改用 --ask-every-time"; }
    PASSWORD=""
fi

[ "$CONNECT" = 1 ] || exit 0
up=(connection up "$CON_NAME")
[ -n "$IFNAME" ] && up+=(ifname "$IFNAME")
if [ "$ASK" = 1 ]; then
    nmcli --ask "${up[@]}" || die "連線失敗"
else
    nmcli "${up[@]}" >/dev/null || die "連線失敗:帳號密碼、是否在 Wi-Fi 群組、訊號範圍"
fi
echo "已連上 $SSID"
