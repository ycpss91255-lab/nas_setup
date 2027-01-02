#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [ $# -eq 0 ] || [ ! -f "$1" ]; then
    echo "用法:bash test/in-docker.sh <repo 裡的腳本> [參數...]" >&2
    exit 1
fi
IMAGE=nas-setup-in-docker
SOCK="$(docker context inspect -f '{{.Endpoints.docker.Host}}')"
SOCK="${SOCK#unix://}"
[ -S "$SOCK" ] || { echo "找不到 docker socket:$SOCK" >&2; exit 1; }
U="$(id -u)" G="$(id -g)" GROUP=(--group-add "$(stat -c %g "$SOCK")")
if [[ "$(docker info -f '{{.SecurityOptions}}')" == *name=rootless* ]]; then U=0 G=0 GROUP=(); fi
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
mkdir "$WORKDIR/home" "$WORKDIR/tmp"
MOUNT=()
[ -z "${IN_DOCKER_MOUNT:-}" ] || MOUNT=(-v "$IN_DOCKER_MOUNT:$IN_DOCKER_MOUNT")
docker build -q -t "$IMAGE" --build-arg "UID=$U" --build-arg "GID=$G" test/in-docker >/dev/null
docker run --rm --init --network host --user "$U:$G" "${GROUP[@]}" \
    -v "$SOCK:/var/run/docker.sock" -v /etc/localtime:/etc/localtime:ro -v "$PWD:$PWD" -v "$WORKDIR:$WORKDIR" "${MOUNT[@]}" -w "$PWD" \
    -e TINI_KILL_PROCESS_GROUP=1 -e "HOME=$WORKDIR/home" -e "TMPDIR=$WORKDIR/tmp" "$IMAGE" bash "$@"
