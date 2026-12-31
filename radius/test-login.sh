#!/usr/bin/env bash
set -euo pipefail

SERVER=""
ACCOUNT=""
CA="ca.pem"
NAME="radius.wifi.lan"
NETWORK="host"
IMAGE="${RADIUS_TOOLS_IMAGE:-}"

usage() {
    echo "用法:bash test-login.sh --server <NAS 的 IP> --user <帳號> [--ca <ca.pem 路徑>] [--name <伺服器名稱>]" >&2
    exit 1
}
while [ $# -gt 0 ]; do
    case "$1" in
        --server|--user|--ca|--name|--network) [ $# -ge 2 ] || usage ;;
    esac
    case "$1" in
        --server) SERVER="$2"; shift 2 ;;
        --user) ACCOUNT="$2"; shift 2 ;;
        --ca) CA="$2"; shift 2 ;;
        --name) NAME="$2"; shift 2 ;;
        --network) NETWORK="$2"; shift 2 ;;
        -h|--help) usage ;;
        *) echo "不認得的參數:$1" >&2; usage ;;
    esac
done
if [ -z "$SERVER" ] || [ -z "$ACCOUNT" ] || [ -z "$NAME" ]; then
    usage
fi
case "$NAME" in
    *\"*|*\\*|*$'\n'*) echo "伺服器名稱不能含引號、反斜線或換行" >&2; exit 1 ;;
esac
[ -s "$CA" ] || { echo "找不到 CA 憑證:$CA" >&2; exit 1; }
CA="$(cd "$(dirname "$CA")" && pwd)/$(basename "$CA")"

ask() {
    local value
    if [ -t 0 ]; then
        IFS= read -rsp "$1" value
        echo >&2
    else
        IFS= read -r value || true
    fi
    printf '%s' "$value"
}
SECRET="$(ask "RADIUS 密碼(和路由器填的一樣):")"
PASSWORD="$(ask "$ACCOUNT 的密碼:")"
[ -n "$SECRET" ] || { echo "RADIUS 密碼是空的" >&2; exit 1; }
[ -n "$PASSWORD" ] || { echo "帳號密碼是空的" >&2; exit 1; }

hex() { printf '%s' "$1" | od -An -tx1 | tr -d ' \n'; }

TOOLS="$(dirname "$0")/test"
if [ -z "$IMAGE" ]; then
    HASH="$(sha256sum < "$TOOLS/Dockerfile")"
    IMAGE="nas-setup-radius-tools:${HASH:0:12}"
fi
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    docker build -q -t "$IMAGE" "$TOOLS" >/dev/null
fi

printf '%s\n%s\n%s\n' "$SECRET" "$(hex "$ACCOUNT")" "$(hex "$PASSWORD")" \
    | docker run --rm -i --network "$NETWORK" -v "$CA:/ca.pem:ro" -e SERVER="$SERVER" -e NAME="$NAME" \
        --entrypoint sh "$IMAGE" -c '
set -eu
IFS= read -r SECRET
read -r ID
read -r PW
umask 077
cat > /tmp/wifi.conf <<EOF
network={
    ssid="test"
    key_mgmt=WPA-EAP
    eap=TTLS
    identity=$ID
    password=$PW
    anonymous_identity="anonymous"
    ca_cert="/ca.pem"
    domain_match="$NAME"
    phase2="auth=PAP"
}
EOF
rc=0
out="$(eapol_test -t 10 -c /tmp/wifi.conf -a "$SERVER" -s "$SECRET" 2>&1)" || rc=$?
if [ "$rc" != 0 ]; then
    printf "%s\n" "$out" | grep -E "verification failed|unknown CA|No response|Access-Reject|EAP-FAILURE|timed out|[Tt]imeout" | tail -3 || true
fi
printf "%s\n" "$out" | tail -1
exit "$rc"
'
