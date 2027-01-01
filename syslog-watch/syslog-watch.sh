#!/usr/bin/env bash
set -euo pipefail

action=${1:-}
case "$action" in
    install|check|remove) shift ;;
    *) echo "Usage: $0 install|check|remove --nas HOST --syslog-host HOST --syslog-dir DIR --nodes-file FILE" >&2; exit 2 ;;
esac
required=(nas syslog-host syslog-dir nodes-file)
unset NAS SYSLOG_HOST SYSLOG_DIR NODES_FILE
while (($#)); do
    case "$1" in
        --nas|--syslog-host|--syslog-dir|--nodes-file)
            [[ $# -ge 2 && $2 != --* ]] || { echo "Missing value for $1" >&2; exit 2; }
            key=${1#--}
            key=${key^^}
            printf -v "${key//-/_}" %s "$2"
            shift 2 ;;
        *) echo "Unknown option $1" >&2; exit 2 ;;
    esac
done
for option in "${required[@]}"; do
    key=${option^^}
    key=${key//-/_}
    [[ -n ${!key:-} ]] || { echo "Missing --$option" >&2; exit 2; }
    [[ ${!key} != *[[:cntrl:]]* && ${!key} != *"'"* && ${!key} != *\\* ]] ||
        { echo "Invalid --$option" >&2; exit 1; }
done
[[ $NAS != -* ]] || exit 1
dir=/share/Container/syslog-watch
read -ra ssh_cmd <<< "${SSH:-ssh}"
remote() {
    "${ssh_cmd[@]}" "$NAS" "$1"
}
setup=$(cat <<'EOF'
set -e
if ! command -v docker >/dev/null; then
    export PATH="$(getcfg container-station Install_Path -f /etc/config/qpkg.conf)/bin:$PATH"
fi
EOF
)
case "$action" in
    install)
        case "${SYSLOG_HOST,,}" in
            localhost|localhost.|::1|127.*)
                echo "Invalid --syslog-host" >&2
                exit 1 ;;
        esac
        SILENCE_MINUTES=${SILENCE_MINUTES-120}
        [[ $SILENCE_MINUTES =~ ^[1-9][0-9]*$ ]] || { echo "Invalid SILENCE_MINUTES" >&2; exit 1; }
        for path in "$SYSLOG_DIR" "$NODES_FILE"; do
            [[ $path == /* && $path != *:* ]] || exit 1
        done
        NODES_DIR=$(dirname "$NODES_FILE")
        NODES_NAME=$(basename "$NODES_FILE")
        command="$setup
umask 077
DOCKER_CONFIG=\$(mktemp -d)
export DOCKER_CONFIG
trap 'rm -rf \"\$DOCKER_CONFIG\"' EXIT
mkdir -p $dir/state
cd $dir
test -f '$SYSLOG_DIR/messages'
test -f '$NODES_FILE'
test -d '$NODES_DIR/secrets'
chgrp 0 $dir/state
chmod 770 $dir/state
tar -xf -
docker compose up -d --build --force-recreate"
        cd "$(dirname "$0")"
        tmp=$(mktemp -d)
        trap 'rm -rf "$tmp"' EXIT
        for key in SILENCE_MINUTES SYSLOG_HOST SYSLOG_DIR NODES_DIR NODES_NAME; do
            printf "%s='%s'\n" "$key" "${!key}"
        done > "$tmp/.env"
        tar -cf - syslog_watch.py Dockerfile compose.yaml -C "$tmp" .env | remote "$command" ;;
    check)
        remote "$setup
cd $dir
docker exec syslog-watch python3 -B -c 'import syslog_watch; syslog_watch.check()'" ;;
    remove)
        remote "$setup
cd $dir
docker compose down --rmi local
rm -f syslog_watch.py Dockerfile compose.yaml .env
cd ..
rmdir $dir/state $dir 2>/dev/null || true" ;;
esac
