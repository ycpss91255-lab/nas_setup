#!/usr/bin/env bash
set -euo pipefail

NAS="${NAS:-}"
SYSLOG_HOST="${SYSLOG_HOST:-}"
ROUTER_IP="${ROUTER_IP:-}"
PROJECT=log-forwarder
DEFAULT_DIR="/share/Container/$PROJECT"
INSTANCE="" PORT="" ROUTER_OPTION=""
SYSLOG_LOG=""
SSH="${SSH:-ssh} -o BatchMode=yes"
read -r -a SSH_CMD <<<"$SSH"

FILES=(compose.yaml fluent-bit.yaml docker-meta.lua)
YES=0
DRY_RUN=0

usage() {
    cat <<EOF
用法:[SSH="ssh <選項>"] $(basename "$0") [here|plan|check|remove] --nas <SSH 目標> [選項]

把 $PROJECT 的設定上傳到 NAS 的 ${REMOTE_DIR:-$DEFAULT_DIR},再用 Container Station 的 docker compose 啟動。
重複執行是安全的：檔案沒變、權限正確、上次部署有完成，就不重建容器。
  here             部署並確認 Syslog 收件，省略動作時使用
  plan             預覽部署，等同 here --dry-run
  check            唯讀檢查，不送測試紀錄
  remove           移除容器與程式檔，保留 state 和 .env，不需要 --syslog-host

  --nas <SSH 目標>  NAS 的 SSH 目標(可用 ~/.ssh/config 的名稱)
  --syslog-log <絕對路徑>  NAS 的 Syslog 紀錄檔，預設讀取 NAS 設定
  --syslog-host <IP>
                   紀錄送到哪：填 NAS 自己的區網 IP(也可用環境變數 SYSLOG_HOST)。
                   不能填 127.0.0.1 等本機位址:QNAP 的 Syslog 伺服器會丟掉本機送來的紀錄。
                   會寫進 NAS 上的 ${REMOTE_DIR:-$DEFAULT_DIR}/.env。
  --router-ip <IP> 也轉送路由器的 syslog(UDP 5514),只收這個來源 IP(也可用環境變數 ROUTER_IP)。
                   沒給就不轉送路由器;重跑時沒給會關掉路由器轉送。
  --instance NAME --port N  並存測試實例，只監聽 127.0.0.1 的 UDP N
  -y               不詢問，直接執行
  --dry-run        只列出要做的事，不改 NAS
EOF
}

ACTION=here
case "${1:-}" in
    here|check|remove) ACTION="$1"; shift ;;
    plan) DRY_RUN=1; shift ;;
esac
while [ $# -gt 0 ]; do
    case "$1" in
        --nas) [ $# -ge 2 ] || { usage >&2; exit 2; }; NAS="$2"; shift 2 ;;
        --syslog-log) [[ "${2:-}" =~ ^/[A-Za-z0-9._/-]+$ ]] || { echo "請指定紀錄檔的絕對路徑" >&2; exit 2; }; SYSLOG_LOG="$2"; shift 2 ;;
        --syslog-host) [ $# -ge 2 ] || { usage >&2; exit 2; }; SYSLOG_HOST="$2"; shift 2 ;;
        --router-ip) [ $# -ge 2 ] || { usage >&2; exit 2; }; ROUTER_IP="$2"; ROUTER_OPTION=yes; shift 2 ;;
        --instance|--port)
            [ -n "${2:-}" ] || { usage >&2; exit 2; }
            if [ "$1" = --instance ]; then INSTANCE="$2"; else PORT="$2"; fi
            shift 2 ;;
        -y|--yes) YES=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "不認得的參數:$1" >&2; usage >&2; exit 2 ;;
    esac
done
INCLUDE_PROJECTS="dns zabbix"
BUFFER_LIMIT=500M
if [ -n "$INSTANCE$PORT" ]; then
    export LC_ALL=C
    [ -n "$INSTANCE" ] && [ -n "$PORT" ] || { echo "--instance 與 --port 要一起給" >&2; exit 2; }
    [[ "$INSTANCE" =~ ^[a-z0-9][a-z0-9-]{0,19}$ ]] ||
        { echo "實例名稱須為 1 到 20 個小寫英文字母、數字或連字號，開頭不可為連字號" >&2; exit 2; }
    [[ "$PORT" =~ ^[1-9][0-9]{3,4}$ ]] && [ "$PORT" -ge 1024 ] && [ "$PORT" -le 65535 ] &&
        [ "$PORT" != 5514 ] && [ "$PORT" != 6514 ] ||
        { echo "--port 須為 1024 到 65535 的整數，且不可使用 5514 或 6514" >&2; exit 2; }
    [ -z "$ROUTER_OPTION$ROUTER_IP${REMOTE_DIR:-}" ] ||
        { echo "--instance 不可搭配 --router-ip、ROUTER_IP 或 REMOTE_DIR" >&2; exit 2; }
    PROJECT="$PROJECT-$INSTANCE"
    INCLUDE_PROJECTS="$PROJECT-source"
    BUFFER_LIMIT=50M
