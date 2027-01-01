#!/usr/bin/env bash
set -euo pipefail
set -f
umask 077
export LC_ALL=C
MODULE="$(cd "$(dirname "$0")" && pwd)"
. "$MODULE/../tools/nas-deploy.sh"

INSTANCE="" PORT=""
OVERRIDE=""
DEPLOY_LOCK=""
SITES=(Corefile lab.hosts reverse.db)
ACTION="${1:-}"
if [ "$ACTION" = here ]; then trap '' PIPE; fi
NAS="" CONF="" FROM="" REPLACE=0 YES=0 FAILED=0
NAS_IP="" DOMAIN="" SUBNET="" UPSTREAM="" CORP_DOMAIN="" CORP_DNS=""
NAS_NAME="" HOSTS_FILE="" EXTERNAL_NAME=""
KEYS="NAS_IP DOMAIN SUBNET UPSTREAM NAS_NAME CORP_DOMAIN CORP_DNS HOSTS_FILE EXTERNAL_NAME"

usage() {
    echo "用法：bash dns/deploy.sh plan|here|check|remove [--nas <SSH 目標>] [--conf <設定檔> | --from <備份資料夾>] [--instance NAME --port N] [--replace] [-y]"
}

case "$ACTION" in
    plan|here|check|remove) shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac
while [ "$#" -gt 0 ]; do
    case "$1" in
        --nas|--conf|--from|--external-name|--instance|--port)
            [ -n "${2:-}" ] && [[ "$2" != -* ]] || nas_error "$1 缺少值" 2
            case "$1" in
                --nas) NAS="$2" ;;
                --conf) CONF="$2" ;;
                --from) FROM="$2" ;;
                --external-name) EXTERNAL_NAME="$2" ;;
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
else
    PORT=53
fi
PROJECT="dns${INSTANCE:+-$INSTANCE}"
DIR="/share/Container/$PROJECT"
PENDING="$DIR/.deploy-pending"
OLD="$DIR/.deploy-old"
[ -z "$FROM" ] || [ -z "$CONF" ] || nas_error "--from 與 --conf 只能選一個" 2

read_conf() {
    local n=0 key value line seen=""
    [ -f "$CONF" ] && [ -r "$CONF" ] || nas_error "無法讀取設定檔" 2
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n+1))
        line="${line%$'\r'}"
        case "$line" in ''|'#'*) continue ;; esac
        key="${line%%=*}"
        value="${line#*=}"
        [[ "$line" == *=* && "$key" =~ ^[A-Z_]+$ && " $KEYS " == *" $key "* && " $seen " != *" $key "* ]] ||
            nas_error "設定檔第 $n 行格式錯誤、鍵不認得或重複" 2
        [[ "$value" != *[!a-zA-Z0-9_./\ -]* ]] || nas_error "第 $n 行 $key 有不合法字元" 2
        printf -v "$key" '%s' "$value"
        seen="$seen $key"
    done < "$CONF"
}

require_settings() {
    local key missing="" value
    for key in NAS_IP DOMAIN SUBNET UPSTREAM; do
        [ -z "${!key}" ] || continue
        if [ -t 0 ]; then
            read -r -p "請輸入 $key：" value || exit 2
            printf -v "$key" '%s' "$value"
        fi
        [ -n "${!key}" ] || missing="$missing $key"
    done
    [ -z "$missing" ] || nas_error "缺少必填設定$missing" 2
}

valid_name() {
    [[ "$1" =~ ^[a-zA-Z0-9.-]+$ ]] && awk -v s="$1" 'BEGIN {
        n=split(s,a,".")
        if(length(s)>253) exit 1
        for(i=1;i<=n;i++) if(!length(a[i]) || length(a[i])>63 || a[i]~/^-|-$/) exit 1
    }'
}

valid_ip() {
    [[ "$1" =~ ^[0-9.]+$ ]] && awk -v s="$1" 'BEGIN {
        if(split(s,a,".")!=4) exit 1
        for(i=1;i<=4;i++) if(a[i]!~/^(0|[1-9][0-9]?[0-9]?)$/ || a[i]+0>255) exit 1
    }'
}

