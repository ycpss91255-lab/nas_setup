#!/usr/bin/env bash
set -u
CASE="$1" STAGE="$2"
REPO="${VM_REPO:-/root/repo}"
STATE="${VM_STATE:-/root/state}/$CASE"
mkdir -p "$STATE"
FAILED=0 CHECKS=0 DONE=no
export DEBIAN_FRONTEND=noninteractive
check() {
    CHECKS=$((CHECKS + 1))
    if [ "$2" = "$3" ]; then
        echo "ok      $1"
    else
        echo "not ok  $1"
        echo "        預期:$3"
        echo "        實際:$2"
        FAILED=1
    fi
}
finish() {
    [ "$DONE" = yes ] || { echo "not ok  $CASE:$STAGE 沒有跑完"; exit 1; }
    [ "$CHECKS" -gt 0 ] || { echo "not ok  $CASE:$STAGE 沒有跑任何檢查"; exit 1; }
    exit "$FAILED"
}
trap finish EXIT
source "$REPO/test/vm/cases/$CASE.sh" || exit 1
"$STAGE" && DONE=yes
