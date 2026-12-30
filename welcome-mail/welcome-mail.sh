#!/usr/bin/env bash
set -euo pipefail

action=${1:-}
case "$action" in
    install|check|remove) shift ;;
    *) echo "Usage: $0 install|check|remove --nas HOST [options] [--dry-run]" >&2; exit 2 ;;
esac
dry=0
required=(nas)
if [[ $action == install ]]; then
    required+=(syslog-host ldap-base ldap-uri nas-url ldap-ca-file ldap-password-file)
fi
while (($#)); do
    case "$1" in
        --dry-run) dry=1; shift; continue ;;
        --nas|--syslog-host|--ldap-base|--ldap-uri|--nas-url|--ldap-ca-file|--ldap-password-file)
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
dir=/share/Container/welcome-mail
read -ra ssh_cmd <<< "${SSH:-ssh}"
remote() {
    if ((dry)); then
        echo "$NAS $1"
    else
        "${ssh_cmd[@]}" "$NAS" "$1"
    fi
}
setup=$(cat <<'EOF'
set -e
if ! command -v docker >/dev/null; then
    export PATH="$(getcfg container-station Install_Path -f /etc/config/qpkg.conf)/bin:$PATH"
fi
EOF
)
compose="docker compose --env-file .env --env-file ../mail.env"
case "$action" in
    install)
        [[ $LDAP_URI == ldaps://?* ]] || { echo "--ldap-uri requires ldaps://" >&2; exit 1; }
        [[ $LDAP_CA_FILE == /* && $LDAP_PASSWORD_FILE == /* ]] || exit 1
        files=(welcome.py template.txt Dockerfile compose.yaml)
        command="$setup
umask 077
mkdir -p $dir/state
cd $dir
test -f ../mail-app-pw && test \"\$(stat -c %a ../mail-app-pw)\" = 600 || exit 1
test -f '$LDAP_CA_FILE'
test -f '$LDAP_PASSWORD_FILE'
tar -xf -
$compose up -d --build"
        if ((dry)); then
            echo "Upload ${files[*]} .env"
            remote "$command"
        else
            cd "$(dirname "$0")"
            tmp=$(mktemp -d)
            trap 'rm -rf "$tmp"' EXIT
            for key in SYSLOG_HOST LDAP_BASE LDAP_URI NAS_URL LDAP_CA_FILE LDAP_PASSWORD_FILE; do
                printf "%s='%s'\n" "$key" "${!key}"
            done > "$tmp/.env"
            tar -cf - "${files[@]}" -C "$tmp" .env | remote "$command"
        fi ;;
    check)
        remote "$setup
cd $dir
test \"\$(stat -c %a ../mail-app-pw)\" = 600
docker exec welcome-mail python3 -c 'import json,sys; sys.exit(not isinstance(json.load(open(\"/state/notified.json\")), dict))'
test ! -e state/ldap-down" ;;
    remove)
        remote "$setup
cd $dir
$compose down
rm -f $dir/welcome.py template.txt Dockerfile compose.yaml .env" ;;
esac
