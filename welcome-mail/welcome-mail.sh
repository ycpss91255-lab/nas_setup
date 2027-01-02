#!/usr/bin/env bash
set +ax
set -euo pipefail

action=${1:-}
case "$action" in
    install|check|remove|send) shift ;;
    *) echo "Usage: $0 install|check|remove|send --nas HOST [options]" >&2; exit 2 ;;
esac
base=$(cd "$(dirname "$0")" && pwd)
config=$base/welcome-mail.conf
required=(nas)
deny=()
account_args=()
unset NAS ADMIN_USER SYSLOG_HOST LDAP_BASE LDAP_URI LDAP_CA_FILE LDAP_PASSWORD_FILE LDAP_BIND_USER SHARE_USER SHARE_PASSWORD_FILE SHARE_PATH SUBJECT_PREFIX
users=()
dry_run=
if [[ $action == install ]]; then
    required+=(syslog-host ldap-base ldap-uri ldap-ca-file ldap-password-file ldap-bind-user share-user share-password-file share-path admin-user)
fi
while (($#)); do
    case "$1" in
        --config|--admin-user|--deny-share|--admin-password-file)
            [[ $action == install ]] || { echo "Unknown option $1" >&2; exit 2; }
            [[ -n ${2:-} && $2 != --* ]] || { echo "Missing value for $1" >&2; exit 2; }
            case "$1" in
                --config) config=$2 ;;
                --admin-user) ADMIN_USER=$2 ;;
                --deny-share) deny+=("$2") ;;
                --admin-password-file) account_args+=("$1" "$2") ;;
            esac
            shift 2 ;;
        --nas|--syslog-host|--ldap-base|--ldap-uri|--ldap-ca-file|--ldap-password-file|--ldap-bind-user|--share-user|--share-password-file|--share-path)
            [[ $1 == --nas || $action == install ]] || { echo "Unknown option $1" >&2; exit 2; }
            [[ -n ${2:-} && $2 != --* ]] || { echo "Missing value for $1" >&2; exit 2; }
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
fail() {
    echo "$1" >&2
    exit 1
}

