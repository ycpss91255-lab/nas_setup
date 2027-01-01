#!/usr/bin/env bash
set -euo pipefail
set -f
umask 077
export LC_ALL=C
MODULE="$(cd "$(dirname "$0")" && pwd)"
. "$MODULE/../../tools/nas-deploy.sh"

INSTANCE="" PORT=""
DAEMONS="db server web agent provision"
SERVICES="$DAEMONS setup alert"
PROGRAMS="compose.yaml ldap.conf zabbix-setup.py zabbix-alert.py zabbix-provision.py alertscripts/zabbix-syslog.sh"
SITES="access nodes.yml alert.env ldap-ca.pem"
PASSWORDS="db_password admin_password ldap_bind_password"
ACTION="${1:-}"
if [ "$ACTION" = here ]; then trap '' PIPE; fi
NAS="" CONF="" FROM="" REPLACE=0 YES=0 FAILED=0
LDAP_HOST="" LDAP_PORT="" LDAP_BASE_DN="" LDAP_BIND_USER="" DNS_SERVER=""
LDAP_CA_FILE="" LDAP_BIND_PW_FILE="" ACCESS_FILE="" NODES_FILE="" ALERT_ENV_FILE="" ADMIN_PW_FILE=""
SETTINGS="LDAP_HOST LDAP_PORT LDAP_BASE_DN LDAP_BIND_USER DNS_SERVER"
FILES="LDAP_CA_FILE LDAP_BIND_PW_FILE ACCESS_FILE NODES_FILE ALERT_ENV_FILE ADMIN_PW_FILE"

usage() {
    echo "用法：bash monitor/zabbix/deploy.sh plan|here|check|remove [--nas <SSH 目標>] [--conf <設定檔>] [--from <備份資料夾>] [--instance NAME --port N] [--replace] [-y]"
}

case "$ACTION" in
    plan|here|check|remove) shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac
while [ "$#" -gt 0 ]; do
    case "$1" in
        --nas|--conf|--from|--instance|--port)
            [ -n "${2:-}" ] && [[ "$2" != -* ]] || nas_error "$1 缺少值" 2
            case "$1" in
                --nas) NAS="$2" ;;
                --conf) CONF="$2" ;;
                --from) FROM="$2" ;;
                --instance) INSTANCE="$2" ;;
                --port) PORT="$2" ;;
            esac
            shift 2 ;;
        --replace) REPLACE=1; shift ;;
        -y) YES=1; shift ;;
        *) usage >&2; exit 2 ;;
    esac
done
if [ -n "$INSTANCE$PORT" ]; then
    [ -n "$INSTANCE" ] && [ -n "$PORT" ] || nas_error "--instance 與 --port 要一起給" 2
    [[ "$INSTANCE" =~ ^[a-z0-9][a-z0-9-]{0,19}$ ]] || nas_error "實例名稱須為 1 到 20 個小寫英文字母、數字或連字號，開頭不可為連字號" 2
    [[ "$PORT" =~ ^[1-9][0-9]{3,4}$ ]] && [ "$PORT" -ge 1024 ] && [ "$PORT" -le 65535 ] ||
        nas_error "--port 須為 1024 到 65535 的整數" 2
    [ "$INSTANCE" != https ] && [ "$PORT" != 8081 ] || nas_error "https 與 8081 保留給正式服務" 2
else
    PORT=8081
fi
SUFFIX="${INSTANCE:+-$INSTANCE}"
PROJECT="zabbix$SUFFIX"
DIR="/share/Container/monitor/$PROJECT"
DATA="/share/monitor-data/$PROJECT"
OVERRIDE="$DIR/compose.site.yaml"
OLD="$DIR/.deploy-old"
PENDING="$DIR/.deploy-pending"

read_conf() {
    local line key value n=0 seen=""
    [ -f "$CONF" ] && [ -r "$CONF" ] || nas_error "無法讀取設定檔" 2
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n+1))
        line="${line%$'\r'}"
        case "$line" in ''|'#'*) continue ;; esac
        key="${line%%=*}"
        value="${line#*=}"
        [[ "$line" == *=* && "$key" =~ ^[A-Z_]+$ && " $SETTINGS $FILES " == *" $key "* && " $seen " != *" $key "* ]] ||
            nas_error "設定檔第 $n 行格式錯誤、鍵不認得或重複" 2
        [[ "$value" != *[!a-zA-Z0-9_./,=\ -]* ]] || nas_error "第 $n 行 $key 有不合法字元" 2
        printf -v "$key" '%s' "$value"
        seen="$seen $key"
    done < "$CONF"
}

