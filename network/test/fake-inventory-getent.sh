#!/usr/bin/env bash
set -euo pipefail
[ "$1" = ahostsv4 ] || exit 3
shift
[ "$1" != -- ] || shift
case "$1" in -*) exit 3 ;; esac
ips="$(awk -v n="$1" '$1==n{print $2}' "$FAKE_DIR/dns")"
[ -n "$ips" ] || exit 2
for _ in $(seq 1500); do
    for ip in $ips; do
        echo "$ip      STREAM $1"
    done
done
