#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
讓 LDAP 帳號在節點上用自己的 rootless docker daemon,不碰 rootful 的 /run/docker.sock。
rootful docker 只留給本機 docker 群組(管理帳號)與系統服務(nas-node-exporter)。

用法:
  bash install-rootless-docker.sh remote --host [SSH_USER@]ADDR[,...] [--stage DIR]
  sudo bash install-rootless-docker.sh here [--stage DIR]
  sudo bash install-rootless-docker.sh check [--user NAME]
  sudo bash install-rootless-docker.sh remove
  sudo bash install-rootless-docker.sh subid --user NAME
  sudo bash install-rootless-docker.sh linger --user NAME [--off]

  remote   從管理用電腦登入目標機器,複製這支腳本並用 sudo 執行 here(sudo 由 sudo 自己問密碼)
  here     設定這一台(可以重複執行)
  check    檢查設定;--user 另外檢查這個 LDAP 帳號碰不到 rootful socket、自己的 daemon 有沒有回應
  remove   拿掉系統設定;subuid/subgid 與 /var/lib/rootless-docker 的資料保留
  subid    現在就替這個 LDAP 帳號配 subuid/subgid(平常登入時 PAM 會自動配)
  linger   替這個帳號開(或 --off 關,之後登入也不再自動開)linger

  --host LIST   目標機器,逗號分隔或重複
  --stage DIR   docker-ce 的機器:放 docker-ce-rootless-extras_*.deb 的資料夾(docker.com 連不到時在管理用電腦下載)
  --user NAME   LDAP 帳號
  --off         linger 改成關閉

here 會做的事:
  - 依 dockerd 的套件判斷來源:Ubuntu docker.io 裝 uidmap rootlesskit slirp4netns dbus-user-session(Ubuntu archive);
    docker-ce 另外要 docker-ce-rootless-extras(已裝,或 --stage 裡的 deb)
  - /etc/systemd/user/docker.service:不用 dockerd-rootless-setuptool.sh,data-root 放 /var/lib/rootless-docker/<uid>
  - /etc/systemd/system/user@.service.d/rootless-docker-delegate.conf:cgroup 委派 cpu cpuset io memory pids
  - /usr/local/sbin/lab-rootless-docker(這支腳本)與 /usr/local/bin/docker(連到它,rootless 帳號指向自己的 socket,第一次用時啟動 daemon)
  - /etc/profile.d/rootless-docker.sh:rootless 帳號登入時設定 DOCKER_HOST
  - PAM(pam_exec):LDAP 帳號開 session 時配 subuid/subgid、建 data-root、預設開 linger(登出後容器繼續跑)
  - 不改 nvidia-container-toolkit 的設定;GPU 機器只回報 rootless 還不支援 --gpus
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
REAL_DOCKER=/usr/bin/docker
UNIT=/etc/systemd/user/docker.service
DELEGATE_DIR=/etc/systemd/system/user@.service.d
DELEGATE="$DELEGATE_DIR/rootless-docker-delegate.conf"
PROFILE=/etc/profile.d/rootless-docker.sh
PAM_PROFILE=/usr/share/pam-configs/rootless-docker
DATA=/var/lib/rootless-docker
LOCK=/run/lock/rootless-docker-subid.lock
NV_CONF=/etc/nvidia-container-runtime/config.toml
LINGER_DIR=/var/lib/systemd/linger
NO_LINGER=/etc/rootless-docker/no-linger
APT_LOG=/var/log/install-rootless-docker-apt.log

HOSTS=(); STAGE=""; USER_NAME=""; OFF=0

parse() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --host)  IFS=',' read -ra _h <<< "${2:?}"; HOSTS+=("${_h[@]}"); shift 2 ;;
            --stage) STAGE="${2:?}"; shift 2 ;;
            --user)  USER_NAME="${2:?}"; shift 2 ;;
            --off)   OFF=1; shift ;;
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
has_subid_line() { grep -q "^$1:" /etc/subuid 2>/dev/null && grep -q "^$1:" /etc/subgid 2>/dev/null; }

eligible_uid() {
    local name; name="$(id -un "$1" 2>/dev/null)" || return 1
    in_range "$1" && ! in_docker_group "$name" && has_subid_line "$1"
}

