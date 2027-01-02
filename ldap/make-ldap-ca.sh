#!/usr/bin/env bash
set -euo pipefail
usage() {
    cat <<'USAGE'
產生 NAS LDAP 用的 CA 與伺服器憑證。在你的電腦執行,openssl 在 docker 裡跑。
這個 CA 只給 LDAP 用,和 Wi-Fi(RADIUS)的 CA 分開。

  bash make-ldap-ca.sh --out <資料夾> --dns <名稱,...> [--ip <IP,...>] [--permit-dns <網域,...>] [--permit-ip <CIDR,...>] [--ca-name <名稱>]
  bash make-ldap-ca.sh --out <資料夾> --renew [--dns <名稱,...>] [--ip <IP,...>]

  --dns LIST   伺服器憑證的名稱,逗號分隔;第一個也是 CN。要包含主機 ldap_uri 用的名稱
  --ip LIST    伺服器憑證的 IP,逗號分隔(用 IP 連線的用戶端,例如 RADIUS 連 127.0.0.1)
  --renew      沿用現有 CA,只換發伺服器憑證(主機不用重新安裝 CA);
               沒給 --dns 就沿用原本的名稱,沒給 --ip 就沿用原本的 IP
  --permit-dns LIST  (只用在建新 CA)CA 名稱限制:只准簽這些名稱和它們底下的名稱;沒給就用 --dns
  --permit-ip LIST   (只用在建新 CA)CA 名稱限制:只准簽這些網段(例如 10.0.0.0/8);沒給就只准 --ip 的位址。
                     回送網段用預設時一併准許。之後要換網段只改 IP,建 CA 時就要給夠大的網段
  --ca-name NAME     (只用在建新 CA)CA 的名稱,預設 NAS LDAP CA

產生:
  ca.key      CA 私鑰:只放管理者自己讀得到的位置與加密備份,不要上傳到主機或 GitHub
  ca.pem      CA 憑證:裝到每台主機(install-ldap-ca.sh)與 RADIUS(certs/ldap-ca.pem)
  server.key  伺服器私鑰(PKCS#8):匯入 NAS
  server.pem  伺服器憑證:匯入 NAS
USAGE
}

CFG_CA_DAYS=3650
CFG_SERVER_DAYS=825
IMAGE="freeradius/freeradius-server:3.2.11@sha256:41846934e7c38c17ac43be6a9e66413849a63d76d6457c1683822063f8392219"

OUT=""; DNS=""; IPS=""; RENEW=0; PERMIT_DNS=""; PERMIT_IP=""; CA_NAME=""
while [ $# -gt 0 ]; do
    case "$1" in
        --out) OUT="${2:?}"; shift 2 ;;
        --dns) DNS="${2:?}"; shift 2 ;;
        --ip) IPS="${2:?}"; shift 2 ;;
        --permit-dns) PERMIT_DNS="${2:?}"; shift 2 ;;
        --permit-ip) PERMIT_IP="${2:?}"; shift 2 ;;
        --ca-name) CA_NAME="${2:?}"; shift 2 ;;
        --renew) RENEW=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "不認得的參數:$1" >&2; exit 1 ;;
    esac
done
[ -n "$OUT" ] || { echo "要給 --out" >&2; exit 1; }
[ "$RENEW" = 1 ] || [ -n "$DNS" ] || { echo "要給 --dns(主機連 NAS 用的名稱)" >&2; exit 1; }

