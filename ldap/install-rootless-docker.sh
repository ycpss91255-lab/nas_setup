#!/usr/bin/env bash
set -euo pipefail
[ "${1:-}" != prepare ] || { PATH=/usr/sbin:/usr/bin:/sbin:/bin; export PATH; unset BASH_ENV ENV CDPATH GLOBIGNORE; }

usage() {
    cat <<'TXT'
讓 LDAP 帳號在節點上用自己的 rootless docker daemon,不碰 rootful 的 /run/docker.sock。
rootful docker 只留給本機 docker 群組(管理帳號)與系統服務(nas-node-exporter)。

用法:
  bash install-rootless-docker.sh remote --host [SSH_USER@]ADDR[,...] [--stage DIR]
  sudo bash install-rootless-docker.sh here [--stage DIR]
  sudo bash install-rootless-docker.sh check [--user NAME]
  sudo bash install-rootless-docker.sh remove
  sudo bash install-rootless-docker.sh subid --user NAME [--restart]
  sudo bash install-rootless-docker.sh linger --user NAME [--off]

  remote   從管理用電腦登入目標機器,複製這支腳本並用 sudo 執行 here(sudo 由 sudo 自己問密碼)
  here     設定這一台(可以重複執行)
  check    檢查設定;--user 另外檢查這個 LDAP 帳號碰不到 rootful socket、自己的 daemon 有沒有回應
  remove   拿掉系統設定;subuid/subgid 與 /var/lib/rootless-docker 的資料保留
  subid    現在就替這個 LDAP 帳號配 subuid/subgid(平常 user manager 啟動時自動配);
           它的 user manager 已經在跑時只 daemon-reload 並提示,不自動重啟
  linger   替這個帳號開(或 --off 關,之後登入也不再自動開)linger

  --host LIST   目標機器,逗號分隔或重複
  --stage DIR   docker-ce 的機器:放 docker-ce-rootless-extras_*.deb 的資料夾(docker.com 連不到時在管理用電腦下載)
  --user NAME   LDAP 帳號
  --off         linger 改成關閉
  --restart     (subid)管理員確認這個帳號沒有程式在跑之後,重啟它的 user manager,套用 cgroup 委派

here 會做的事:
  - 依 dockerd 的套件判斷來源:Ubuntu docker.io 裝 uidmap rootlesskit slirp4netns dbus-user-session acl(Ubuntu archive);
    docker-ce 另外要 docker-ce-rootless-extras(已裝,或 --stage 裡和 docker-ce 同版本、同架構的 deb)
  - /etc/systemd/user/docker.service:不用 dockerd-rootless-setuptool.sh,data-root 放 /var/lib/rootless-docker/<uid>
  - /etc/systemd/system/user@.service.d/rootless-docker-delegate.conf:cgroup 委派 cpu cpuset io memory pids
  - /usr/local/sbin/lab-rootless-docker(這支腳本)與 /usr/local/bin/docker(連到它,rootless 帳號指向自己的 socket,第一次用時啟動 daemon)
  - /usr/local/bin/docker-clean(也連到它):使用者自己執行,清自己的 rootless docker 的建置快取與沒有名稱的映像
  - /etc/profile.d/rootless-docker.sh:rootless 帳號登入時設定 DOCKER_HOST
  - /etc/systemd/system/user@.service.d/rootless-docker-prepare.conf:每個帳號的 user manager 啟動前(root、systemd 的乾淨環境)
    配 subuid/subgid、建 data-root、預設開 linger(登出後容器繼續跑)
  - 安裝前就在跑的 user manager(還沒配 subuid/subgid 或 data-root 的 LDAP 帳號):現在補配、建 data-root、
    對它 daemon-reload;不自動重啟,提示管理員確認後用 subid --user NAME --restart 套用 cgroup 委派
  - 不改 nvidia-container-toolkit 的設定;GPU 機器提示用法(已用 gpu/install-rootless-gpu.sh 設定:--device nvidia.com/gpu=all;還沒:請管理員設定)
TXT
    exit "${1:-1}"
}

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }
warn() { echo "警告:$*" >&2; }

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
UID_MIN=1000000
SUB_BASE=2000000000
SUB_SIZE=65536
SUB_END=2147352576
UID_MAX=$(( UID_MIN + (SUB_END - SUB_BASE) / SUB_SIZE - 1 ))
SELF_DST=/usr/local/sbin/lab-rootless-docker
WRAP=/usr/local/bin/docker
CLEAN=/usr/local/bin/docker-clean
REAL_DOCKER=/usr/bin/docker
UNIT=/etc/systemd/user/docker.service
DELEGATE_DIR=/etc/systemd/system/user@.service.d
DELEGATE="$DELEGATE_DIR/rootless-docker-delegate.conf"
PROFILE=/etc/profile.d/rootless-docker.sh
PAM_PROFILE=/usr/share/pam-configs/rootless-docker
PREPARE="$DELEGATE_DIR/rootless-docker-prepare.conf"
BOOT_UNIT=lab-rootless-linger.service
BOOT="/etc/systemd/system/$BOOT_UNIT"
STATE=/etc/rootless-docker
AUTO_LINGER="$STATE/auto-linger"
DATA=/var/lib/rootless-docker
LOCK_DIR=/run/rootless-docker
LOCK="$LOCK_DIR/subid.lock"
LINGER_LOCK="$LOCK_DIR/linger.lock"
MANAGED="$STATE/managed.sha256"
NV_CONF=/etc/nvidia-container-runtime/config.toml
LINGER_DIR=/var/lib/systemd/linger
NO_LINGER="$STATE/no-linger"
APT_LOG=/var/log/install-rootless-docker-apt.log

HOSTS=(); STAGE=""; USER_NAME=""; OFF=0; RESTART=0; CUR_SH=""

parse() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --host)  IFS=',' read -ra _h <<< "${2:?}"; HOSTS+=("${_h[@]}"); shift 2 ;;
            --stage) STAGE="${2:?}"; shift 2 ;;
            --user)  USER_NAME="${2:?}"; shift 2 ;;
            --off)   OFF=1; shift ;;
            --restart) RESTART=1; shift ;;
            -h|--help) usage 0 ;;
            *) die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
}

need_root() { [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"; }

apt_q() {
    if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 apt-get -y -q "$@" </dev/null >>"$APT_LOG" 2>&1; then
        tail -n 20 "$APT_LOG" >&2
        die "apt-get $* 失敗,完整記錄在 $APT_LOG"
    fi
}

pkg_installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'; }

sub_start() { echo $(( SUB_BASE + ($1 - UID_MIN) * SUB_SIZE )); }
in_range() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge "$UID_MIN" ] && [ "$1" -le "$UID_MAX" ]; }

docker_gid() { getent group docker | cut -d: -f3; }
in_docker_group() {
    local g dg; dg="$(docker_gid)"; [ -n "$dg" ] || return 1
    for g in $(id -G "$1" 2>/dev/null); do [ "$g" != "$dg" ] || return 0; done
    return 1
}
has_subid_line() {
    local want; want="$1:$(sub_start "$1"):${SUB_SIZE}"
    grep -qxF "$want" /etc/subuid 2>/dev/null && grep -qxF "$want" /etc/subgid 2>/dev/null
}

eligible_uid() {
    local name; name="$(id -un "$1" 2>/dev/null)" || return 1
    in_range "$1" && ! in_docker_group "$name" && has_subid_line "$1"
}