generate() {
    local net zone
    NAS_NAME="${NAS_NAME:-nas}"
    valid_ip "$NAS_IP" || nas_error "NAS_IP 要填 IPv4 位址" 2
    net="${SUBNET%/24}"
    if [[ "$SUBNET" != *.0/24 ]] || ! valid_ip "$net"; then nas_error "SUBNET 只接受 /24 網段" 2; fi
    [ "${NAS_IP%.*}" = "${net%.*}" ] || nas_error "NAS_IP 不在 SUBNET 內" 2
    if ! valid_name "$NAS_NAME.$DOMAIN" || [[ "$NAS_NAME" == *.* ]]; then nas_error "DOMAIN 或 NAS_NAME 格式錯誤" 2; fi
    if [ -n "$CORP_DOMAIN$CORP_DNS" ]; then
        valid_name "$CORP_DOMAIN" && [ -n "$CORP_DNS" ] && [ "$CORP_DOMAIN" != "$DOMAIN" ] ||
            nas_error "CORP_DOMAIN 和 CORP_DNS 要一起填，公司網域要和 DOMAIN 不同" 2
    fi
    [[ "$UPSTREAM$CORP_DNS" != *[!0-9.\ ]* ]] || nas_error "上游要填 IPv4 位址" 2
    zone="$(awk -F. '{print $3"."$2"."$1".in-addr.arpa"}' <<<"$net")"
    awk -v ip="$NAS_IP" -v domain="$DOMAIN" -v zone="$zone" -v up="$UPSTREAM" \
        -v corp="$CORP_DOMAIN" -v dns="$CORP_DNS" '
        $1=="corp.example" {company=1}
        company && !corp {if($1=="}") company=0; next}
        $1=="bind" {$0="    bind "ip}
        $1=="forward" {$0="    forward . "(company ? dns : up) ($NF=="{" ? " {" : "")}
        $1=="}" {company=0}
        $1=="lab.internal" {$0=domain" "zone" {"}
        $1=="file" {sub(/2\.0\.192\.in-addr\.arpa/,zone)}
        $1=="corp.example" {$0=corp" {"}
        {print}
    ' "$MODULE/Corefile.example" > "$INPUT/Corefile"
    awk -v name="$NAS_NAME" -v domain="$DOMAIN" -v zone="$zone" '
        {sub(/2\.0\.192\.in-addr\.arpa/,zone); sub(/nas\.lab\.internal/,name"."domain); sub(/hostmaster\.lab\.internal/,"hostmaster."domain); print}
    ' "$MODULE/reverse.db.example" > "$INPUT/reverse.db"
    if [ -n "$HOSTS_FILE" ]; then
        if [ ! -f "$HOSTS_FILE" ] || ! cat < "$HOSTS_FILE" > "$INPUT/lab.hosts"; then nas_error "無法讀取 HOSTS_FILE" 2; fi
    else
        echo "$NAS_IP $NAS_NAME.$DOMAIN" > "$INPUT/lab.hosts"
    fi
}

