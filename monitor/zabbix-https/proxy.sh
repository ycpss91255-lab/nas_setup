#!/bin/sh
set -eu
sed "s/@SITE_NAME@/$SITE_NAME/g" /opt/nginx.conf > /tmp/nginx.conf
nginx -c /tmp/nginx.conf -g 'daemon off;' &
pid=$!
trap 'kill -QUIT "$pid"; wait "$pid"; exit 0' TERM INT
used="$(cksum < /certs/site.pem)"
while kill -0 "$pid" 2>/dev/null; do
    sleep "${CERT_POLL:-60}" &
    wait $! || true
    now="$(cksum < /certs/site.pem)" || continue
    if [ "$now" != "$used" ] && nginx -q -t -c /tmp/nginx.conf; then
        nginx -c /tmp/nginx.conf -s reload
        used="$now"
        echo "已載入新憑證"
    fi
done
wait "$pid"