subid_state() {
    local f="$1" uid="$2" name="$3" start want out line
    start="$(sub_start "$uid")"; want="${uid}:${start}:${SUB_SIZE}"
    if [ ! -e "$f" ] && [ ! -L "$f" ]; then echo missing; return 0; fi
    out="$(awk -F: -v u="$uid" -v n="$name" -v s="$start" -v c="$SUB_SIZE" -v w="$want" '
        $0 == w { p = 1; next }
        $1 == u || $1 == n { print "other " $0; next }
        $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && s < $2 + $3 && $2 < s + c { print "overlap " $0 }
        END { print (p ? "present" : "missing") }' "$f")" || { warn "讀不到 ${f},subuid/subgid 都不修改"; return 1; }
    case "$(tail -n1 <<< "$out")" in present|missing) ;; *) warn "讀不到 ${f},subuid/subgid 都不修改"; return 1 ;; esac
    line="$(sed -n 's/^other //p' <<< "$out")"
    if [ -n "$line" ]; then
        warn "$f 裡 ${name}(uid ${uid})已經有別的範圍:${line//$'\n'/ },不修改(應該是 ${want})"
        return 1
    fi
    line="$(sed -n 's/^overlap //p' <<< "$out")"
    if [ -n "$line" ]; then
        warn "$f 裡已有和 ${want} 重疊的範圍:${line//$'\n'/ },不修改"
        return 1
    fi
    tail -n1 <<< "$out"
}

append_line() {
    if [ -s "$1" ] && [ -n "$(tail -c1 "$1")" ]; then printf '\n' >> "$1" || return 1; fi
    printf '%s\n' "$2" >> "$1"
}

lock_subid() {
    if [ -e "$LOCK_DIR" ] && { [ -L "$LOCK_DIR" ] || [ "$(stat -c '%u %a' "$LOCK_DIR")" != "0 700" ]; }; then
        warn "$LOCK_DIR 不是 root 0700 的目錄,不使用"
        return 1
    fi
    install -d -m0700 -o root -g root "$LOCK_DIR" || return 1
    exec 9>"$LOCK" || return 1
    flock -w 10 9 || { warn "等不到 $LOCK"; return 1; }
}

ensure_subid() {
    local name="$1" uid su sg want
    uid="$(id -u "$name" 2>/dev/null)" || { warn "查不到帳號 $name"; return 1; }
    in_range "$uid" || { warn "${name} 的 uid ${uid} 不在 LDAP rootless 範圍(${UID_MIN}–${UID_MAX})"; return 1; }
    lock_subid || return 1
    want="${uid}:$(sub_start "$uid"):${SUB_SIZE}"
    su="$(subid_state /etc/subuid "$uid" "$name")" && sg="$(subid_state /etc/subgid "$uid" "$name")" || { exec 9>&-; return 1; }
    [ "$su" = present ] || append_line /etc/subuid "$want" || { exec 9>&-; return 1; }
    [ "$sg" = present ] || append_line /etc/subgid "$want" || { exec 9>&-; return 1; }
    exec 9>&-
    has_subid_line "$uid" || { warn "寫入後 /etc/subuid、/etc/subgid 沒有 ${want}"; return 1; }
}

ensure_data() {
    local uid gid
    uid="$(id -u "$1" 2>/dev/null)" && gid="$(id -g "$1" 2>/dev/null)" || return 1
    [[ "$uid" =~ ^[0-9]+$ ]] && [[ "$gid" =~ ^[0-9]+$ ]] || return 1
    [ -d "$DATA" ] || install -d -m0711 -o root -g root "$DATA" || return 1
    [ -d "$DATA/$uid" ] || install -d -m0700 -o "$uid" -g "$gid" "$DATA/$uid" || return 1
}

prepare_main() {
    local uid="${1:-}" name
    [[ "$uid" =~ ^[0-9]+$ ]] || exit 0
    if [ "$uid" -gt "$UID_MAX" ] && [ "$uid" -lt "$SUB_BASE" ]; then
        logger -t rootless-docker "uid ${uid} 超過 rootless 上限 ${UID_MAX},沒有配 subuid/subgid" 2>/dev/null || true
    fi
    in_range "$uid" || exit 0
    name="$(id -un "$uid" 2>/dev/null)" || exit 0
    if ensure_subid "$name"; then
        ensure_data "$name" || true
    else
        logger -t rootless-docker "subuid/subgid 沒有配給 ${name}(uid ${uid}),請管理員執行 check --user ${name}" 2>/dev/null || true
    fi
    auto_linger "$name" "$uid" || true
    exit 0
}

lock_linger() {
    if [ -e "$LOCK_DIR" ] && { [ -L "$LOCK_DIR" ] || [ "$(stat -c '%u %a' "$LOCK_DIR")" != "0 700" ]; }; then
        warn "$LOCK_DIR 不是 root 0700 的目錄,不使用"
        return 1
    fi
    install -d -m0700 -o root -g root "$LOCK_DIR" || return 1
    exec 8>"$LINGER_LOCK" || return 1
    flock -w 10 8 || { exec 8>&-; warn "等不到 $LINGER_LOCK"; return 1; }
}

drop_name() {
    local rest rc=0
    [ -f "$1" ] || return 0
    rest="$(grep -vxF -- "$2" "$1")" || rc=$?
    [ "$rc" -le 1 ] || { warn "讀不到 $1"; return 1; }
    if [ -n "$rest" ]; then printf '%s\n' "$rest" > "$1.new" || return 1; else : > "$1.new" || return 1; fi
    mv "$1.new" "$1"
}

auto_linger() {
    [ ! -e "$LINGER_DIR/$1" ] || return 0
    ! grep -qxF "$1" "$NO_LINGER" 2>/dev/null || return 0
    eligible_uid "$2" || return 0
    lock_linger || return 1
    if [ -e "$LINGER_DIR/$1" ] || grep -qxF "$1" "$NO_LINGER" 2>/dev/null; then exec 8>&-; return 0; fi
    install -d -m0755 "$STATE" && { grep -qxF "$1" "$AUTO_LINGER" 2>/dev/null || printf '%s\n' "$1" >> "$AUTO_LINGER"; } || { exec 8>&-; return 1; }
    exec 8>&-
    setsid flock -w 30 "$LINGER_LOCK" sh -c '! grep -qxF "$1" "$2" 2>/dev/null || exit 0; exec loginctl enable-linger "$1"' sh "$1" "$NO_LINGER" </dev/null >/dev/null 2>&1 &
}

user_systemctl() {
    timeout -k 3 10 systemctl --user -M "$1@" "${@:2}"
}

manager_hint() {
    warn "${1} 的 user manager 在安裝前就在跑:subuid/subgid 已配,可以用 rootless docker;cgroup 委派(--memory、--cpus 等)要等 user manager 重新啟動才生效。開著 linger 時登出不會停掉它;確認 ${1} 沒有程式在跑後執行 sudo bash ${SELF_DST} subid --user ${1} --restart,或等重新開機"
}

refresh_running_user() {
    local name="$1" uid="$2"
    if ! ensure_subid "$name"; then
        warn "${name} 的 subuid/subgid 沒有配(原因見上面),user manager 沒有變動"
        return 0
    fi
    if ! ensure_data "$name"; then
        warn "${name} 的 data-root 沒有建好,user manager 沒有變動"
        return 0
    fi
    user_systemctl "$name" daemon-reload || warn "${name} 的 user manager daemon-reload 失敗,docker 的 user unit 要等 user manager 重新啟動才看得到"
    auto_linger "$name" "$uid" || warn "${name} 的 linger 沒有自動開"
    manager_hint "$name"
}

