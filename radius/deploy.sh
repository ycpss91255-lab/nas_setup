#!/usr/bin/env bash
set -euo pipefail
set -f
umask 077
export LC_ALL=C
MODULE="$(cd "$(dirname "$0")" && pwd)"
. "$MODULE/../tools/nas-deploy.sh"

INSTANCE="" PORT=""
DIRS="mods policy sites certs secrets"
PROGRAMS="clients.conf start.sh wifi-log.sh mods/eap mods/ldap mods/wifi_macs mods/wifi_syslog policy/wifi sites/default sites/inner-tunnel"
CERTS="certs/ca.pem certs/server.pem certs/server.key"
SITES="$CERTS certs/ldap-ca.pem secrets/ldap_bind_pw secrets/radius_secret wifi-macs.csv wifi-mode.conf"
ACTION="${1:-}"
if [ "$ACTION" = here ]; then trap '' PIPE; fi
NAS="" CONF="" FROM="" REPLACE=0 YES=0 FAILED=0
LDAP_HOST="" LDAP_BASE_DN="" LDAP_BIND_USER="" WIFI_GROUP="" CLIENT_IP="" SYSLOG_HOST="" SYSLOG_PORT="" TZ=""
CERT_DIR="" LDAP_CA_FILE="" LDAP_BIND_PW_FILE="" RADIUS_SECRET_FILE="" MAC_CSV="" MAC_MODE=""
SETTINGS="LDAP_HOST LDAP_BASE_DN LDAP_BIND_USER WIFI_GROUP CLIENT_IP SYSLOG_HOST SYSLOG_PORT TZ"
FILES="CERT_DIR LDAP_CA_FILE LDAP_BIND_PW_FILE RADIUS_SECRET_FILE MAC_CSV MAC_MODE"

usage() {
    echo "用法：bash radius/deploy.sh plan|here|check|remove [--nas <SSH 目標>] [--conf <設定檔>] [--from <備份資料夾>] [--instance NAME --port N] [--replace] [-y]"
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
    [ "$PORT" != 1812 ] && [ "$PORT" != 1813 ] || nas_error "1812 與 1813 保留給正式服務" 2
else
    PORT=1812
fi
PROJECT="wifi-radius${INSTANCE:+-$INSTANCE}"
DIR="/share/Container/$PROJECT"
PENDING="$DIR/.deploy-pending"
OLD="$DIR/.deploy-old"
OVERRIDE="$DIR/compose.site.yaml"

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
        [[ "${#value}" -le 512 && "$value" != *[!a-zA-Z0-9_./,=+\ -]* ]] || nas_error "第 $n 行 $key 有不合法字元" 2
        printf -v "$key" '%s' "$value"
        seen="$seen $key"
    done < "$CONF"
}

valid_ip() {
    [[ "$1" =~ ^[0-9.]+$ ]] &&
        awk -F. 'NF!=4 {exit 1} {for(i=1;i<=4;i++) if($i!~/^(0|[1-9][0-9]?[0-9]?)$/ || $i+0>255) exit 1}' <<<"$1"
}

valid_host() {
    if [[ "$1" =~ ^[0-9.]+$ ]]; then valid_ip "$1"; return; fi
    [[ "$1" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?)*$ ]]
}

