#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
IMAGE=nas-setup-welcome-mail-test
docker build -t "$IMAGE" - <<'DOCKERFILE'
FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends acl bats util-linux python3 python3-ldap python3-pyasn1 && rm -rf /var/lib/apt/lists/*
RUN python3 -c 'import ldap.syncrepl'
WORKDIR /module
DOCKERFILE

docker run --rm --network none -v "$PWD:/module:ro" -v "$PWD/../tools:/tools:ro" -v "$PWD/../radius:/radius:ro" -e PYTHONPATH=/radius "$IMAGE" bash -euc '
    failed=0
    python3 -B -m unittest discover -v -s test || failed=1
    bats test/*.bats || failed=1
    exit "$failed"
'
