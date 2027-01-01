#!/usr/bin/env bash
set -euo pipefail
usage() {
    cat <<'USAGE'
產生給使用者的 Wi-Fi MAC 查詢腳本和一鍵設定檔(Linux、Windows、iPhone/iPad/Mac)。SSID 和 CA 在這裡填入，產生的檔案不要放進 repo。

  bash build-kit.sh --ssid <SSID> --ca <ca.pem> --out <資料夾> [選項]
  bash build-kit.sh [--config <設定檔>]

  --server-name    RADIUS 伺服器憑證的名稱(預設 radius.wifi.lan)
  --expect-sha256  CA 的 SHA-256 指紋(DER,可含冒號);不符就停止
  --guide <資料夾> Wi-Fi 說明範本 README.md、<系統>/README*.md(radius/guide/;寫 repo 就是這個 repo 裡的),產生填好 SSID 的副本
  --guide-name     最上層說明的檔名(預設 README.md)
  --config <檔案>  從設定檔讀上面的值(格式見 kit.conf.example)。指令參數優先

產生(依系統分資料夾，每個資料夾自己就是完整的一份):
  Windows/wifi-windows.cmd             點兩下開啟選單
  Windows/scripts/wifi-windows.ps1     Windows 選單
  Windows/scripts/wifi-mac-windows.ps1 查 MAC
  Windows/scripts/wifi-setup-windows.ps1 設定 Wi-Fi
  Windows/wifi-ca.crt                  CA 憑證(DER,點兩下匯入)
  macOS與iPhone/wifi-mac-macos.command Mac 點兩下查 MAC
  macOS與iPhone/<SSID>.mobileconfig    Mac、iPhone、iPad 描述檔(內含 CA)
  Android/wifi-ca.pem                  CA 憑證(手動安裝用)
  Linux/wifi-mac-linux.sh             Linux 查 MAC
  Linux/wifi-setup-linux.sh            Linux(NetworkManager)
  Linux/wifi-ca.pem                    CA 憑證(手動設定用)
  README.md/.pdf、<系統>/README*.md/.pdf  有給 --guide 時(PDF 用 docker 轉)
  管理員用/SHA256SUMS                  全部檔案的 SHA-256(相對於成品最上層)
USAGE
}

die() { echo "錯誤:$*" >&2; exit 1; }
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/kit-conf.sh"
SSID=""; CA=""; OUT=""; SERVER_NAME=""; EXPECT=""; GUIDE=""; GUIDE_NAME=""; CONFIG=""
while [ $# -gt 0 ]; do
    case "$1" in
        --ssid|--ca|--out|--server-name|--expect-sha256|--guide|--guide-name|--config) [ $# -ge 2 ] || die "$1 要接一個值" ;;
    esac
    case "$1" in
        --ssid) SSID="$2"; shift 2 ;;
        --ca) CA="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        --server-name) SERVER_NAME="$2"; shift 2 ;;
        --expect-sha256) EXPECT="$2"; shift 2 ;;
        --guide) GUIDE="$2"; shift 2 ;;
        --guide-name) GUIDE_NAME="$2"; shift 2 ;;
        --config) CONFIG="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