fi
REMOTE_DIR="${REMOTE_DIR:-/share/Container/$PROJECT}"
if [ -t 0 ]; then
    [ -n "$NAS" ] || read -r -p "NAS 的 SSH 目標：" NAS || exit 2
    [ "$ACTION" = remove ] || [ -n "$SYSLOG_HOST" ] || read -r -p "NAS 的區網 IP：" SYSLOG_HOST || exit 2
fi
if [ -z "$NAS" ] || { [ "$ACTION" != remove ] && [ -z "$SYSLOG_HOST" ]; }; then
    [ -n "$NAS" ] || echo "缺少 --nas，請填 NAS 的 SSH 目標" >&2
    [ "$ACTION" = remove ] || [ -n "$SYSLOG_HOST" ] || echo "缺少 --syslog-host，請填 NAS 的區網 IP" >&2
    exit 2
fi
[[ "$NAS" =~ ^[A-Za-z0-9_@.:-]+$ && "$NAS" != -* ]] || { usage >&2; exit 2; }

local_address() {
    local h n
    h="$(printf %s "$1" | tr '[:upper:]' '[:lower:]')"
    case "$h" in
        localhost | localhost.* | localhost6 | localhost6.* | ip6-localhost | ip6-loopback | 0.0.0.0 | 127.* | 0177.* | 00177.* | 0x7f.* | 0x07f.* | 0x007f.*) return 0 ;;
        *:*) [[ "$h" =~ ^[0:]*1?$ || "$h" =~ ^[0:]*ffff:(127\.|7f[0-9a-f]{2}:) ]]; return ;;
    esac
    if [[ "$h" =~ ^0x[0-9a-f]{1,8}$ ]]; then
        n=$((16#${h#0x}))
    elif [[ "$h" =~ ^0[0-7]{1,11}$ ]]; then
        n=$((8#$h))
    elif [[ "$h" =~ ^[0-9]{1,10}$ ]]; then
        n=$((10#$h))
    else
        return 1
    fi
    [ "$n" -eq 0 ] || [ $((n >> 24)) -eq 127 ]
}
case "$SYSLOG_HOST" in
    -* | *[!A-Za-z0-9.:-]*) echo "--syslog-host 只能有英數字、點、冒號、減號:$SYSLOG_HOST" >&2; exit 1 ;;
esac
case "$REMOTE_DIR" in
    */../*|*/..|*/./*|*/.|*//*|/share|/share/*/) echo "REMOTE_DIR 路徑不安全" >&2; exit 1 ;;
    /*) ;;
    *) echo "REMOTE_DIR 要是絕對路徑:$REMOTE_DIR" >&2; exit 1 ;;
esac
case "$REMOTE_DIR" in
    *[!A-Za-z0-9._/-]*) echo "REMOTE_DIR 只能有英數字、點、底線、斜線、減號:$REMOTE_DIR" >&2; exit 1 ;;
    */) echo "REMOTE_DIR 結尾不能有斜線:$REMOTE_DIR" >&2; exit 1 ;;
esac
case "$ROUTER_IP" in
    -* | *[!0-9.]*) echo "--router-ip 只能是 IPv4 位址:$ROUTER_IP" >&2; exit 1 ;;
esac
if local_address "$SYSLOG_HOST"; then
    echo "SYSLOG_HOST 不能是本機位址($SYSLOG_HOST):QNAP 的 Syslog 伺服器會丟掉 127.0.0.1 送來的紀錄，請填 NAS 的區網 IP" >&2
    exit 1
fi

cd "$(dirname "$0")"

LOCAL_DIR="$(mktemp -d)"
ENV_FILE="$LOCAL_DIR/.env"
cleanup() {
    trap '' INT TERM
    rm -rf "$LOCAL_DIR"
    if [ "$RESTORE_FILES" = 1 ] && ! { owner && restore_files && { [ "$WAS_PENDING" = yes ] || remote "rm -f '$REMOTE_DIR/.redeploy-pending'"; }; }; then
        echo "無法放回原檔，請檢查 $STAGING/old" >&2
        STAGING=""
    fi
    if [ -n "${STAGING:-}" ]; then remote "rm -rf '$STAGING'" || echo "無法清除 $STAGING" >&2; fi
    if [ "$ACTION" = here ] && [ "$DRY_RUN" = 0 ]; then echo "here 耗時 $SECONDS 秒"; fi
}
STAGING=""
RESTORE_FILES=0
trap cleanup EXIT
trap 'exit 1' INT TERM
printf 'SYSLOG_HOST=%s\n' "$SYSLOG_HOST" > "$ENV_FILE"
[ -z "$ROUTER_IP" ] || printf 'ROUTER_IP=%s\n' "$ROUTER_IP" >> "$ENV_FILE"
UPLOADS=("${FILES[@]}" .env)
source_of() {
    if [ -f "$LOCAL_DIR/$1" ]; then echo "$LOCAL_DIR/$1"; else echo "$1"; fi
}

if [ -n "$INSTANCE" ] && [ "$ACTION" != remove ]; then
    awk -v project="$PROJECT" -v dir="$REMOTE_DIR" -v projects="$INCLUDE_PROJECTS" -v limit="$BUFFER_LIMIT" '
        /^name:/ {if ($0!="name: log-forwarder") exit 1; name++; $0="name: " project}
        /^    container_name:/ {
            if ($0!="    container_name: log-forwarder") exit 1
            container++
            $0="    container_name: " project
        }
        /^    cpus:/ {exit 1}
        /^    mem_limit:/ {
            if ($0!="    mem_limit: 128m") exit 1
            memory++
            print "    cpus: 0.5"
        }
        /^      INCLUDE_PROJECTS:/ {
            if ($0 !~ /^      INCLUDE_PROJECTS: "[^"]+"$/) exit 1
            include++
            $0="      INCLUDE_PROJECTS: \"" projects "\""
        }
        /^      BUFFER_LIMIT:/ {
            if ($0!="      BUFFER_LIMIT: 500M") exit 1
            buffer++
            $0="      BUFFER_LIMIT: " limit
        }
        /LOG_FORWARDER_DIR/ {
            if (!sub(/\$\{LOG_FORWARDER_DIR:-\/share\/Container\/log-forwarder\}/,"${LOG_FORWARDER_DIR:-" dir "}")) exit 1
            mounts++
        }
        {print}
        END {if (name!=1 || container!=1 || memory!=1 || include!=1 || buffer!=1 || mounts!=3) exit 1}
    ' compose.yaml > "$LOCAL_DIR/compose.yaml" || { echo "compose.yaml 不符合實例設定格式" >&2; exit 1; }
    awk -v port="$PORT" '
        /^  [^ ]/ {inputs=($0=="  inputs:"); syslog=0}
        inputs && /^    -/ {syslog=($0=="    - name: syslog")}
        inputs && /^[^#]*[[:space:]{,]["\047]?name["\047]?[[:space:]]*:[[:space:]]*["\047]?syslog["\047]?([[:space:]#,}]|$)/ {count++}
        syslog && /^      mode:/ {if ($0!="      mode: udp") exit 1; udp++}
        syslog && /^      listen:/ {
            if ($0!="      listen: 0.0.0.0") exit 1
            address++
            $0="      listen: 127.0.0.1"
        }
        syslog && /^      port:/ {
            if ($0!="      port: 5514") exit 1
            ports++
            $0="      port: " port
        }
        {print}
        END {if (count!=1 || udp!=1 || address!=1 || ports!=1) exit 1}
    ' fluent-bit.yaml > "$LOCAL_DIR/fluent-bit.yaml" || { echo "fluent-bit.yaml 不符合實例監聽設定格式" >&2; exit 1; }
fi

remote() { "${SSH_CMD[@]}" "$NAS" "$@" </dev/null; }
upload() { "${SSH_CMD[@]}" "$NAS" "$@"; }

DOCKER="$(remote 'p="$(getcfg container-station Install_Path -f /etc/config/qpkg.conf)"; if [ -n "$p" ] && [ -x "$p/bin/docker" ]; then echo "$p/bin/docker"; else command -v docker; fi')" || true
[[ "$DOCKER" =~ ^/[A-Za-z0-9._/-]+$ ]] || { echo "NG NAS 上找不到 docker，請先安裝 Container Station" >&2; exit 1; }
case "$REMOTE_DIR" in
    /share/*)
        share="${REMOTE_DIR#/share/}"
        share="${share%%/*}"
        [[ "$REMOTE_DIR" = /share/*/* ]] && remote "[ -d '/share/$share/' ] && a=\$(stat -c %d /share) && b=\$(stat -c %d '/share/$share/') && [ \"\$a\" != \"\$b\" ]" ||
            { echo "NG 請先在 NAS 網頁建立共用資料夾 $share，確認掛載後再指定子目錄" >&2; exit 1; } ;;
esac

instance_dir() {
    [ -n "$INSTANCE" ] || return 0
    remote "[ ! -L '$REMOTE_DIR' ] || exit 1
        [ -e '$REMOTE_DIR' ] || exit 0
        cd '$REMOTE_DIR' && [ ! -L compose.yaml ] || exit 1
        [ -e compose.yaml ] || exit 0
        [ -f compose.yaml ] && awk '/^name[[:space:]]*:/ {n++; if (\$0 != \"name: $PROJECT\") bad=1} END {exit (n!=1 || bad)}' compose.yaml" ||
        { echo "NG 無法確認 $REMOTE_DIR/compose.yaml 屬於 $PROJECT" >&2; exit 1; }
}
confirm() {
    if [ "$YES" = 0 ]; then
        read -r -p "確定執行?[y/N] " ans || exit 1
        case "$ans" in y|Y|yes) ;; *) echo "取消"; exit 1 ;; esac
    fi
    instance_dir
}