needs_refresh() {
    ! has_subid_line "$1" || [ ! -d "$DATA/$1" ]
}

running_managers() {
    local out
    out="$(systemctl list-units --type=service --state=running --no-legend --plain 'user@*.service' 2>/dev/null)" || return 1
    sed -nE 's/^[[:space:]]*user@([0-9]+)\.service[[:space:]].*/\1/p' <<< "$out"
}

refresh_running() {
    local managers uid name
    managers="$(running_managers)" || die "列不出正在跑的 user manager(systemctl list-units 失敗)"
    for uid in $managers; do
        in_range "$uid" || continue
        name="$(id -un "$uid" 2>/dev/null)" || continue
        ! in_docker_group "$name" || continue
        if needs_refresh "$uid"; then
            log "${name} 的 user manager 在安裝前就在跑,補 subuid/subgid 與 data-root"
            refresh_running_user "$name" "$uid"
        elif [ "$1" -eq 1 ]; then
            log "${name} 的 user manager 正在跑,docker 的 user unit 有更新,對它 daemon-reload(不重啟)"
            user_systemctl "$name" daemon-reload || warn "${name} 的 user manager daemon-reload 失敗,新的 docker user unit 要等 user manager 重新啟動才生效"
        fi
    done
}

subid_main() {
    need_root
    [ -n "$USER_NAME" ] || die "要給 --user"
    local uid
    uid="$(id -u "$USER_NAME" 2>/dev/null)" || die "查不到帳號 $USER_NAME"
    USER_NAME="$(id -un "$uid" 2>/dev/null)" || die "查不到 uid $uid 的帳號名稱"
    if [ "$RESTART" -eq 1 ]; then
        ! in_docker_group "$USER_NAME" || die "${USER_NAME} 在本機 docker 群組,不是 rootless 帳號,不重啟它的 user manager"
        [ -f "$DELEGATE" ] && [ -f "$PREPARE" ] || die "這台還沒有 rootless 的 user@ 設定,先執行 here 再重啟"
    fi
    ensure_subid "$USER_NAME" || die "${USER_NAME} 沒有配 subuid/subgid"
    ensure_data "$USER_NAME" || die "${USER_NAME} 的 data-root 沒有建好"
    log "${USER_NAME}:$(grep "^${uid}:" /etc/subuid)"
    if ! systemctl is-active --quiet "user@${uid}.service"; then
        [ "$RESTART" -eq 0 ] || log "${USER_NAME} 的 user manager 沒有在跑,不用重啟;下次啟動時就會套用"
        return 0
    fi
    if [ "$RESTART" -eq 1 ]; then
        log "重啟 ${USER_NAME} 的 user manager(user@${uid}.service),它底下的服務、scope、D-Bus 和 rootless 容器都會停"
        systemctl restart "user@${uid}.service" || die "${USER_NAME} 的 user manager 沒有重啟成功"
        return 0
    fi
    in_docker_group "$USER_NAME" && return 0
    user_systemctl "$USER_NAME" daemon-reload || warn "${USER_NAME} 的 user manager daemon-reload 失敗,docker 的 user unit 要等 user manager 重新啟動才看得到"
    manager_hint "$USER_NAME"
}

wrap_main() {
    local uid sock; uid="$(id -u)"; sock="/run/user/${uid}/docker.sock"
    if [ -z "${DOCKER_HOST:-}" ] && [ -z "${DOCKER_CONTEXT:-}" ] && eligible_uid "$uid"; then
        export DOCKER_HOST="unix://${sock}"
    fi
    case "${1:-}" in ""|--version|-v|--help|-h|help) exec "$REAL_DOCKER" "$@" ;; esac
    if [ "${DOCKER_HOST:-}" = "unix://${sock}" ] && [ ! -S "$sock" ]; then
        [ -n "${XDG_RUNTIME_DIR:-}" ] || export XDG_RUNTIME_DIR="/run/user/${uid}"
        echo "==> 第一次使用,啟動你的 rootless docker daemon(systemctl --user enable --now docker)" >&2
        if systemctl --user --no-block enable --now docker.service >/dev/null 2>&1; then
            local _; for _ in $(seq 1 40); do [ -S "$sock" ] && break; sleep 0.5; done
        else
            echo "警告:rootless docker daemon 沒有啟動,看 systemctl --user status docker、journalctl --user -u docker" >&2
        fi
    fi
    exec "$REAL_DOCKER" "$@"
}

clean_main() {
    local uid sock opts cache used images answer id names n=0
    if [ $# -gt 0 ]; then
        echo "用法:docker-clean(不用 sudo、不帶參數)"
        echo "清理你在這台的 rootless docker:建置快取,以及沒有名稱、沒有容器使用的映像。會先列出再詢問。"
        case "$1" in -h|--help) exit 0 ;; *) exit 1 ;; esac
    fi
    uid="$(id -u)"; sock="/run/user/${uid}/docker.sock"
    [ "$uid" -ne 0 ] || die "不要用 sudo 或 root 執行,這個指令只清你自己的 docker"
    if [ ! -S "$sock" ] || [ -L "$sock" ] || [ "$(stat -c %u "$sock")" != "$uid" ]; then
        echo "你在這台沒有執行中的 rootless docker,沒有清理。用過但目前停著的話,先執行 docker info 再試。"
        exit 0
    fi
    unset DOCKER_CONTEXT
    export DOCKER_HOST="unix://${sock}" BUILDX_BUILDER=default
    opts="$("$REAL_DOCKER" info -f '{{json .SecurityOptions}}')" || die "你的 docker 沒有回應,沒有清理"
    [[ "$opts" == *name=rootless* ]] || die "連到的 docker 不是 rootless,沒有清理"
    cache="$("$REAL_DOCKER" system df --format '{{.Type}}\t{{.Size}}' | sed -n 's/^Build Cache\t//p')"
    used="$("$REAL_DOCKER" ps -aq --no-trunc | xargs -r "$REAL_DOCKER" inspect -f '{{.Image}}')"
    images="$("$REAL_DOCKER" image ls --no-trunc --filter dangling=true --format '{{.Repository}}\t{{.ID}}\t{{.Size}}\t{{.CreatedSince}}' |
        awk -F'\t' 'NR == FNR { skip[$1]; next } $1 == "<none>" && !($2 in skip) { print "  " $2 "  " $3 "  " $4 }' <(echo "$used") -)"
    echo "目前用量:"
    "$REAL_DOCKER" system df
    echo
    if [[ "${cache:-0B}" == 0B* ]] && [ -z "$images" ]; then echo "沒有可以清的項目。"; exit 0; fi
    echo "會刪除:"
    echo "- 全部的建置快取,共 ${cache:-0B}(和映像共用的部分不會空出空間;下次建置會比較慢)"
    echo "- 沒有名稱、沒有容器使用的映像:"
    echo "${images:-  沒有}"
    echo "不會動到:容器、volume、有名稱的映像。"
    read -r -p "要刪除嗎?輸入 y 確認:" answer || true
    case "$answer" in y|Y|yes) ;; *) echo "沒有刪除。"; exit 0 ;; esac
    "$REAL_DOCKER" builder prune -af | tail -n 1 || warn "建置快取沒有清完"
    while read -r id _; do
        [ -n "$id" ] || continue
        names="$("$REAL_DOCKER" image inspect -f '{{join .RepoTags " "}}' "$id" 2>/dev/null)" || continue
        [ -z "${names//[[:space:]]/}" ] || continue
        if "$REAL_DOCKER" image rm "$id" >/dev/null 2>&1; then n=$(( n + 1 )); fi
    done <<< "$images"
    echo "刪除了 $n 個沒有名稱的映像。"
    echo "清理後的用量:"
    "$REAL_DOCKER" system df
    exit 0
}