require_settings() {
    local key value missing="" required="$SETTINGS"
    LDAP_HOST="${LDAP_HOST:-127.0.0.1}"
    if [ "$ACTION" != check ] && [ -z "$FROM" ]; then
        required="$required CERT_DIR LDAP_CA_FILE LDAP_BIND_PW_FILE"
    fi
    for key in $required; do
        if [ -z "${!key}" ] && [ -t 0 ]; then
            IFS= read -r -p "請輸入 $key：" value || exit 2
            printf -v "$key" '%s' "$value"
        fi
        [ -n "${!key}" ] || missing="$missing $key"
    done
    [ -z "$missing" ] || nas_error "缺少必填設定$missing" 2
    valid_ip "$CLIENT_IP" || nas_error "CLIENT_IP 要填路由器來源 IPv4 位址" 2
    valid_host "$LDAP_HOST" && valid_host "$SYSLOG_HOST" || nas_error "LDAP_HOST 或 SYSLOG_HOST 格式錯誤" 2
    case "$(printf %s "$SYSLOG_HOST" | tr A-Z a-z)" in
        127.*|0.0.0.0|localhost|localhost.*) nas_error "SYSLOG_HOST 請填區網位址" 2 ;;
    esac
    [[ "$SYSLOG_PORT" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$SYSLOG_PORT" -le 65535 ] || nas_error "SYSLOG_PORT 格式錯誤" 2
    [[ "$TZ" =~ ^[A-Za-z0-9][A-Za-z0-9/_+-]*$ ]] || nas_error "TZ 格式錯誤" 2
    [[ "$LDAP_BASE_DN" =~ ^[a-zA-Z]+=[a-zA-Z0-9_.-]+(,[a-zA-Z]+=[a-zA-Z0-9_.-]+)*$ ]] || nas_error "LDAP_BASE_DN 格式錯誤" 2
    for key in LDAP_BIND_USER WIFI_GROUP; do
        [[ "${!key}" =~ ^[a-zA-Z0-9_.-]+$ ]] || nas_error "$key 格式錯誤" 2
    done
    case "$MAC_MODE" in ''|report|enforce) ;; *) nas_error "MAC_MODE 只接受 enforce 或 report" 2 ;; esac
    {
        printf 'services:\n  radius:\n    environment:\n'
        for key in $SETTINGS; do printf '      %s: "%s"\n' "$key" "${!key}"; done
    } > "$WORK/compose.site.yaml"
}

cert_pair() {
    local d="$1/certs" pub key
    openssl verify -purpose sslserver -trusted "$d/ca.pem" "$d/server.pem" >/dev/null 2>&1 &&
        pub="$(openssl x509 -in "$d/server.pem" -noout -pubkey 2>/dev/null)" &&
        key="$(openssl pkey -in "$d/server.key" -passin pass: -pubout 2>/dev/null)" &&
        [ -n "$pub" ] && [ "$key" = "$pub" ]
}

password_ok() {
    awk 'NR==1 {sub(/^\357\273\277/,""); sub(/\r$/,""); ok=length($0) && !index($0,"\r")} END {exit !(NR==1 && ok)}' < "$1"
}