owner() {
    if LABEL="$(remote "'$DOCKER' inspect -f '{{index .Config.Labels \"com.docker.compose.project.config_files\"}}' $PROJECT 2>/dev/null")"; then
        [ "$LABEL" = "$REMOTE_DIR/compose.yaml" ] && return 0
        echo "$PROJECT 由 Container Station 網頁或其他專案管理，請在原處處理" >&2
        return 1
    fi
    LABEL=""
    remote "ids=\$('$DOCKER' ps -aq --filter 'name=^/$PROJECT$') && [ -z \"\$ids\" ]" || { echo "無法確認容器歸屬" >&2; return 1; }
}
if ! owner; then
    [ "$ACTION" = check ] || [ "$DRY_RUN" = 1 ] || exit 1
fi

DIR_KIND="$(remote "if [ -L '$REMOTE_DIR' ]; then echo link; elif [ ! -e '$REMOTE_DIR' ]; then echo missing; elif [ ! -d '$REMOTE_DIR' ]; then echo other; elif cd '$REMOTE_DIR' && [ -O . ]; then echo ok; else echo notmine; fi" || true)"
case "$DIR_KIND" in
    ok | missing) ;;
    link) echo "NG $REMOTE_DIR 是符號連結，不部署" >&2; exit 1 ;;
    notmine) echo "NG $REMOTE_DIR 不是 SSH 帳號擁有的，擁有者可以換掉裡面的檔案，不部署" >&2; exit 1 ;;
    other) echo "NG $REMOTE_DIR 不是資料夾，不部署" >&2; exit 1 ;;
    *) echo "NG 查不到 $REMOTE_DIR 的狀態，不部署" >&2; exit 1 ;;