gpu_kind() {
    if [ -e /etc/nv_tegra_release ]; then echo jetson
    elif [ -e /dev/nvidiactl ] || command -v nvidia-smi >/dev/null 2>&1; then echo nvidia
    fi
}

GPU_TMPFILES=/etc/tmpfiles.d/nas-rootless-gpu.conf
CDI_DIRS=(/etc/cdi /var/run/cdi)

rootless_gpu_ready() {
    local d f
    [ -f "$GPU_TMPFILES" ] || return 1
    for d in "${CDI_DIRS[@]}"; do
        for f in "$d"/*.yaml "$d"/*.json; do
            [ -f "$f" ] && grep -q 'nvidia.com/gpu' "$f" && return 0
        done
    done
    return 1
}

gpu_hint() {
    if rootless_gpu_ready; then
        echo "GPU:rootless 用 docker run --device nvidia.com/gpu=all(CDI)"
    else
        echo "GPU:rootless 的 GPU 還沒設定,請管理員執行 gpu/install-rootless-gpu.sh here(rootful 與 k3s 的 GPU 不受影響)"
    fi
}

docker_pkg() {
    local d p; d="$(command -v dockerd 2>/dev/null)" || return 1
    for p in "$(readlink -f "$d")" "$d"; do
        dpkg -S "$p" 2>/dev/null | head -n1 | cut -d: -f1 | grep . && return 0
    done
    return 1
}

rootless_sh() {
    local p c
    for c in "$(command -v dockerd-rootless.sh 2>/dev/null || true)" /usr/share/docker.io/contrib/dockerd-rootless.sh \
             "$(dpkg -S '*/dockerd-rootless.sh' 2>/dev/null | sed -n 's/^[^:]*: //p' | head -n1 || true)" \
             "$(dpkg -L "$1" docker-ce-rootless-extras 2>/dev/null | grep '/dockerd-rootless\.sh$' | head -n1 || true)"; do
        [ -n "$c" ] && [ -x "$c" ] && { p="$c"; break; }
    done
    [ -n "${p:-}" ] || return 1
    echo "$p"
}

pick_deb() {
    local arch ver d m=()
    arch="$(dpkg --print-architecture)" || die "讀不到這台的套件架構(dpkg --print-architecture)"
    ver="$(dpkg-query -W -f='${Version}' docker-ce 2>/dev/null)" || ver=""
    [ -n "$ver" ] || die "讀不到 docker-ce 的版本,無法挑 --stage 裡的 docker-ce-rootless-extras"
    for d in "$STAGE"/docker-ce-rootless-extras_*.deb; do
        [ -f "$d" ] || continue
        [ "$(dpkg-deb -f "$d" Package 2>/dev/null)" = docker-ce-rootless-extras ] || continue
        [ "$(dpkg-deb -f "$d" Version 2>/dev/null)" = "$ver" ] || continue
        case "$(dpkg-deb -f "$d" Architecture 2>/dev/null)" in "$arch"|all) m+=("$d") ;; esac
    done
    [ ${#m[@]} -gt 0 ] || die "--stage ${STAGE} 裡沒有和 docker-ce ${ver}(${arch})相同版本的 docker-ce-rootless-extras_*.deb;請在管理用電腦下載這個版本、架構的 deb"
    readlink -f "${m[0]}"
}

write_if_changed() {
    local f="$1" mode="$2" content="$3"
    if [ -f "$f" ] && [ ! -L "$f" ] && [ "$(cat "$f")" = "$content" ]; then return 1; fi
    install -d -m0755 "$(dirname "$f")" || die "無法建立 $(dirname "$f")"
    printf '%s\n' "$content" > "$f" || die "無法寫入 $f"
    chmod "$mode" "$f" || die "無法設定 $f 的權限"
    log "寫入 $f"
}

ours() {
    [ -e "$1" ] || [ -L "$1" ] || return 0
    [ -f "$1" ] && [ ! -L "$1" ] && grep -qF "$2" "$1"
}

expected_text() {
    local sh
    case "$1" in
        "$UNIT") sh="$(sed -n 's/^ExecStart=\([^ ]*\) .*/\1/p' "$1" | head -n1)"; [ -n "$sh" ] || return 1; unit_text "$sh" ;;
        "$PROFILE") profile_text ;;
        "$DELEGATE") delegate_text ;;
        "$PREPARE") prepare_text ;;
        "$BOOT") boot_text ;;
        *) return 1 ;;
    esac
}

current_text() {
    case "$1" in
        "$UNIT") [ -n "$CUR_SH" ] || return 1; unit_text "$CUR_SH" ;;
        "$PROFILE") profile_text ;;
        "$DELEGATE") delegate_text ;;
        "$PREPARE") prepare_text ;;
        "$BOOT") boot_text ;;
        *) return 1 ;;
    esac
}

recorded() {
    local want
    [ -f "$MANAGED" ] || return 1
    want="$(awk -v f="$1" '$2 == f {print $1}' "$MANAGED")"
    [ -n "$want" ] && [ "$want" = "$(sha256sum < "$1" | cut -d' ' -f1)" ]
}

record_hash() {
    local rest
    install -d -m0755 "$STATE" || return 1
    rest="$(awk -v f="$1" '$2 != f' "$MANAGED" 2>/dev/null || true)"
    { [ -z "$rest" ] || printf '%s\n' "$rest"; sha256sum "$1"; } > "$MANAGED.new" && mv "$MANAGED.new" "$MANAGED"
}

ours_file() {
    local want
    [ -e "$1" ] || [ -L "$1" ] || return 0
    [ -f "$1" ] && [ ! -L "$1" ] || return 1
    if [ -f "$MANAGED" ] && awk -v f="$1" '$2 == f {found = 1} END {exit !found}' "$MANAGED"; then
        recorded "$1" && return 0
        want="$(current_text "$1")" || return 1
        [ "$(cat "$1")" = "$want" ]
        return
    fi
    want="$(expected_text "$1")" || return 1
    [ "$(cat "$1")" = "$want" ]
}

foreign_files() {
    local f
    for f in "$UNIT" "$PROFILE" "$DELEGATE" "$PREPARE" "$BOOT"; do ours_file "$f" || echo "$f"; done
    ours "$SELF_DST" "lab-rootless-docker" || echo "$SELF_DST"
    for f in "$WRAP" "$CLEAN"; do
        if [ -e "$f" ] || [ -L "$f" ]; then [ "$(readlink "$f" 2>/dev/null)" = "$SELF_DST" ] || echo "$f"; fi
    done
}