require_settings() {
    local key value missing="" required="LDAP_HOST LDAP_BASE_DN LDAP_BIND_USER"
    if [ "$ACTION" != check ]; then
        if [ -z "$FROM" ]; then
            required="$required LDAP_CA_FILE ACCESS_FILE NODES_FILE ALERT_ENV_FILE LDAP_BIND_PW_FILE"
        elif [ ! -e "$FROM/secrets/ldap_bind_password" ]; then
            required="$required LDAP_BIND_PW_FILE"
        fi
    fi
    for key in $required; do
        [ -z "${!key}" ] || continue
        if [ -t 0 ]; then
            if [ "$key" = LDAP_BIND_PW_FILE ]; then
                IFS= read -rs -p "請輸入 LDAP 查詢密碼：" value || exit 2
                echo >&2
                LDAP_BIND_PW_FILE="$WORK/bind"
                printf '%s\n' "$value" > "$LDAP_BIND_PW_FILE"
                unset value
            else
                IFS= read -r -p "請輸入 $key：" value || exit 2
                printf -v "$key" '%s' "$value"
            fi
        fi
        [ -n "${!key}" ] || missing="$missing $key"
    done
    [ -z "$missing" ] || nas_error "缺少必填設定$missing" 2
    LDAP_PORT="${LDAP_PORT:-636}"
    [[ "$LDAP_PORT" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$LDAP_PORT" -le 65535 ] || nas_error "LDAP_PORT 格式錯誤" 2
    [[ "$LDAP_HOST" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?)*$ ]] ||
        nas_error "LDAP_HOST 格式錯誤" 2
    [[ "$LDAP_BIND_USER" =~ ^[a-zA-Z0-9_.-]+$ && "$LDAP_BASE_DN" =~ ^[a-zA-Z]+=[a-zA-Z0-9_.-]+(,[a-zA-Z]+=[a-zA-Z0-9_.-]+)*$ ]] ||
        nas_error "LDAP_BIND_USER 或 LDAP_BASE_DN 格式錯誤" 2
    if [ -n "$DNS_SERVER" ]; then
        awk -F. 'NF!=4 {exit 1} {for(i=1;i<=4;i++) if($i!~/^(0|[1-9][0-9]?[0-9]?)$/ || $i+0>255) exit 1}' <<<"$DNS_SERVER" ||
            nas_error "DNS_SERVER 要填 IPv4 位址" 2
    fi
}

generate() {
    local key
    {
        printf 'services:\n  setup:\n    environment:\n'
        for key in LDAP_HOST LDAP_PORT LDAP_BASE_DN LDAP_BIND_USER; do
            printf '      %s: "%s"\n' "$key" "${!key}"
        done
        if [ -n "$DNS_SERVER" ]; then
            printf '  server:\n    dns: ["%s"]\n  web:\n    dns: ["%s"]\n' "$DNS_SERVER" "$DNS_SERVER"
        fi
    } > "$WORK/compose.site.yaml"
}

password_ok() {
    awk -v name="$2" '
        {sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "")}
        !length($0) || (name=="admin_password" && (length($0)<16 || tolower($0)~/admin|zabbix/)) {exit 1}
        END {if(NR!=1) exit 1}
    ' < "$1"
}

