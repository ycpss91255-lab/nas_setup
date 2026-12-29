#!/usr/bin/env bash
set -euo pipefail
umask 077
dir="$(cd "$(dirname "$0")" && pwd)"
exec python3 "$dir/renew_leases.py" "$@"
