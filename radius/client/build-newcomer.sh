#!/usr/bin/env bash
set -euo pipefail
usage() {
    cat <<'USAGE'
產生填好實際值的新人須知。成品不要放進 repo。

  bash build-newcomer.sh --nas-host <NAS 完整名稱> --nas-ca <NAS 憑證> --out <資料夾>

產生 README.md、README.pdf、nas/nas-ca.crt。Wi-Fi 說明用 build-kit.sh 另外產生，放在旁邊的 wifi/。
USAGE
}
die() { echo "錯誤:$*" >&2; exit 1; }
HERE="$(cd "$(dirname "$0")" && pwd)"
HOST=""; CA=""; OUT=""
while [ $# -gt 0 ]; do
    case "$1" in
        --nas-host|--nas-ca|--out) [ $# -ge 2 ] || die "$1 要接一個值" ;;
    esac
    case "$1" in
        --nas-host) HOST="$2"; shift 2 ;;
        --nas-ca) CA="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
[ -n "$HOST" ] && [ -n "$CA" ] && [ -n "$OUT" ] || { usage >&2; exit 2; }
[[ "$HOST" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "NAS 名稱格式不對"
[[ "$(openssl x509 -in "$CA" -noout -ext basicConstraints 2>/dev/null)" == *CA:TRUE* ]] || die "$CA 不是 CA 憑證"
p="$(realpath -m "$OUT")"
while [ "$p" != / ]; do
    [ ! -e "$p/.git" ] || die "成品不要放在 git repo 裡:$OUT"
    p="$(dirname "$p")"
done
SHA1="$(openssl x509 -in "$CA" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')"
NAME="$(openssl x509 -in "$CA" -noout -subject -nameopt multiline,utf8,-esc_msb | sed -n 's/^ *commonName *= //p' | tail -n 1)"
[[ "$NAME" =~ ^[A-Za-z0-9\ ._-]+$ ]] || die "憑證名稱只能有英數字、空白、點、底線、減號"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
sed -e "s/YOUR_NAS_HOST/$HOST/g" -e "s/YOUR_NAS_CA_SHA1/$SHA1/g" -e "s/YOUR_NAS_CA_NAME/$NAME/g" "$HERE/../newcomer/README.md" > "$WORK/README.md"
bash "$HERE/pdf/to-pdf.sh" "$WORK" || die "轉 PDF 失敗(要能執行 docker)"
install -d -m 755 "$OUT" "$OUT/nas"
install -m 644 "$WORK/README.md" "$WORK/README.pdf" "$OUT/"
openssl x509 -in "$CA" -out "$WORK/nas-ca.crt"
install -m 644 "$WORK/nas-ca.crt" "$OUT/nas/nas-ca.crt"
echo "已產生到 $OUT"
