#!/usr/bin/env bash
set -euo pipefail

action=${1:-}
case "$action" in
    install|check|remove) shift ;;
    *) echo "Usage: $0 install|check|remove --nas HOST [options]" >&2; exit 2 ;;
esac
required=(nas)
unset NAS SYSLOG_HOST SYSLOG_DIR DHCP_CONF_DIR DHCP_LEASES_DIR COUNT_CLOSED DEVICES_FILE
if [[ $action == install ]]; then
    required+=(syslog-host syslog-dir dhcp-conf-dir dhcp-leases-dir count-closed)
fi
while (($#)); do
    case "$1" in
        --nas|--syslog-host|--syslog-dir|--dhcp-conf-dir|--dhcp-leases-dir|--count-closed|--devices-file)
            [[ $# -ge 2 && $2 != --* ]] || { echo "Missing value for $1" >&2; exit 2; }
            key=${1#--}
            key=${key^^}
            printf -v "${key//-/_}" %s "$2"
            shift 2 ;;
        *) echo "Unknown option $1" >&2; exit 2 ;;
    esac
done
if [[ -v DEVICES_FILE ]]; then
    required+=(devices-file)
fi
for option in "${required[@]}"; do
    key=${option^^}
    key=${key//-/_}
    [[ -n ${!key:-} ]] || { echo "Missing --$option" >&2; exit 2; }
    [[ ${!key} != *[[:cntrl:]]* && ${!key} != *"'"* && ${!key} != *\\* ]] ||
        { echo "Invalid --$option" >&2; exit 1; }
done
[[ $NAS != -* ]] || exit 1
dir=/share/Container/login-watch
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
        [[ $COUNT_CLOSED == yes || $COUNT_CLOSED == no ]] || { echo "Invalid --count-closed" >&2; exit 1; }
        ALERT_MAX=${ALERT_MAX:-3}
        [[ $ALERT_MAX =~ ^[0-9]+$ ]] || { echo "Invalid ALERT_MAX" >&2; exit 1; }
        for path in "$SYSLOG_DIR" "$DHCP_CONF_DIR" "$DHCP_LEASES_DIR" "${DEVICES_FILE-$dir/empty.txt}"; do
            [[ $path == /* && $path != *:* ]] || exit 1
        done
        DEVICES_FILE=${DEVICES_FILE-$dir/empty.txt}
        command="$setup
umask 077
DOCKER_CONFIG=\$(mktemp -d)
export DOCKER_CONFIG
trap 'rm -rf \"\$DOCKER_CONFIG\"' EXIT
mkdir -p $dir/state
cd $dir
test -f '$SYSLOG_DIR/messages'
test -d '$DHCP_CONF_DIR'
test -d '$DHCP_LEASES_DIR'
touch empty.txt
test -f '$DEVICES_FILE'
tar -xf -
docker compose up -d --build"
        cd "$(dirname "$0")"
        tmp=$(mktemp -d)
        trap 'rm -rf "$tmp"' EXIT
        for key in ALERT_MAX SYSLOG_HOST SYSLOG_DIR DHCP_CONF_DIR DHCP_LEASES_DIR COUNT_CLOSED DEVICES_FILE; do
            printf "%s='%s'\n" "$key" "${!key}"
        done > "$tmp/.env"
        tar -cf - login_watch.py Dockerfile compose.yaml -C "$tmp" .env | remote "$command" ;;
    check)
        remote "$setup
cd $dir
docker exec login-watch python3 -B -c 'import tempfile, login_watch as w; w.load(); w.LOG.open().close(); tempfile.TemporaryFile(dir=\"/state\").close()'" ;;
    remove)
        remote "$setup
cd $dir
docker compose down --rmi local
rm -f login_watch.py Dockerfile compose.yaml .env empty.txt
cd ..
rmdir $dir/state $dir 2>/dev/null || true" ;;
esac