copy_input() {
    local src="$1" name="$2"
    [ -f "$src" ] && [ ! -L "$src" ] && [ "${src##*/}" != ca.key ] &&
        cat < "$src" > "$INPUT/$name" || nas_error "無法讀取 $name" 2
    if [[ "$name" == secrets/* ]]; then
        password_ok "$INPUT/$name" || nas_error "$name 要有一行密碼" 2
    fi
    awk -v name="$name" '/BEGIN .*PRIVATE KEY/ {keys++}
        END {exit (keys+0 != (name=="certs/server.key" ? 1 : 0))}' "$INPUT/$name" ||
        nas_error "$name 的私鑰數量不正確" 2
}

prepare_input() {
    local name
    mkdir -p "$INPUT/certs" "$INPUT/secrets"
    if [ -n "$FROM" ]; then
        for name in $SITES; do
            if [ "$name" = wifi-mode.conf ] && [ ! -e "$FROM/$name" ] && [ ! -L "$FROM/$name" ]; then continue; fi
            copy_input "$FROM/$name" "$name"
        done
    else
        copy_input "$LDAP_CA_FILE" certs/ldap-ca.pem
        copy_input "$LDAP_BIND_PW_FILE" secrets/ldap_bind_pw
        if [ -n "$RADIUS_SECRET_FILE" ]; then copy_input "$RADIUS_SECRET_FILE" secrets/radius_secret; fi
        if [ -n "$MAC_CSV" ]; then copy_input "$MAC_CSV" wifi-macs.csv; fi
        if [ -n "$MAC_MODE" ]; then printf 'WIFI_MAC_MODE=%s\n' "$MAC_MODE" > "$INPUT/wifi-mode.conf"; fi
        if [ ! -e "$CERT_DIR/ca.pem" ]; then
            for name in ca.pem ca.key server.key server.pem; do
                [ ! -e "$CERT_DIR/$name" ] && [ ! -L "$CERT_DIR/$name" ] || nas_error "憑證不完整，請找回原本的 CA" 2
            done
            if [ -n "$NAS" ] || [ "$ACTION" = plan ] || [ "${NAS_PREFLIGHT:-0}" = 1 ]; then return 0; fi
            nas_error "請先備好 CERT_DIR 的 Wi-Fi 憑證" 2
        fi
        for name in $CERTS; do copy_input "$CERT_DIR/${name#*/}" "$name"; done
    fi
    cert_pair "$INPUT" || nas_error "Wi-Fi 憑證過期、簽發者不符或私鑰不配對" 2
}

make_certs() {
    local INPUT="$1/input" name
    bash "$MODULE/make-certs.sh" --out "$CERT_DIR" || nas_error "產生憑證失敗"
    for name in $CERTS; do copy_input "$CERT_DIR/${name#*/}" "$name"; done
    cert_pair "$INPUT" || nas_error "新憑證或私鑰無效" 2
    : > "$1/radius/.new-ca"
}

copy_programs() {
    local name
    mkdir -p "$1"/{mods,sites,policy}
    for name in $PROGRAMS; do cp "$MODULE/conf/$name" "$1/$name"; done
}

remote_radius() {
    local bundle="$WORK/send" dest="$WORK/send/radius" key
    copy_programs "$dest/conf"
    cp "$MODULE"/{deploy.sh,compose.yaml,images.lock} "$dest/"
    set -- "$ACTION" -y
    if [ -n "$INSTANCE" ]; then set -- "$@" --instance "$INSTANCE" --port "$PORT"; fi
    if [ -f "$WORK/compose.site.yaml" ]; then
        for key in $SETTINGS; do printf '%s=%s\n' "$key" "${!key}"; done > "$bundle/site"
        set -- "$@" --conf site
    fi
    if [ -d "$INPUT" ]; then
        if [ -n "$FROM" ]; then
            set -- "$@" --from input
        else
            {
                echo CERT_DIR=input/certs
                echo LDAP_CA_FILE=input/certs/ldap-ca.pem
                echo LDAP_BIND_PW_FILE=input/secrets/ldap_bind_pw
                if [ -f "$INPUT/secrets/radius_secret" ]; then echo RADIUS_SECRET_FILE=input/secrets/radius_secret; fi
                if [ -f "$INPUT/wifi-macs.csv" ]; then echo MAC_CSV=input/wifi-macs.csv; fi
                echo "MAC_MODE=$MAC_MODE"
            } >> "$bundle/site"
        fi
        mv "$INPUT" "$bundle/input"
    fi
    if [ "$REPLACE" = 1 ]; then set -- "$@" --replace; fi
    if [ "$ACTION" = here ] && [ ! -f "$bundle/input/certs/ca.pem" ]; then set -- --prepare make_certs "$@"; fi
    nas_remote "$bundle" radius/deploy.sh "$MODULE/images.lock" "$@"
}

owner() { nas_owner --strict "$PROJECT"; }

qts_off() {
    local enabled file=/etc/config/radius_global.conf
    [ -e "$file" ] || return 0
    enabled="$(getcfg Global Enable -u -d FALSE -f "$file" 2>/dev/null)" || return 1
    [ "$enabled" = FALSE ]
}

instance_port() {
    local file="${1:-$DIR}/sites/default"
    [ -f "$file" ] && [ ! -L "$file" ] &&
        awk '$1=="listen" {listen=1} $1=="}" {listen=0}
            listen && $1=="port" && $3~/^[0-9]+$/ {print $3; found++}
            END {exit found!=1}' "$file"
}

ports_free() {
    local running="$WAS_RUNNING"
    if [ -n "$INSTANCE" ] && [ "$running" = 1 ] && [ "$(instance_port)" != "$PORT" ]; then running=0; fi
    netstat -lnu | awk -v running="$running" -v port="$PORT" -v instance="$INSTANCE" '
        /^udp/ && $4 ~ (":" port "$") {if(running && $4=="0.0.0.0:" port) running=0; else used=1}
        /^udp/ && instance=="" && $4 ~ /:1813$/ {used=1}
        END {exit used}
    '
}

listening() {
    netstat -lnu | awk -v port="$PORT" '$1=="udp" && $4=="0.0.0.0:" port {found=1} END {exit !found}'
}

ldap_tls() {
    local ca="$1/certs/ldap-ca.pem" host="$2"
    valid_host "$host" || return 1
    if valid_ip "$host"; then set -- -verify_ip "$host"; else set -- -verify_hostname "$host" -servername "$host"; fi
    openssl s_client -connect "$host:636" -CAfile "$ca" -verify_return_error "$@" </dev/null > "$WORK/ldap.pem" 2>/dev/null &&
        openssl x509 -in "$WORK/ldap.pem" -noout >/dev/null 2>&1
}

expires_ok() {
    openssl x509 -in "$1" -noout -checkend 2592000 >/dev/null 2>&1
}

safe_dir() {
    [ ! -L "$1" ] && { [ ! -e "$1" ] || { [ -d "$1" ] && [ -O "$1" ] && [ -x "$1" ]; }; } ||
        nas_error "$1 必須是部署帳號擁有的實體資料夾"
}

dir_ok() { [ -d "$1" ] && [ ! -L "$1" ] && [ -O "$1" ] && [ "$(stat -c %a "$1")" = 700 ]; }
file_ok() { [ -f "$1" ] && [ -O "$1" ] && nas_mode "$1" 600; }

secure_dir() {
    safe_dir "$1"
    if [ ! -d "$1" ]; then mkdir "$1" && nas_chmod "$1" 700; fi
    if ! dir_ok "$1"; then chmod 700 "$1" && chmod ug-s,-t "$1"; fi
    dir_ok "$1" || nas_error "無法限制 $1 的存取權限"
}

ready() {
    local since i
    nas_stable "$1" || return 1
    if [ "$STARTED" = 0 ]; then
        listening
        return
    fi
    since="$(nas_inspect "$1" '{{.State.StartedAt}}')" || return 1
    for ((i=0; i<15; i++)); do
        if "$DOCKER" logs --since "$since" "$1" 2>&1 | grep -F 'Ready to process requests' >/dev/null; then
            if [ -n "$INSTANCE" ]; then listening || return 1; fi
            [ "$(nas_inspect "$1" '{{.State.Status}} {{.State.StartedAt}}')" = "running $since" ]
            return
        fi
        sleep 1
    done
    return 1
}

environment_ok() {
    local key
    nas_inspect "$PROJECT" '{{range .Config.Env}}{{println .}}{{end}}' > "$WORK/env" || return 1
    for key in $SETTINGS; do
        grep -Fx "$key=${!key}" "$WORK/env" >/dev/null || return 1
    done
}

read_site() {
    local key value
    for key in $SETTINGS; do
        value="$(awk -v k="$key:" '$1==k {gsub(/"/,"",$2);print $2}' "$OVERRIDE")" || return 1
        [ -n "$value" ] || return 1
        printf -v "$key" '%s' "$value"
    done
}