esac
instance_dir
if [ "$ACTION" = remove ]; then
    echo "移除 $PROJECT 容器及 ${FILES[*]}，保留 $REMOTE_DIR/state 和 $REMOTE_DIR/.env"
    [ "$DRY_RUN" = 0 ] || exit 0
    confirm
    owner || exit 1
    if [ -n "$LABEL" ]; then remote "'$DOCKER' rm -f $PROJECT" || exit 1; fi
    if [ "$DIR_KIND" = ok ]; then
        remote "[ ! -L '$REMOTE_DIR' ] && cd '$REMOTE_DIR' && [ -O . ] && rm -f ${FILES[*]} .redeploy-pending .deploy-pending" || exit 1
    fi
    exit 0
fi

for f in "${FILES[@]}" images.lock; do
    [ -f "$f" ] || { echo "找不到 $f" >&2; exit 1; }
done
read -r IMAGE _ IMAGE_ID < images.lock
[[ "$IMAGE" =~ ^[a-z0-9._:/-]+$ && "$IMAGE_ID" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "images.lock 格式錯誤" >&2; exit 2; }
check_images() { SSH="$SSH" DOCKER="$DOCKER" bash ../tools/check-images.sh --nas "$NAS" images.lock; }
NEED_IMAGE=0
if image_result="$(check_images 2>&1)"; then
    :
else
    rc=$?
    [ "$rc" = 1 ] || { echo "NG $image_result" >&2; exit 1; }
    NEED_IMAGE=1
    if [ "$ACTION" = here ]; then echo "會準備映像檔 $IMAGE 並核對 Image ID"; fi
fi
FAILED=0
report() {
    if [ "$1" = "$2" ]; then echo "ok  $3"; else echo "NG  $3"; FAILED=1; fi
}
CHANGED=()
for f in "${UPLOADS[@]}"; do
    local_sum="$(sha256sum "$(source_of "$f")" | cut -d' ' -f1)"
    remote_sum="$(remote "if [ -f '$REMOTE_DIR/$f' ] && [ ! -L '$REMOTE_DIR/$f' ]; then sha256sum '$REMOTE_DIR/$f' 2>/dev/null | cut -d' ' -f1; fi" || true)"
    [ "$local_sum" = "$remote_sum" ] || CHANGED+=("$f")
    if [ "$ACTION" = check ]; then report "$local_sum" "$remote_sum" "$f 內容"; fi
done
OWNER_OUT="$(remote "cd '$REMOTE_DIR' 2>/dev/null || { echo __end__; exit 0; }; for f in ${UPLOADS[*]}; do if [ -L \"\$f\" ]; then echo \"\$f\"; elif [ -e \"\$f\" ]; then [ -f \"\$f\" ] && [ -O \"\$f\" ] || echo \"\$f\"; fi; done; echo __end__" || true)"
[ "${OWNER_OUT##*__end__}" = "" ] && [[ "$OWNER_OUT" == *__end__ ]] || { echo "查不到 $REMOTE_DIR 裡檔案的擁有者，不部署" >&2; exit 1; }
while IFS= read -r n; do
    [ -n "$n" ] && [ "$n" != __end__ ] || continue
    case " ${CHANGED[*]-} " in
        *" $n "*) ;;
        *) CHANGED+=("$n"); echo "注意:$REMOTE_DIR/$n 不是 SSH 帳號擁有的一般檔案(擁有者不對或是符號連結),內容相同也重新上傳(換成新檔)" >&2 ;;
    esac
