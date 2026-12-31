#!/usr/bin/env bash
set -euo pipefail

action=${1:-}
case "$action" in
    install|check|remove|send) shift ;;
    *) echo "Usage: $0 install|check|remove|send --nas HOST [options]" >&2; exit 2 ;;
esac
required=(nas)
users=()
dry_run=
if [[ $action == install ]]; then
    unset SMB_HOST RESOURCE_DIR WIFI_SSID SSH_PREFIX ADMIN_CONTACT
    required+=(syslog-host ldap-base ldap-uri nas-url ldap-ca-file ldap-password-file ldap-bind-user)
fi
validate_value() {
    [[ $2 != *[[:cntrl:]]* && $2 != *"'"* && $2 != *\\* ]] ||
        { echo "Invalid $1" >&2; exit 1; }
}
while (($#)); do
    case "$1" in
        --smb-host|--resource-dir|--wifi-ssid|--ssh-prefix|--admin-contact)
            [[ $action == install ]] || { echo "Unknown option $1" >&2; exit 2; }
            validate_value "$1" "${2:-}"
            ;&
        --nas|--syslog-host|--ldap-base|--ldap-uri|--nas-url|--ldap-ca-file|--ldap-password-file|--ldap-bind-user)
            [[ $# -ge 2 && $2 != --* ]] || { echo "Missing value for $1" >&2; exit 2; }
            key=${1#--}
            key=${key^^}
            printf -v "${key//-/_}" %s "$2"
            shift 2 ;;
        --user)
            [[ $action == send ]] || { echo "Unknown option $1" >&2; exit 2; }
            [[ $# -ge 2 ]] || { echo "Missing value for $1" >&2; exit 2; }
            [[ $2 =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*$ ]] || { echo "Invalid --user $2" >&2; exit 2; }
            [[ " ${users[*]} " == *" $2 "* ]] || users+=("$2")
            shift 2 ;;
        --dry-run)
            [[ $action == send ]] || { echo "Unknown option $1" >&2; exit 2; }
            dry_run=" --dry-run"
            shift ;;
        *) echo "Unknown option $1" >&2; exit 2 ;;
    esac
done
for option in "${required[@]}"; do
    key=${option^^}
    key=${key//-/_}
    [[ -n ${!key:-} ]] || { echo "Missing --$option" >&2; exit 2; }
    validate_value "--$option" "${!key}"
done
[[ $action != send || ${#users[@]} -gt 0 ]] || { echo "Missing --user" >&2; exit 2; }
[[ $NAS != -* ]] || exit 1
dir=/share/Container/welcome-mail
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
        [[ $LDAP_URI == ldaps://?* ]] || { echo "--ldap-uri requires ldaps://" >&2; exit 1; }
        [[ $LDAP_CA_FILE == /* && $LDAP_PASSWORD_FILE == /* ]] || exit 1
        [[ $LDAP_BIND_USER =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*$ ]] || { echo "Invalid --ldap-bind-user" >&2; exit 1; }
        files=(welcome.py template.txt Dockerfile compose.yaml)
        command="$setup
umask 077
DOCKER_CONFIG=\$(mktemp -d)
export DOCKER_CONFIG
trap 'rm -rf \"\$DOCKER_CONFIG\"' EXIT
mkdir -p $dir/state
cd $dir
test -f /share/ZFS23_DATA/nas-backup/vault/secrets/mail-app-pw
test \"\$(stat -c %a /share/ZFS23_DATA/nas-backup/vault/secrets/mail-app-pw)\" = 600
test -f /share/ZFS23_DATA/nas-backup/vault/secrets/mail-sender
test \"\$(stat -c %a /share/ZFS23_DATA/nas-backup/vault/secrets/mail-sender)\" = 600
test -f '$LDAP_CA_FILE'
test -f '$LDAP_PASSWORD_FILE'
tar -xf -
docker compose up -d --build"
        cd "$(dirname "$0")"
        tmp=$(mktemp -d)
        trap 'rm -rf "$tmp"' EXIT
        for key in SYSLOG_HOST LDAP_BASE LDAP_URI NAS_URL LDAP_CA_FILE LDAP_PASSWORD_FILE LDAP_BIND_USER \
                   SMB_HOST RESOURCE_DIR WIFI_SSID SSH_PREFIX ADMIN_CONTACT; do
            printf "%s='%s'\n" "$key" "${!key:-}"
        done > "$tmp/.env"
        tar -cf - "${files[@]}" -C "$tmp" .env | remote "$command" ;;
    check)
        remote "$setup
cd $dir
docker exec welcome-mail python3 -c 'import tempfile, welcome; welcome.load_state(\"/state/notified.json\"); tempfile.TemporaryFile(dir=\"/state\").close()'
test ! -e state/fault
test ! -e state/fault-mail" ;;
    send)
        remote "$setup
cd $dir
docker exec welcome-mail python3 -B welcome.py send$dry_run --$(printf " '%s'" "${users[@]}")" ;;
    remove)
        remote "$setup
cd $dir
docker compose down --rmi local
rm -f welcome.py template.txt Dockerfile compose.yaml .env
cd ..
rmdir $dir/state $dir 2>/dev/null || true" ;;
esac
