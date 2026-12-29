#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
將 GitLab Runner 從 rootful Docker 搬到 LDAP 帳號的 rootless Docker。

用法:
  sudo bash migrate-runner-rootless.sh here  --dir 目錄 --user 帳號 [--dry-run]
  sudo bash migrate-runner-rootless.sh check --dir 目錄 --user 帳號

  here       先備份設定與權限,再搬移映像並切換服務
  check      唯讀檢查搬移結果
  --dir      Runner 的 compose 目錄
  --user     執行 rootless Docker 的 LDAP 帳號
  --dry-run  只檢查前提並顯示計畫
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }
warn() { echo "警告:$*" >&2; }
run() {
    local description=$1
    shift
    if (( DRY )); then echo "  (dry-run) $description"; else log "$description"; "$@"; fi
}

mask() {
    sed -E 's/(glrt-|glpat-|GR1348941)[^[:space:]]*/***/g; s/(token|runner)=[^[:space:]]*/\1=***/g'
}

DIR="" RUSER="" DRY=0 FAILED=0 ALLOW=""
STAMP=$(date +%Y%m%d)
LAB=/usr/local/sbin/lab-rootless-docker
OLD=0 NEW=0 RUNNERS=0 TRUST=0 MIN_API=""
DROPIN_DIR=/etc/systemd/system/docker.service.d
IMAGES=() VOLUMES=() TREES=()

parse() {
    while (( $# )); do
        case "$1" in
            --dir|--user)
                [[ -n ${2:-} && $2 != --* ]] || die "要給 $1 的值"
                if [[ $1 == --dir ]]; then DIR=$2; else RUSER=$2; fi
                shift 2 ;;
            --dry-run) [[ $cmd == here ]] || die "不認得的參數:$1(請看 --help)"; DRY=1; shift ;;
            -h|--help) usage 0 ;;
            *) die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    [[ -n $DIR ]] || die "要給 --dir"
    [[ -n $RUSER ]] || die "要給 --user"
    (( EUID == 0 )) || die "要用 root 執行(sudo)"
    [[ -d $DIR ]] || die "不是資料夾:$DIR"
    DIR=$(realpath -- "$DIR")
    ! system_path "$DIR" || die "--dir 不能是系統目錄:$DIR"
    cd "$DIR"
    unset DOCKER_CONTEXT
}