copy_input() {
    local src="$1" name="$2"
    [ -f "$src" ] && [ ! -L "$src" ] || nas_error "無法讀取 $name" 2
    if [[ "$name" == secrets/* ]] && [ "${3:-}" != backup ]; then
        nas_mode "$src" 600 || nas_mode "$src" 400 || nas_error "$name 權限必須是 600 或 400" 2
    fi
    cat < "$src" > "$INPUT/$name" || nas_error "無法讀取 $name" 2
    if [[ "$name" == secrets/* ]]; then
        password_ok "$INPUT/$name" "${name#*/}" || nas_error "$name 密碼不合規" 2
    fi
}

prepare_input() {
    local name
    mkdir -p "$INPUT/secrets"
    if [ -n "$FROM" ]; then
        for name in $SITES; do copy_input "$FROM/$name" "$name"; done
        if [ -e "$FROM/secrets/ldap_bind_password" ]; then
            copy_input "$FROM/secrets/ldap_bind_password" secrets/ldap_bind_password backup
        else
            copy_input "$LDAP_BIND_PW_FILE" secrets/ldap_bind_password
        fi
        for name in secrets/admin_password secrets/db_password; do
            if [ -e "$FROM/$name" ] || [ -L "$FROM/$name" ]; then copy_input "$FROM/$name" "$name" backup; fi
        done
    else
        copy_input "$ACCESS_FILE" access
        copy_input "$NODES_FILE" nodes.yml
        copy_input "$ALERT_ENV_FILE" alert.env
        copy_input "$LDAP_CA_FILE" ldap-ca.pem
        copy_input "$LDAP_BIND_PW_FILE" secrets/ldap_bind_password
    fi
    if [ ! -f "$INPUT/secrets/admin_password" ] && [ -n "$ADMIN_PW_FILE" ]; then
        copy_input "$ADMIN_PW_FILE" secrets/admin_password
    fi
}

remote_zabbix() {
    local bundle="$WORK/send" key file dest="$WORK/send/monitor/zabbix"
    mkdir -p "$dest/alertscripts"
    for file in $PROGRAMS deploy.sh zabbix-check.py images.lock; do cp "$MODULE/$file" "$dest/$file"; done
    set -- "$ACTION" -y
    if [ -n "$INSTANCE" ]; then set -- "$@" --instance "$INSTANCE" --port "$PORT"; fi
    if [ -f "$WORK/compose.site.yaml" ]; then
        for key in $SETTINGS; do printf '%s=%s\n' "$key" "${!key}"; done > "$bundle/site"
        if [ "$ACTION" = check ] && [ -n "$LDAP_CA_FILE" ]; then
            cat < "$LDAP_CA_FILE" > "$bundle/ca.pem"
            echo LDAP_CA_FILE=ca.pem >> "$bundle/site"
        fi
        set -- "$@" --conf site
    fi
    if [ -d "$INPUT" ]; then
        mv "$INPUT" "$bundle/input"
        set -- "$@" --from input
    fi
    if [ "$REPLACE" = 1 ]; then set -- "$@" --replace; fi
    nas_remote "$bundle" monitor/zabbix/deploy.sh "$MODULE/images.lock" "$@"
}

owner() {
    local service
    set --
    for service in $SERVICES; do set -- "$@" "zabbix-$service$SUFFIX"; done
    nas_owner "$@" || nas_error "無法確認 $PROJECT 容器歸屬"
}

image_ref() {
    awk -v name="$1:" '/^  [a-z]+:$/ {service=$1} service==name && $1=="image:" {print $2}' "$2"
}

image_id() {
    local i
    i="$(lock_index "$(image_ref "$1" "$MODULE/compose.yaml")")" || return 1
    echo "${LOCK_IDS[$i]}"
}

file_mode() {
    case "$1" in
        access|alert.env|secrets/*) echo 640:0 ;;
        alertscripts/*) echo 755 ;;
        *) echo 644 ;;
    esac
}

safe_dir() {
    [ ! -L "$1" ] && { [ ! -e "$1" ] || { [ -d "$1" ] && [ -x "$1" ]; }; } ||
        nas_error "$1 是符號連結或無法進入的資料夾"
}

directory() {
    local path="$1" mode="$2"
    case "$3" in
        check) nas_check "$path 權限 $mode" directory_ok "$path" "$mode" ;;
        plan)
            safe_dir "$path"
            if [ ! -d "$path" ]; then
                echo "建立 $path"
            elif ! nas_mode "$path" "$mode"; then
                [ -O "$path" ] || nas_error "無法修正 $path 權限"
                echo "修正 $path 權限"
            else
                return 0
            fi
            CHANGED=1 ;;
        install)
            safe_dir "$path"
            [ -d "$path" ] || mkdir "$path"
            nas_mode "$path" "$mode" || nas_chmod "$path" "$mode" ;;
    esac
}

directory_ok() { [ -d "$1" ] && nas_mode "$1" "$2"; }

directories() {
    directory "$DIR/alertscripts" 755 "$1"
    directory "$DIR/secrets" 750:0 "$1"
    directory "$DIR/secrets/provision" 700 "$1"
    directory "$DATA" 755 "$1"
    directory "$DATA/postgres" 755 "$1"
}

valid_ca() {
    openssl x509 -in "$1" -noout -checkend 0 >/dev/null 2>&1 &&
        openssl x509 -in "$1" -noout -text 2>/dev/null | grep 'CA:TRUE' >/dev/null
}

plan_password() {
    local name="secrets/$1" src="$INPUT/secrets/$1"
    nas_safe_file "$DIR/$name"
    if [ -f "$DIR/$name" ]; then
        if [ -f "$src" ] && ! cmp -s "$src" "$DIR/$name"; then echo "$name 內容不同，保留 NAS 上的密碼"; fi
        src="$DIR/$name"
        password_ok "$src" "$1" || nas_error "NAS 上的 $name 密碼不合規" 2
    elif [ ! -f "$src" ]; then
        [ "$HAS_DATA" = 0 ] || nas_error "postgres 已有資料或無法讀取，請提供原本的 $1"
        echo "產生 $name"
        src="$WORK/$1"
        openssl rand -hex 32 > "$src"
    fi
    nas_plan_file site "$src" "$name" 640:0
}

status() { nas_inspect "zabbix-$1$SUFFIX" '{{.State.Status}}:{{.State.ExitCode}}'; }

desired_status() {
    case "$1" in
        setup|alert) [ "$(status "$1")" = exited:0 ] ;;
        *) [[ "$(status "$1")" == running:* ]] ;;
    esac
}

inspect_services() {
    local service id ref state
    WAS_RUNNING=0 OLD_ID="" OLD_REF="" UPGRADE=0 NEED_UP=0 BOOTSTRAP=0
    : > "$WORK/recovery"
    for service in $SERVICES; do
        id="$(nas_inspect "zabbix-$service$SUFFIX" '{{.Image}}' || true)"
        if [ -n "$id" ]; then
            ref="$(nas_inspect "zabbix-$service$SUFFIX" '{{.Config.Image}}')"
            printf '%s %s %s\n' "$service" "$id" "$ref" >> "$WORK/recovery"
            if [ "$service" = db ]; then OLD_ID="$id"; OLD_REF="$ref"; fi
            state="$(status "$service")"
            if [[ "$state" == running:* ]]; then WAS_RUNNING=1; fi
        fi
        if [ "$id" != "$(image_id "$service")" ]; then
            if [ -n "$id" ] && { [ "$service" = db ] || [ "$service" = server ]; }; then UPGRADE=1; fi
            NEED_UP=1
            echo "建立或更新 zabbix-$service$SUFFIX"
        elif ! desired_status "$service"; then
            NEED_UP=1
            echo "啟動 zabbix-$service$SUFFIX"
        else
            echo "保留 zabbix-$service$SUFFIX"
        fi
    done
    if [ -f "$PENDING" ]; then
        if grep -q '^bootstrap$' "$OLD/recovery"; then BOOTSTRAP=1; fi
        if grep -q '^dump ' "$OLD/recovery"; then
            UPGRADE=1
        elif [ "$UPGRADE" = 1 ] && [ "$BOOTSTRAP" = 0 ]; then
            nas_error "請先用上次的映像檔完成中斷的部署再升級"
        elif [ "$HAS_DATA" = 1 ] && [ "$BOOTSTRAP" = 0 ]; then
            while read -r service id ref; do
                case "$service" in
                    db|server) [ "$id" = "$(image_id "$service")" ] || nas_error "請先用上次的映像檔完成中斷的部署再升級" ;;
                esac
            done < "$OLD/recovery"
        fi
    elif [ "$HAS_DATA" = 1 ] && { [ -z "$OLD_ID" ] || ! grep -q '^server ' "$WORK/recovery"; }; then
        echo bootstrap >> "$WORK/recovery"
        BOOTSTRAP=1
        WAS_RUNNING=0
    fi
    if [ "$BOOTSTRAP" = 1 ]; then UPGRADE=1; fi
}

program_source() {
    if [ "$1" = compose.yaml ]; then echo "$COMPOSE_SOURCE"; else echo "$MODULE/$1"; fi
}

instance_binding() {
    "$DOCKER" port "zabbix-web$SUFFIX" 8080/tcp 2>/dev/null
}

preflight() {
    local name contents parent="${DIR%/*}"
    safe_dir "$parent"
    if [ ! -d "$parent" ]; then parent="${parent%/*}"; fi
    nas_plan_dir 755 "$parent"
    safe_dir "$OLD"
    if [ -f "$PENDING" ]; then
        nas_safe_file "$OLD/started"
        if [ -f "$OLD/started" ]; then nas_mode "$OLD/started" 600 || nas_error "啟動記錄權限錯誤"; fi
        [ -O "$OLD" ] && nas_mode "$OLD" 700 && [ -f "$OLD/recovery" ] && nas_mode "$OLD/recovery" 600 ||
            nas_error "上次部署的快照不完整，請檢查 $OLD"
    fi
    directories plan
    HAS_DATA=0
    if [ -d "$DATA/postgres" ]; then
        contents="$(ls -A "$DATA/postgres")" && [ -z "$contents" ] || HAS_DATA=1
    fi
    safe_dir "$DATA/dump"
    for name in $PROGRAMS; do
        nas_plan_file program "$(program_source "$name")" "$name" "$(file_mode "$name")"
    done
    nas_plan_file program "$WORK/compose.site.yaml" compose.site.yaml 644
    for name in $SITES; do nas_plan_file site "$INPUT/$name" "$name" "$(file_mode "$name")"; done
    for name in $PASSWORDS; do plan_password "$name"; done
    valid_ca "$WORK/new/ldap-ca.pem" || nas_error "LDAP CA 憑證無效或已過期" 2
    "$DOCKER" compose -p "$PROJECT" -f "$WORK/new/compose.yaml" -f "$WORK/new/compose.site.yaml" config -q >/dev/null 2>&1 ||
        nas_error "Compose 設定驗證失敗" 2
    inspect_services
    if [ -n "$INSTANCE" ] && [ "$(instance_binding)" != "127.0.0.1:$PORT" ]; then
        netstat -lnt | awk -v port="$PORT" '
            $4 ~ /^(127\.0\.0\.1|0\.0\.0\.0|::|\[::\]|\*):/ && $4 ~ ":" port "$" {used=1}
            END {exit used}
        ' || nas_error "無法確認 127.0.0.1 的 TCP $PORT 埠可用，請檢查是否被占用"
    fi
    FULL=0
    if [ -f "$PENDING" ] || grep -Ev '^(access|nodes\.yml|alert\.env) ' "$WORK/changes" >/dev/null; then
        FULL=1
        echo "重建常駐容器並重跑 setup、alert"
    elif [ "$CHANGED" = 1 ]; then
        echo "重跑 setup、alert"
    fi
    if [ "$UPGRADE" = 1 ] && [ -f "$PENDING" ] && [ -f "$OLD/started" ]; then
        grep -q '^dump ' "$OLD/recovery" || nas_error "缺少更新前的資料庫備份記錄"
        echo "沿用新版啟動前的資料庫備份"
    elif [ "$UPGRADE" = 1 ]; then
        echo "更新前備份資料庫到 $DATA/dump"
        if [ "$BOOTSTRAP" = 1 ]; then
            echo "先單獨啟動 db"
        elif [ "$ACTION" = here ]; then
            desired_status db || nas_error "請先啟動舊版資料庫再升級"
            check_space
        fi
    fi
}

check_space() {
    local needed available
    needed="$("$DOCKER" exec "zabbix-db$SUFFIX" psql -U zabbix -Atqc 'SELECT pg_database_size(current_database())/1024')" || nas_error "無法取得資料庫大小"
    available="$(df -Pk "$DATA" | awk 'END {print $4}')"
    [[ "$available" =~ ^[0-9]+$ && "$needed" =~ ^[0-9]+$ ]] && [ "$available" -gt "$((needed*2))" ] ||
        nas_error "monitor-data 空間不足以備份及還原資料庫"
}

dump_database() {
    local tmp
    directory "$DATA/dump" 700 install || return 1
    tmp="$(mktemp "$DATA/dump/$(date +%Y%m%d-%H%M%S)${1:-}-XXXXXX")" || return 1
    if ! nas_chmod "$tmp" 600 || ! "$DOCKER" exec "zabbix-db$SUFFIX" pg_dump -U zabbix -Fc zabbix > "$tmp" || [ ! -s "$tmp" ]; then
        rm -f "$tmp"
        return 1
    fi
    mv "$tmp" "$tmp.dump" || return 1
    echo "資料庫已備份到 $tmp.dump" >&2 || true
    if [ -n "${1:-}" ]; then return 0; fi
    if [ -f "$PENDING" ]; then awk '$1!="dump"' "$OLD/recovery" > "$WORK/recovery" || return 1; fi
    printf 'dump %s\n' "${tmp##*/}.dump" >> "$WORK/recovery" || return 1
    if [ -f "$PENDING" ]; then nas_atomic "$WORK/recovery" "$OLD/recovery" 600; fi
}

