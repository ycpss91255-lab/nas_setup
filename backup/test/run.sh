#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
IMAGE="nas-setup-usb-backup-test-$$"
docker build -q -t "$IMAGE" . >/dev/null
trap 'docker image rm "$IMAGE" >/dev/null 2>&1 || true' EXIT
docker run --rm --network none -v "$(cd .. && pwd)":/src:ro "$IMAGE" bash /src/test/cases.sh