radius_check() {
    local name safe=1
    nas_check "容器歸屬" owner
    if [ -z "$INSTANCE" ]; then nas_check "QTS 內建 RADIUS 已關閉" qts_off; fi
    nas_check "部署完成" test ! -e "$PENDING"
    nas_check "容器 Image ID" test "$(nas_inspect "$PROJECT" '{{.Image}}' || true)" = "${LOCK_IDS[0]}"
    nas_check "容器穩定且已就緒" ready "$PROJECT"
    nas_check "容器重啟次數為零" test "$(nas_inspect "$PROJECT" '{{.RestartCount}}' || true)" = 0
    nas_check "$DIR 權限 700" dir_ok "$DIR"
    if [ -L "$DIR" ]; then exit 1; fi
    for name in $DIRS; do
        nas_check "$name 權限 700" dir_ok "$DIR/$name"
        if [ -L "$DIR/$name" ] || [ ! -d "$DIR/$name" ]; then safe=0; fi
    done
    [ "$safe" = 1 ] || exit 1
    for name in compose.yaml compose.site.yaml $PROGRAMS $SITES; do
        nas_check "$name 權限 600" file_ok "$DIR/$name"
        if [ -L "$DIR/$name" ] || [ ! -f "$DIR/$name" ]; then safe=0; fi
    done
    [ "$safe" = 1 ] || exit 1
    nas_check "compose.yaml 內容" cmp -s "$DIR/compose.yaml" "$COMPOSE_SOURCE"
    for name in $PROGRAMS; do nas_check "$name 內容" cmp -s "$DIR/$name" "$CONF_SOURCE/$name"; done
    if [ -n "$CONF" ]; then
        nas_check "compose.site.yaml 內容" cmp -s "$OVERRIDE" "$WORK/compose.site.yaml"
    else
        nas_check "讀取站點設定" read_site
    fi
    nas_check "容器環境值" environment_ok
    for name in ldap_bind_pw radius_secret; do nas_check "$name 格式" password_ok "$DIR/secrets/$name"; done
    nas_check "Wi-Fi 憑證簽發者與私鑰" cert_pair "$DIR"
    for name in ca.pem server.pem ldap-ca.pem; do nas_check "$name 有效期超過 30 天" expires_ok "$DIR/certs/$name"; done
    nas_check "LDAP 連線及憑證" ldap_tls "$DIR" "$LDAP_HOST"
    nas_check "LDAP 伺服器憑證有效期超過 30 天" expires_ok "$WORK/ldap.pem"
    exit "$FAILED"
}

