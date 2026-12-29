#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
IMAGE="nas-setup-usb-backup-test-$$"
docker build -q -t "$IMAGE" . >/dev/null
trap 'docker image rm "$IMAGE" >/dev/null 2>&1 || true' EXIT
REPO="$(cd ../.. && pwd)"
rc=0
docker run --rm --network none -v "$REPO/backup":/src:ro "$IMAGE" bash /src/test/cases.sh || rc=1
docker run --rm --network none -v "$REPO":/repo:ro "$IMAGE" bash /repo/backup/test/root-cron-cases.sh || rc=1
exit "$rc"