file_ok() { [ -f "$DIR/$1" ] && nas_mode "$DIR/$1" "$(file_mode "$1")"; }

mounted_ca() {
    valid_ca "$DIR/ldap-ca.pem" &&
        { [ -z "$LDAP_CA_FILE" ] || cmp -s "$LDAP_CA_FILE" "$DIR/ldap-ca.pem"; } &&
        "$DOCKER" exec "zabbix-web$SUFFIX" cat /etc/openldap/ldap-ca.pem | cmp -s - "$DIR/ldap-ca.pem" &&
        "$DOCKER" exec "zabbix-web$SUFFIX" cat /etc/openldap/ldap.conf | cmp -s - "$MODULE/ldap.conf"
}

api_check() {
    "$DOCKER" compose -p "$PROJECT" -f "$DIR/compose.yaml" -f "$OVERRIDE" run --rm --no-deps -T --pull never setup python - \
        < "$MODULE/zabbix-check.py" 2>&1 | awk '{print substr($0,1,300)}'
}

zabbix_check() {
    local name service ready
    nas_check "部署完成" test ! -e "$PENDING"
    directory "$DIR" 755 check
    directories check
    for name in $PROGRAMS compose.site.yaml $SITES secrets/db_password secrets/admin_password secrets/ldap_bind_password; do
        nas_check "$name 檔案與權限" file_ok "$name"
    done
    for name in $PROGRAMS; do nas_check "$name 內容" cmp -s "$(program_source "$name")" "$DIR/$name"; done
    for name in $PASSWORDS; do
        if file_ok "secrets/$name"; then nas_check "$name 格式" password_ok "$DIR/secrets/$name" "$name"; fi
    done
    nas_check "${PROJECT}_default 網路" test "$("$DOCKER" network inspect -f '{{.Name}}' "${PROJECT}_default" 2>/dev/null || true)" = "${PROJECT}_default"
    if [ -n "$INSTANCE" ]; then nas_check "網頁埠" test "$(instance_binding)" = "127.0.0.1:$PORT"; fi
    ready="$FAILED"
    if [ -n "$CONF" ]; then nas_check "LDAP 與 DNS 設定" cmp -s "$WORK/compose.site.yaml" "$OVERRIDE"; fi
    for service in $SERVICES; do
        nas_check "zabbix-$service$SUFFIX 狀態" desired_status "$service"
        nas_check "zabbix-$service$SUFFIX Image ID" test "$(nas_inspect "zabbix-$service$SUFFIX" '{{.Image}}' || true)" = "$(image_id "$service")"
    done
    nas_check "LDAP CA 與驗證設定" mounted_ca
    if [ "$ready" = 0 ] && desired_status web; then
        nas_check "Zabbix API" api_check
    else
        nas_check "API 檢查所需的部署狀態" false
    fi
    exit "$FAILED"
}