subid_file() {
    local f="$1" uid="$2" name="$3" start want line
    start="$(sub_start "$uid")"; want="${uid}:${start}:${SUB_SIZE}"
    touch "$f"
    line="$(awk -F: -v u="$uid" -v n="$name" '$1==u || $1==n' "$f")"
    if [ -n "$line" ]; then
        [ "$line" = "$want" ] && return 0
        warn "$f 裡 ${name}(uid ${uid})已經有別的範圍:${line//$'\n'/ },不修改(應該是 ${want})"
        return 1
    fi
    line="$(awk -F: -v s="$start" -v c="$SUB_SIZE" '$2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && s < $2+$3 && $2 < s+c' "$f")"
    if [ -n "$line" ]; then
        warn "$f 裡已有和 ${want} 重疊的範圍:${line//$'\n'/ },不修改"
        return 1
    fi
    printf '%s\n' "$want" >> "$f"
}

ensure_subid() {
    local name="$1" uid rc=0
    uid="$(id -u "$name" 2>/dev/null)" || { warn "查不到帳號 $name"; return 1; }
    in_range "$uid" || { warn "${name} 的 uid ${uid} 不在 LDAP rootless 範圍(${UID_MIN}–${UID_MAX})"; return 1; }
    mkdir -p "$(dirname "$LOCK")"
    exec 9>"$LOCK"
    flock -w 10 9 || { warn "等不到 $LOCK"; return 1; }
    subid_file /etc/subuid "$uid" "$name" || rc=1
    subid_file /etc/subgid "$uid" "$name" || rc=1
    exec 9>&-
    return "$rc"
}

ensure_data() {
    local uid gid; uid="$(id -u "$1")"; gid="$(id -g "$1")"
    [ -d "$DATA" ] || install -d -m0711 -o root -g root "$DATA"
    [ -d "$DATA/$uid" ] || install -d -m0700 -o "$uid" -g "$gid" "$DATA/$uid"
}

pam_main() {
    [ "${PAM_TYPE:-}" = open_session ] || exit 0
    local uid; uid="$(id -u "${PAM_USER:-}" 2>/dev/null)" || exit 0
    in_range "$uid" || exit 0
    ensure_subid "$PAM_USER" || logger -t rootless-docker "subuid/subgid 沒有配給 ${PAM_USER}(uid ${uid}),請管理員執行 check --user ${PAM_USER}" 2>/dev/null || true
    ensure_data "$PAM_USER" || true
    auto_linger "$PAM_USER" "$uid"
    exit 0
}

auto_linger() {
    [ ! -e "$LINGER_DIR/$1" ] || return 0
    ! grep -qxF "$1" "$NO_LINGER" 2>/dev/null || return 0
    eligible_uid "$2" || return 0
    PATH="${PATH:-/usr/sbin:/usr/bin:/sbin:/bin}" setsid loginctl enable-linger "$1" </dev/null >/dev/null 2>&1 &
}

wrap_main() {
    local uid sock; uid="$(id -u)"; sock="/run/user/${uid}/docker.sock"
    if [ -z "${DOCKER_HOST:-}" ] && [ -z "${DOCKER_CONTEXT:-}" ] && eligible_uid "$uid"; then
        export DOCKER_HOST="unix://${sock}"
    fi
    if [ "${DOCKER_HOST:-}" = "unix://${sock}" ] && [ ! -S "$sock" ]; then
        echo "==> 第一次使用,啟動你的 rootless docker daemon(systemctl --user enable --now docker)" >&2
        if systemctl --user enable --now docker.service >/dev/null 2>&1; then
            local _; for _ in $(seq 1 40); do [ -S "$sock" ] && break; sleep 0.5; done
        else
            echo "警告:rootless docker daemon 沒有啟動,看 systemctl --user status docker、journalctl --user -u docker" >&2
        fi
    fi
    exec "$REAL_DOCKER" "$@"
}