unit_text() {
    cat <<EOF
[Unit]
Description=Docker Application Container Engine (Rootless)
Documentation=https://docs.docker.com/go/rootless/

[Service]
Environment=PATH=$(dirname "$1"):/usr/sbin:/usr/bin:/sbin:/bin
Environment=DOCKERD_ROOTLESS_ROOTLESSKIT_NET=slirp4netns
Environment=DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER=builtin
ExecCondition=${SELF_DST} eligible
ExecStart=$1 --data-root ${DATA}/%U
ExecReload=/bin/kill -s HUP \$MAINPID
TimeoutSec=0
RestartSec=2
Restart=always
StartLimitBurst=3
StartLimitInterval=60s
LimitNOFILE=infinity
LimitNPROC=infinity
LimitCORE=infinity
TasksMax=infinity
Delegate=yes
Type=notify
NotifyAccess=all
KillMode=mixed

[Install]
WantedBy=default.target
EOF
}

profile_text() {
    cat <<EOF
if [ -z "\${DOCKER_HOST:-}" ] && [ -z "\${DOCKER_CONTEXT:-}" ] && [ -x ${SELF_DST} ] && ${SELF_DST} eligible 2>/dev/null; then
    DOCKER_HOST="unix:///run/user/\$(id -u)/docker.sock"
    export DOCKER_HOST
fi
EOF
}

delegate_text() {
    printf '[Service]\nDelegate=cpu cpuset io memory pids'
}

prepare_text() {
    printf '[Service]\nExecStartPre=+-/bin/bash -p %s prepare %%i' "$SELF_DST"
}

boot_text() {
    cat <<EOF
[Unit]
Description=Start rootless docker user managers that could not start at boot
After=sssd.service systemd-logind.service

[Service]
Type=exec
ExecStart=/bin/bash -p ${SELF_DST} linger-boot

[Install]
WantedBy=multi-user.target
EOF
}

linger_boot_main() {
    local n=0 f name uid left
    local -A tries=()
    while :; do
        left=()
        for f in "$LINGER_DIR"/*; do
            [ -e "$f" ] || continue
            name="${f##*/}"
            ! grep -qxF "$name" "$NO_LINGER" 2>/dev/null || continue
            uid="$(id -u "$name" 2>/dev/null)" && [ "$(id -nu "$name" 2>/dev/null)" = "$name" ] || { left+=("$name"); unset "tries[$name]"; continue; }
            in_range "$uid" || continue
            ! systemctl is-active --quiet "user@${uid}.service" || continue
            if [ "${tries[$name]:-0}" -ge 5 ]; then
                [ "${tries[$name]}" -gt 5 ] || log "${name}:試了 5 次還是沒有啟動,不再試"
                tries[$name]=6
                continue
            fi
            left+=("$name")
            lock_linger || continue
            ! systemctl is-active --quiet sssd || tries[$name]=$((${tries[$name]:-0} + 1))
            if [ -e "$f" ] && ! grep -qxF "$name" "$NO_LINGER" 2>/dev/null; then
                loginctl enable-linger "$name" 8>&- || true
                systemctl start --no-block "user@${uid}.service" 8>&- || true
            fi
            exec 8>&-
        done
        [ ${#left[@]} -gt 0 ] || return 0
        if [ "$n" -ge 1440 ]; then log "試了一天仍沒有啟動:${left[*]}"; return 0; fi
        n=$((n + 1))
        sleep 60
    done
}

here_main() {
    need_root
    command -v apt-get >/dev/null || die "不是 Debian/Ubuntu(沒有 apt-get)"
    local pkg want=() p missing=() deb="" sh foreign f unit_changed=0
    pkg="$(docker_pkg)" || die "$(hostname) 沒有 dockerd(先裝 docker)"
    [ -n "$pkg" ] || die "看不出 dockerd 屬於哪個套件"
    CUR_SH="$(rootless_sh "$pkg" 2>/dev/null || true)"
    foreign="$(foreign_files)"
    remove_old_pam
    [ -z "$foreign" ] || die "這些檔案已經存在而且不是這支腳本裝的,先確認它們是什麼:${foreign//$'\n'/ }"
    want=(uidmap slirp4netns dbus-user-session acl)
    case "$pkg" in
        docker-ce|docker-ce-cli)
            log "docker 來源:docker-ce(download.docker.com)"
            if ! pkg_installed docker-ce-rootless-extras; then
                [ -n "$STAGE" ] || die "docker-ce 需要 docker-ce-rootless-extras;這台連不到 docker.com,請在管理用電腦下載和 docker-ce 同版本的 docker-ce-rootless-extras_*.deb,用 --stage 資料夾帶過來"
                deb="$(pick_deb)"
            fi ;;
        *)
            log "docker 來源:${pkg}(Ubuntu archive)"
            want=(uidmap rootlesskit slirp4netns dbus-user-session acl) ;;
    esac
    for p in "${want[@]}"; do pkg_installed "$p" || missing+=("$p"); done
    if [ ${#missing[@]} -gt 0 ] || [ -n "$deb" ]; then
        log "安裝 ${missing[*]} ${deb}"
        [ ${#missing[@]} -eq 0 ] || apt_q update
        apt_q install --no-install-recommends "${missing[@]}" ${deb:+"$deb"}
    fi
    sh="$(rootless_sh "$pkg")" || die "找不到可執行的 dockerd-rootless.sh(套件 ${pkg})"
    log "dockerd-rootless.sh:$sh"

    install -d -m0711 -o root -g root "$DATA"
    chmod 0711 "$DATA"
    install -m0755 "$SELF" "$SELF_DST" || die "無法安裝 $SELF_DST"
    for f in "$WRAP" "$CLEAN"; do
        [ -L "$f" ] || { ln -s "$SELF_DST" "$f" || die "無法建立 $f"; log "建立 $f -> $SELF_DST"; }
    done
    write_if_changed "$UNIT" 644 "$(unit_text "$sh")" && unit_changed=1
    write_if_changed "$DELEGATE" 644 "$(delegate_text)" || true
    write_if_changed "$PREPARE" 644 "$(prepare_text)" || true
    write_if_changed "$PROFILE" 644 "$(profile_text)" || true
    write_if_changed "$BOOT" 644 "$(boot_text)" || true
    for f in "$UNIT" "$DELEGATE" "$PREPARE" "$PROFILE" "$BOOT"; do record_hash "$f" || die "無法記錄 $f 的雜湊($MANAGED)"; done
    systemctl daemon-reload || die "systemctl daemon-reload 失敗"
    systemctl enable "$BOOT_UNIT" >/dev/null 2>&1 || die "$BOOT_UNIT 沒有啟用"
    refresh_running "$unit_changed"
    case "$(gpu_kind)" in
        nvidia|jetson) log "$(gpu_hint);沒有改 ${NV_CONF}" ;;
    esac
    log "$(hostname) 完成。LDAP 帳號下次啟動 user manager(登入)時配 subuid/subgid、開 linger,第一次執行 docker 時啟動自己的 daemon;安裝前就在跑的 user manager 已補 subuid/subgid(cgroup 委派要重啟才生效,見上面的提示)。"
    log "rootful socket 要另外用 install-docker-access.sh remove 拿掉 LDAP 群組的 ACL"
}

remove_main() {
    need_root
    local f s uid name frag fail=0 left=() pkg
    remove_old_pam
    pkg="$(docker_pkg 2>/dev/null || true)"
    [ -z "$pkg" ] || CUR_SH="$(rootless_sh "$pkg" 2>/dev/null || true)"
    if [ -e "$BOOT" ] && ours_file "$BOOT"; then
        systemctl disable --now "$BOOT_UNIT" >/dev/null 2>&1 || die "$BOOT_UNIT 停用失敗,沒有移除任何檔案"
    fi
    for f in "$PROFILE" "$UNIT" "$DELEGATE" "$PREPARE" "$BOOT"; do
        if ! ours_file "$f"; then
            warn "$f 不是這支腳本裝的(內容和這支腳本產生的不同),保留"
            continue
        fi
        rm -f "$f"
    done
    rm -f "$MANAGED"
    rmdir "$DELEGATE_DIR" 2>/dev/null || true
    for f in "$WRAP" "$CLEAN"; do [ "$(readlink "$f" 2>/dev/null)" != "$SELF_DST" ] || rm -f "$f"; done
    systemctl daemon-reload || die "systemctl daemon-reload 失敗"
    for s in /run/user/*/docker.sock; do
        [ -S "$s" ] || continue
        uid="$(basename "$(dirname "$s")")"
        name="$(id -un "$uid" 2>/dev/null)" || continue
        in_range "$uid" || continue
        if ! frag="$(user_systemctl "$name" show -p FragmentPath --value docker.service)"; then
            warn "讀不到 ${name} 的 docker.service 是哪個檔案,沒有停"
            fail=1
            continue
        fi
        if [ "$frag" != "$UNIT" ]; then
            warn "${name} 的 docker.service 是 ${frag:-不明的來源},不是這支腳本裝的,保留"
            continue
        fi
        log "停止 ${name} 的 rootless daemon(容器會停,資料保留)"
        timeout -k 5 90 systemctl --user -M "${name}@" stop docker.service || { warn "${name} 的 daemon 沒有停下來"; fail=1; }
    done
    if [ -f "$AUTO_LINGER" ]; then
        lock_linger || die "拿不到 linger 名單的鎖"
        while read -r name; do
            [ -n "$name" ] || continue
            loginctl disable-linger "$name" || [ ! -e "$LINGER_DIR/$name" ] || { warn "${name} 的 linger 沒有關掉"; left+=("$name"); }
        done < "$AUTO_LINGER"
        if [ ${#left[@]} -gt 0 ]; then
            printf '%s\n' "${left[@]}" > "$AUTO_LINGER.new" && mv "$AUTO_LINGER.new" "$AUTO_LINGER" || warn "無法更新 $AUTO_LINGER"
            fail=1
        else
            rm -f "$AUTO_LINGER"
        fi
        exec 8>&-
    fi
    [ "$fail" -eq 0 ] || die "有帳號的 rootless daemon 沒停下來或 linger 沒關掉(見上面),系統設定已拿掉;修好後重跑 remove"
    log "已移除系統設定。保留:/etc/subuid、/etc/subgid 的範圍,${DATA} 裡每個人的資料、套件、${NO_LINGER}"
    if ours "$SELF_DST" "lab-rootless-docker"; then rm -f "$SELF_DST"; fi
}

R_FAIL=0
r_ok() { echo "  OK   $*"; }
r_ng() { echo "  NG   $*"; R_FAIL=1; }
r_info() { echo "  --   $*"; }

rootful_socket() {
    local p; p="$(systemctl show docker.socket -p Listen --value 2>/dev/null | awk '$2=="(Stream)" && $1 ~ /^\// {print $1; exit}')"
    echo "${p:-/run/docker.sock}"
}

sssd_min_id() {
    [ -r /etc/sssd/sssd.conf ] || return 0
    awk '/^[[:space:]]*\[domain\// { d++; c = d; has[d] = 0; next }
         /^[[:space:]]*\[/ { c = 0; next }
         c && /^[[:space:]]*min_id[[:space:]]*=/ { v = $0; sub(/^[^=]*=[[:space:]]*/, "", v); sub(/[[:space:]].*$/, "", v); val[c] = v; has[c] = 1 }
         END { m = ""; for (i = 1; i <= d; i++) { x = has[i] ? val[i] + 0 : 1; if (m == "" || x < m) m = x } print m }' /etc/sssd/sssd.conf
}