validate_inputs() {
    local name
    TRIAL="$PROJECT-validate-$$"
    {
        printf 'services:\n  validate:\n    image: %s\n' "$(image_ref setup "$MODULE/compose.yaml")"
        printf '    network_mode: none\n    command: ["python", "/check.py", "validate"]\n    volumes:\n'
        printf '      - "%s:/check.py:ro"\n' "$MODULE/zabbix-check.py"
        for name in access nodes.yml alert.env zabbix-setup.py zabbix-alert.py; do
            printf '      - "%s:/run/zabbix/%s:ro"\n' "$WORK/new/$name" "$name"
        done
    } > "$WORK/validate.yaml"
    if ! trial_compose up --pull never --exit-code-from validate > "$WORK/validation.log" 2>&1; then
        tail -20 "$WORK/validation.log" | awk '{print substr($0,1,300)}' >&2 || true
        nas_error "站點設定驗證失敗，保留原服務"
    fi
    trial_compose down >/dev/null 2>&1
    TRIAL=""
}

trial_compose() { "$DOCKER" compose -p "$TRIAL" -f "$WORK/validate.yaml" "$@"; }

up() {
    local force="$1"
    shift
    if [ "$force" = 1 ]; then set -- --force-recreate "$@"; fi
    nas_compose up -d --pull never --no-deps "$@"
}