done <<<"$OWNER_OUT"
PENDING="$(remote "if [ -e '$REMOTE_DIR/.redeploy-pending' ] || [ -L '$REMOTE_DIR/.redeploy-pending' ] || [ -e '$REMOTE_DIR/.deploy-pending' ]; then echo yes; else echo no; fi" || true)"
case "$PENDING" in yes | no) ;; *) echo "查不到 $REMOTE_DIR 的部署標記，不部署" >&2; exit 1 ;; esac
RUNNING="$(remote "'$DOCKER' inspect -f '{{.State.Running}}' $PROJECT 2>/dev/null" || true)"
CURRENT_IMAGE="$(remote "'$DOCKER' inspect -f '{{.Image}}' $PROJECT 2>/dev/null" || true)"
WANT_MODES="755 644 644 644 600"
PERM_FILES=". ${FILES[*]} .env"
KNOWN=" ${FILES[*]} .env state .redeploy-pending .deploy-pending "
perm_now() {
    remote "cd '$REMOTE_DIR' 2>/dev/null || { echo missing; exit 0; }; stat -c '%a' $PERM_FILES 2>/dev/null | tr '\n' ' '; if command -v getfacl >/dev/null 2>&1 && command -v setfacl >/dev/null 2>&1; then o=\$(getfacl -s -p -P $PERM_FILES 2>/dev/null) || { echo err; exit 0; }; printf '%s\n' \"\$o\" | grep -c '^# file' || true; else echo noacl; fi" || echo err
}
PERM_NOW="$(perm_now)"
PERM_FIX=0
case "$PERM_NOW" in
    "$WANT_MODES 0" | "$WANT_MODES noacl" | missing) ;;
    *) PERM_FIX=1 ;;
esac
if [ "$ACTION" = here ] && [ "$PERM_FIX" -eq 1 ] && [ "${#CHANGED[@]}" -lt "${#UPLOADS[@]}" ]; then
    echo "注意:權限或 ACL 和預期不同(可能被放寬過，或少了檔案),別人可能還開著舊檔，全部重新上傳(換成新檔)並重建容器" >&2
    CHANGED=("${UPLOADS[@]}")
fi
if [ "$ACTION" = here ] && [ "$(remote "command -v getfacl >/dev/null 2>&1 && command -v setfacl >/dev/null 2>&1 && echo yes" || true)" != yes ]; then
    echo "NAS 上沒有 getfacl/setfacl,沒辦法檢查與拿掉額外的 ACL(上傳的檔案可能被其他帳號寫入),不部署" >&2
    exit 1
fi
check_state() {
    local kind
    kind="$(remote "cd '$REMOTE_DIR' 2>/dev/null || exit 0; if [ -L state ]; then echo link; elif [ -e state ] && [ ! -d state ]; then echo other; elif [ -d state ]; then [ \"\$(stat -c %u state)\" = 0 ] || echo 擁有者不是 root; m=\$(stat -c %a state); case \"\${m#\"\${m%???}\"}\" in 7[0145][0145]) ;; *) echo 權限不對 ;; esac; fi" || echo err)"
    [ -z "$kind" ] && return 0
    echo "$REMOTE_DIR/state 不安全($(printf '%s' "$kind" | tr '\n' ' ')),容器會把它當成可寫的暫存目錄掛進去。確認後手動刪掉再重跑" >&2
    return 1
}
setting() { remote "getcfg Global '$1' -f /etc/config/syslog_server.conf" || return 1; }
if [ "$ACTION" = check ]; then
    report "$RUNNING" true "$PROJECT 容器執行中"
    report "$NEED_IMAGE" 0 "映像檔 $IMAGE 的 Image ID"
    report "$CURRENT_IMAGE" "$IMAGE_ID" "容器的 Image ID"
    report "$OWNER_OUT" __end__ "檔案類型與擁有者"
    report "$PERM_NOW" "$WANT_MODES 0" "部署目錄、程式檔與 .env 權限及 ACL"
    report "$PENDING" no "上次部署已完成"
    if check_state; then echo "ok  state 權限"; else echo "NG  state 權限"; FAILED=1; fi
    report "$(setting Enable)" TRUE "NAS 網頁啟用 Syslog 伺服器"
    report "$(setting 'TCP Enable')" TRUE "NAS 網頁啟用 Syslog TCP"
    report "$(setting 'TCP Port')" 514 "NAS 網頁設定 TCP 連接埠 514"
    listener="$(remote "netstat -lnt | awk '\$1 ~ /^tcp6?$/ && \$4 ~ /:514$/ && \$6 == \"LISTEN\" {found=1} END {print found+0}'" || true)"
    report "$listener" 1 "Syslog 伺服器監聽 TCP 514"
    report "$(setting 'alert mail')" TRUE "NAS 網頁啟用 Syslog 寄信通知"
    report "$(setting 'alert mail severity')" 3 "NAS 網頁設定寄信等級為 Err 以上"
    exit "$FAILED"
fi
check_state || exit 1
if [ -n "$INSTANCE" ]; then
    own=0
    if [ "$RUNNING" = true ] && [ "$LABEL" = "$REMOTE_DIR/compose.yaml" ]; then
        started="$(remote "'$DOCKER' inspect -f '{{.State.StartedAt}}' $PROJECT")" || started=""
        changed="$(remote "cd '$REMOTE_DIR' && [ ! -L fluent-bit.yaml ] && grep -Fx -A 1 '      listen: 127.0.0.1' fluent-bit.yaml | grep -Fxq '      port: $PORT' && date -u -r fluent-bit.yaml +%Y-%m-%dT%H:%M:%S")" || changed=""
        if [[ "$started" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8} ]] && [ -n "$changed" ] && [[ "$changed" < "${started:0:19}" ]]; then own=1; fi
    fi
    remote "netstat -lnu" | awk -v port="$PORT" -v own="$own" '
        /^udp/ && $4 ~ (":" port "$") {
            if (own && $4=="127.0.0.1:" port) own=0
            else used=1
        }
        END {exit used+0}
    ' || { echo "無法確認 UDP $PORT 可用，請檢查是否被占用" >&2; exit 1; }
