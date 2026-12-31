#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
image="gateway-test:$$-$RANDOM"
docker build -q -t "$image" gateway/test
trap 'docker image rm "$image" >/dev/null' EXIT
docker run --rm --network none -v "$PWD:/repo:ro" "$image" bats gateway/test