wait_api() {
    local i
    for ((i=0; i<120; i++)); do
        if curl -fsS --max-time 5 -H 'Content-Type: application/json-rpc' \
            -d '{"jsonrpc":"2.0","method":"apiinfo.version","params":{},"id":1}' \
            "http://127.0.0.1:$PORT/api_jsonrpc.php" 2>/dev/null | grep '"result"' >/dev/null; then return 0; fi
        sleep 3
    done
    nas_logs "zabbix-server$SUFFIX"
    nas_logs "zabbix-web$SUFFIX"
    return 1
}

job() {
    if ! up "$CHANGED" "$1" || [ "$("$DOCKER" wait "zabbix-$1$SUFFIX")" != 0 ]; then
        nas_logs "zabbix-$1$SUFFIX"
        echo "zabbix-$1$SUFFIX 執行失敗" >&2 || true
        return 1
    fi
}

stable() {
    nas_stable "zabbix-$1$SUFFIX" || { nas_logs "zabbix-$1$SUFFIX"; return 1; }
}

start_services() {
    local service
    if [ "$FULL" = 1 ] || [ "$NEED_UP" = 1 ]; then
        up "$FULL" db server web agent && stable db || return 1
    fi
    wait_api || return 1
    job setup || return 1
    if [ "$FULL" = 1 ] || [ "$NEED_UP" = 1 ]; then up "$FULL" provision || return 1; fi
    job alert || return 1
    for service in $DAEMONS; do stable "$service" || return 1; done
}

wait_db() {
    local i
    stable db || return 1
    for ((i=0; i<60; i++)); do
        if "$DOCKER" exec "zabbix-db$SUFFIX" pg_isready -U zabbix -q; then return 0; fi
        sleep 1
    done
    return 1
}

restore_database() {
    local dump="$DATA/dump/$1" temp="restore_$$" previous="previous_$$"
    [[ "$1" =~ ^[a-zA-Z0-9-]+\.dump$ ]] && [ -s "$dump" ] && nas_mode "$dump" 600 || return 1
    up 0 db && wait_db || return 1
    "$DOCKER" exec "zabbix-db$SUFFIX" createdb -U zabbix -T template0 "$temp" || return 1
    if ! "$DOCKER" exec -i "zabbix-db$SUFFIX" pg_restore -U zabbix -d "$temp" --exit-on-error < "$dump" 2> "$WORK/restore.log"; then
        echo "無法從 $dump 還原資料庫，原資料庫未切換" >&2 || true
        "$DOCKER" exec "zabbix-db$SUFFIX" dropdb -U zabbix "$temp"
        return 1
    fi
    "$DOCKER" exec "zabbix-db$SUFFIX" psql -U zabbix -d postgres -v ON_ERROR_STOP=1 \
        -c "ALTER DATABASE zabbix ALLOW_CONNECTIONS false" \
        -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='zabbix'" \
        -c "BEGIN; ALTER DATABASE zabbix RENAME TO $previous; ALTER DATABASE $temp RENAME TO zabbix; COMMIT;" >/dev/null || {
        "$DOCKER" exec "zabbix-db$SUFFIX" psql -U zabbix -d postgres -c "ALTER DATABASE zabbix ALLOW_CONNECTIONS true" >/dev/null
        return 1
    }
    rm -f "$OLD/started" || return 1
    "$DOCKER" exec "zabbix-db$SUFFIX" dropdb -U zabbix "$previous" || echo "無法刪除已換下的資料庫 $previous" >&2 || true
}

