#!/bin/sh
set -eu
umask 077
CA="${CA_PATH:-/ca}"
OUT="${CERT_PATH:-/certs}"
RENEW_DAYS="${RENEW_DAYS:-90}"

usable() {
    [ -s "$OUT/site.pem" ] || return 1
    openssl x509 -in "$OUT/site.pem" -noout -checkend "$1" >/dev/null 2>&1 || return 1
    openssl verify -CAfile "$CA/ca.pem" -purpose sslserver -verify_hostname "$SITE_NAME" "$OUT/site.pem" >/dev/null 2>&1 || return 1
    [ "$(openssl x509 -in "$OUT/site.pem" -noout -pubkey)" = "$(openssl pkey -in "$OUT/site.pem" -pubout 2>/dev/null)" ]
}

issue() {
    days=""
    for d in 397 300 200 100; do
        if openssl x509 -in "$CA/ca.pem" -noout -checkend "$((d * 86400 + 60))" >/dev/null 2>&1; then days="$d"; break; fi
    done
    [ -n "$days" ] || { echo "ERROR: 讀不到 CA，或 CA 剩不到 100 天，沒有簽發憑證" >&2; return 1; }
    t="$(mktemp -d "$OUT/.new.XXXXXX")" || return 1
    printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:%s\n' "$SITE_NAME" > "$t/ext"
    if openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -sha256 -nodes -keyout "$t/key" -out "$t/csr" -subj "/CN=$SITE_NAME" 2> "$t/log" \
        && openssl x509 -req -in "$t/csr" -CA "$CA/ca.pem" -CAkey "$CA/ca.key" -set_serial "0x$(openssl rand -hex 16)" \
            -days "$days" -sha256 -extfile "$t/ext" -out "$t/crt" 2>> "$t/log" \
        && cat "$t/crt" "$t/key" > "$t/pem" \
        && openssl verify -CAfile "$CA/ca.pem" -purpose sslserver -verify_hostname "$SITE_NAME" "$t/pem" >> "$t/log" 2>&1 \
        && mv -f "$t/pem" "$OUT/site.pem"; then
        rm -rf "$t"
        echo "已簽發 $SITE_NAME 的憑證，$(openssl x509 -in "$OUT/site.pem" -noout -enddate)"
        return 0
    fi
    sed 's/^/ERROR: 簽發憑證失敗:/' "$t/log" >&2
    rm -rf "$t"
    return 1
}

once() { usable "$((RENEW_DAYS * 86400))" || issue; }

case "${1:-}" in
    check) usable 0 ;;
    once) rm -rf "$OUT"/.new.*; once ;;
    loop)
        trap 'exit 0' TERM INT
        rm -rf "$OUT"/.new.*
        while :; do
            once || true
            sleep "${CHECK_SECONDS:-43200}" &
            wait $! || true
        done
        ;;
    *) echo "用法:cert.sh check|once|loop" >&2; exit 2 ;;
esac