rootful() { env -u DOCKER_CONTEXT DOCKER_HOST=unix:///var/run/docker.sock docker "$@"; }
as_user() {
    runuser -u "$RUSER" -- env HOME="$UHOME" XDG_RUNTIME_DIR="$RT" DBUS_SESSION_BUS_ADDRESS="unix:path=$RT/bus" "$@"
}
rootless() { as_user DOCKER_HOST="unix://$RT/docker.sock" docker "$@"; }
compose() {
    local engine=$1
    shift
    "$engine" compose --project-directory "$DIR" -f "$COMPOSE" "$@"
}

ok() { if [[ $cmd == check ]]; then echo "OK $*"; fi; }
bad() {
    [[ $cmd == check ]] || die "$*"
    echo "NG $*"
    FAILED=1
}

account() {
    local gid groups
    U_ID=$(id -u -- "$RUSER") || die "找不到帳號:$RUSER"
    GROUP=$(id -gn -- "$RUSER")
    UHOME=$(getent passwd "$RUSER" | cut -d: -f6) || die "找不到 $RUSER 的家目錄"
    RT=/run/user/$U_ID
    ok "帳號 $RUSER"
    if [[ -f /etc/systemd/user/docker.service && -x $LAB ]]; then
        ok "已安裝 rootless Docker"
    else
        bad "還沒安裝 rootless Docker,先跑 ldap/install-rootless-docker.sh here"
    fi
    gid=$(getent group docker | cut -d: -f3 || true)
    groups=$(id -G -- "$RUSER")
    if [[ -n $gid && " $groups " == *" $gid "* ]]; then
        bad "$RUSER 在本機 docker 群組裡(等同 root),不是 rootless 帳號"
    else
        ok "$RUSER 不在本機 docker 群組裡"
    fi
    if runuser -u "$RUSER" -- "$LAB" eligible >/dev/null 2>&1; then
        ok "$RUSER 是 rootless 帳號"
    else
        bad "$RUSER 不是 rootless 帳號(uid 範圍、subuid/subgid,見 ldap/install-rootless-docker.sh)"
    fi
    if [[ -f /var/lib/systemd/linger/$RUSER ]]; then
        ok "已啟用 linger"
    else
        bad "請先執行 ldap/install-rootless-docker.sh linger --user $RUSER"
    fi
    if [[ -S $RT/bus ]]; then ok "$RT/bus"; else bad "使用者管理員未啟動,找不到 $RT/bus"; fi
    if [[ $cmd == here ]]; then
        runuser -u "$RUSER" -- test -x "$DIR" || die "$RUSER 無法進入 $DIR"
    fi
}

read_min_api() {
    local f v
    for f in "$DROPIN_DIR"/*.conf; do
        [[ -f $f ]] || continue
        v=$(sed -n 's/^[[:space:]]*Environment=.*DOCKER_MIN_API_VERSION=\([^"[:space:]]*\).*/\1/p' "$f" | tail -n1)
        [[ -z $v ]] || MIN_API=$v
    done
    [[ -z $MIN_API || $MIN_API =~ ^[0-9]+\.[0-9]+$ ]] || die "rootful docker 的 DOCKER_MIN_API_VERSION 格式不對:$MIN_API"
    UDROP=$UHOME/.config/systemd/user/docker.service.d/min-api-version.conf
    [[ -n $MIN_API ]] || return 0
    MIN_API_CONF=$(printf '[Service]\nEnvironment=DOCKER_MIN_API_VERSION=%s' "$MIN_API")
    if [[ $(cat "$UDROP" 2>/dev/null) == "$MIN_API_CONF" ]]; then
        ok "帳號的 rootless daemon 也設 DOCKER_MIN_API_VERSION=$MIN_API"
    elif [[ $cmd == check ]]; then
        bad "rootful 設了 DOCKER_MIN_API_VERSION=$MIN_API,帳號的 $UDROP 沒有一樣的設定(舊版 runner 的 job 會因 API 版本太舊失敗)"
    fi
}

min_api_step() {
    [[ -n $MIN_API ]] || return 0
    if [[ $(cat "$UDROP" 2>/dev/null) == "$MIN_API_CONF" ]]; then
        log "  $UDROP 已經是 DOCKER_MIN_API_VERSION=$MIN_API"
        return 0
    fi
    log "  rootful 設了 DOCKER_MIN_API_VERSION=$MIN_API,寫入 $UDROP 並重啟帳號的 daemon"
    as_user mkdir -p "${UDROP%/*}" || die "無法建立 ${UDROP%/*}"
    printf '%s\n' "$MIN_API_CONF" | as_user tee "$UDROP" >/dev/null || die "無法寫入 $UDROP"
    as_user systemctl --user daemon-reload || die "systemctl --user daemon-reload 失敗"
    as_user systemctl --user restart docker || die "systemctl --user restart docker 失敗"
}

read_compose() {
    local file key value host dest opts
    COMPOSE=""
    CONF=""
    for file in compose.yaml compose.yml docker-compose.yml docker-compose.yaml; do
        if [[ -f $DIR/$file ]]; then COMPOSE=$DIR/$file; break; fi
    done
    [[ -n $COMPOSE ]] || die "$DIR 找不到 compose 檔"
    local entries
    entries=$(awk '
        /^[[:space:]]*volumes:[[:space:]]*(#.*)?$/ { mounts=1; next }
        /^[[:space:]]*[^[:space:]#-]/ { mounts=0 }
        /^[[:space:]]*image:[[:space:]]+/ { key="image"; sub(/^[[:space:]]*image:[[:space:]]+/, "") }
        mounts && /^[[:space:]]*-[[:space:]]+/ { key="mount"; sub(/^[[:space:]]*-[[:space:]]+/, "") }
        key {
            sub(/[[:space:]]+#.*/, "")
            sub(/[[:space:]]+$/, "")
            gsub(/^["\047]|["\047]$/, "")
            print key, $0
            key=""
        }
    ' "$COMPOSE")
    while read -r key value; do
        if [[ $key == image ]]; then [[ $value == *'$'* ]] || IMAGES+=("$value"); continue; fi
        IFS=: read -r host dest opts <<< "$value"
        case "$dest" in
            /etc/gitlab-runner)
                [[ $host == /* || $host == .* ]] || die "掛 /etc/gitlab-runner 的是 named volume($host),不支援;請改成主機目錄的 bind mount"
                CONF=$(realpath -m -- "$host") ;;
            /var/run/docker.sock)
                case "$host" in
                    /var/run/docker.sock|/run/docker.sock) OLD=1 ;;
                    "$RT/docker.sock") NEW=1 ;;
                esac ;;
        esac
    done <<< "$entries"
    [[ -n $CONF ]] || die "compose 沒有掛載 /etc/gitlab-runner"
    TOML=$CONF/config.toml
    [[ -f $TOML ]] || die "找不到 $TOML"
    ! system_path "$CONF" || die "設定目錄不能是系統目錄:$CONF"
    TREES=("$CONF")
    if [[ $cmd == here ]]; then
        [[ -z $(find "$CONF" -xdev -user 0 -type f -links +1 -print -quit) ]] || die "$CONF 裡有 root 擁有、有多個硬連結的檔案,不改擁有者"
        command -v getfacl >/dev/null 2>&1 || die "沒有 getfacl,先裝 acl 套件"
        runuser -u "$RUSER" -- test -r "$COMPOSE" || die "$RUSER 讀不到 $COMPOSE"
    fi
    if (( NEW && ! OLD )); then
        ok "compose 使用 $RT/docker.sock"
    elif [[ $cmd == check ]] || (( ! OLD )); then
        bad "請檢查 compose 的 docker.sock 掛載,目標來源為 $RT/docker.sock"
    fi
}

toml_entries() {
    awk '
        { sub(/^[[:space:]]*/, "") }
        !array && /^\[\[[[:space:]]*runners[[:space:]]*\]\]/ { print "runner"; next }
        !array && /^privileged[[:space:]]*=[[:space:]]*true([[:space:]#]|$)/ { print "privileged"; next }
        !array && /^(image|helper_image|builds_dir|volumes)[[:space:]]*=/ {
            key=$1
            sub(/=.*/, "", key)
            sub(/^[^=]*=[[:space:]]*/, "")
            if (key=="volumes") {
                if (!sub(/^\[/, "")) exit 1
                array=1
            }
        }
        key {
            while (1) {
                sub(/^[[:space:],]*/, "")
                if (array && /^\]/) { array=0; key=""; break }
                if (array && /^($|#)/) break
                if (!match($0, /^("[^"]*"|\047[^\047]*\047)/)) exit 1
                print key, substr($0,2,RLENGTH-2)
                $0=substr($0,RLENGTH+1)
                if (!array) { key=""; break }
            }
        }
        END { if (array) exit 1 }
    ' "$TOML"
}

system_path() {
    case "$1" in
        /|/home|/var|/var/lib|/var/cache|/var/log|/var/tmp|/tmp|/opt|/srv|/mnt|/media|/data) return 0 ;;
    esac
    case "$1/" in
        /etc/*|/usr/*|/bin/*|/sbin/*|/lib/*|/lib32/*|/lib64/*|/libx32/*|/boot/*|/dev/*|/proc/*|/sys/*|/run/*|/root/*|/snap/*|/var/lib/docker/*|/var/lib/rootless-docker/*|/var/lib/containerd/*|/var/run/*) return 0 ;;
    esac
    return 1
}

trusted() { [[ -n $(find "$1" -maxdepth 0 -user 0 ! -perm /022 2>/dev/null) ]]; }

volume() {
    local host dest opts foreign
    IFS=: read -r host dest opts <<< "$1"
    while [[ $host == */ && $host != / ]]; do host=${host%/}; done
    [[ $host == /* && -n $dest && ,$opts, != *,ro,* ]] || return 0
    if [[ $host == /var/run/docker.sock || $host == /run/docker.sock ]]; then
        bad "請把 $host 改成 $RT/docker.sock"
        return
    fi
    [[ $host != "$RT/docker.sock" && ! -S $host ]] || return 0
    if [[ $(realpath -m -- "$host") != "$host" ]] || system_path "$host"; then
        bad "拒絕變更系統目錄或非實際路徑:$host"
        return
    fi
    if [[ $cmd == check ]]; then
        if [[ -e $host && $(stat -c %u "$host") == "$U_ID" ]]; then
            ok "$RUSER 擁有 $host"
        else
            bad "$host 不存在或擁有者不是 $RUSER"
        fi
    else
        if (( ! TRUST )) && { [[ ! -e $host ]] || [[ -n $(find "$host" -xdev ! -uid "$U_ID" -print -quit) ]]; }; then
            die "$TOML 已經不是 root 擁有(之前搬過),不依它建立或改 $host 的擁有者;確認這個掛載是對的之後手動處理"
        fi
        if [[ -e $host ]]; then
            foreign=$(find "$host" -xdev ! -user 0 ! -uid "$U_ID" -print -quit)
            [[ -z $foreign ]] || die "$host 含其他帳號的檔案"
            [[ -z $(find "$host" -xdev -user 0 -type f -links +1 -print -quit) ]] || die "$host 裡有 root 擁有、有多個硬連結的檔案,不改擁有者"
        fi
    fi
    VOLUMES+=("$host")
}

read_config() {
    local entries key value actual privileged=0 builds_ok=1
    entries=$(toml_entries) || die "無法解析 $TOML"
    if trusted "$TOML"; then TRUST=1; else TRUST=0; fi
    while read -r key value; do
        case "$key" in
            runner) (( ++RUNNERS )) ;;
            privileged) privileged=1; bad "rootless 不支援 privileged 容器" ;;
            builds_dir)
                actual=$(realpath -m -- "$value")
                if [[ $actual != "$value" ]]; then
                    builds_ok=0
                    bad "工作前的 preclean 會拒絕非標準路徑,請把 builds_dir 改成實際路徑 $actual"
                fi ;;
            volumes) volume "$value" ;;
            image|helper_image) IMAGES+=("$value") ;;
        esac
    done <<< "$entries"
    if (( ! privileged )); then ok "沒有啟用 privileged"; fi
    if (( builds_ok )); then ok "builds_dir 都是實際路徑"; fi
}

backup() {
    local base=/root/onboard-backup/gitlab_runner-$STAMP timed n=2 ids cid path
    umask 077
    mkdir -p /root/onboard-backup
    BK=$base
    timed=$base-$(date +%H%M%S)
    until mkdir -m 700 "$BK" 2>/dev/null; do
        [[ -e $BK || -L $BK ]] || die "無法建立備份目錄 $BK"
        if [[ $BK == "$base" ]]; then BK=$timed; else BK=$timed-$n; (( ++n )); fi
    done
    log "備份目錄 $BK"
    cp -a "$COMPOSE" "$BK/"
    cp -a "$CONF" "$BK/config"
    ALLOW=$(find "$DIR" -maxdepth 2 -type f -name image-allowlist.txt -print -quit)
    if [[ -z $ALLOW ]]; then
        ALLOW=$(find "$CONF" -type f -name image-allowlist.txt -print -quit)
    fi
    if [[ -n $ALLOW ]]; then cp -a "$ALLOW" "$BK/image-allowlist.txt"; fi
    ids=$(compose rootful ps -aq 2>/dev/null) || die "無法查詢 rootful 容器"
    if [[ -n $ids ]]; then
        while read -r cid; do
            rootful inspect --format '{{.Name}} {{json .Mounts}}' "$cid"
        done <<< "$ids"
    else
        echo "目前沒有 rootful 容器"
    fi > "$BK/mounts.txt"
    rootful images --format '{{.Repository}}:{{.Tag}} {{.ID}}' > "$BK/images.txt" || die "無法列出 rootful 映像"
    rootful system df > "$BK/system-df.txt" || die "無法執行 rootful docker system df"
    find "${TREES[@]}" -xdev -user 0 -printf '%u:%g %m %p\n' > "$BK/root-owned.txt"
    getfacl -R -p "${TREES[@]}" > "$BK/runner-dir.acl"
    for path in "${VOLUMES[@]}"; do
        if [[ -e $path ]]; then getfacl -R -p "$path"; fi
    done > "$BK/volumes.acl"
}

enable_daemon() {
    local i
    min_api_step
    as_user systemctl --user enable --now docker || die "無法啟用 rootless daemon"
    for ((i=1; i<=30; i++)); do
        if rootless info >/dev/null 2>&1; then return 0; fi
        if (( i < 30 )); then sleep 1; fi
    done
    die "rootless daemon 沒有回應"
}

has_image() { "$1" image inspect "$2" >/dev/null 2>&1; }

move_images() {
    local src img n=0
    local -A seen=()
    src=$(rootful images --format '{{.Repository}}:{{.Tag}}') || die "無法列出 rootful 映像"
    while read -r img; do
        case "$img" in
            gitlab/gitlab-runner-helper:*|registry.gitlab.com/gitlab-org/gitlab-runner/gitlab-runner-helper:*) IMAGES+=("$img") ;;
        esac
    done <<< "$src"
    if [[ -n $ALLOW ]]; then
        while read -r img || [[ -n $img ]]; do
            case "$img" in
                ''|'#'*|*'*'*|*'?'*) continue ;;
            esac
            IMAGES+=("$img")
        done < "$ALLOW"
    fi
    for img in "${IMAGES[@]}"; do
        [[ -n $img && $img != -* && -z ${seen[$img]:-} ]] || continue
        seen[$img]=1
        if has_image rootless "$img"; then continue; fi
        if has_image rootful "$img"; then
            log "  $img"
            rootful save "$img" | rootless load || die "搬映像失敗:$img(rootful runner 還在跑,沒有改其他東西)"
            (( ++n ))
        else
            warn "rootful 與 rootless 都沒有 $img,Runner 需要時會自己 pull"
        fi
    done
    (( n )) || log "  映像都已經在 rootless docker,不用搬"
}

stop_rootful() {
    local ids
    ids=$(compose rootful ps -q 2>/dev/null) || die "無法查詢 rootful 容器"
    if [[ -z $ids ]]; then log "  rootful 沒有這個 compose 的容器,不用 down"; return 0; fi
    compose rootful down 2>&1 | mask || die "rootful docker compose down 失敗"
}

rewrite_socket() {
    if (( ! OLD )); then log "  compose 已經掛 $RT/docker.sock"; return 0; fi
    [[ -e $COMPOSE.bak-$STAMP ]] || cp -a "$COMPOSE" "$COMPOSE.bak-$STAMP"
    sed -Ei "s@^([[:space:]]*-[[:space:]]+[\"']?)(/var)?/run/docker\\.sock:(/var/run/docker\\.sock)([:\"'[:space:]]|$)@\\1$RT/docker.sock:\\3\\4@" "$COMPOSE"
    if grep -Eq '(/var)?/run/docker\.sock:/var/run/docker\.sock' "$COMPOSE"; then
        die "$COMPOSE 的 docker.sock 沒有改成功(rootful 已經 down);手動改成 $RT/docker.sock 後重跑"
    fi
    log "  原檔留 $COMPOSE.bak-$STAMP"
}

ownership() {
    local path
    find "${TREES[@]}" -xdev -user 0 ! -path "$COMPOSE" ! -path "$COMPOSE.bak-*" -exec chown -h "$RUSER:$GROUP" {} +
    for path in "${VOLUMES[@]}"; do
        if [[ -e $path ]]; then
            find "$path" -xdev \( ! -uid "$U_ID" -o ! -group "$GROUP" \) -exec chown -h "$RUSER:$GROUP" {} +
        else
            install -d -o "$RUSER" -g "$GROUP" "$path"
        fi
    done
}

start_rootless() { compose rootless up -d 2>&1 | mask || die "rootless docker compose up -d 失敗"; }

verify() {
    local attempts=$1 ids=${2:-} i output valid
    for ((i=1; i<=attempts; i++)); do
        if [[ $cmd == here ]]; then ids=$(compose rootless ps -q 2>/dev/null) || ids=""; fi
        if [[ -n $ids ]]; then
            output=$(rootless exec "${ids%%$'\n'*}" gitlab-runner verify 2>&1 | mask) || true
            valid=$(awk '/is valid/ && !/is not valid/ {n++} END {print n+0}' <<< "$output")
            if (( valid >= RUNNERS )); then printf '%s\n' "$output"; ok "verify 通過"; return 0; fi
        fi
        if (( i < attempts )); then sleep 2; fi
    done
    [[ -z ${output:-} ]] || printf '%s\n' "$output"
    bad "verify 失敗,需要 $RUNNERS 個有效的 Runner"
}

here() {
    log "將 $DIR 的 Runner 搬到 $RUSER,使用 $RT/docker.sock"
    run "備份設定、掛載、映像清單與權限" backup
    run "啟用 rootless daemon" enable_daemon
    run "搬移缺少的映像" move_images
    run "停止執行中的 rootful Runner" stop_rootful
    run "更新 compose 的 docker.sock 來源" rewrite_socket
    run "調整 $DIR、$CONF 和可寫入掛載的擁有者" ownership
    run "啟動 rootless Runner" start_rootless
    run "執行 gitlab-runner verify" verify 5
    if (( ! DRY )); then log "搬移完成,備份位於 $BK。如需手動還原,請依 README 恢復設定與權限並重啟原服務。"; fi
}

check() {
    local path owned ids
    for path in "${TREES[@]}"; do
        if owned=$(find "$path" -xdev -user 0 ! -path "$COMPOSE" ! -path "$COMPOSE.bak-*" -print -quit) && [[ -z $owned ]]; then
            ok "$path 沒有 root 擁有的項目"
        else
            bad "$path 仍有 root 擁有的項目或無法檢查"
        fi
    done
    if ids=$(compose rootful ps -q 2>/dev/null) && [[ -z $ids ]]; then
        ok "rootful 容器已停止"
    else
        bad "rootful 容器仍在執行或無法查詢"
    fi
    if [[ ! -S $RT/docker.sock ]]; then
        bad "沒有 $RT/docker.sock,rootless daemon 沒在跑(check 不會啟動它)"
        return "$FAILED"
    fi
    if rootless info >/dev/null 2>&1; then ok "rootless daemon 有回應"; else bad "rootless daemon 沒有回應"; fi
    if ids=$(compose rootless ps -q 2>/dev/null) && [[ -n $ids ]]; then
        ok "rootless 容器執行中"
        verify 1 "$ids"
    else
        bad "找不到執行中的 rootless 容器"
    fi
    return "$FAILED"
}

cmd="${1:-}"
case "$cmd" in
    here|check)
        shift
        parse "$@"
        account
        read_min_api
        read_compose
        read_config
        "$cmd" ;;
    -h|--help) usage 0 ;;
    "") usage ;;
    *) die "不認得的參數:$1(請看 --help)" ;;
esac