valid() {
    local option=$1 value=$2
    [[ -n $value && $value != *[[:cntrl:]]* && $value != *"'"* && $value != *\\* ]] || return 1
    case $option in
        nas|admin-user|share-user|share-password-file|share-path|deny-share)
            [[ $value != *..* && $value != *'"'* ]] || return 1 ;;
    esac
    case $option in
        nas) [[ $value =~ ^[A-Za-z0-9._@-]+$ && $value != -* ]] ;;
        ldap-uri) [[ $value == ldaps://?* ]] ;;
        ldap-ca-file|ldap-password-file|share-password-file) [[ $value == /* ]] ;;
        share-path) [[ $value =~ ^/[^/]+/[^/]+ && $value/ != */./* && $value != *//* ]] ;;
        ldap-bind-user|admin-user|share-user|deny-share)
            [[ $value =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*$ ]] || return 1
            [[ $option != share-user || ( $value == *[!0-9]* && $value != "${ADMIN_USER:-}" ) ]] &&
                [[ $option != admin-user || $value != "${SHARE_USER:-}" ]] ;;
    esac
}

read_config() {
    local line key value option
    local -A seen=()
    local -a excluded=()
    while IFS= read -r line || [[ -n $line ]]; do
        [[ -n $line ]] || continue
        [[ $line == *=* ]] || fail "設定檔格式錯誤"
        key=${line%%=*}
        value=${line#*=}
        if [[ $key == DENY_SHARE ]]; then
            excluded+=("$value")
            continue
        fi
        option=${key,,}
        option=${option//_/-}
        [[ $key =~ ^[A-Z_]+$ && " ${required[*]} subject-prefix " == *" $option "* ]] || fail "未知設定欄位"
        [[ -n $value ]] || fail "設定欄位 $key 不可為空"
        [[ ! -v seen[$key] ]] || fail "重複設定 $key"
        seen[$key]=1
        [[ -v $key ]] || printf -v "$key" %s "$value"
    done < "$config"
    if (( ! ${#deny[@]} )); then deny=("${excluded[@]}"); fi
}

configure() {
    local key option answer
    local -a missing=() additions=()
    if [[ -e $config ]]; then
        [[ -f $config && -r $config ]] || fail "無法讀取設定檔"
        read_config
    fi
    [[ -z ${SUBJECT_PREFIX:-} ]] || valid subject-prefix "$SUBJECT_PREFIX" || fail "Invalid SUBJECT_PREFIX"
    for answer in "${deny[@]}"; do
        valid deny-share "$answer" || fail "Invalid --deny-share"
        account_args+=(--deny-share "$answer")
    done
    for option in "${required[@]}"; do
        key=${option^^}
        key=${key//-/_}
        if [[ -z ${!key:-} ]]; then
            missing+=("$option")
        elif ! valid "$option" "${!key}"; then
            [[ $option != ldap-uri ]] || fail "--ldap-uri requires ldaps://"
            fail "Invalid --$option"
        fi
    done
    (( ${#missing[@]} )) || return 0
    if ! { exec 3<>/dev/tty; } 2>/dev/null; then
        printf 'Missing --%s\n' "${missing[@]}" >&2
        exit 2
    fi
    for option in "${missing[@]}"; do
        key=${option^^}
        key=${key//-/_}
        while true; do
            printf '%s：' "$key" >&3
            IFS= read -r answer <&3 || fail "無法讀取 $key"
            valid "$option" "$answer" && break
            echo "Invalid --$option" >&2
            if [[ $option == ldap-uri ]]; then echo "請使用 ldaps://" >&2; fi
        done
        printf -v "$key" %s "$answer"
        additions+=("$key=$answer")
    done
    exec 3>&-
    pending=$(mktemp -- "$config.XXXXXX")
    if [[ -s $config ]]; then
        cat -- "$config" > "$pending"
        if [[ -n $(tail -c 1 -- "$config") ]]; then echo >> "$pending"; fi
    fi
    printf '%s\n' "${additions[@]}" >> "$pending"
    chmod 600 "$pending"
    mv -f -- "$pending" "$config"
    pending=
}

if [[ $action != install ]]; then
    [[ -n ${NAS:-} ]] || { echo "Missing --nas" >&2; exit 2; }
    [[ $NAS != -* && $NAS != *[[:cntrl:]]* && $NAS != *"'"* && $NAS != *\\* ]] || fail "Invalid --nas"
fi
[[ $action != send || ${#users[@]} -gt 0 ]] || { echo "Missing --user" >&2; exit 2; }
dir=/share/Container/welcome-mail
read -ra SSH_CMD <<< "${SSH:-ssh}"
nas_run() {
    "${SSH_CMD[@]}" "$NAS" "$1"
}
setup=$(cat <<'EOF'
set -e
if ! command -v docker >/dev/null; then
    export PATH="$(getcfg container-station Install_Path -f /etc/config/qpkg.conf)/bin:$PATH"
fi
EOF
)
check_command="$setup
cd $dir
docker exec welcome-mail python3 -c 'import tempfile, welcome; welcome.load_state(\"/state/notified.json\"); tempfile.TemporaryFile(dir=\"/state\").close()'
test ! -e state/fault
test ! -e state/fault-mail
test ! -e state/fault-login"

prepare_secrets() {
    local vault=/share/ZFS23_DATA/nas-backup/vault/secrets missing name path
    local -a paths=() values=()
    unset secret
    missing=$(nas_run "set -e
test -f '$LDAP_CA_FILE' || { echo 'NAS 缺少 LDAP CA 憑證，請先安裝' >&2; exit 1; }
inspect() {
    if [ ! -e \"\$1\" ] && [ ! -L \"\$1\" ]; then
        echo \"\$2\"
    elif [ ! -f \"\$1\" ] || { [ \"\$2\" != LDAP ] && [ \"\$(stat -L -c %a \"\$1\")\" != 600 ]; }; then
        echo \"\$2 不是一般檔案，或權限不是 600\" >&2
        exit 1
    fi
}
inspect '$LDAP_PASSWORD_FILE' LDAP
inspect '$vault/mail-app-pw' mail-app-pw
inspect '$vault/mail-sender' mail-sender" </dev/null)
    [[ -n $missing ]] || return 0
    stage=讀取缺少的機密
    { exec 3<>/dev/tty; } 2>/dev/null || fail "沒有終端機，缺少 $missing"
    while IFS= read -r name; do
        case $name in
            LDAP) path=$LDAP_PASSWORD_FILE; name="LDAP 查詢密碼" ;;
            mail-app-pw|mail-sender) path=$vault/$name ;;
            *) fail "無法辨識 NAS 檢查結果" ;;
        esac
        secret=
        while [[ -z $secret ]]; do
            printf '%s：' "$name" >&3
            IFS= read -rs secret <&3 || fail "無法讀取 $name"
            echo >&3
        done
        paths+=("'$path'")
        values+=("$secret")
    done <<< "$missing"
    exec 3>&-
    stage=寫入缺少的機密檔
    printf '%s\n' "${values[@]}" | nas_run "set +ax
set -e
umask 077
unset value
for path in ${paths[*]}; do
    IFS= read -r value
    mkdir -p \"\$(dirname \"\$path\")\"
    tmp=\$(mktemp \"\$path.XXXXXX\")
    trap 'rm -f \"\$tmp\"' EXIT
    printf '%s\\n' \"\$value\" > \"\$tmp\"
    chmod 600 \"\$tmp\"
    ln -T \"\$tmp\" \"\$path\"
    rm -f \"\$tmp\"
    trap - EXIT
done"
    unset secret
    recreate=" --force-recreate"
}

deploy_image() {
    local files=("$base/Dockerfile" "$base/welcome.py" "$base/../radius/share_link.py" "$base/template.txt")
    local image id
    source "$base/../tools/images-common.sh"
    check_docker_arg
    find_remote_docker
    IMAGE_TAG=$(cat "${files[@]}" | sha256sum)
    IMAGE_TAG=${IMAGE_TAG:0:12}
    image=welcome-mail:$IMAGE_TAG
    id=$(remote_id "$image")
    if is_sha256 "$id"; then return 0; fi
    stage=工作站建置映像檔
    mkdir "$tmp/context"
    cp "${files[@]}" "$tmp/context/"
    docker build --platform linux/amd64 -t "$image" "$tmp/context"
    stage=匯出映像檔
    docker save "$image" > "$tmp/image.tar"
    id=$(tar_image_id "$tmp/image.tar")
    is_sha256 "$id" || fail "無法取得 Image ID"
    stage=載入映像檔
    remote_load < "$tmp/image.tar"
    stage="比對 Image ID"
    if [[ $(remote_id "$image") != "$id" ]]; then
        remote "$DOCKER image rm '$image'" >/dev/null || true
        fail "NAS Image ID 不符"
    fi
}

cleanup() {
    local result=$?
    if (( result != 0 )); then echo "$stage 失敗" >&2; fi
    if [[ -n $pending ]]; then rm -f -- "$pending"; fi
    if [[ -n $tmp ]]; then rm -rf -- "$tmp"; fi
}

case "$action" in
    install)
        umask 077
        tmp="" pending="" recreate="" stage=讀取安裝設定
        trap cleanup EXIT
        configure
        stage="NAS 事前檢查"
        prepare_secrets
        stage=建立及檢查分享帳號
        bash "$base/share-account.sh" install --nas "$NAS" --admin-user "$ADMIN_USER" \
            --share-user "$SHARE_USER" --share-password-file "$SHARE_PASSWORD_FILE" \
            --share-path "$SHARE_PATH" "${account_args[@]}"
        stage=檢查映像檔
        tmp=$(mktemp -d)
        deploy_image
        stage="上傳設定並啟動服務，請查看 docker logs welcome-mail"
        for key in SYSLOG_HOST LDAP_BASE LDAP_URI LDAP_CA_FILE LDAP_PASSWORD_FILE LDAP_BIND_USER SHARE_USER SHARE_PASSWORD_FILE SHARE_PATH IMAGE_TAG; do
            printf "%s='%s'\n" "$key" "${!key}"
        done > "$tmp/.env"
        [[ -z ${SUBJECT_PREFIX:-} ]] || printf "SUBJECT_PREFIX='%s'\n" "$SUBJECT_PREFIX" >> "$tmp/.env"
        tar -cf - -C "$base" compose.yaml -C "$tmp" .env | nas_run "$setup
umask 077
DOCKER_CONFIG=\$(mktemp -d)
export DOCKER_CONFIG
trap 'rm -rf \"\$DOCKER_CONFIG\"' EXIT
mkdir -p $dir/state
cd $dir
tar -xf -
docker compose up -d$recreate"
        stage="等待首次同步及檢查服務，請查看 docker logs welcome-mail"
        timeout --foreground 120 "${SSH_CMD[@]}" "$NAS" "
tries=0
until sh >/dev/null 2>&1 <<'CHECK'
$check_command
docker exec welcome-mail python3 -c '
import os, sys
from datetime import datetime
StartedAt = datetime.fromisoformat(sys.argv[1][:19] + \"+00:00\").timestamp()
sys.exit(os.stat(\"/state/notified.json\").st_mtime < StartedAt)
' \"\$(docker inspect -f '{{.State.StartedAt}}' welcome-mail)\"
CHECK
do
    [ \"\$tries\" -lt 60 ] || exit 1
    sleep 2 || exit 1
    tries=\$((tries+1))
done" </dev/null ;;
    check)
        nas_run "$check_command" ;;
    send)
        nas_run "$setup
cd $dir
docker exec welcome-mail python3 -B welcome.py send$dry_run --$(printf " '%s'" "${users[@]}")" ;;
    remove)
        nas_run "$setup
cd $dir
docker compose down --rmi local
images=\$(docker image ls --format '{{.Repository}}:{{.Tag}}')
for image in \$images; do
    case \$image in
        'welcome-mail:<none>') continue ;;
        welcome-mail:*|welcome-mail-welcome-mail:latest|welcome-mail_welcome-mail:latest)
            docker image rm \"\$image\" ;;
    esac
done
rm -f welcome.py share_link.py template.txt Dockerfile compose.yaml .env
cd ..
rmdir $dir/state $dir 2>/dev/null || true" ;;
esac