fi
remote "cd '$REMOTE_DIR' 2>/dev/null || exit 0; for f in ${UPLOADS[*]}; do [ -L \"\$f\" ] || [ ! -d \"\$f\" ] || exit 1; done" ||
    { echo "部署檔案位置是資料夾或無法確認檔案類型" >&2; exit 1; }
UNKNOWN=()
while IFS= read -r n; do
    [ -n "$n" ] || continue
    case "$KNOWN" in *" $n "*) ;; *) UNKNOWN+=("$n") ;; esac
done < <(remote "cd '$REMOTE_DIR' 2>/dev/null && ls -A" || true)
[ "${#UNKNOWN[@]}" -eq 0 ] || echo "注意:$REMOTE_DIR 裡有不認得的檔案:${UNKNOWN[*]}(不會處理，確認後手動刪掉)" >&2
prep_dir() {
    remote "[ ! -L '$REMOTE_DIR' ] && mkdir -p '$REMOTE_DIR' && cd '$REMOTE_DIR' && [ -O . ] && { ! command -v setfacl >/dev/null 2>&1 || setfacl -b .; } && chmod 755 . && chmod ug-s,-t ."
}
fix_perms() {
    remote "cd '$REMOTE_DIR' && { ! command -v setfacl >/dev/null 2>&1 || setfacl -b $PERM_FILES; } && chmod 755 . && chmod ug-s,-t . && chmod 644 ${FILES[*]} && chmod 600 .env" || return 1
    case "$(perm_now)" in
        "$WANT_MODES 0" | "$WANT_MODES noacl") return 0 ;;
        *) return 1 ;;
    esac
}

echo "NAS:$NAS"
echo "目錄:$REMOTE_DIR"
echo "Syslog:$SYSLOG_HOST:514(TCP)"
if [ -n "$ROUTER_IP" ]; then echo "路由器:$ROUTER_IP → UDP 5514"; else echo "路由器：不轉送"; fi
if [ "${#CHANGED[@]}" -eq 0 ]; then
    echo "要上傳的檔案：無(都和 NAS 上的一樣)"
else
    echo "要上傳的檔案:${CHANGED[*]}"
fi
if [ "${#CHANGED[@]}" -gt 0 ]; then
    echo "容器：重新建立 $PROJECT"
elif [ "$PENDING" = yes ]; then
    echo "容器：重新建立 $PROJECT(上次部署沒有完成)"
elif [ "$RUNNING" = true ] && [ "$CURRENT_IMAGE" = "$IMAGE_ID" ]; then
    echo "容器:$PROJECT 已在執行，不變動"
else
    echo "容器：啟動 $PROJECT"
fi

[ "$PERM_FIX" -eq 0 ] || echo "權限：要修正(目錄 755、設定檔 644、.env 600,拿掉額外的 ACL)"
UP_TO_DATE=0
if [ "${#CHANGED[@]}" -eq 0 ] && [ "$RUNNING" = true ] && [ "$CURRENT_IMAGE" = "$IMAGE_ID" ] && [ "$PENDING" != yes ]; then
    UP_TO_DATE=1
fi
if [ "$UP_TO_DATE" = 1 ] && [ "$NEED_IMAGE" = 0 ]; then
    echo "不需要變更"
    exit 0
fi
if [ "$DRY_RUN" -eq 1 ]; then
    echo "(--dry-run,未變更 NAS)"
    exit 0
