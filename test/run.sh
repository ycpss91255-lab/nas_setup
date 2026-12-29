#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
UBUNTU="${UBUNTU:-24.04}"
IMAGE="nas-setup-test:${UBUNTU}"
docker build -q --build-arg "UBUNTU=${UBUNTU}" -t "$IMAGE" test >/dev/null
if [ $# -eq 0 ]; then
    mapfile -t files < <(find . \( -path ./.git -o -path ./onboard -o -path ./jump \) -prune -o -name '*.bats' -print | sort)
else
    files=("$@")
fi
docker run --rm --network none -v "$PWD:/repo:ro" "$IMAGE" bats "${files[@]}"