dns_config() {
    local dir="$1" info zone origin upstream ip
    if [ -n "$INSTANCE" ] && ! awk '
        {sub(/#.*/,""); sub(/\r$/,"")}
        !NF {next}
        !depth && /:/ {exit 1}
        $1 ~ /^(health|ready|prometheus|pprof)$/ {exit 1}
        {if($NF=="{") depth++; if($1=="}") depth--}
    ' "$dir/Corefile"; then
        nas_error "測試實例的 Corefile 不可自帶埠號，也不可啟用 health、ready、prometheus、pprof" 2
    fi
    info="$(awk -v external="$EXTERNAL_NAME" '
        function internal(s, suffix) {
            sub(/\.$/,"",s)
            suffix="." tolower(s)
            return substr("." tolower(external),length(external)+2-length(suffix))==suffix
        }
        {sub(/#.*/,""); sub(/\r$/,"")}
        !NF {next}
        !depth {
            if($NF!="{") exit 1
            if(NF==3 && $2~/\.in-addr\.arpa$/) {domain=$1; zone=$2; labs++}
            else if($1==".") root++
            else if(NF!=2) exit 1
            if($1!="." && internal($1)) inside=1
            blocks++; binds=0
        }
        $1=="bind" {
            if(depth!=1 || NF!=2 || (ip && ip!=$2)) exit 1
            ip=$2; binds++
        }
        $1=="file" && $2=="/etc/coredns/reverse.db" {db=$3}
        $1=="forward" {
            end=NF-($NF=="{")
            if(end<3 || $2!=".") exit 1
            for(i=3;i<=end;i++) up=up" "$i
            forwards++
        }
        {if($NF=="{") depth++; if($1=="}") {depth--; if(depth==0 && binds!=1) exit 1}}
        END {
            if(depth || labs!=1 || root!=1 || blocks<2 || blocks>3 || forwards!=blocks-1 || zone!=db) exit 1
            if(inside) print "internal"; else print ip,domain,zone,up
        }
    ' "$dir/Corefile")" || { echo "Corefile 的 bind、forward 或反查區域不一致" >&2; return 2; }
    if [ "$info" = internal ]; then
        echo "EXTERNAL_NAME 必須在實驗室與公司網域以外" >&2
        if [ "$ACTION" = check ]; then exit 2; fi
        return 2
    fi
    read -r BIND LAB zone upstream <<<"$info"
    if ! valid_ip "$BIND" || ! valid_name "$LAB"; then echo "bind 或網域格式錯誤" >&2; return 2; fi
    origin="$(awk '$1=="$ORIGIN" {sub(/\.$/,"",$2);print $2}' "$dir/reverse.db")" || return 2
    [ "$zone" = "$origin" ] || { echo "reverse.db 與 Corefile 反查區域不一致" >&2; return 2; }
    for ip in $upstream; do
        valid_ip "$ip" && [ "$ip" != "$BIND" ] && [[ "$ip" != 127.* ]] ||
            { echo "上游格式錯誤或指向 NAS 自己" >&2; return 2; }
    done
    UPSTREAMS="$upstream"
    info="$(awk '
        function valid(ip, a,i) {
            if(split(ip,a,".")!=4) return 0
            for(i=1;i<=4;i++) if(a[i]!~/^(0|[1-9][0-9]?[0-9]?)$/ || a[i]+0>255) return 0
            return 1
        }
        function host(s, a,i,n) {
            sub(/\.$/,"",s)
            n=split(s,a,".")
            if(!n || length(s)>253) return 0
            for(i=1;i<=n;i++) if(a[i]!~/^[a-zA-Z0-9_-]+$/ || a[i]~/^-|-$/ || length(a[i])>63) return 0
            return 1
        }
        {sub(/#.*/,""); sub(/\r$/,"")}
        NF {
            bad=NF<2 || !valid($1)
            for(i=2;i<=NF;i++) if(!host($i)) bad=1
            if(bad) {print "lab.hosts 第 "NR" 行格式錯誤"; failed=1}
            else if(!first) {sub(/\.$/,"",$2); first=$1" "$2}
        }
        END {if(!first || failed) exit 1; print first}
    ' "$dir/lab.hosts")" || {
        echo "${info:-lab.hosts 至少要有一筆有效紀錄}" >&2
        return 2
    }
    read -r FIRST_IP FIRST_NAME <<<"$info"
}

dns_interface() {
    local addresses ip
    addresses="$(ip addr | awk '$1=="inet" {split($2,a,"/");print a[1]}')" || return 1
    grep -Fx "$BIND" <<<"$addresses" >/dev/null || { echo "NAS 介面沒有 bind 位址" >&2; return 1; }
    for ip in $UPSTREAMS; do
        if grep -Fx "$ip" <<<"$addresses" >/dev/null; then echo "上游不能指向 NAS" >&2; return 2; fi
    done
}

dns_queries() {
    local server="@${1:-$BIND}" missing="deploy-$$-$RANDOM.$LAB"
    local opts=(+tries=1 +time=2 "$server" -p "${2:-$PORT}")
    nas_check "第一筆正查" forward_answer
    nas_check "第一筆反查" reverse_answer
    nas_check "不存在的名稱回 NXDOMAIN" missing_answer
    nas_check "上游 DNS 解析 $EXTERNAL_NAME" external_answer
}

forward_answer() { dig "${opts[@]}" +short "$FIRST_NAME" A | grep -Fx "$FIRST_IP" >/dev/null; }
reverse_answer() { dig "${opts[@]}" +short -x "$FIRST_IP" | grep -Fxi "$FIRST_NAME." >/dev/null; }
missing_answer() { dig "${opts[@]}" +noall +comments "$missing" | grep 'status: NXDOMAIN,' >/dev/null; }
external_answer() { dig "${opts[@]}" +short "$EXTERNAL_NAME" A | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' >/dev/null; }

running() { [ "$(nas_inspect "$PROJECT" '{{.State.Status}}')" = running ]; }
instance_port() { nas_inspect "$PROJECT" '{{index .Config.Cmd 1}}'; }
locked_image() { [ "$(nas_inspect "$PROJECT" '{{.Image}}')" = "${LOCK_IDS[0]}" ]; }

dns_check() {
    local name safe=1
    nas_check "容器執行中" running
    nas_check "容器 Image ID" locked_image
    nas_check "部署資料夾權限" nas_mode "$DIR" 755
    nas_check "部署完成" test ! -e "$PENDING"
    nas_check "compose.yaml 內容" compose_matches
    nas_check "compose.yaml 權限" nas_mode "$DIR/compose.yaml" 644
    for name in "${SITES[@]}"; do
        nas_check "$name 為一般檔案且其他人可讀，權限 644" site_readable "$DIR/$name"
        if [ -L "$DIR/$name" ] || [ ! -f "$DIR/$name" ]; then safe=0; fi
    done
    if [ "$safe" = 1 ] && dns_config "$DIR"; then
        echo "ok  DNS 設定"
        nas_check "bind 位址與上游" dns_interface
        dns_queries
    else
        echo "NG  DNS 設定"
        FAILED=1
    fi
    exit "$FAILED"
}

site_readable() { [ -f "$1" ] && nas_mode "$1" 644; }
compose_matches() { [ -f "$DIR/compose.yaml" ] && [ ! -L "$DIR/compose.yaml" ] && cmp -s "$COMPOSE_SOURCE" "$DIR/compose.yaml"; }

dns_trial() {
    local trial="$WORK/trial" port
    port="$(netstat -lnut | awk -v start="$((20000+RANDOM))" '
        {n=split($4,a,":"); used[a[n]]=1}
        END {for(i=start;i<65536;i++) if(!used[i]) {print i; exit}; exit 1}
    ')" || nas_error "找不到試跑用的 TCP、UDP 高埠"
    mkdir "$trial"
    awk '$1=="bind" {$0="    bind 127.0.0.1"} {print}' "$WORK/new/Corefile" > "$trial/Corefile"
    cp "$WORK/new/lab.hosts" "$WORK/new/reverse.db" "$trial/"
    chmod 755 "$trial"
    chmod 644 "$trial"/{Corefile,lab.hosts,reverse.db}
    TRIAL="$("$DOCKER" run -d --pull never --network host --read-only --cap-drop ALL --cap-add NET_BIND_SERVICE \
        -v "$trial:/etc/coredns:ro" "${LOCK_IDS[0]}" -dns.port "$port" -conf /etc/coredns/Corefile)" || nas_error "無法試跑 CoreDNS"
    nas_stable "$TRIAL" || nas_error "CoreDNS 無法讀取新設定，保留原服務" 2
    dns_queries 127.0.0.1 "$port"
    nas_checks_ok || nas_error "試跑查詢失敗，保留原服務"
    "$DOCKER" rm -f "$TRIAL" >/dev/null
    TRIAL=""
}

rollback() {
    if [ "$WAS_RUNNING" = 0 ]; then
        echo "啟動失敗，保留 $DIR" >&2 || true
        if [ "$STARTED" = 1 ]; then nas_compose down || return 1; fi
        return 0
    fi
    echo "部署失敗，還原原本的檔案與服務" >&2 || true
    nas_restore || return 1
    if [ "$("$DOCKER" image inspect -f '{{.Id}}' "$OLD_REF" 2>/dev/null)" != "$OLD_ID" ]; then
        "$DOCKER" tag "$OLD_ID" "$OLD_REF" || return 1
    fi
    if [ "$(awk '$1=="image:" {print $2}' "$DIR/compose.yaml")" != "$OLD_REF" ]; then
        OVERRIDE="$WORK/restore.yaml"
        printf 'services:\n  dns:\n    image: %s\n' "$OLD_REF" > "$OVERRIDE" || return 1
    fi
    nas_up && nas_stable "$PROJECT" && [ "$(nas_inspect "$PROJECT" '{{.Image}}')" = "$OLD_ID" ] || return 1
    FAILED=0
    dns_config "$DIR" || return 1
    if [ -n "$INSTANCE" ]; then PORT="$(instance_port)" || return 1; fi
    dns_queries
    nas_checks_ok && nas_finish
}

cleanup() {
    local rc=$?
    trap '' HUP INT TERM PIPE
    trap - EXIT
    set +e
    if [ -n "$TRIAL" ]; then "$DOCKER" rm -f "$TRIAL" >/dev/null; fi
    if [ "$TRANSACTION" = 1 ]; then
        rc=1
        if [ "$STARTED" = 1 ]; then nas_logs "$PROJECT"; fi
        rollback || echo "還原失敗，請檢查 $DIR 和容器狀態" >&2
    fi
    nas_release
    rm -rf "$WORK"
    exit "$rc"
}

remote_dns() {
    local bundle="$WORK/send"
    mkdir -p "$bundle/dns"
    cp "$MODULE"/{deploy.sh,images.lock,compose.yaml} "$bundle/dns/"
    set -- "$ACTION" -y --external-name "$EXTERNAL_NAME"
    if [ -n "$INSTANCE" ]; then set -- "$@" --instance "$INSTANCE" --port "$PORT"; fi
    if [ -d "$INPUT" ]; then
        mv "$INPUT" "$bundle/input"
        set -- "$@" --from input
    fi
    if [ "$REPLACE" = 1 ]; then set -- "$@" --replace; fi
    nas_remote "$bundle" dns/deploy.sh "$MODULE/images.lock" "$@"
}

if [ "$ACTION" = remove ]; then
    if [ -z "$INSTANCE" ]; then echo "移除前請先把 DHCP 的 DNS 改回原本的位址，等用戶端更新後再移除。"; fi
    if [ "$YES" = 0 ]; then
        [ -t 0 ] || nas_error "非互動移除需要 -y"
        read -r -p "確定移除 $PROJECT？[y/N] " answer || exit 1
        case "$answer" in y|Y|yes) ;; *) exit 1 ;; esac
    fi
fi
[ -z "$CONF" ] || read_conf
if [ -z "$FROM" ] && { [ "$ACTION" = here ] || [ "$ACTION" = plan ]; }; then require_settings; fi
EXTERNAL_NAME="${EXTERNAL_NAME:-example.com}"
valid_name "$EXTERNAL_NAME" || nas_error "EXTERNAL_NAME 格式錯誤" 2
nas_lock "$MODULE/images.lock"

TRIAL="" OLD_ID="" OLD_REF="" WAS_RUNNING=0 STARTED=0 TRANSACTION=0
WORK="$(mktemp -d)"
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
COMPOSE_SOURCE="$MODULE/compose.yaml"
if [ -n "$INSTANCE" ]; then
    nas_instance_compose "$COMPOSE_SOURCE" "$INSTANCE" /share/Container/dns |
        sed "s/command: \\[/command: [\"-dns.port\", \"$PORT\", /" > "$WORK/compose.yaml"
    COMPOSE_SOURCE="$WORK/compose.yaml"
fi
[ "${#LOCK_REFS[@]}" = 1 ] && [ "$(awk '$1=="image:" {print $2}' "$COMPOSE_SOURCE")" = "${LOCK_REFS[0]}" ] ||
    nas_error "compose.yaml 與 images.lock 不一致" 2
INPUT="$WORK/input"
if [ "$ACTION" = plan ] || [ "$ACTION" = here ]; then
    mkdir "$INPUT"
    if [ -n "$FROM" ]; then
        for file in "${SITES[@]}"; do
            if [ ! -f "$FROM/$file" ] || ! cat < "$FROM/$file" > "$INPUT/$file"; then nas_error "無法讀取備份 $file" 2; fi
        done
    else
        generate
    fi
    dns_config "$INPUT"
fi
if [ -n "$NAS" ]; then remote_dns; exit 0; fi

nas_share Container || { echo "NG  Container 共用資料夾" >&2; exit 1; }
nas_docker
nas_owner "$PROJECT" || nas_error "無法確認 $PROJECT 屬於本專案"
if [ "$ACTION" = check ]; then dns_check; fi
if [ "$ACTION" = remove ]; then
    [ ! -L "$DIR" ] || nas_error "$DIR 是符號連結"
    nas_safe_file "$DIR/compose.yaml"
    nas_acquire
    nas_owner "$PROJECT" || exit 1
    nas_compose down || exit 1
    nas_finish || exit 1
    echo "保留設定檔、資料和備份於 $DIR"
    exit 0
fi

preflight() {
    nas_plan_dir 755
    nas_plan_file program "$COMPOSE_SOURCE" compose.yaml 644
    for file in "${SITES[@]}"; do nas_plan_file site "$INPUT/$file" "$file" 644; done
    dns_config "$WORK/new"
    dns_interface
    command -v dig >/dev/null || nas_error "找不到 dig"
    "$DOCKER" compose -p "$PROJECT" -f "$WORK/new/compose.yaml" config -q >/dev/null 2>&1 ||
        nas_error "Compose 設定驗證失敗" 2
    WAS_RUNNING=0
    OLD_ID="$(nas_inspect "$PROJECT" '{{.Image}}' || true)"
    OLD_REF=""
    if [ -n "$OLD_ID" ]; then OLD_REF="$(nas_inspect "$PROJECT" '{{.Config.Image}}')"; fi
    if running; then
        WAS_RUNNING=1
        [ -n "$OLD_ID" ] || nas_error "無法取得原容器的 Image ID"
        if [ "$CHANGED" = 1 ] || ! locked_image; then echo "需要重建 $PROJECT"; else echo "保留執行中的 $PROJECT"; fi
    else
        echo "建立或啟動 $PROJECT"
    fi
    if [ "$WAS_RUNNING" = 0 ] || { [ -n "$INSTANCE" ] && [ "$(instance_port)" != "$PORT" ]; }; then
        netstat -lnut | awk -v ip="$BIND" -v port="$PORT" '
            $4==ip":"port || $4=="0.0.0.0:"port || $4==":::"port || $4=="[::]:"port || $4=="*:"port {used=1}
            END {exit used}
        ' || nas_error "無法確認 $BIND 的 TCP、UDP $PORT 埠可用，請檢查是否被占用"
    fi
}

preflight
if [ "$ACTION" = plan ]; then nas_images; exit 0; fi
nas_acquire
nas_owner "$PROJECT" || exit 1
preflight >/dev/null
nas_images
if [ "${NAS_PREFLIGHT:-0}" = 1 ]; then exit 0; fi
if [ "$CHANGED" = 1 ] || [ "$WAS_RUNNING" = 0 ] || ! locked_image; then
    if [ "$WAS_RUNNING" = 1 ]; then dns_trial; fi
    nas_install || nas_error "無法安裝檔案"
fi
STARTED=1
if ! nas_up || ! nas_stable "$PROJECT" || ! locked_image; then nas_error "$PROJECT 啟動失敗或 Image ID 不符"; fi
dns_queries
nas_checks_ok || nas_error "DNS 查詢驗證失敗"
TRANSACTION=0
nas_finish
echo "$PROJECT 部署完成"
