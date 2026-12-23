#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
IMAGE="${TEST_IMAGE:-ubuntu:24.04}"
rc=0
for t in tools/test/*-test.sh; do
    echo "== $t"
    docker run --rm --network none -v "$PWD:/repo:ro" -w /repo "$IMAGE" bash "$t" || rc=1
done
exit "$rc"