replace_database() {
    if ! up 0 db || ! wait_db || ! dump_database -before-restore; then
        echo "還原前備份失敗，不切換或刪除資料庫，保留 $PENDING" >&2 || true
        return 1
    fi
    restore_database "$1"
}

restore_images() {
    local service id ref
    while read -r service id ref; do
        [ "$service" = dump ] && continue
        [[ " $SERVICES " == *" $service "* ]] && is_sha256 "$id" && is_ref "$ref" || return 1
        [ "$ref" = "$(image_ref "$service" "$DIR/compose.yaml")" ] || return 1
        if [ "$("$DOCKER" image inspect -f '{{.Id}}' "$ref" 2>/dev/null)" != "$id" ]; then
            "$DOCKER" tag "$id" "$ref" || return 1
        fi
    done < "$OLD/recovery"
}

rollback() {
    local service id ref dump=""
    if [ -f "$OLD/started" ] && [ "$UPGRADE" = 1 ]; then
        dump="$(awk '$1=="dump" {print $2}' "$OLD/recovery")" && [ -n "$dump" ] || return 1
    fi
    if [ "$WAS_RUNNING" = 0 ]; then
        echo "啟動失敗，保留 $DIR 和 $DATA" >&2 || true
        if [ -n "$dump" ]; then
            nas_compose stop server web agent provision setup alert || return 1
            replace_database "$dump" || return 1
        fi
        if [ -n "$dump" ] || [ -f "$OLD/started" ] || [ "$BOOTSTRAP" = 1 ]; then nas_compose down || return 1; fi
        if [ "$BOOTSTRAP" = 1 ] || [ -n "$dump" ]; then
            if [ -f "$OLD/compose.yaml" ]; then nas_restore || return 1; fi
            nas_finish || return 1
            echo "用原本版本的 repo 重跑即可" >&2
        fi
        return 0
    fi
    echo "部署失敗，還原檔案與原服務" >&2 || true
    if [ -f "$OLD/started" ] && { [ "$FULL" = 1 ] || [ "$UPGRADE" = 1 ]; }; then nas_compose stop || return 1; fi
    nas_restore && restore_images || return 1
    if [ -n "$INSTANCE" ]; then
        PORT="$(awk -F: '/"127[.]0[.]0[.]1:[0-9]+:8080"/ {print $2}' "$DIR/compose.yaml")"
        [ -n "$PORT" ] || return 1
    fi
    if [ -n "$dump" ]; then
        replace_database "$dump" || return 1
        FULL=0 NEED_UP=1
    fi
    CHANGED=1
    start_services || return 1
    while read -r service id ref; do
        [ "$service" = dump ] && continue
        [ "$(nas_inspect "zabbix-$service$SUFFIX" '{{.Image}}')" = "$id" ] || return 1
    done < "$OLD/recovery"
    nas_finish
}

cleanup() {
    local rc=$?
    trap '' HUP INT TERM PIPE
    trap - EXIT
    set +e
    if [ -n "$TRIAL" ]; then trial_compose down >/dev/null 2>&1; fi
    if [ "$TRANSACTION" = 1 ]; then
        rc=1
        rollback || echo "還原失敗，請保留 $OLD 和 $PENDING 並檢查容器狀態" >&2
    fi
    nas_release
    rm -rf "$WORK"
    if [ "$ACTION" = here ] && [ -z "$NAS" ] && [ "${NAS_PREFLIGHT:-0}" != 1 ]; then echo "here 耗時 $SECONDS 秒"; fi
    exit "$rc"
}

remove_zabbix() {
    safe_dir "${DIR%/*}"
    safe_dir "$DIR"
    nas_safe_file "$DIR/compose.yaml"
    nas_safe_file "$OVERRIDE"
    if [ -z "$INSTANCE" ] && { nas_inspect zabbix-https '{{.Id}}' >/dev/null ||
        [ -n "$("$DOCKER" ps -aq --filter label=com.docker.compose.project=zabbix-https)" ]; }; then
        nas_error "請先移除 zabbix-https"
    fi
    if [ -d "${DIR%/*}" ]; then
        nas_acquire
        owner
        if [ ! -f "$OVERRIDE" ]; then OVERRIDE=""; fi
        nas_compose down --remove-orphans || exit 1
        nas_finish
    fi
    echo "保留設定、密碼和憑證於 $DIR，資料庫與備份於 $DATA"
}