docker_member_issues() {
    local dg u uid min
    dg="$(docker_gid)"; [ -n "$dg" ] || return 0
    while read -r u; do
        [ -n "$u" ] || continue
        if ! uid="$(id -u "$u" 2>/dev/null)"; then echo "本機 docker 群組的成員 ${u} 查不到(LDAP 連不到?),無法確認它不是 LDAP 帳號"; continue; fi
        [ "$uid" -lt "$UID_MIN" ] || echo "LDAP 帳號在本機 docker 群組(等同 root):$u"
    done < <(getent group docker | cut -d: -f4 | tr ',' '\n' | sort -u)
    while read -r u; do
        [ -n "$u" ] && echo "LDAP 帳號的主要群組是本機 docker 群組(等同 root):$u"
    done < <(getent passwd | awk -F: -v g="$dg" -v m="$UID_MIN" '$4 == g && $3 >= m {print $1}')
    min="$(sssd_min_id)"
    if [ -n "$min" ] && [ "$dg" -ge "$min" ]; then
        echo "docker 群組的 gid ${dg} 在 sssd 的 LDAP id 範圍內(min_id ${min}),sssd 不列舉帳號,無法確認沒有 LDAP 帳號以它為主要群組"
    fi
}

pam_hits() { grep -lsF "${SELF_DST} pam" /etc/pam.d/* 2>/dev/null || true; }

remove_old_pam() {
    local hit
    if [ -e "$PAM_PROFILE" ] || [ -L "$PAM_PROFILE" ]; then
        [ -f "$PAM_PROFILE" ] && [ ! -L "$PAM_PROFILE" ] && grep -qF "${SELF_DST} pam" "$PAM_PROFILE" || die "$PAM_PROFILE 不是這支腳本裝的,先確認它是什麼"
        log "拿掉舊版的 PAM 設定(pam-auth-update --remove rootless-docker)"
        command -v pam-auth-update >/dev/null || die "沒有 pam-auth-update,無法拿掉 $PAM_PROFILE"
        DEBIAN_FRONTEND=noninteractive pam-auth-update --remove rootless-docker || die "pam-auth-update --remove 失敗,舊的 PAM 設定還在"
    fi
    hit="$(pam_hits)"
    [ -z "$hit" ] || die "/etc/pam.d 還有呼叫 ${SELF_DST} pam 的舊行(以 root 執行):${hit//$'\n'/ },請手動刪掉那幾行再重跑"
    rm -f "$PAM_PROFILE"
}

check_pam() {
    local hit
    hit="$(grep -lsF "$SELF_DST" /etc/pam.d/* 2>/dev/null || true)"
    [ -z "$hit" ] && r_ok "/etc/pam.d 沒有呼叫 $SELF_DST" || r_ng "/etc/pam.d 還有呼叫 ${SELF_DST}(舊版 PAM 設定,以 root 執行、會讀使用者環境):${hit//$'\n'/ },重跑 here"
}

check_sssd() {
    local conf=/etc/sssd/sssd.conf v
    [ -r "$conf" ] || { r_info "沒有 $conf,沒有檢查 LDAP uid 範圍"; return; }
    if grep -Eiq '^[[:space:]]*ldap_id_mapping[[:space:]]*=[[:space:]]*true' "$conf"; then
        r_ng "sssd 開了 ldap_id_mapping,uid 由 SID 算出,可能和 subuid 範圍(${SUB_BASE} 起)重疊"
        return
    fi
    v="$(sed -nE 's/^[[:space:]]*max_id[[:space:]]*=[[:space:]]*([0-9]+).*/\1/p' "$conf" | sort -n | tail -n1)"
    if [ -n "$v" ] && [ "$v" -ge "$SUB_BASE" ]; then
        r_ng "sssd 的 max_id ${v} 碰到 subuid 範圍(${SUB_BASE} 起)"
    else
        r_ok "sssd 沒有 id mapping,max_id ${v:-0}(0 = 不限,uid 用 LDAP 的 POSIX 屬性;要確認 LDAP 的 uid 都小於 ${SUB_BASE})"
    fi
}