gpu_kind() {
    if [ -e /etc/nv_tegra_release ]; then echo jetson
    elif [ -e /dev/nvidiactl ] || command -v nvidia-smi >/dev/null 2>&1; then echo nvidia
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

write_if_changed() {
    local f="$1" mode="$2" content="$3"
    if [ -f "$f" ] && [ "$(cat "$f")" = "$content" ]; then return 1; fi
    install -d -m0755 "$(dirname "$f")"
    printf '%s\n' "$content" > "$f"
    chmod "$mode" "$f"
    log "寫入 $f"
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
if [ -z "\${DOCKER_HOST:-}" ] && [ -x ${SELF_DST} ] && ${SELF_DST} eligible 2>/dev/null; then
    DOCKER_HOST="unix:///run/user/\$(id -u)/docker.sock"
    export DOCKER_HOST
fi
EOF
}

pam_text() {
    cat <<EOF
Name: rootless docker subuid/subgid for LDAP users (install-rootless-docker.sh)
Default: no
Priority: 0
Session-Type: Additional
Session-Interactive-Only: no
Session:
	optional	pam_exec.so quiet /usr/bin/timeout 10 ${SELF_DST} pam
EOF
}

here_main() {
    need_root
    command -v apt-get >/dev/null && command -v pam-auth-update >/dev/null || die "不是 Debian/Ubuntu(沒有 apt-get 或 pam-auth-update)"
    local pkg want=() p missing=() deb="" sh
    pkg="$(docker_pkg)" || die "$(hostname) 沒有 dockerd(先裝 docker)"
    [ -n "$pkg" ] || die "看不出 dockerd 屬於哪個套件"
    if [ -e "$WRAP" ] && [ "$(readlink "$WRAP" 2>/dev/null)" != "$SELF_DST" ]; then
        die "$WRAP 已經存在而且不是這支腳本裝的,先確認它是什麼"
    fi
    want=(uidmap slirp4netns dbus-user-session)
    case "$pkg" in
        docker-ce|docker-ce-cli)
            log "docker 來源:docker-ce(download.docker.com)"
            if ! pkg_installed docker-ce-rootless-extras; then
                [ -n "$STAGE" ] && deb="$(ls "$STAGE"/docker-ce-rootless-extras_*.deb 2>/dev/null | sort | tail -n1)"
                [ -n "$deb" ] || die "docker-ce 需要 docker-ce-rootless-extras;這台連不到 docker.com,請在管理用電腦下載和 docker-ce 同版本的 docker-ce-rootless-extras_*.deb,用 --stage 資料夾帶過來"
            fi ;;
        *)
            log "docker 來源:${pkg}(Ubuntu archive)"
            want=(uidmap rootlesskit slirp4netns dbus-user-session) ;;
    esac
    for p in "${want[@]}"; do pkg_installed "$p" || missing+=("$p"); done
    if [ ${#missing[@]} -gt 0 ] || [ -n "$deb" ]; then
        log "安裝 ${missing[*]} ${deb}"
        apt_q update
        apt_q install --no-install-recommends "${missing[@]}" ${deb:+"$deb"}
    fi
    sh="$(rootless_sh "$pkg")" || die "找不到可執行的 dockerd-rootless.sh(套件 ${pkg})"
    log "dockerd-rootless.sh:$sh"

    install -d -m0711 -o root -g root "$DATA"
    chmod 0711 "$DATA"
    install -m0755 "$SELF" "$SELF_DST"
    [ -L "$WRAP" ] || { ln -s "$SELF_DST" "$WRAP"; log "建立 $WRAP -> $SELF_DST"; }
    write_if_changed "$UNIT" 644 "$(unit_text "$sh")" || true
    if write_if_changed "$DELEGATE" 644 "$(printf '[Service]\nDelegate=cpu cpuset io memory pids')"; then
        systemctl daemon-reload
    fi
    write_if_changed "$PROFILE" 644 "$(profile_text)" || true
    write_if_changed "$PAM_PROFILE" 644 "$(pam_text)" || true
    if ! grep -q "$SELF_DST pam" /etc/pam.d/common-session 2>/dev/null; then
        log "啟用 PAM 設定(pam-auth-update --enable rootless-docker)"
        DEBIAN_FRONTEND=noninteractive pam-auth-update --enable rootless-docker
    fi
    grep -q "$SELF_DST pam" /etc/pam.d/common-session || die "pam-auth-update 沒有加進 /etc/pam.d/common-session"
    case "$(gpu_kind)" in
        nvidia|jetson) warn "這台有 NVIDIA GPU:rootless 尚未支援 --gpus(沒有改 ${NV_CONF},rootful 與 k3s 的 GPU 不受影響)" ;;
    esac
    log "$(hostname) 完成。LDAP 帳號下次登入時配 subuid/subgid,第一次執行 docker 時啟動自己的 daemon。"
    log "rootful socket 要另外用 install-docker-access.sh remove 拿掉 LDAP 群組的 ACL"
}

