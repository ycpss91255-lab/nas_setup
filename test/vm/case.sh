#!/usr/bin/env bash
set -u
CASE="$1" STAGE="$2"
REPO="${VM_REPO:-/root/repo}"
STATE="${VM_STATE:-/root/state}/$CASE"
mkdir -p "$STATE"
FAILED=0
export DEBIAN_FRONTEND=noninteractive
check() {
    if [ "$2" = "$3" ]; then
        echo "ok      $1"
    else
        echo "not ok  $1"
        echo "        預期:$3"
        echo "        實際:$2"
        FAILED=1
    fi
}
source "$REPO/test/vm/cases/$CASE.sh"
"$STAGE"
exit "$FAILED"
