#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
if [ $# -eq 0 ]; then
    mapfile -t files < <(find ldap/test -name '*.bats' | sort)
    set -- "${files[@]}"
fi
exec bash test/run.sh "$@"