remove_main() {
    need_root
    if [ -f "$PAM_PROFILE" ]; then
        DEBIAN_FRONTEND=noninteractive pam-auth-update --remove rootless-docker || true
        rm -f "$PAM_PROFILE"
    fi
    grep -q "$SELF_DST pam" /etc/pam.d/common-session 2>/dev/null && die "/etc/pam.d/common-session 還有 $SELF_DST,手動執行 pam-auth-update"
    rm -f "$PROFILE" "$UNIT" "$DELEGATE"
    rmdir "$DELEGATE_DIR" 2>/dev/null || true
    [ "$(readlink "$WRAP" 2>/dev/null)" != "$SELF_DST" ] || rm -f "$WRAP"
    systemctl daemon-reload || true
    log "已移除系統設定。保留:/etc/subuid、/etc/subgid 的範圍,${DATA} 裡每個人的資料、套件"
    local s
    for s in /run/user/*/docker.sock; do [ -S "$s" ] && warn "還在跑的 rootless daemon:$s(使用者登出或 systemctl --user stop docker 後才停)"; done
    rm -f "$SELF_DST"
}

R_FAIL=0
r_ok() { echo "  OK   $*"; }
r_ng() { echo "  NG   $*"; R_FAIL=1; }
r_info() { echo "  --   $*"; }

rootful_socket() {
    local p; p="$(systemctl show docker.socket -p Listen --value 2>/dev/null | awk '$2=="(Stream)" && $1 ~ /^\// {print $1; exit}')"
    echo "${p:-/run/docker.sock}"
}

check_main() {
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
    [ -f "$PROFILE" ] && r_ok "有 $PROFILE" || r_ng "沒有 $PROFILE"
    grep -q "$SELF_DST pam" /etc/pam.d/common-session 2>/dev/null && r_ok "PAM 會配 subuid/subgid" || r_ng "PAM 沒有啟用 rootless-docker"
    grep -qx 'Delegate=cpu cpuset io memory pids' "$DELEGATE" 2>/dev/null && r_ok "cgroup 委派 cpu cpuset io memory pids" || r_ng "沒有 $DELEGATE"
    [ -d "$DATA" ] && [ "$(stat -c '%a %U' "$DATA")" = "711 root" ] && r_ok "$DATA 是 root 0711" || r_ng "$DATA 不存在或不是 root 0711"
    sock="$(rootful_socket)"
    if [ -S "$sock" ]; then
        extra="$(getfacl -cpn "$sock" 2>/dev/null | grep -E '^(user|group):[^:]+:' || true)"
        [ -z "$extra" ] && r_ok "rootful socket $sock 沒有額外的 ACL" || r_ng "rootful socket $sock 還有 ACL:${extra//$'\n'/ }(install-docker-access.sh remove)"
        [ $(( 0$(stat -c %a "$sock") & 7 )) -eq 0 ] && r_ok "rootful socket 其他人不能讀寫($(stat -c '%U:%G %a' "$sock"))" || r_ng "rootful socket 其他人可以讀寫($(stat -c %a "$sock"))"
    else
        r_info "沒有 rootful socket $sock"
    fi
    v="$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null || true)"
    if [ "$v" = 1 ]; then
        if grep -rlqs 'rootlesskit' /etc/apparmor.d/ 2>/dev/null; then r_info "AppArmor 限制 userns,有 rootlesskit 的 profile"
        else r_info "AppArmor 限制 userns,/etc/apparmor.d 沒有 rootlesskit 的 profile(daemon 起不來時先看這裡)"; fi
    fi
    case "$(gpu_kind)" in nvidia|jetson) r_info "GPU:rootless 尚未支援 --gpus,要用 GPU 請找管理員(rootful 不受影響)" ;; esac
    [ -z "$USER_NAME" ] || check_user "$USER_NAME" "$sock"
    return "$R_FAIL"
}

check_user() {
    local name="$1" sock="$2" uid start rt out
    uid="$(id -u "$name" 2>/dev/null)" || { r_ng "查不到帳號 $name"; return; }
    in_range "$uid" || { r_ng "${name} 的 uid ${uid} 不在 LDAP rootless 範圍"; return; }
    start="$(sub_start "$uid")"
    grep -qx "${uid}:${start}:${SUB_SIZE}" /etc/subuid 2>/dev/null && grep -qx "${uid}:${start}:${SUB_SIZE}" /etc/subgid 2>/dev/null \
        && r_ok "${name} 的 subuid/subgid 是 ${uid}:${start}:${SUB_SIZE}" \
        || r_ng "${name} 的 subuid/subgid 不是 ${uid}:${start}:${SUB_SIZE}(還沒登入過,或有衝突:看 /etc/subuid)"
    in_docker_group "$name" && r_ng "${name} 在本機 docker 群組(等同 root)" || r_ok "${name} 不在本機 docker 群組"
    if [ -S "$sock" ]; then
        if runuser -u "$name" -- sh -c "[ -w '$sock' ] || [ -r '$sock' ]"; then r_ng "${name} 可以讀寫 rootful socket $sock"
        else r_ok "${name} 不能讀寫 rootful socket $sock"; fi
    fi
    rt="/run/user/${uid}"
    if [ ! -S "$rt/bus" ]; then
        r_info "${name} 沒有登入也沒開 linger,沒有測 rootless daemon(用 ${name} 登入一次再跑 check --user)"
        return
    fi
    out="$(runuser -u "$name" -- env XDG_RUNTIME_DIR="$rt" DBUS_SESSION_BUS_ADDRESS="unix:path=$rt/bus" DOCKER_HOST="unix://$rt/docker.sock" \
        "$REAL_DOCKER" info --format '{{json .SecurityOptions}}' 2>&1)" || { r_ng "${name} 的 rootless daemon 沒有回應:$(tail -n1 <<< "$out")"; return; }
    [[ "$out" == *rootless* ]] && r_ok "${name} 的 rootless daemon 有回應(SecurityOptions 有 rootless)" || r_ng "${name} 的 daemon 不是 rootless:$out"
}

linger_main() {
    need_root
    [ -n "$USER_NAME" ] || die "要給 --user"
    local uid; uid="$(id -u "$USER_NAME" 2>/dev/null)" || die "查不到帳號 $USER_NAME"
    if [ "$OFF" -eq 1 ]; then
        install -d -m0755 "$(dirname "$NO_LINGER")"
        grep -qxF "$USER_NAME" "$NO_LINGER" 2>/dev/null || printf '%s\n' "$USER_NAME" >> "$NO_LINGER"
        loginctl disable-linger "$USER_NAME"
        log "${USER_NAME} 已關閉 linger,登入時也不會再自動開(${NO_LINGER})"
        return
    fi
    eligible_uid "$uid" || die "${USER_NAME} 不是 rootless 帳號(uid 要在 ${UID_MIN}–${UID_MAX}、不在 docker 群組、已配 subuid/subgid)"
    if [ -f "$NO_LINGER" ]; then sed -i "/^${USER_NAME}\$/d" "$NO_LINGER"; fi
    loginctl enable-linger "$USER_NAME"
    log "${USER_NAME} 已開 linger:登出後 daemon 和容器繼續跑;開機時只有用過 docker(daemon 已 enable)的人會自動啟動"
}

remote_main() {
    [ ${#HOSTS[@]} -gt 0 ] || die "要給 --host"
    [ -z "$STAGE" ] || [ -d "$STAGE" ] || die "--stage 不是資料夾:$STAGE"
    local h rd rc fail=0 args
    for h in "${HOSTS[@]}"; do
        [[ "$h" =~ ^([A-Za-z0-9._-]+@)?[A-Za-z0-9._:-]+$ ]] || die "--host 不合規則:$h"
    done
    for h in "${HOSTS[@]}"; do
        log "========== $h =========="
        rd="$(ssh "$h" 'umask 077; mktemp -d /tmp/rootless-docker.XXXXXX' </dev/null)" || { warn "$h 無法登入"; fail=1; continue; }
        [[ "$rd" =~ ^/tmp/rootless-docker\.[A-Za-z0-9]+$ ]] || { warn "$h 回傳的暫存目錄不對:$rd"; fail=1; continue; }
        args=(here)
        rc=0
        scp -q "$SELF" "$h:$rd/install-rootless-docker.sh" || rc=1
        if [ "$rc" -eq 0 ] && [ -n "$STAGE" ]; then scp -q -r "$STAGE" "$h:$rd/stage" || rc=1; args+=(--stage "$rd/stage"); fi
        [ "$rc" -ne 0 ] || ssh -t "$h" "sudo bash $rd/install-rootless-docker.sh ${args[*]}" || rc=$?
        ssh "$h" "rm -rf $rd" </dev/null || warn "$h:無法刪除 $rd"
        [ "$rc" -eq 0 ] || { warn "$h 失敗(結束碼 $rc)"; fail=1; }
    done
    return "$fail"
}

case "$(basename "$0")" in docker) wrap_main "$@" ;; esac

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
    here)     parse "$@"; here_main ;;
    remote)   parse "$@"; remote_main ;;
    check)    parse "$@"; check_main ;;
    remove)   parse "$@"; remove_main ;;
    subid)    parse "$@"; need_root; [ -n "$USER_NAME" ] || die "要給 --user"; ensure_subid "$USER_NAME" || die "${USER_NAME} 沒有配 subuid/subgid"; ensure_data "$USER_NAME"; log "${USER_NAME}:$(grep "^$(id -u "$USER_NAME"):" /etc/subuid)" ;;
    linger)   parse "$@"; linger_main ;;
    pam)      pam_main ;;
    eligible) eligible_uid "$(id -u)" ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