fi
if [ "$UP_TO_DATE" = 0 ]; then
    if [ -z "$SYSLOG_LOG" ]; then
        SYSLOG_LOG="$(setting 'log file path')" || SYSLOG_LOG=""
        log_share="$(setting 'log file share')" || log_share=""
        if [ -n "$log_share" ] && [[ "$SYSLOG_LOG" != /share/* && "$SYSLOG_LOG" != /var/* ]]; then
            SYSLOG_LOG="/share/$log_share/${SYSLOG_LOG#/}"
        fi
        if [[ "$SYSLOG_LOG" =~ ^/[A-Za-z0-9._/-]+$ ]] && remote "[ -d '$SYSLOG_LOG' ]"; then
            SYSLOG_LOG="${SYSLOG_LOG%/}/messages"
        fi
    fi
    [[ "$SYSLOG_LOG" =~ ^/[A-Za-z0-9._/-]+$ ]] && remote "[ -f '$SYSLOG_LOG' ] && [ -r '$SYSLOG_LOG' ]" ||
        { echo "無法確認 Syslog 收件，請檢查紀錄檔讀取權限或指定 --syslog-log" >&2; exit 1; }
    [ "$(setting 'alert mail')" = FALSE ] || [ "$(setting 'alert mail severity')" = 3 ] ||
        { echo "請先在 NAS 網頁將 Syslog 寄信等級設為 Err 以上" >&2; exit 1; }
fi
confirm
owner || exit 1
if [ "$NEED_IMAGE" = 1 ]; then
    SSH="$SSH" DOCKER="$DOCKER" bash ../tools/stage-image.sh --nas "$NAS" -y images.lock || exit 1
    check_images || exit 1
fi
[ "$UP_TO_DATE" = 0 ] || exit 0

prep_dir || { echo "無法建立或收緊 $REMOTE_DIR(目錄要是 SSH 帳號擁有的)" >&2; exit 1; }
COMPOSE="COMPOSE_PROJECT_NAME='$PROJECT' LOG_FORWARDER_DIR='$REMOTE_DIR' '$DOCKER' compose -f compose.yaml"
ROLLBACK=0
restore_files() {
    remote "[ ! -L '$REMOTE_DIR' ] && cd '$REMOTE_DIR' && [ -O . ] &&
        cp -a '$STAGING/old' '$STAGING/restore' && for f in ${UPLOADS[*]}; do
            if [ -e \"$STAGING/restore/\$f.missing\" ]; then
                rm -f \"\$f\" || exit 1
            else
                [ ! -d \"\$f\" ] && mv \"$STAGING/restore/\$f\" \"\$f\" || exit 1
            fi
        done"
}
if [ "${#CHANGED[@]}" -gt 0 ] || [ "$RUNNING" = true ]; then
    tmp="$(remote "cd '$REMOTE_DIR' && umask 077 && mktemp -d .deploy.XXXXXXXX")" || exit 1
    [[ "$tmp" =~ ^\.deploy\.[A-Za-z0-9]+$ ]] || exit 1
    STAGING="$REMOTE_DIR/$tmp"
    for f in "${UPLOADS[@]}"; do
        case " ${CHANGED[*]-} " in
            *" $f "*) upload "umask 077 && set -C && cat > '$STAGING/$f'" < "$(source_of "$f")" || exit 1 ;;
            *) remote "cp '$REMOTE_DIR/$f' '$STAGING/$f'" || exit 1 ;;
        esac
    done
    remote "cd '$STAGING' && $COMPOSE config -q && chmod 644 fluent-bit.yaml docker-meta.lua &&
        '$DOCKER' run --rm --pull never --network none --cap-drop ALL --env-file .env -e SYSLOG_PORT=514 -e BUFFER_LIMIT=$BUFFER_LIMIT -e 'INCLUDE_PROJECTS=$INCLUDE_PROJECTS' \
        -v '$STAGING/fluent-bit.yaml:/fluent-bit/conf/fluent-bit.yaml:ro' -v '$STAGING/docker-meta.lua:/fluent-bit/conf/docker-meta.lua:ro' \
        '$IMAGE' /fluent-bit/bin/fluent-bit --dry-run -c /fluent-bit/conf/fluent-bit.yaml && chmod 600 fluent-bit.yaml docker-meta.lua" >/dev/null 2>&1 ||
        { echo "Compose 或 Fluent Bit 設定驗證失敗，未替換正式檔案" >&2; exit 1; }
    if [ "$RUNNING" = true ]; then
        remote "cd '$REMOTE_DIR' && mkdir '$STAGING/old' && for f in ${UPLOADS[*]}; do
            if [ -e \"\$f\" ] || [ -L \"\$f\" ]; then
                cp -a \"\$f\" '$STAGING/old/' || exit 1
            else
                : > \"$STAGING/old/\$f.missing\" || exit 1
            fi
        done" || exit 1
        ROLLBACK=1
    fi
fi
if [ "${#CHANGED[@]}" -gt 0 ]; then
    remote "umask 077 && rm -f '$REMOTE_DIR/.redeploy-pending' && set -C && : > '$REMOTE_DIR/.redeploy-pending'" || { echo "無法在 $REMOTE_DIR 建立標記檔" >&2; exit 1; }
    WAS_PENDING="$PENDING"
    PENDING=yes
    RESTORE_FILES="$ROLLBACK"
    for f in "${CHANGED[@]}"; do
        remote "cd '$REMOTE_DIR' && if [ -L '$f' ] || [ -p '$f' ]; then rm -f '$f'; else [ ! -d '$f' ]; fi && mv '$STAGING/$f' '$f'" || { echo "無法替換 $f" >&2; exit 1; }
    done
fi
fix_perms || { echo "無法修正 $REMOTE_DIR 的權限(修正後檢查仍不對)" >&2; exit 1; }
for f in "${UPLOADS[@]}"; do
    local_sum="$(sha256sum "$(source_of "$f")" | cut -d' ' -f1)"
    remote_sum="$(remote "if [ -f '$REMOTE_DIR/$f' ] && [ ! -L '$REMOTE_DIR/$f' ]; then sha256sum '$REMOTE_DIR/$f' 2>/dev/null | cut -d' ' -f1; fi" || true)"
    [ "$local_sum" = "$remote_sum" ] || { echo "收緊權限後 $REMOTE_DIR/$f 的內容和要部署的不同，不啟動容器。確認後重跑" >&2; exit 1; }
done
check_state || exit 1
[ "$PERM_FIX" -eq 0 ] || echo "權限已修正"

state() { remote "'$DOCKER' inspect -f '{{.State.Running}}' $PROJECT 2>/dev/null" || true; }
restarts() { remote "'$DOCKER' inspect -f '{{.RestartCount}}' $PROJECT 2>/dev/null" || true; }
stable() {
    local i before
    for ((i=0; i<15; i++)); do
        [ "$(state)" = true ] && break
        sleep 2
    done
    [ "$i" -lt 15 ] || return 1
    before="$(restarts)"
    [[ "$before" =~ ^[0-9]+$ ]] || return 1
    sleep "${READY_WAIT:-15}"
    [ "$(state)" = true ] && [ "$before" = "$(restarts)" ]
}
restore() {
    if [ "$CURRENT_IMAGE" != "$IMAGE_ID" ]; then
        [[ "$CURRENT_IMAGE" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
        remote "cd '$STAGING/old' && if grep -Fqx '    image: $IMAGE' compose.yaml; then '$DOCKER' tag '$CURRENT_IMAGE' '$IMAGE'; fi" || return 1
    fi
    restore_files || return 1
    ROLLBACK=0
    remote "cd '$REMOTE_DIR' && $COMPOSE up -d --force-recreate" &&
        stable && [ "$(remote "'$DOCKER' inspect -f '{{.Image}}' $PROJECT")" = "$CURRENT_IMAGE" ] &&
        remote "cd '$REMOTE_DIR' && rm -f .redeploy-pending .deploy-pending"
}
fail() {
    trap '' INT TERM
    echo "$1" >&2
    remote "'$DOCKER' logs --tail 20 $PROJECT 2>&1 | awk '{print substr(\$0,1,300)}'" >&2 || true
    if [ "$ROLLBACK" = 1 ]; then
        if owner && restore; then
            echo "已還原原本的設定並重新啟動" >&2
        elif [ "$ROLLBACK" = 0 ]; then
            echo "已放回 $REMOTE_DIR 的原檔，但無法確認原版已重新啟動，請檢查 $STAGING/old" >&2
            STAGING=""
        else
            echo "還原失敗，請檢查 $REMOTE_DIR 及 $STAGING/old" >&2
            STAGING=""
        fi
    elif ! owner; then
        exit 1
    elif [ "$RUNNING" != true ] && [ -n "$LABEL" ]; then
        remote "'$DOCKER' stop $PROJECT" || echo "無法停止 $PROJECT" >&2
    else
        echo "沒有可安全還原的舊設定，請檢查後重跑" >&2
    fi
    exit 1
}
verify_syslog() {
    local token
    token="$(remote 'openssl rand -hex 16')" && [[ "$token" =~ ^[0-9a-f]{32}$ ]] || return 1
    remote "bash -c 'printf \"<30>%s %s $PROJECT-check: %s\\n\" \"\$(LC_ALL=C date \"+%b %e %H:%M:%S\")\" \"\$(hostname)\" \"$token\" > /dev/tcp/$SYSLOG_HOST/514'" || return 1
    upload "bash -s -- '$SYSLOG_LOG' '$token'" <<'VERIFY'
log="$1"
token="$2"
SECONDS=0
while [ "$SECONDS" -lt 30 ]; do
    latest=""
    for file in "${log}_"[0-9]*; do
        [ -f "$file" ] || continue
        if [ -z "$latest" ] || [ "$file" -nt "$latest" ]; then latest="$file"; fi
    done
    for file in "$log" "$latest"; do
        [ -n "$file" ] && [ -f "$file" ] && [ -r "$file" ] || continue
        if grep -Fc "$token" "$file" >/dev/null 2>&1; then exit 0; fi
    done
    [ ! -e "$log" ] || [ -r "$log" ] || exit 1
    sleep 1
done
exit 1
VERIFY
}

force=""
if [ "$PENDING" = yes ]; then force="--force-recreate"; fi
owner || exit 1
remote "umask 077 && rm -f '$REMOTE_DIR/.redeploy-pending' && set -C && : > '$REMOTE_DIR/.redeploy-pending'" || { echo "無法在 $REMOTE_DIR 建立標記檔" >&2; exit 1; }
trap 'RESTORE_FILES=0; fail "$PROJECT 更新中斷"' INT TERM
RESTORE_FILES=0
remote "cd '$REMOTE_DIR' && $COMPOSE up -d $force" || fail "$PROJECT 啟動失敗"
stable || fail "$PROJECT 未穩定執行，請檢查設定"
[ "$(remote "'$DOCKER' inspect -f '{{.Image}}' $PROJECT")" = "$IMAGE_ID" ] || fail "容器 Image ID 不符"
if ! verify_syslog; then
    message="無法確認 Syslog 收件，請檢查 TCP 514、紀錄檔路徑與讀取權限"
    [ "$RUNNING" = true ] || fail "$message"
    echo "$message，保留已穩定執行的容器，請修正後重跑" >&2
    exit 1
fi
remote "cd '$REMOTE_DIR' && rm -f .redeploy-pending .deploy-pending" || exit 1
trap 'exit 1' INT TERM
echo "$PROJECT 已穩定執行，NAS 已收到 Info 測試紀錄。"