check_loaded() {
    local managers uid v p bad=0
    if ! managers="$(running_managers)"; then
        r_ng "列不出正在跑的 user manager,無法確認 systemd 已載入 ${PREPARE}"
        return
    fi
    if [ -z "$managers" ]; then
        r_info "沒有正在跑的 user manager,沒有確認 systemd 載入的 user@ 設定"
        return
    fi
    for uid in $managers; do
        v="$(systemctl show -p NeedDaemonReload --value "user@${uid}.service" 2>/dev/null)" || v=""
        [ "$v" = no ] || { r_ng "user@${uid}.service 的設定需要 daemon-reload(NeedDaemonReload=${v:-讀不到}),重跑 here"; bad=1; }
        v="$(systemctl show -p DropInPaths --value "user@${uid}.service" 2>/dev/null)" || v=""
        for p in "$PREPARE" "$DELEGATE"; do
            [[ " $v " == *" $p "* ]] || { r_ng "user@${uid}.service 沒有載入 ${p},重跑 here"; bad=1; }
        done
    done
    [ "$bad" -eq 1 ] || r_ok "正在跑的 user manager 都已載入 rootless 的 user@ 設定"
}

check_main() {
    need_root
    local c sh sock extra v
    for c in rootlesskit slirp4netns newuidmap newgidmap; do
        command -v "$c" >/dev/null 2>&1 && r_ok "有 $c" || r_ng "沒有 $c"
    done
    if [ -f "$UNIT" ]; then
        sh="$(sed -n 's/^ExecStart=\([^ ]*\) .*/\1/p' "$UNIT")"
        [ -x "$sh" ] && r_ok "user unit $UNIT(${sh})" || r_ng "user unit 的 ${sh:-ExecStart} 不能執行"
    else
        r_ng "沒有 $UNIT"
    fi
    [ -x "$SELF_DST" ] && [ "$(readlink "$WRAP" 2>/dev/null)" = "$SELF_DST" ] && r_ok "docker 指令 $WRAP -> $SELF_DST" || r_ng "沒有 $SELF_DST 或 $WRAP"
    [ "$(readlink "$CLEAN" 2>/dev/null)" = "$SELF_DST" ] && r_ok "清理指令 $CLEAN -> $SELF_DST" || r_ng "沒有 $CLEAN,重跑 here"
    [ -f "$PROFILE" ] && r_ok "有 $PROFILE" || r_ng "沒有 $PROFILE"
    systemctl is-enabled --quiet "$BOOT_UNIT" 2>/dev/null && r_ok "開機時沒起來的 rootless 使用者服務會補啟動($BOOT_UNIT)" || r_ng "$BOOT_UNIT 沒有啟用,重跑 here"
    grep -qF "${SELF_DST} prepare" "$PREPARE" 2>/dev/null && r_ok "user manager 啟動前會配 subuid/subgid($PREPARE)" || r_ng "沒有 $PREPARE"
    grep -qx 'Delegate=cpu cpuset io memory pids' "$DELEGATE" 2>/dev/null && r_ok "cgroup 委派 cpu cpuset io memory pids" || r_ng "沒有 $DELEGATE"
    [ -d "$DATA" ] && [ "$(stat -c '%a %U' "$DATA")" = "711 root" ] && r_ok "$DATA 是 root 0711" || r_ng "$DATA 不存在或不是 root 0711"
    sock="$(rootful_socket)"
    if [ -S "$sock" ]; then
        if ! extra="$(getfacl -cpn "$sock" 2>/dev/null)"; then
            r_ng "getfacl 讀不到 $sock 的 ACL(沒有 acl 套件?),無法確認"
        else
            extra="$(printf '%s\n' "$extra" | grep -E '^(user|group):[^:]+:' || true)"
            [ -z "$extra" ] && r_ok "rootful socket $sock 沒有額外的 ACL" || r_ng "rootful socket $sock 還有 ACL:${extra//$'\n'/ }(install-docker-access.sh remove)"
        fi
        v="$(stat -Lc '%U:%G %a' "$sock")"
        [ "$v" = "root:docker 660" ] && r_ok "rootful socket 是 root:docker 660" || r_ng "rootful socket 是 ${v},應該是 root:docker 660"
        extra="$(docker_member_issues)"
        if [ -z "$extra" ]; then r_ok "本機 docker 群組沒有 LDAP 帳號"
        else while IFS= read -r v; do r_ng "$v"; done <<< "$extra"; fi
    else
        r_info "沒有 rootful socket $sock"
    fi
    v="$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null || true)"
    if [ "$v" = 1 ]; then
        if grep -rlqs 'rootlesskit' /etc/apparmor.d/ 2>/dev/null; then r_info "AppArmor 限制 userns,有 rootlesskit 的 profile"
        else r_info "AppArmor 限制 userns,/etc/apparmor.d 沒有 rootlesskit 的 profile(daemon 起不來時先看這裡)"; fi
    fi
    check_sssd
    check_pam
    check_loaded
    [ -e /usr/lib/systemd/user/dbus.socket ] && r_ok "有 dbus-user-session(使用者的 D-Bus)" || r_ng "沒有 dbus-user-session,systemctl --user 連不到使用者的 D-Bus"
    v="$(cat /proc/sys/user/max_user_namespaces 2>/dev/null || true)"
    [ "$v" != 0 ] || r_ng "user.max_user_namespaces 是 0,不能建立 user namespace"
    v="$(cat /proc/sys/kernel/unprivileged_userns_clone 2>/dev/null || true)"
    [ "$v" != 0 ] || r_ng "kernel.unprivileged_userns_clone 是 0,一般帳號不能建立 user namespace"
    case "$(gpu_kind)" in nvidia|jetson) r_info "$(gpu_hint)" ;; esac
    [ -z "$USER_NAME" ] || check_user "$USER_NAME" "$sock"
    return "$R_FAIL"
}

as_user() {
    local name="$1" rt="$2" cfg out rc=0 envs; shift 2
    cfg="$(mktemp -d /run/rootless-docker-check.XXXXXX)" || return 1
    out="$(mktemp /run/rootless-docker-check.XXXXXX)" || { rmdir "$cfg"; return 1; }
    chmod 0755 "$cfg"
    envs=(PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME="$cfg" DOCKER_CONFIG="$cfg")
    [ -z "$rt" ] || envs+=(XDG_RUNTIME_DIR="$rt" DBUS_SESSION_BUS_ADDRESS="unix:path=$rt/bus" DOCKER_HOST="unix://$rt/docker.sock")
    timeout -k 5 15 setsid -w runuser -u "$name" -- env -i "${envs[@]}" "$@" </dev/null >"$out" 2>&1 || rc=$?
    cat "$out"
    rm -f "$out"; rm -rf "$cfg"
    return "$rc"
}

