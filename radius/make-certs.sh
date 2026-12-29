#!/usr/bin/env bash
set -euo pipefail
usage() {
    cat <<'USAGE'
產生 Wi-Fi 驗證用的憑證(自己的 CA + 伺服器憑證)。在你的電腦執行，openssl 在 docker 裡跑。

  bash make-certs.sh --out <資料夾> [--name <伺服器名稱>] [--renew]

產生:
  ca.key      CA 私鑰：只留在你的電腦(之後換發伺服器憑證要用),不要上傳
  ca.pem      CA 憑證：上傳到 NAS,也給手機/電腦安裝或信任
  server.key  伺服器私鑰：上傳到 NAS
  server.pem  伺服器憑證：上傳到 NAS

--renew:沿用現有 CA 和伺服器名稱，只換發伺服器憑證(手機/電腦不用重新設定)。
USAGE
}

CFG_OUT=""
CFG_NAME="radius.wifi.lan"
CFG_CA_DAYS=3650
CFG_SERVER_DAYS=825
IMAGE="freeradius/freeradius-server:3.2.11@sha256:41846934e7c38c17ac43be6a9e66413849a63d76d6457c1683822063f8392219"

OUT="$CFG_OUT"; NAME=""; RENEW=0
while [ $# -gt 0 ]; do
    case "$1" in
        --out) OUT="$2"; shift 2 ;;
        --name) NAME="$2"; shift 2 ;;
        --renew) RENEW=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "不認得的參數:$1" >&2; exit 1 ;;
    esac
done
[ -n "$OUT" ] || read -rp "憑證要放在哪個資料夾:" OUT
[ -n "$OUT" ] || { echo "沒有資料夾" >&2; exit 1; }

mkdir -p "$OUT"; chmod 700 "$OUT"
OUT="$(cd "$OUT" && pwd)"

if [ "$RENEW" = 1 ]; then
    [ -s "$OUT/ca.key" ] && [ -s "$OUT/ca.pem" ] || { echo "--renew 需要 $OUT 裡已有 ca.key、ca.pem" >&2; exit 1; }
    [ -s "$OUT/server.pem" ] || [ -n "$NAME" ] || { echo "$OUT 裡沒有 server.pem,不知道原本的名稱，請加 --name" >&2; exit 1; }
else
    NAME="${NAME:-$CFG_NAME}"
    for f in ca.key ca.pem server.key server.pem; do
        [ -e "$OUT/$f" ] && { echo "$OUT/$f 已存在。要換發伺服器憑證請加 --renew;要全部重做請先自己移走舊檔" >&2; exit 1; }
    done
fi

SECOPTS="$(docker info -f '{{.SecurityOptions}}')" || { echo "連不到 docker,無法產生憑證" >&2; exit 1; }
if [[ "$SECOPTS" == *name=rootless* ]]; then
    RUN_AS=0:0
else
    RUN_AS="$(id -u):$(id -g)"
fi
docker run --rm --network none -u "$RUN_AS" -v "$OUT:/out" --entrypoint sh \
    -e NAME="$NAME" -e CA_DAYS="$CFG_CA_DAYS" -e SERVER_DAYS="$CFG_SERVER_DAYS" -e RENEW="$RENEW" \
    "$IMAGE" -c '
set -eu
cd /out
umask 077
T="$(mktemp -d .new.XXXXXX)"
REPLACING=0
finish() {
    rc=$?
    if [ "$REPLACING" = 1 ]; then
        rm -f server.key server.pem
        if [ "$RENEW" = 1 ]; then
            for f in server.key server.pem; do
                if [ -e "$T/old/$f" ]; then mv -f "$T/old/$f" "$f"; fi
            done
        else
            rm -f ca.key ca.pem
        fi
    fi
    rm -rf "$T"
    exit "$rc"
}
trap finish EXIT
quiet() {
    "$@" 2>"$T/error.log" || { cat "$T/error.log" >&2; exit 1; }
}
trap "exit 1" HUP INT TERM

if [ "$RENEW" = 1 ]; then
    if [ -s server.pem ]; then
        current="$(openssl x509 -in server.pem -noout -ext subjectAltName | sed -n "s/^ *DNS:\([^, ]*\).*/\1/p")"
        [ -n "$current" ] || { echo "讀不到 server.pem 的伺服器名稱" >&2; exit 1; }
        if [ "${NAME:-$current}" != "$current" ]; then
            echo "現有憑證的名稱是 $current,和 --name $NAME 不同。換名稱後，已設定的裝置都會連不上" >&2
            echo "確定要換:先移走 server.pem、server.key 再重跑，並通知所有人改設定" >&2
            exit 1
        fi
        NAME="$current"
    fi
    cp ca.key ca.pem "$T/"
else
    quiet openssl req -x509 -newkey rsa:3072 -sha256 -nodes -days "$CA_DAYS" \
        -keyout "$T/ca.key" -out "$T/ca.pem" -subj "/CN=Wi-Fi RADIUS CA" \
        -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
        -addext "keyUsage=critical,keyCertSign,cRLSign"
fi
quiet openssl req -newkey rsa:3072 -sha256 -nodes -keyout "$T/server.key" -out "$T/server.csr" \
    -subj "/CN=$NAME"
printf "basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:%s\n" "$NAME" > "$T/server.ext"
quiet openssl x509 -req -in "$T/server.csr" -CA "$T/ca.pem" -CAkey "$T/ca.key" -CAcreateserial \
    -days "$SERVER_DAYS" -sha256 -extfile "$T/server.ext" -out "$T/server.pem"

openssl verify -CAfile "$T/ca.pem" -purpose sslserver -verify_hostname "$NAME" "$T/server.pem" >/dev/null
[ "$(openssl x509 -in "$T/server.pem" -noout -pubkey)" = "$(openssl pkey -in "$T/server.key" -pubout)" ]
chmod 600 "$T/ca.key" "$T/server.key"; chmod 644 "$T/ca.pem" "$T/server.pem"

if [ "$RENEW" = 1 ]; then
    mkdir "$T/old"
    for f in server.key server.pem; do
        if [ -e "$f" ]; then cp -p "$f" "$T/old/$f"; fi
    done
    REPLACING=1
else
    REPLACING=1
    mv -f "$T/ca.key" ca.key
    mv -f "$T/ca.pem" ca.pem
fi
mv -f "$T/server.key" server.key
mv -f "$T/server.pem" server.pem
REPLACING=0

echo "伺服器名稱:     $NAME"
echo "伺服器憑證到期:$(openssl x509 -in server.pem -noout -enddate | cut -d= -f2)"
echo "CA 到期:        $(openssl x509 -in ca.pem -noout -enddate | cut -d= -f2)"
'
echo "完成:$OUT"
echo "上傳到 NAS:ca.pem、server.pem、server.key(ca.key 不要上傳)"