valid_ip() {
    local IFS=. a b c d
    [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    read -r a b c d <<< "$1"
    [ "$a" -le 255 ] && [ "$b" -le 255 ] && [ "$c" -le 255 ] && [ "$d" -le 255 ]
}
valid_name() { [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9_-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9_-]*[A-Za-z0-9])?)*$ ]]; }
netmask() {
    local m=$(( (0xffffffff << (32 - $1)) & 0xffffffff ))
    echo "$(( m >> 24 )).$(( (m >> 16) & 255 )).$(( (m >> 8) & 255 )).$(( m & 255 ))"
}
[ "$RENEW" != 1 ] || [ -z "$PERMIT_DNS$PERMIT_IP$CA_NAME" ] || { echo "--renew 沿用現有 CA,不能給 --permit-dns、--permit-ip、--ca-name" >&2; exit 1; }
CA_NAME="${CA_NAME:-NAS LDAP CA}"
[[ "$CA_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9\ ._-]{0,63}$ ]] || { echo "CA 名稱格式不對:$CA_NAME" >&2; exit 1; }
SAN_DNS=""; SAN_IP=""
if [ -n "$DNS" ]; then
    IFS=',' read -ra _d <<< "$DNS"
    for n in "${_d[@]}"; do
        valid_name "$n" || { echo "名稱格式不對:$n" >&2; exit 1; }
        SAN_DNS+="${SAN_DNS:+,}DNS:$n"
    done
fi
if [ -n "$IPS" ]; then
    [ "$RENEW" = 1 ] || [ -n "$DNS" ] || { echo "--ip 要和 --dns 一起給" >&2; exit 1; }
    IFS=',' read -ra _i <<< "$IPS"
    for n in "${_i[@]}"; do
        valid_ip "$n" || { echo "IP 格式不對:$n" >&2; exit 1; }
        SAN_IP+="${SAN_IP:+,}IP:$n"
    done
fi

NAME_CONSTRAINTS=""
if [ "$RENEW" != 1 ]; then
    [[ "$PERMIT_DNS$PERMIT_IP$DNS$IPS" != *$'\n'* ]] || { echo "--dns、--ip、--permit-dns、--permit-ip 不能有換行" >&2; exit 1; }
    IFS=',' read -ra _p <<< "${PERMIT_DNS:-$DNS}"
    for n in "${_p[@]}"; do
        valid_name "$n" || { echo "--permit-dns 格式不對:$n" >&2; exit 1; }
        NAME_CONSTRAINTS+=",permitted;DNS:$n"
    done
    if [ -z "$PERMIT_IP" ]; then
        PERMIT_IP="127.0.0.0/8"
        IFS=',' read -ra _i <<< "$IPS"
        for n in ${_i[@]+"${_i[@]}"}; do PERMIT_IP+=",$n/32"; done
    fi
    IFS=',' read -ra _p <<< "$PERMIT_IP"
    for n in "${_p[@]}"; do
        [[ "$n" == */* ]] && valid_ip "${n%/*}" && [[ "${n#*/}" =~ ^([1-9]|[12][0-9]|3[0-2])$ ]] ||
            { echo "--permit-ip 要寫成 位址/前綴長度:$n" >&2; exit 1; }
        NAME_CONSTRAINTS+=",permitted;IP:${n%/*}/$(netmask "${n#*/}")"
    done
fi

mkdir -p "$OUT"; chmod 700 "$OUT"
OUT="$(cd "$OUT" && pwd)"
if [ "$RENEW" = 1 ]; then
    [ -s "$OUT/ca.key" ] && [ -s "$OUT/ca.pem" ] || { echo "--renew 需要 $OUT 裡已有 ca.key、ca.pem" >&2; exit 1; }
    [ -n "$SAN_DNS" ] || [ -s "$OUT/server.pem" ] || { echo "$OUT 裡沒有 server.pem,請給 --dns" >&2; exit 1; }
else
    for f in ca.key ca.pem server.key server.pem; do
        [ ! -e "$OUT/$f" ] || { echo "$OUT/$f 已存在。換發伺服器憑證請加 --renew;要全部重做請先自己移走舊檔" >&2; exit 1; }
    done
fi

SECOPTS="$(docker info -f '{{.SecurityOptions}}')" || { echo "連不到 docker,無法產生憑證" >&2; exit 1; }
if [[ "$SECOPTS" == *name=rootless* ]]; then
    RUN_AS=0:0
else
    RUN_AS="$(id -u):$(id -g)"
fi
docker run --rm --network none -u "$RUN_AS" -v "$OUT:/out" --entrypoint sh \
    -e SAN_DNS="$SAN_DNS" -e SAN_IP="$SAN_IP" -e CA_DAYS="$CFG_CA_DAYS" -e SERVER_DAYS="$CFG_SERVER_DAYS" -e RENEW="$RENEW" \
    -e CA_NAME="$CA_NAME" -e NAME_CONSTRAINTS="${NAME_CONSTRAINTS#,}" \
    "$IMAGE" -c '
set -eu
cd /out
umask 077
T="$(mktemp -d .new.XXXXXX)"
trap "rm -rf \"\$T\"" EXIT
trap "exit 1" HUP INT TERM
quiet() {
    "$@" 2>"$T/error.log" || { cat "$T/error.log" >&2; exit 1; }
}
if [ "$RENEW" = 1 ] && [ -s server.pem ]; then
    OLD="$(openssl x509 -in server.pem -noout -ext subjectAltName | tail -n +2 | tr -d " " | sed "s/IPAddress:/IP:/g" | tr , "\n")"
    [ -n "$SAN_DNS" ] || SAN_DNS="$(printf "%s\n" "$OLD" | grep "^DNS:" | paste -sd, -)"
    [ -n "$SAN_IP" ] || SAN_IP="$(printf "%s\n" "$OLD" | grep "^IP:" | paste -sd, -)"
fi
SAN="$SAN_DNS${SAN_IP:+,$SAN_IP}"
CN="$(printf %s "$SAN" | tr , "\n" | sed -n "s/^DNS://p" | head -1)"
[ -n "$CN" ] || { echo "SAN 裡沒有名稱" >&2; exit 1; }
if [ "$RENEW" = 1 ]; then
    cp ca.key ca.pem "$T/"
else
    quiet openssl req -x509 -newkey rsa:3072 -sha256 -nodes -days "$CA_DAYS" \
        -keyout "$T/ca.key" -out "$T/ca.pem" -subj "/CN=$CA_NAME" \
        -addext "nameConstraints=critical,$NAME_CONSTRAINTS" \
        -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
        -addext "keyUsage=critical,keyCertSign,cRLSign"
fi
quiet openssl req -newkey rsa:2048 -sha256 -nodes -keyout "$T/server.key" -out "$T/server.csr" -subj "/CN=$CN"
printf "basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nsubjectAltName=%s\n" "$SAN" > "$T/server.ext"
expiry() {
    end="$(openssl x509 -in "$1" -noout -enddate)"
    date -u -d "${end#*=}" +%s
}
ca_end="$(expiry "$T/ca.pem")"
remaining=$(( (ca_end - $(date +%s) - 60) / 86400 ))
[ "$remaining" -ge 90 ] || { echo "CA 剩不到 90 天，請建立新的 CA" >&2; exit 1; }
if [ "$remaining" -lt "$SERVER_DAYS" ]; then SERVER_DAYS="$remaining"; fi
quiet openssl x509 -req -in "$T/server.csr" -CA "$T/ca.pem" -CAkey "$T/ca.key" -CAcreateserial \
    -days "$SERVER_DAYS" -sha256 -extfile "$T/server.ext" -out "$T/server.pem"
[ "$(expiry "$T/server.pem")" -le "$ca_end" ] || { echo "伺服器憑證期限超過 CA，請重試" >&2; exit 1; }
for e in $(printf %s "$SAN" | tr , " "); do
    case "$e" in
        DNS:*) quiet openssl verify -CAfile "$T/ca.pem" -purpose sslserver -verify_hostname "${e#DNS:}" "$T/server.pem" >/dev/null ;;
        IP:*) quiet openssl verify -CAfile "$T/ca.pem" -purpose sslserver -verify_ip "${e#IP:}" "$T/server.pem" >/dev/null ;;
    esac
done
[ "$(openssl x509 -in "$T/server.pem" -noout -pubkey)" = "$(openssl pkey -in "$T/server.key" -pubout)" ]
chmod 600 "$T/ca.key" "$T/server.key"; chmod 644 "$T/ca.pem" "$T/server.pem"
if [ "$RENEW" != 1 ]; then
    mv -f "$T/ca.key" ca.key
    mv -f "$T/ca.pem" ca.pem
fi
if [ "$RENEW" = 1 ]; then
    for f in server.key server.pem; do
        if [ -e "$f" ]; then cp -p "$f" "$T/old.$f"; fi
    done
fi
if ! { mv -f "$T/server.key" server.key && mv -f "$T/server.pem" server.pem; }; then
    for f in server.key server.pem; do
        if [ -e "$T/old.$f" ]; then mv -f "$T/old.$f" "$f"; else rm -f "$f"; fi
    done
    echo "換上新的伺服器憑證失敗,已改回原本的檔案" >&2
    exit 1
fi
echo "伺服器憑證:$SAN"
echo "伺服器憑證到期:$(openssl x509 -in server.pem -noout -enddate | cut -d= -f2)"
echo "CA 到期:        $(openssl x509 -in ca.pem -noout -enddate | cut -d= -f2)"
echo "CA SHA-256:     $(openssl x509 -in ca.pem -noout -fingerprint -sha256 | cut -d= -f2)"
'
echo "完成:$OUT"
echo "匯入 NAS:server.pem、server.key;主機與 RADIUS:ca.pem;ca.key 不要匯入 NAS,也不要放到主機"
