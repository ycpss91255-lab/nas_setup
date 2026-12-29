#!/usr/bin/env bash
set -euo pipefail
usage() {
    cat <<'USAGE'
產生給使用者的 Wi-Fi 一鍵設定檔(Linux、Windows、iPhone/iPad/Mac)。SSID 和 CA 在這裡填入，產生的檔案不要放進 repo。

  bash build-kit.sh --ssid <SSID> --ca <ca.pem> --out <資料夾> [--server-name <名稱>] [--expect-sha256 <指紋>]

  --server-name    RADIUS 伺服器憑證的名稱(預設 radius.wifi.lan)
  --expect-sha256  CA 的 SHA-256 指紋(DER,可含冒號);不符就停止

產生:
  wifi-setup-linux.sh      Linux(NetworkManager)
  wifi-setup-windows.ps1   Windows(由 wifi-setup-windows.cmd 執行)
  wifi-setup-windows.cmd   Windows 使用者點兩下這個
  <SSID>.mobileconfig      iPhone、iPad、Mac 描述檔
  wifi-ca.pem              CA 憑證(Android 手動安裝用)
  SHA256SUMS
USAGE
}

die() { echo "錯誤:$*" >&2; exit 1; }
SSID=""; CA=""; OUT=""; SERVER_NAME="radius.wifi.lan"; EXPECT=""
while [ $# -gt 0 ]; do
    case "$1" in
        --ssid|--ca|--out|--server-name|--expect-sha256) [ $# -ge 2 ] || die "$1 要接一個值" ;;
    esac
    case "$1" in
        --ssid) SSID="$2"; shift 2 ;;
        --ca) CA="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        --server-name) SERVER_NAME="$2"; shift 2 ;;
        --expect-sha256) EXPECT="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
[ -n "$SSID" ] && [ -n "$CA" ] && [ -n "$OUT" ] || { usage >&2; exit 2; }
[[ "$SSID" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$ ]] || die "SSID 只能有英數字、點、底線、減號(1–32 字，英數字開頭)"
[[ "$SSID" != *__* ]] || die "SSID 不能有連續兩個底線"
[[ "$SERVER_NAME" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "伺服器名稱格式不對"
[ -f "$CA" ] || die "找不到 CA 檔案:$CA"

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
openssl x509 -in "$CA" -outform PEM -out "$WORK/ca.pem" 2>/dev/null || die "CA 檔案不是 PEM 憑證"
openssl x509 -in "$WORK/ca.pem" -noout -ext basicConstraints 2>/dev/null | grep -q 'CA:TRUE' || die "這張憑證不是 CA"
fp() { openssl x509 -in "$WORK/ca.pem" -noout -fingerprint "-$1" | sed 's/.*=//; s/://g'; }
SHA256_DER="$(fp sha256)"
SHA1="$(fp sha1)"
if [ -n "$EXPECT" ]; then
    want="$(tr -d ': ' <<<"$EXPECT" | tr a-f A-F)"
    [ "$want" = "$SHA256_DER" ] || die "CA 的 SHA-256 指紋不符(實際 $SHA256_DER)"
fi
SHA256_PEM="$(sha256sum "$WORK/ca.pem" | cut -d' ' -f1)"
SHA1_GROUPED="$(sed 's/.\{8\}/& /g; s/ $//' <<<"$SHA1")"

mkdir -p "$OUT"
fill() {
    WIFI_SSID="$SSID" WIFI_SERVER_NAME="$SERVER_NAME" WIFI_CA_SHA256="$SHA256_PEM" WIFI_CA_SHA256_DER="$SHA256_DER" \
    WIFI_CA_SHA1="$SHA1" WIFI_CA_SHA1_GROUPED="$SHA1_GROUPED" WIFI_CA_PEM_FILE="$WORK/ca.pem" \
    python3 -I - "$1" "$2" <<'PY'
import os, sys
src, dst = sys.argv[1], sys.argv[2]
raw = open(src, "rb").read()
bom = raw.startswith(b"\xef\xbb\xbf")
text = raw.decode("utf-8-sig")
pem = open(os.environ["WIFI_CA_PEM_FILE"]).read().rstrip("\n")
text = text.replace("__WIFI_CA_PEM__", pem)
for k in ("WIFI_SSID", "WIFI_SERVER_NAME", "WIFI_CA_SHA256_DER", "WIFI_CA_SHA256", "WIFI_CA_SHA1_GROUPED", "WIFI_CA_SHA1"):
    text = text.replace("__" + k + "__", os.environ[k])
if "__WIFI_" in text:
    sys.exit("錯誤:範本還有沒填的值:" + src)
open(dst, "wb").write((b"\xef\xbb\xbf" if bom else b"") + text.encode("utf-8"))
PY
}
fill "$HERE/templates/wifi-setup-linux.sh" "$OUT/wifi-setup-linux.sh"
chmod 755 "$OUT/wifi-setup-linux.sh"
fill "$HERE/templates/wifi-setup-windows.ps1" "$OUT/wifi-setup-windows.ps1"
cp "$HERE/templates/wifi-setup-windows.cmd" "$OUT/wifi-setup-windows.cmd"
python3 -I "$HERE/make-mobileconfig.py" --ssid "$SSID" --server-name "$SERVER_NAME" --ca "$WORK/ca.pem" --out "$OUT/$SSID.mobileconfig"
install -m 644 "$WORK/ca.pem" "$OUT/wifi-ca.pem"
(cd "$OUT" && sha256sum wifi-setup-linux.sh wifi-setup-windows.ps1 wifi-setup-windows.cmd "$SSID.mobileconfig" wifi-ca.pem > SHA256SUMS)
echo "已產生到 $OUT(CA SHA-256 $SHA256_DER)"
