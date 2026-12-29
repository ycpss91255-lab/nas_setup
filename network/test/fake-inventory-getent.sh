#!/usr/bin/env bash
set -euo pipefail
[ "$1" = ahostsv4 ] || exit 3
ip="$(awk -v n="$2" '$1==n{print $2}' "$FAKE_DIR/dns")"
[ -n "$ip" ] || exit 2
echo "$ip      STREAM $2"
