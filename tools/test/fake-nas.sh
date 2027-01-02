#!/usr/bin/env bash

FAKE_CONTEXT="$(cd "$(dirname "${BASH_SOURCE[0]}")/fake-nas" && pwd)"
FAKE_DOCKER=/opt/container-station/bin/docker

nas_root() { docker exec "$FAKE_NAS" "$@"; }
nas() { docker exec -u nas -e HOME=/home/nas -w /home/nas "$FAKE_NAS" "$@"; }
nas_docker() { nas "$FAKE_DOCKER" "$@"; }
nas_load() { docker save "$@" | docker exec -i "$FAKE_NAS" "$FAKE_DOCKER" load >/dev/null; }

copy_in() {
    tar -C "$(dirname "$1")" --owner=0 --group=0 --transform "s|.*|${3##*/}|" -cf - "$(basename "$1")" | docker cp - "$2:${3%/*}/"
}

fake_nas_start() {
    local work="$1" subnet="$2" port
    FAKE_NAS="fake-nas-$$-$RANDOM"
    FAKE_NET="$FAKE_NAS-net"
    FAKE_IMAGE="$FAKE_NAS:local"
    FAKE_IP="$subnet.2"
    ssh-keygen -q -t ed25519 -N '' -f "$work/key"
    docker build -q -t "$FAKE_IMAGE" "$FAKE_CONTEXT" >/dev/null
    docker network create --subnet "$subnet.0/24" "$FAKE_NET" >/dev/null
    docker create --name "$FAKE_NAS" --privileged --network "$FAKE_NET" --ip "$FAKE_IP" \
        -e DOCKER_TLS_CERTDIR= -e DOCKER_IGNORE_BR_NETFILTER_ERROR=1 \
        --tmpfs /share:size=16m -v /data -p 127.0.0.1::22 "$FAKE_IMAGE" >/dev/null
    copy_in "$work/key.pub" "$FAKE_NAS" /run/test.pub
    docker start "$FAKE_NAS" >/dev/null
    port="$(docker port "$FAKE_NAS" 22/tcp)"
    SSH="ssh -F /dev/null -i $work/key -p ${port##*:} -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=3 -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=$work/known_hosts"
    export SSH
    for _ in {1..60}; do
        if nas_docker info >/dev/null 2>&1 && nas_docker compose version >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    docker logs --tail 20 "$FAKE_NAS" >&2
    echo "假 NAS 啟動失敗" >&2
    return 1
}

fake_nas_stop() {
    [ -n "${FAKE_NAS:-}" ] || return 0
    docker rm -fv "$FAKE_NAS" >/dev/null 2>&1 || true
    docker network rm "$FAKE_NET" >/dev/null 2>&1 || true
    docker image rm "$FAKE_IMAGE" >/dev/null 2>&1 || true
}