first_deploy() {
    local name
    [ -z "$OLD_ID" ] || return 1
    for name in compose.yaml $SITES; do
        [ ! -e "$DIR/$name" ] && [ ! -L "$DIR/$name" ] || return 1
    done
}

plan_site() {
    local name="$1" src="$INPUT/$1"
    nas_safe_file "$DIR/$name"
    if [ ! -f "$src" ]; then
        if [ -f "$DIR/$name" ]; then
            src="$DIR/$name"
        else
            src="$WORK/${name##*/}"
            case "$name" in
                wifi-mode.conf) echo WIFI_MAC_MODE=enforce > "$src" ;;
                wifi-macs.csv) echo 'MAC,名稱,使用者,類別' > "$src" ;;
                secrets/radius_secret)
                    { [ -f "$PENDING" ] && grep -Fxq "$name site missing" "$OLD/files"; } ||
                        first_deploy ||
                        nas_error "曾部署過，請提供原本的 RADIUS_SECRET_FILE" 2
                    echo "產生 $DIR/$name，路由器要填同一組密碼"
                    if [ "$ACTION" = plan ] || [ "${NAS_PREFLIGHT:-0}" = 1 ]; then return 0; fi
                    if [ ! -s "$src" ]; then openssl rand -base64 24 > "$src"; fi ;;
                certs/*)
                    echo "在管理電腦建立 $name"
                    return ;;
                *) nas_error "缺少 $name" 2 ;;
            esac
        fi
    fi
    nas_plan_file site "$src" "$name" 600
}

preflight() {
    local name ports="$PORT"
    if [ -z "$INSTANCE" ]; then ports="$ports、1813"; fi
    nas_plan_dir 700 "${DIR%/*}" dir_ok
    safe_dir "$OLD"
    for name in $DIRS; do
        safe_dir "$DIR/$name"
        if ! dir_ok "$DIR/$name"; then echo "建立或修正 $name 權限"; CHANGED=1; fi
    done
    if [ -e "$DIR/.wifi-macs.lock" ] || [ -e "$DIR/.wifi-macs.pending" ]; then nas_error "請先完成白名單變更"; fi
    WAS_RUNNING=0 OLD_REF=""
    OLD_ID="$(nas_inspect "$PROJECT" '{{.Image}}' || true)"
    if [ -n "$OLD_ID" ]; then
        OLD_REF="$(nas_inspect "$PROJECT" '{{.Config.Image}}')"
        if [ "$(nas_inspect "$PROJECT" '{{.State.Status}}')" = running ]; then WAS_RUNNING=1; fi
    fi
    if [ ! -f "$INPUT/certs/ca.pem" ] || [ -f "$MODULE/.new-ca" ]; then
        first_deploy || nas_error "曾部署過，請提供原本的 Wi-Fi 憑證" 2
    fi
    if [ -z "$INSTANCE" ] && ! qts_off; then
        echo "無法確認 QTS 內建 RADIUS 已關閉，請檢查設定與讀取權限" >&2
        [ "$ACTION" = plan ] || exit 1
    fi
    if ! ports_free; then
        echo "請確認 UDP $ports 沒有被其他程式占用" >&2
        [ "$ACTION" = plan ] || exit 1
    fi
    nas_plan_file program "$COMPOSE_SOURCE" compose.yaml 600
    nas_plan_file program "$WORK/compose.site.yaml" compose.site.yaml 600
    for name in $PROGRAMS; do nas_plan_file program "$CONF_SOURCE/$name" "$name" 600; done
    for name in $SITES; do plan_site "$name"; done
    for name in ldap_bind_pw radius_secret; do
        if [ -f "$WORK/new/secrets/$name" ]; then
            password_ok "$WORK/new/secrets/$name" || nas_error "$name 必須是一行密碼" 2
        fi
    done
    if [ -f "$WORK/new/certs/server.pem" ]; then
        cert_pair "$WORK/new" || nas_error "部署後的 Wi-Fi 憑證或私鑰無效" 2
    fi
    ldap_tls "$WORK/new" "$LDAP_HOST" || nas_error "LDAP 連線失敗或伺服器憑證驗證失敗"
    "$DOCKER" compose -p "$PROJECT" -f "$WORK/new/compose.yaml" -f "$WORK/new/compose.site.yaml" config -q >/dev/null 2>&1 ||
        nas_error "Compose 設定驗證失敗" 2
    if [ "$WAS_RUNNING" = 0 ]; then echo "建立或啟動 $PROJECT"
    elif [ "$CHANGED" = 1 ] || [ "$OLD_ID" != "${LOCK_IDS[0]}" ]; then echo "重建 $PROJECT"
    else echo "保留執行中的 $PROJECT"; fi
}

trial() {
    local key
    set -- run --rm --pull never --network none --cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE \
        --cap-add SETGID --cap-add SETUID --security-opt no-new-privileges:true \
        -v "$WORK/new:/opt/wifi:ro" --tmpfs /run/wifi-radius:mode=0770,uid=0,gid=101
    for key in $SETTINGS; do set -- "$@" -e "$key=${!key}"; done
    "$DOCKER" "$@" --entrypoint sh "${LOCK_IDS[0]}" /opt/wifi/start.sh -C >/dev/null 2>&1 ||
        nas_error "隔離驗證失敗，請檢查白名單、時區及 FreeRADIUS 設定，保留原服務" 2
}

failure_logs() {
    local file
    set -- "$WORK/new/secrets/ldap_bind_pw" "$WORK/new/secrets/radius_secret"
    for file in "$OLD/secrets/ldap_bind_pw" "$OLD/secrets/radius_secret"; do
        if [ -f "$file" ] && [ ! -L "$file" ]; then set -- "$@" "$file"; fi
    done
    "$DOCKER" logs --tail 20 "$PROJECT" 2>&1 | awk '
        FILENAME!="-" {
            sub(/^\357\273\277/,""); sub(/\r$/,"")
            if(length($0)) secrets[++n]=$0
            next
        }
        {
            for(i=1;i<=n;i++) if(index($0,secrets[i])) {print "（已隱藏密碼）"; next}
            print substr($0,1,300)
        }
    ' "$@" - >&2 || true
}

verify_service() {
    ready "$PROJECT" && [ "$(nas_inspect "$PROJECT" '{{.Image}}')" = "$1" ] &&
        environment_ok && cert_pair "$DIR" && ldap_tls "$DIR" "$LDAP_HOST"
}

rollback() {
    if [ "$WAS_RUNNING" = 0 ]; then
        echo "啟動失敗，保留 $DIR 供重跑" >&2 || true
        if [ "$STARTED" = 1 ]; then nas_compose down || return 1; fi
        return 0
    fi
    echo "部署失敗，還原原本的檔案與服務" >&2 || true
    nas_restore 600 && read_site || return 1
    if [ -n "$INSTANCE" ]; then PORT="$(instance_port)" || return 1; fi
    if [ "$("$DOCKER" image inspect -f '{{.Id}}' "$OLD_REF" 2>/dev/null)" != "$OLD_ID" ]; then
        "$DOCKER" tag "$OLD_ID" "$OLD_REF" || return 1
    fi
    CHANGED=1
    STARTED=1
    nas_up && verify_service "$OLD_ID" && nas_finish
}

cleanup() {
    local rc=$?
    trap '' HUP INT TERM PIPE
    trap - EXIT
    set +e
    if [ "$TRANSACTION" = 1 ]; then
        rc=1
        if [ "$STARTED" = 1 ]; then failure_logs; fi
        rollback || echo "還原失敗，請保留 $OLD 和 $PENDING 並檢查容器狀態" >&2
    fi
    nas_release
    rm -rf "$WORK"
    if [ "$ACTION" = here ] && [ -z "$NAS" ] && [ "${NAS_PREFLIGHT:-0}" != 1 ]; then echo "here 耗時 $SECONDS 秒"; fi
    exit "$rc"
}

if [ "$ACTION" = remove ] && [ "$YES" = 0 ]; then
    [ -t 0 ] || nas_error "非互動移除需要 -y"
    read -r -p "移除後無法驗證新的 Wi-Fi 連線，確定移除 $PROJECT？[y/N] " answer || exit 1
    case "$answer" in y|Y|yes) ;; *) exit 1 ;; esac
fi
[ -z "$CONF" ] || read_conf
TRANSACTION=0 STARTED=0 DEPLOY_LOCK=""
WORK="$(mktemp -d)"
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
INPUT="$WORK/input"
if [ "$ACTION" = here ] || [ "$ACTION" = plan ] || { [ "$ACTION" = check ] && [ -n "$CONF" ]; }; then
    require_settings
fi
COMPOSE_SOURCE="$MODULE/compose.yaml"
nas_lock "$MODULE/images.lock"
[ "${#LOCK_REFS[@]}" = 1 ] && [ "$(awk '$1=="image:" {print $2}' "$COMPOSE_SOURCE")" = "${LOCK_REFS[0]}" ] ||
    nas_error "compose.yaml 與 images.lock 不一致" 2
if [ "$ACTION" = here ] || [ "$ACTION" = plan ]; then prepare_input; fi
if [ -n "$NAS" ]; then remote_radius; exit 0; fi

CONF_SOURCE="$MODULE/conf"
if [ -n "$INSTANCE" ]; then
    nas_instance_compose "$COMPOSE_SOURCE" "$INSTANCE" /share/Container/wifi-radius 0.5 256m > "$WORK/compose.yaml"
    COMPOSE_SOURCE="$WORK/compose.yaml"
    CONF_SOURCE="$WORK/conf"
    copy_programs "$CONF_SOURCE"
    sed "/^[[:space:]]*listen[[:space:]]*{/,/^[[:space:]]*}/s/port = 1812$/port = $PORT/" \
        "$MODULE/conf/sites/default" > "$CONF_SOURCE/sites/default"
    [ "$(instance_port "$CONF_SOURCE")" = "$PORT" ] || nas_error "無法設定實例監聽埠" 2
fi

nas_share Container || nas_error "NG  Container 共用資料夾"
nas_docker
if [ "$ACTION" = check ]; then radius_check; fi
owner || nas_error "無法確認 $PROJECT 容器歸屬"
if [ "$ACTION" = remove ]; then
    safe_dir "$DIR"
    nas_safe_file "$DIR/compose.yaml"
    nas_safe_file "$OVERRIDE"
    nas_acquire
    owner || exit 1
    if [ ! -f "$OVERRIDE" ]; then OVERRIDE=""; fi
    nas_compose down --remove-orphans || exit 1
    nas_finish
    echo "保留名單、密碼、憑證、設定和備份於 $DIR"
    exit 0
fi

preflight
if [ "$ACTION" = plan ] || [ "${NAS_PREFLIGHT:-0}" = 1 ]; then nas_images; exit 0; fi
nas_acquire
owner || exit 1
preflight >/dev/null
nas_images
if [ "$CHANGED" = 0 ] && [ "$WAS_RUNNING" = 1 ] && [ "$OLD_ID" = "${LOCK_IDS[0]}" ]; then
    verify_service "$OLD_ID" || { failure_logs; nas_error "服務驗證失敗"; }
    echo "$PROJECT 已在執行，無需更新"
    exit 0
fi
trial
secure_dir "$DIR"
for name in $DIRS; do secure_dir "$DIR/$name"; done
: > "$WORK/recovery"
nas_install prepared || nas_error "安裝檔案或建立快照失敗"
for name in compose.yaml compose.site.yaml $PROGRAMS $SITES; do
    file_ok "$DIR/$name" || nas_error "$name 安裝權限錯誤"
done
STARTED=1
nas_up && verify_service "${LOCK_IDS[0]}" || nas_error "$PROJECT 啟動或驗證失敗"
TRANSACTION=0
nas_finish
echo "$PROJECT 部署完成，請用實際裝置連線確認"