if [ "$ACTION" = remove ] && [ "$YES" = 0 ]; then
    [ -t 0 ] || nas_error "非互動移除需要 -y"
    read -r -p "確定移除 $PROJECT？[y/N] " answer || exit 1
    case "$answer" in y|Y|yes) ;; *) exit 1 ;; esac
fi
[ -z "$CONF" ] || read_conf
TRIAL="" TRANSACTION=0 DEPLOY_LOCK=""
WORK="$(mktemp -d)"
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
INPUT="$WORK/input"
if [ "$ACTION" = here ] || [ "$ACTION" = plan ]; then
    require_settings
    generate
    prepare_input
elif [ "$ACTION" = check ] && [ -n "$CONF" ]; then
    require_settings
    generate
fi

nas_lock "$MODULE/images.lock"
for service in $SERVICES; do
    image_id "$service" >/dev/null || nas_error "compose.yaml 與 images.lock 不一致" 2
done
if [ -n "$NAS" ]; then remote_zabbix; exit 0; fi

COMPOSE_SOURCE="$MODULE/compose.yaml"
if [ -n "$INSTANCE" ]; then
    nas_instance_compose "$COMPOSE_SOURCE" "$INSTANCE" /share/Container/monitor/zabbix 1 1g |
        sed "s|/share/monitor-data/zabbix/|$DATA/|g; s|\"\(127[.]0[.]0[.]1:\)\{0,1\}8081:8080\"|\"127.0.0.1:$PORT:8080\"|" > "$WORK/compose.yaml"
    grep -F "127.0.0.1:$PORT:8080" "$WORK/compose.yaml" >/dev/null || nas_error "無法設定實例的網頁埠" 2
    COMPOSE_SOURCE="$WORK/compose.yaml"
fi

for share in Container monitor-data; do
    nas_share "$share" || nas_error "NG  $share 共用資料夾"
done
nas_docker
owner
case "$ACTION" in
    check) zabbix_check ;;
    remove) remove_zabbix; exit 0 ;;
esac

preflight
if [ "$ACTION" = plan ] || [ "${NAS_PREFLIGHT:-0}" = 1 ]; then nas_images; exit 0; fi
if [ ! -d "${DIR%/*}" ]; then mkdir "${DIR%/*}"; nas_chmod "${DIR%/*}" 755; fi
nas_acquire
owner
preflight >/dev/null
nas_images
if [ "$CHANGED" = 0 ] && [ "$NEED_UP" = 0 ]; then
    for service in $DAEMONS; do stable "$service" || exit 1; done
    wait_api || nas_error "Zabbix API 沒有回應"
    echo "$PROJECT 已在執行，無需更新"
    exit 0
fi
if [ "$WAS_RUNNING" = 1 ] && [ ! -f "$PENDING" ]; then
    if grep -E '^(access|nodes.yml|alert.env|zabbix-setup.py|zabbix-alert.py) ' "$WORK/changes" >/dev/null; then validate_inputs; fi
fi
if [ "$UPGRADE" = 1 ] && [ "$BOOTSTRAP" = 0 ] && { [ ! -f "$PENDING" ] || [ ! -f "$OLD/started" ]; }; then
    dump_database || nas_error "資料庫備份失敗"
fi
directory "$DIR" 755 install
directories install
nas_install || nas_error "安裝檔案或建立快照失敗"
for file in $PROGRAMS compose.site.yaml $SITES secrets/db_password secrets/admin_password secrets/ldap_bind_password; do
    file_ok "$file" || nas_error "$file 掛載來源或權限錯誤"
done
if [ ! -f "$OLD/started" ]; then
    if [ "$BOOTSTRAP" = 1 ]; then
        if grep -Eq '^(server|web|agent|provision|setup|alert) ' "$OLD/recovery"; then
            nas_compose stop server web agent provision setup alert || exit 1
        fi
        up 0 db && wait_db || nas_error "無法單獨啟動資料庫"
        check_space
        dump_database || nas_error "資料庫備份失敗"
    fi
    nas_atomic /dev/null "$OLD/started" 600 || nas_error "無法記錄新版啟動狀態"
fi
start_services || nas_error "$PROJECT 啟動失敗"
for service in $SERVICES; do
    [ "$(nas_inspect "zabbix-$service$SUFFIX" '{{.Image}}')" = "$(image_id "$service")" ] || nas_error "$service Image ID 不符"
done
TRANSACTION=0
nas_finish
echo "$PROJECT 部署完成"