CONF_SSID=""; CONF_CA=""; CONF_OUT=""; CONF_SERVER_NAME=""; CONF_EXPECT=""; CONF_GUIDE=""; CONF_GUIDE_NAME=""
if [ -n "$CONFIG" ]; then kit_conf_load "$CONFIG"; fi
SSID="${SSID:-$CONF_SSID}"; CA="${CA:-$CONF_CA}"; OUT="${OUT:-$CONF_OUT}"
SERVER_NAME="${SERVER_NAME:-${CONF_SERVER_NAME:-radius.wifi.lan}}"; EXPECT="${EXPECT:-$CONF_EXPECT}"
GUIDE="${GUIDE:-$CONF_GUIDE}"; GUIDE_NAME="${GUIDE_NAME:-${CONF_GUIDE_NAME:-README.md}}"
while [[ "$OUT" == */ ]]; do OUT="${OUT%/}"; done
[ -n "$SSID" ] && [ -n "$CA" ] && [ -n "$OUT" ] || { usage >&2; exit 2; }
[[ "$SSID" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$ ]] || die "SSID 只能有英數字、點、底線、減號(1–32 字，英數字開頭)"
[[ "$SSID" != *__* ]] || die "SSID 不能有連續兩個底線"
[[ "$SERVER_NAME" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "伺服器名稱格式不對"
[ -f "$CA" ] || die "找不到 CA 檔案:$CA"
[ "$GUIDE" != repo ] || GUIDE="$HERE/../guide"
[ -z "$GUIDE" ] || [ -d "$GUIDE" ] || die "找不到說明資料夾:$GUIDE"
{ kit_name_ok "$GUIDE_NAME" && [[ "$GUIDE_NAME" == *.md ]]; } || die "說明副本的檔名要是 .md,不能有空白、/、*、?、#、%、括號、方括號、:、\\,也不能用 - 或 . 開頭"
EXPECT="${EXPECT##*=}"
p="$(realpath -m "$OUT")"
while [ "$p" != / ]; do
    [ ! -e "$p/.git" ] || die "成品不要放在 git repo 裡(會把真的 SSID 和 CA commit 出去):$OUT"
    p="$(dirname "$p")"
done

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
if [ -n "$GUIDE" ]; then
    python3 -I "$HERE/fill-guide.py" "$GUIDE" "$WORK/guide" "$SSID" "$SHA256_DER" "$SHA1" "$GUIDE_NAME" "$SERVER_NAME" || exit 1
    docker build -q -t nas-setup-kit-pdf "$HERE/pdf" >/dev/null || die "轉 PDF 失敗(要能執行 docker)"
    (cd "$WORK/guide" && tar -cf - .) | docker run --rm -i --network none nas-setup-kit-pdf | tar -xf - -C "$WORK/guide" || die "轉 PDF 失敗(要能執行 docker)"
    find "$WORK/guide" -type f -name '*.md' -print0 | while IFS= read -r -d '' md; do
        [ -s "${md%.md}.pdf" ] || die "PDF 不存在或是空檔:${md%.md}.pdf"
    done
fi
SHA1_GROUPED="$(sed 's/.\{8\}/& /g; s/ $//' <<<"$SHA1")"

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
WIN=Windows; APPLE=macOS與iPhone; ANDROID=Android; LINUX=Linux
files=("$WIN/wifi-windows.cmd" "$WIN/scripts/wifi-setup-windows.ps1" "$WIN/wifi-ca.crt" "$APPLE/$SSID.mobileconfig" "$ANDROID/wifi-ca.pem" "$LINUX/wifi-setup-linux.sh" "$LINUX/wifi-ca.pem")
files+=("$WIN/scripts/wifi-windows.ps1" "$WIN/scripts/wifi-mac-windows.ps1" "$APPLE/wifi-mac-macos.command" "$LINUX/wifi-mac-linux.sh")
if [ -n "$GUIDE" ]; then
    while IFS= read -r g; do
        kit_path_ok "$g" || die "說明的檔名不對:$g"
        case "$g" in */*) case "${g%%/*}" in "$WIN"|"$APPLE"|"$ANDROID"|"$LINUX") ;; *) die "說明放在不認得的資料夾:$g" ;; esac ;; esac
        files+=("$g")
    done < <(cd "$WORK/guide" && find . -type f \( -name '*.md' -o -name '*.pdf' -o -name '*.png' \) | sed 's|^\./||' | sort)
fi
[ ! -L "$OUT" ] || die "$OUT 是符號連結，不寫進去"
[ ! -e "$OUT" ] || [ -d "$OUT" ] || die "$OUT 不是資料夾"
for d in "$WIN" "$APPLE" "$ANDROID" "$LINUX"; do
    if [ -L "$OUT/$d" ] || { [ -e "$OUT/$d" ] && [ ! -d "$OUT/$d" ]; }; then die "$OUT/$d 不是資料夾，不寫進去"; fi
done
for f in "${files[@]}" 管理員用/SHA256SUMS; do
    up="$(dirname "$f")"
    while [ "$up" != . ]; do
        if [ -L "$OUT/$up" ] || { [ -e "$OUT/$up" ] && [ ! -d "$OUT/$up" ]; }; then die "$OUT/$up 不是資料夾，不寫進去"; fi
        up="$(dirname "$up")"
    done
    if [ -L "$OUT/$f" ] || { [ -e "$OUT/$f" ] && [ ! -f "$OUT/$f" ]; }; then die "$OUT/$f 不是一般檔案，不寫進去"; fi
done
if [ -d "$OUT" ]; then
    stray="$(cd "$OUT" && find . -mindepth 1 \( -type f -o -type l \) | sed 's|^\./||' | grep -vxF -f <(printf '%s\n' "${files[@]}" 管理員用/SHA256SUMS) || true)"
    [ -z "$stray" ] || die "$OUT 裡有不屬於這次成品的檔案(例如舊的平放版或舊 SSID 的描述檔),先移走再產生:
$stray"
fi
[ -d "$OUT" ] || install -d -m 755 "$OUT"
for d in "$WIN" "$APPLE" "$ANDROID" "$LINUX" "$WIN/scripts" 管理員用; do install -d -m 755 "$OUT/$d"; done
install -m 755 "$HERE/templates/wifi-mac-linux.sh" "$OUT/$LINUX/"
install -m 755 "$HERE/templates/wifi-mac-macos.command" "$OUT/$APPLE/"
install -m 644 "$HERE/templates/wifi-windows.cmd" "$OUT/$WIN/"
install -m 644 "$HERE/templates/wifi-windows.ps1" "$HERE/templates/wifi-mac-windows.ps1" "$OUT/$WIN/scripts/"
fill "$HERE/templates/wifi-setup-linux.sh" "$OUT/$LINUX/wifi-setup-linux.sh"
chmod 755 "$OUT/$LINUX/wifi-setup-linux.sh"
fill "$HERE/templates/wifi-setup-windows.ps1" "$OUT/$WIN/scripts/wifi-setup-windows.ps1"
python3 -I "$HERE/make-mobileconfig.py" --ssid "$SSID" --server-name "$SERVER_NAME" --ca "$WORK/ca.pem" --out "$OUT/$APPLE/$SSID.mobileconfig"
for d in "$ANDROID" "$LINUX"; do install -m 644 "$WORK/ca.pem" "$OUT/$d/wifi-ca.pem"; done
openssl x509 -in "$WORK/ca.pem" -outform DER -out "$WORK/ca.crt"
install -m 644 "$WORK/ca.crt" "$OUT/$WIN/wifi-ca.crt"
chmod 644 "$OUT/$WIN/scripts/wifi-setup-windows.ps1" "$OUT/$APPLE/$SSID.mobileconfig"
for g in "${files[@]}"; do
    case "$g" in */*/*) install -d -m 755 "$OUT/$(dirname "$g")" ;; esac
    case "$g" in *.md|*.pdf|*.png) install -m 644 "$WORK/guide/$g" "$OUT/$g" ;; esac
done
(cd "$OUT" && sha256sum "${files[@]}" > 管理員用/SHA256SUMS && chmod 644 管理員用/SHA256SUMS)
echo "已產生到 $OUT(CA SHA-256 $SHA256_DER)"