check_user() {
    local name="$1" sock="$2" uid start rt out rc
    uid="$(id -u "$name" 2>/dev/null)" || { r_ng "查不到帳號 $name"; return; }
    in_range "$uid" || { r_ng "${name} 的 uid ${uid} 不在 LDAP rootless 範圍(${UID_MIN}–${UID_MAX}),不會配 subuid,不能用 rootless"; return; }
    start="$(sub_start "$uid")"
    rt="/run/user/${uid}"
    if has_subid_line "$uid"; then
        r_ok "${name} 的 subuid/subgid 是 ${uid}:${start}:${SUB_SIZE}"
    elif [ ! -e "$DATA/$uid" ] && [ ! -S "$rt/bus" ] && [ "$(subid_state /etc/subuid "$uid" "$name" 2>/dev/null)" = missing ] && [ "$(subid_state /etc/subgid "$uid" "$name" 2>/dev/null)" = missing ]; then
        r_info "${name} 還沒登入過這台,subuid/subgid 會在第一次登入時配(登入一次再跑 check --user)"
    else
        r_ng "${name} 的 subuid/subgid 不是 ${uid}:${start}:${SUB_SIZE}(有衝突或沒配好:看 /etc/subuid、/etc/subgid)"
    fi
    in_docker_group "$name" && r_ng "${name} 在本機 docker 群組(等同 root)" || r_ok "${name} 不在本機 docker 群組"
    if [ -S "$sock" ]; then
        out="$(as_user "$name" "" sh -c 'if [ -w "$1" ] || [ -r "$1" ]; then echo RW; else echo NONE; fi' _ "$sock" || true)"
        case "$out" in
            NONE) r_ok "${name} 不能讀寫 rootful socket $sock" ;;
            RW)   r_ng "${name} 可以讀寫 rootful socket $sock" ;;
            *)    r_ng "無法用 ${name} 檢查 rootful socket(runuser:${out:-沒有輸出})" ;;
        esac
    fi
    if [ ! -S "$rt/bus" ]; then
        r_info "${name} 沒有登入也沒開 linger,沒有測 rootless daemon(用 ${name} 登入一次再跑 check --user)"
        return
    fi
    if [ ! -S "$rt/docker.sock" ]; then
        rc=0; out="$(user_systemctl "$name" is-enabled docker.service 2>/dev/null)" || rc=$?
        if [ "$rc" -eq 0 ]; then
            r_ng "${name} 的 rootless daemon 已 enable,但沒有 $rt/docker.sock(看 journalctl --user -u docker)"
        elif [ "$out" = disabled ]; then
            r_info "${name} 還沒用過 docker(daemon 在第一次執行 docker 時才啟動),沒有測 rootless daemon"
        else
            r_ng "${name} 的 docker.service 狀態查不到(systemctl --user is-enabled 結束碼 ${rc}:${out:-沒有輸出}),也沒有 $rt/docker.sock"
        fi
        return
    fi
    out="$(as_user "$name" "$rt" "$REAL_DOCKER" info --format '{{json .SecurityOptions}}')" || { r_ng "${name} 的 rootless daemon 沒有回應:$(tail -n1 <<< "${out:-逾時或沒有輸出}")"; return; }
    [[ "$out" == *rootless* ]] && r_ok "${name} 的 rootless daemon 有回應(SecurityOptions 有 rootless)" || r_ng "${name} 的 daemon 不是 rootless:$out"
}

linger_main() {
    need_root
    [ -n "$USER_NAME" ] || die "要給 --user"
    local uid; uid="$(id -u "$USER_NAME" 2>/dev/null)" || die "查不到帳號 $USER_NAME"
    USER_NAME="$(id -un "$uid")" || die "查不到 uid $uid 的帳號名稱"
    if [ "$OFF" -eq 0 ]; then
        eligible_uid "$uid" || die "${USER_NAME} 不是 rootless 帳號(uid 要在 ${UID_MIN}–${UID_MAX}、不在 docker 群組、已配 subuid/subgid)"
    fi
    lock_linger || die "拿不到 linger 名單的鎖"
    if [ "$OFF" -eq 1 ]; then
        install -d -m0755 "$(dirname "$NO_LINGER")"
        grep -qxF "$USER_NAME" "$NO_LINGER" 2>/dev/null || printf '%s\n' "$USER_NAME" >> "$NO_LINGER" || die "無法寫入 $NO_LINGER"
        loginctl disable-linger "$USER_NAME" || [ ! -e "$LINGER_DIR/$USER_NAME" ] || die "${USER_NAME} 的 linger 沒有關掉(loginctl disable-linger 失敗),還留在 ${AUTO_LINGER};修好後重跑"
        drop_name "$AUTO_LINGER" "$USER_NAME" || die "無法更新 $AUTO_LINGER"
        exec 8>&-
        log "${USER_NAME} 已關閉 linger,登入時也不會再自動開(${NO_LINGER})"
        return
    fi
    drop_name "$AUTO_LINGER" "$USER_NAME" || die "無法更新 $AUTO_LINGER"
    drop_name "$NO_LINGER" "$USER_NAME" || die "無法更新 $NO_LINGER"
    exec 8>&-
    loginctl enable-linger "$USER_NAME"
    log "${USER_NAME} 已開 linger:登出後 daemon 和容器繼續跑;開機時只有用過 docker(daemon 已 enable)的人會自動啟動"
}

remote_main() {
    [ ${#HOSTS[@]} -gt 0 ] || die "要給 --host"
    [ -z "$STAGE" ] || [ -d "$STAGE" ] || die "--stage 不是資料夾:$STAGE"
    local h rd rc fail=0 args
    for h in "${HOSTS[@]}"; do
        [[ "$h" =~ ^([A-Za-z0-9][A-Za-z0-9._-]*@)?[A-Za-z0-9][A-Za-z0-9._:-]*$ ]] || die "--host 不合規則:$h"
    done
    for h in "${HOSTS[@]}"; do
        log "========== $h =========="
        rd="$(ssh -- "$h" 'umask 077; mktemp -d /tmp/rootless-docker.XXXXXX' </dev/null)" || { warn "$h 無法登入"; fail=1; continue; }
        [[ "$rd" =~ ^/tmp/rootless-docker\.[A-Za-z0-9]+$ ]] || { warn "$h 回傳的暫存目錄不對:$rd"; fail=1; continue; }
        args=(here)
        rc=0
        scp -q -- "$SELF" "$h:$rd/install-rootless-docker.sh" || rc=1
        if [ "$rc" -eq 0 ] && [ -n "$STAGE" ]; then scp -q -r -- "$STAGE" "$h:$rd/stage" || rc=1; args+=(--stage "$rd/stage"); fi
        [ "$rc" -ne 0 ] || ssh -t -- "$h" "sudo bash $rd/install-rootless-docker.sh ${args[*]}" || rc=$?
        ssh -- "$h" "rm -rf $rd" </dev/null || warn "$h:無法刪除 $rd"
        [ "$rc" -eq 0 ] || { warn "$h 失敗(結束碼 $rc)"; fail=1; }
    done
    return "$fail"
}

case "$(basename "$0")" in docker) wrap_main "$@" ;; docker-clean) clean_main "$@" ;; esac

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
    here)     parse "$@"; here_main ;;
    remote)   parse "$@"; remote_main ;;
    check)    parse "$@"; check_main ;;
    remove)   parse "$@"; remove_main ;;
    subid)    parse "$@"; subid_main ;;
    linger)   parse "$@"; linger_main ;;
    prepare)  prepare_main "$@" ;;
    linger-boot) linger_boot_main ;;
    eligible) eligible_uid "$(id -u)" ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
