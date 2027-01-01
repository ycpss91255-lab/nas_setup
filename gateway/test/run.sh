#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
UBUNTU="${UBUNTU:-26.04}"
image="gateway-test:$$-$RANDOM"
docker build -q --build-arg "UBUNTU=${UBUNTU}" -t "$image" gateway/test
trap 'docker image rm "$image" >/dev/null' EXIT
docker run --rm --network none -v "$PWD:/repo:ro" "$image" bats gateway/test
