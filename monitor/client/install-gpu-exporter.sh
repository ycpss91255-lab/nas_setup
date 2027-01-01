#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034
set -euo pipefail

CFG_HOSTS=""
CFG_YES=0

NAME="nas-gpu-exporter"
PREFIX="/usr/local/lib/$NAME"
UNIT="/etc/systemd/system/$NAME.service"

NVIDIA_VERSION="2.2.0"
NVIDIA_URL="https://github.com/utkuozdemir/nvidia_gpu_exporter/releases/download/v${NVIDIA_VERSION}"
NVIDIA_SHA_x86_64="51174ff19cb52597d1aeb5605a1df176b9ef97dc71c54a13e1766e69eef3c071"
NVIDIA_SHA_aarch64="7a091ddeb262f1a8697829469b1ca7193aaaa5bbe8f9321853580a4da6c34b32"
NVIDIA_PORT=9835

JETSON_COMMIT="e87c7c8986fb30f7c4ed8834d217a03f3b71a285"
JETSON_URL="https://raw.githubusercontent.com/pgodlews/jetson-orin-exporter/${JETSON_COMMIT}/jetson_exporter.py"
JETSON_SHA="4101c842caa40cd07fdd908b850ab9a757fb41be354ffb580e78e56371a3e8ce"
JETSON_PORT=9101
PROMCLIENT_FILE="prometheus_client-0.26.0-py3-none-any.whl"
PROMCLIENT_URL="https://files.pythonhosted.org/packages/eb/a3/b69efbf4143b5b9859b977770bbbabcc2796b702fa69dc40271e45cd5a56/${PROMCLIENT_FILE}"
PROMCLIENT_SHA="fa93d06737aa02bacd05794768508bb97d2fbee28cb3bca04eaae92f0ca953d6"

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
BATCH="$(dirname "$SELF")/../../multi-host/batch.sh"

WORK=""
unset pw _v
T_HOST=(); T_USER=(); T_SHOW=(); T_KEY=(); T_SUDO=(); T_KIND=(); T_ARCH=(); T_RDIR=()
SO=(); REASON=""

die()  { echo "錯誤:$*" >&2; exit 1; }
warn() { echo "警告:$*" >&2; }
log()  { echo "==> $*"; }
usage() {
    cat <<'EOF'
在有 NVIDIA GPU 的機器裝 GPU exporter(systemd 服務 nas-gpu-exporter,非 root),
讓 NAS 上的 Zabbix 抓 GPU 使用率、記憶體、溫度、功耗。說明見 monitor/README.md 的「GPU」。

自動判斷機器種類:
  nvidia   x86 / arm64 + NVIDIA 獨立顯卡:utkuozdemir/nvidia_gpu_exporter,埠 9835
  jetson   NVIDIA Jetson(L4T,要已裝 jetson-stats 的 jtop 服務):pgodlews/jetson-orin-exporter,埠 9101
下載的檔案都固定版本並比對 sha256。移除用同目錄的 remove-gpu-exporter.sh。

主要用法:在你自己的電腦上執行,可以一次多台。
  bash install-gpu-exporter.sh --host [SSH_USER@]IP[,[SSH_USER@]IP...]
  能用 SSH key 登入就直接用;不行才問密碼(sudo 也用同一個密碼)。
  多台時同時檢查、同時安裝,每台的輸出各自寫在紀錄檔。
  在你的電腦下載並驗證檔案,檢查每台(SSH、sudo、GPU 種類),顯示摘要,
  輸入 y 後全部自動完成;確認之前不會改任何機器。

在目標機器上直接執行(用 sudo,檔案從網路下載):
  sudo bash install-gpu-exporter.sh here    安裝或更新這一台
  bash install-gpu-exporter.sh check        只看狀態

參數
  --host [SSH_USER@]IP   目標機器,可重複或用逗號 a,b,c
  --hosts-file FILE      機器清單,每行「名稱 [SSH 目標]」,可重複
  --jobs N               多台時同時執行的上限,1 到 50,預設 10
  --yes, -y              跳過最後的確認
  -h, --help             顯示這份說明
EOF
    exit "${1:-1}"
}
valid_name() { [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]; }

[ -t 1 ] && printf '\e[?1004l'
flush_stdin() {
    [ -t 0 ] || return 0
    local _t; while read -r -t 0.05 -n 4096 _t 2>/dev/null; do :; done; return 0
}
read_secret() {
    local _v
    flush_stdin
    read -rsp "$2" _v; echo
    _v="${_v//$'\e[I'/}"; _v="${_v//$'\e[O'/}"
    printf -v "$1" '%s' "$_v"
}
preset_secret() {
    local f="${INSTALL_ALL_SECRETS:-}/$1"
    [ -n "${INSTALL_ALL_SECRETS:-}" ] && [ -r "$f" ] || return 1
    printf -v "$2" '%s' "$(head -n1 "$f")"
}
ssh_resolve() { ssh -G "$1" 2>/dev/null | awk -v f="$2" '$1==f {print $2; exit}'; }

detect_kind() {
    if [ -e /etc/nv_tegra_release ]; then echo jetson
    elif [ -e /dev/nvidiactl ] || command -v nvidia-smi >/dev/null 2>&1; then echo nvidia
    else echo none; fi
}

fetch() {
    local url="$1" out="$2"
    if command -v curl >/dev/null 2>&1; then curl -fsSL -o "$out" "$url"
    elif command -v wget >/dev/null 2>&1; then wget -qO "$out" "$url"
    elif command -v python3 >/dev/null 2>&1; then
        python3 -c 'import sys,urllib.request; urllib.request.urlretrieve(sys.argv[1], sys.argv[2])' "$url" "$out"
    else die "沒有 curl、wget 或 python3 可以下載 $url"; fi
}

get_file() {
    local dir="$1" file="$2" url="$3" sha="$4"
    if [ ! -f "$dir/$file" ]; then
        fetch "$url" "$dir/$file.part" || die "下載失敗:$url"
        mv "$dir/$file.part" "$dir/$file"
    fi
    echo "$sha  $dir/$file" | sha256sum -c --quiet - >/dev/null 2>&1 \
        || { rm -f "$dir/$file"; die "$file 的 sha256 不符,已刪除"; }
}

nvidia_file() { echo "nvidia_gpu_exporter_${NVIDIA_VERSION}_linux_$1.tar.gz"; }
nvidia_sha() {
    case "$1" in
        x86_64) echo "$NVIDIA_SHA_x86_64" ;;
        aarch64) echo "$NVIDIA_SHA_aarch64" ;;
        *) return 1 ;;
    esac
}
tar_arch() { case "$1" in aarch64) echo arm64 ;; *) echo "$1" ;; esac; }

fetch_for() {
    local dir="$1" kind="$2" arch="$3" sha
    case "$kind" in
        nvidia)
            sha="$(nvidia_sha "$arch")" || die "不支援的架構:$arch"
            get_file "$dir" "$(nvidia_file "$(tar_arch "$arch")")" \
                "$NVIDIA_URL/$(nvidia_file "$(tar_arch "$arch")")" "$sha"
            ;;
        jetson)
            get_file "$dir" jetson_exporter.py "$JETSON_URL" "$JETSON_SHA"
            get_file "$dir" "$PROMCLIENT_FILE" "$PROMCLIENT_URL" "$PROMCLIENT_SHA"
            ;;
    esac
}

unit_text() {
    local kind="$1"
    cat <<EOF
[Unit]
Description=GPU exporter for Zabbix ($kind, nas_setup)
EOF
    if [ "$kind" = jetson ]; then
        cat <<EOF
After=network-online.target jtop.service
Wants=network-online.target
Requires=jtop.service

[Service]
User=$NAME
Group=$NAME
SupplementaryGroups=jtop
Environment=PYTHONPATH=$PREFIX/lib
Environment=PYTHONDONTWRITEBYTECODE=1
Environment=PYTHONUNBUFFERED=1
ExecStart=/usr/bin/python3 $PREFIX/jetson_exporter.py
EOF
    else
        cat <<EOF
After=network-online.target
Wants=network-online.target

[Service]
User=$NAME
Group=$NAME
ExecStart=$PREFIX/nvidia_gpu_exporter --web.listen-address=:$NVIDIA_PORT
EOF
    fi
    cat <<EOF
Restart=always
RestartSec=10
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ProtectControlGroups=yes
ProtectKernelModules=yes

[Install]
WantedBy=multi-user.target
EOF
}

port_of() { if [ "$1" = jetson ]; then echo "$JETSON_PORT"; else echo "$NVIDIA_PORT"; fi; }
probe_of() { if [ "$1" = jetson ]; then echo jetson_gpu_usage_percent; else echo nvidia_smi_utilization_gpu_ratio; fi; }

scrape() {
    python3 -c 'import sys,urllib.request; sys.stdout.write(urllib.request.urlopen(sys.argv[1], timeout=10).read().decode())' \
        "http://127.0.0.1:$1/metrics" 2>/dev/null || true
}

put_file() {
    local src="$1" dst="$2" mode="$3"
    if [ -f "$dst" ] && cmp -s "$src" "$dst"; then return 1; fi
    install -m "$mode" -o root -g root "$src" "$dst" || die "無法寫入 $dst"
}

install_here() {
    local src="$1" kind arch tmp changed=0 port out _
    [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo bash $0 here)"
    command -v systemctl >/dev/null 2>&1 || die "$(hostname) 沒有 systemd"
    kind="$(detect_kind)"; arch="$(uname -m)"
    [ "$kind" != none ] || die "$(hostname) 沒有 NVIDIA GPU"
    if [ "$kind" = jetson ]; then
        systemctl is-active --quiet jtop.service || die "$(hostname) 的 jtop 服務沒有在跑(先裝 jetson-stats)"
        getent group jtop >/dev/null || die "$(hostname) 沒有 jtop 群組"
        command -v python3 >/dev/null 2>&1 || die "$(hostname) 沒有 python3"
        python3 -c 'import jtop' 2>/dev/null || die "$(hostname) 的 python3 找不到 jtop 模組"
    else
        nvidia_sha "$arch" >/dev/null || die "不支援的架構:$arch"
    fi
    tmp="$(mktemp -d)"; WORK="$tmp"
    trap 'rm -rf "$WORK"' EXIT
    if [ -n "$src" ]; then cp -a "$src"/. "$tmp"/; fi
    fetch_for "$tmp" "$kind" "$arch"

    if getent passwd "$NAME" >/dev/null && [ "$(id -u "$NAME")" -ge 1000 ]; then
        systemctl stop "$NAME.service" 2>/dev/null || true
        userdel "$NAME"
        getent group "$NAME" >/dev/null && groupdel "$NAME"
        log "$(hostname):$NAME 的 uid 不在系統範圍，重建"
        changed=1
    fi
    if ! getent passwd "$NAME" >/dev/null; then
        useradd --system -K SYS_UID_MIN=100 -K SYS_UID_MAX=999 -K SYS_GID_MIN=100 -K SYS_GID_MAX=999 \
            --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin --user-group "$NAME"
        log "$(hostname):建立系統帳號 $NAME(uid $(id -u "$NAME"))"
    fi
    install -d -m 755 -o root -g root "$PREFIX"
    if [ "$kind" = jetson ]; then
        rm -f "$PREFIX/nvidia_gpu_exporter"
        put_file "$tmp/jetson_exporter.py" "$PREFIX/jetson_exporter.py" 644 && changed=1
        if [ ! -f "$PREFIX/lib/.$PROMCLIENT_FILE" ]; then
            rm -rf "${PREFIX:?}/lib"
            install -d -m 755 -o root -g root "$PREFIX/lib"
            python3 -m zipfile -e "$tmp/$PROMCLIENT_FILE" "$PREFIX/lib"
            touch "$PREFIX/lib/.$PROMCLIENT_FILE"
            chown -R root:root "$PREFIX/lib"; chmod -R u=rwX,go=rX "$PREFIX/lib"
            changed=1
        fi
    else
        rm -rf "${PREFIX:?}/jetson_exporter.py" "${PREFIX:?}/lib"
        tar -xzf "$tmp/$(nvidia_file "$(tar_arch "$arch")")" -C "$tmp" nvidia_gpu_exporter
        put_file "$tmp/nvidia_gpu_exporter" "$PREFIX/nvidia_gpu_exporter" 755 && changed=1
    fi
    unit_text "$kind" > "$tmp/unit"
    put_file "$tmp/unit" "$UNIT" 644 && { changed=1; systemctl daemon-reload; }
    systemctl enable --quiet "$NAME.service"
    if [ "$changed" = 1 ] || ! systemctl is-active --quiet "$NAME.service"; then
        log "$(hostname):啟動 $NAME($kind)"
        systemctl restart "$NAME.service"
    else
        log "$(hostname):已經是同一版本,不用改"
    fi
    port="$(port_of "$kind")"
    for _ in $(seq 1 15); do
        out="$(scrape "$port")"
        if grep -q "^$(probe_of "$kind")" <<<"$out"; then
            log "$(hostname):正常($kind),Zabbix 可以抓 http://<這台的 IP>:$port/metrics"
            return 0
        fi
        sleep 2
    done
    journalctl -u "$NAME.service" -n 20 --no-pager >&2 || true
    die "$(hostname):$NAME 沒有回應(埠 $port 被占用?)"
}

check_here() {
    local kind
    kind="$(detect_kind)"
    if systemctl cat "$NAME.service" >/dev/null 2>&1; then
        echo "$(hostname):$NAME 種類=$kind 執行中=$(systemctl is-active "$NAME.service") 開機啟動=$(systemctl is-enabled "$NAME.service") 埠=$(port_of "$kind")"
    else
        echo "$(hostname):沒有安裝 $NAME(種類=$kind)"
    fi
}

cleanup() {
    local s
    [ -n "$WORK" ] && [ -d "$WORK" ] || return 0
    for s in "$WORK"/cm-*; do
        [ ! -S "$s" ] || ssh -o ControlPath="$s" -O exit _ >/dev/null 2>&1 || true
    done
    rm -rf "$WORK"
}

set_so() {
    SO=(-o "ControlPath=${WORK}/cm-$1" -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new)
    [ -z "${T_USER[$1]}" ] || SO+=(-o "User=${T_USER[$1]}")
}
r_ssh()    { local i="$1"; shift; set_so "$i"; ssh -n "${SO[@]}" -o ControlMaster=no -o BatchMode=yes "${T_HOST[$i]}" "$@"; }
r_ssh_in() { local i="$1"; shift; set_so "$i"; ssh    "${SO[@]}" -o ControlMaster=no -o BatchMode=yes "${T_HOST[$i]}" "$@"; }
r_scp()    { local i="$1" dest="$2"; shift 2; set_so "$i"; scp -q "${SO[@]}" -o ControlMaster=no -o BatchMode=yes "$@" "${T_HOST[$i]}:${dest}/"; }

r_open() {
    local i="$1"
    [ ! -S "${WORK}/cm-$i" ] || return 0
    set_so "$i"
    if [ ! -e "${WORK}/nokey.$i" ] \
       && ssh "${SO[@]}" -o BatchMode=yes -o ControlMaster=yes -o ControlPersist=30m -fN "${T_HOST[$i]}" </dev/null 2>"${WORK}/key.$i"; then
        T_KEY[i]=1; return 0
    fi
    [ -z "${MH_OUT:-}" ] || batch_no_key "$i" || return 1
    check_ssh_version
    get_pw "$i" || return 1
    set_so "$i"
    SSH_ASKPASS="${WORK}/askpass" SSH_ASKPASS_REQUIRE=force PW_FILE="${WORK}/pw.$i" \
        ssh "${SO[@]}" -o "PreferredAuthentications=password,keyboard-interactive" -o NumberOfPasswordPrompts=1 \
            -o ControlMaster=yes -o ControlPersist=30m -fN "${T_HOST[$i]}" </dev/null
}
check_ssh_version() {
    local v
    v="$(ssh -V 2>&1)"
    [[ "$v" =~ OpenSSH_([0-9]+)\.([0-9]+) ]] || die "看不懂 ssh 版本:$v"
    { [ "${BASH_REMATCH[1]}" -gt 8 ] || { [ "${BASH_REMATCH[1]}" -eq 8 ] && [ "${BASH_REMATCH[2]}" -ge 4 ]; }; } \
        || die "用密碼登入時,這台電腦需要 OpenSSH 8.4 以上(SSH_ASKPASS_REQUIRE),目前是 $v。也可以改用 SSH key"
}
get_pw() {
    local i="$1"
    [ -s "${WORK}/pw.$i" ] && return 0
    [ -z "${MH_OUT:-}" ] || exit 3
    preset_secret "host-${T_HOST[$i]}" pw || read_secret pw "${T_SHOW[$i]} 的密碼:"
    [ -n "$pw" ] || { warn "密碼是空的"; return 1; }
    ( umask 077; printf '%s\n' "$pw" > "${WORK}/pw.$i" )
}

add_host() {
    local arg h u="" rh ru
    arg="$(echo "$1" | xargs)"
    if [[ "$arg" == *@* ]]; then u="${arg%@*}"; h="${arg##*@}"; else h="$arg"; fi
    [[ "$h" =~ ^[A-Za-z0-9._-]+$ ]] || die "位址不正確:$h"
    [ -z "$u" ] || valid_name "$u" || die "使用者名稱不正確:$u"
    rh="$(ssh_resolve "$h" hostname || true)"; rh="${rh:-$h}"
    ru="${u:-$(ssh_resolve "$h" user || true)}"; ru="${ru:-$(id -un)}"
    T_HOST+=("$h"); T_USER+=("$u"); T_SHOW+=("${ru}@${rh}"); T_KEY+=(0); T_SUDO+=(nopw); T_KIND+=(none); T_ARCH+=("")
}

precheck() {
    local i="$1" info
    REASON=""
    r_open "$i" || { REASON="SSH 登入失敗"; return 1; }
    info="$(r_ssh "$i" "bash -c $(printf '%q' "$(declare -f detect_kind); detect_kind; uname -m; systemctl is-active jtop.service 2>/dev/null || true; command -v python3 || true")")" \
        || { REASON="無法讀取機器資訊"; return 1; }
    T_KIND[i]="$(sed -n 1p <<<"$info")"; T_ARCH[i]="$(sed -n 2p <<<"$info")"
    case "${T_KIND[$i]}" in
        none) REASON="沒有 NVIDIA GPU"; return 1 ;;
        jetson)
            [ "$(sed -n 3p <<<"$info")" = active ] || { REASON="jtop 服務沒有在跑(先裝 jetson-stats)"; return 1; } ;;
        nvidia)
            nvidia_sha "${T_ARCH[$i]}" >/dev/null || { REASON="不支援的架構 ${T_ARCH[$i]}"; return 1; } ;;
    esac
    grep -q python3 <<<"$(sed -n 4p <<<"$info")" || { REASON="沒有 python3(驗證用)"; return 1; }
    if r_ssh "$i" 'sudo -n true' >/dev/null 2>&1; then T_SUDO[i]=nopw
    else
        get_pw "$i" || { REASON="沒有密碼"; return 1; }
        r_ssh_in "$i" "sudo -S -p '' true" < "${WORK}/pw.$i" >/dev/null 2>&1 \
            || { REASON="${T_SHOW[$i]%@*} 不能 sudo"; return 1; }
        T_SUDO[i]=pw
    fi
}

run_on() {
    local i="$1" rdir rc=0 cmd files=("$SELF")
    case "${T_KIND[$i]}" in
        nvidia) files+=("$WORK/files/$(nvidia_file "$(tar_arch "${T_ARCH[$i]}")")") ;;
        jetson) files+=("$WORK/files/jetson_exporter.py" "$WORK/files/$PROMCLIENT_FILE") ;;
    esac
    rdir="$(r_ssh "$i" 'umask 077; mktemp -d /tmp/nas-gpu-exporter.XXXXXX')" || return 1
    T_RDIR[i]="$rdir"
    r_ssh "$i" "mkdir '$rdir/files'" || return 1
    r_scp "$i" "$rdir" "$SELF" && r_scp "$i" "$rdir/files" "${files[@]:1}" \
        || { r_ssh "$i" "rm -rf '$rdir'" || true; return 1; }
    cmd="bash $(printf '%q' "$rdir/$(basename "$SELF")") here --src $(printf '%q' "$rdir/files")"
    case "${T_SUDO[$i]}" in
        nopw) r_ssh "$i" "sudo -n $cmd" || rc=$? ;;
        pw)   r_ssh_in "$i" "sudo -S -p '' $cmd" < "${WORK}/pw.$i" || rc=$? ;;
    esac
    r_ssh "$i" "rm -rf '$rdir'" || warn "${T_SHOW[$i]}:無法刪除 $rdir"
    return "$rc"
}

remote_main() {
    local h i a check=precheck ok=() bad=() results=() names=() args=()
    command -v ssh >/dev/null && command -v scp >/dev/null || die "找不到 ssh 或 scp"
    command -v sha256sum >/dev/null || die "找不到 sha256sum"
    WORK="$(mktemp -d /tmp/nas-gpu-exporter-deploy.XXXXXX)"; chmod 700 "$WORK"
    mkdir "$WORK/files"
    trap cleanup EXIT
    printf '#!/bin/sh\nexec cat "$PW_FILE"\n' > "${WORK}/askpass"; chmod 700 "${WORK}/askpass"

    for h in "${HOSTS[@]}"; do add_host "$h"; done
    echo
    args=(bash "$0" --jobs "$JOBS")
    [ "$ASSUME_YES" -eq 0 ] || args+=(--yes)
    if [ ${#T_HOST[@]} -gt 1 ]; then
        source "$BATCH"
        log "同時檢查 ${#T_HOST[@]} 台"
        batch_check; check=batch_result
    fi
    for i in "${!T_HOST[@]}"; do
        [ "$check" = batch_result ] || log "檢查 ${T_SHOW[$i]}"
        if "$check" "$i"; then ok+=("$i"); else bad+=("${T_SHOW[$i]}:$REASON"); fi
    done
    echo
    for i in "${ok[@]}";  do echo "  通過    ${T_SHOW[$i]}(${T_KIND[$i]},${T_ARCH[$i]})"; done
    for i in "${bad[@]}"; do echo "  跳過    $i"; done
    if [ ${#ok[@]} -eq 0 ] && [ "$check" = batch_result ]; then B_STATUS=0; batch_finish "${args[@]}" || true; fi
    [ ${#ok[@]} -gt 0 ] || die "沒有可以設定的機器,沒有修改任何東西"

    log "下載並驗證檔案"
    for i in "${ok[@]}"; do fetch_for "$WORK/files" "${T_KIND[$i]}" "${T_ARCH[$i]}"; done

    for i in "${ok[@]}"; do names+=("${T_SHOW[$i]}(${T_KIND[$i]}:$(port_of "${T_KIND[$i]}"))"); done
    cat <<EOF

================ 摘要 ================
 目標機器 :${names[*]}
 會建立   :系統帳號 ${NAME}、${PREFIX}/、systemd 服務 ${NAME}(開機自動啟動)
 nvidia   :nvidia_gpu_exporter v${NVIDIA_VERSION},埠 ${NVIDIA_PORT}
 jetson   :jetson-orin-exporter ${JETSON_COMMIT:0:7} + ${PROMCLIENT_FILE},埠 ${JETSON_PORT}
 不會修改 :套件、驅動、jetson-stats
======================================
EOF
    if [ "$ASSUME_YES" -eq 0 ]; then
        read -rp "確定套用?[y/N] " a
        [[ "$a" =~ ^[Yy]$ ]] || die "已中止,沒有修改任何東西"
    fi
    if [ "$check" = batch_result ]; then batch_run "${ok[@]}"; ok=(); fi
    for i in "${ok[@]}"; do
        echo; log "========== ${T_SHOW[$i]} =========="
        if run_on "$i"; then results+=("完成    ${T_SHOW[$i]}"); else results+=("失敗    ${T_SHOW[$i]}"); fi
    done
    echo; log "結果"
    for i in "${results[@]}"; do echo "  $i"; done
    for i in "${bad[@]}";     do echo "  跳過    $i"; done
    echo "記得在 NAS 的 Container/monitor/zabbix/nodes.yml 幫這些機器加上 gpu 標籤,再重跑 zabbix-setup 容器"
    if [ "$check" = batch_result ]; then batch_finish "${args[@]}"; return; fi
    for i in "${results[@]}" "${bad[@]}"; do [[ "$i" == 完成* ]] || return 1; done
}

MODE=remote; HOSTS=(); HOST_FILES=(); JOBS=10; ASSUME_YES=0; SRC=""
while [ $# -gt 0 ]; do
    case "$1" in
        here|check) MODE="$1" ;;
        --host) [ $# -ge 2 ] || die "--host 要給值"; IFS=, read -ra h <<<"$2"; HOSTS+=("${h[@]}"); shift ;;
        --hosts-file) [ $# -ge 2 ] || die "--hosts-file 要給值"; HOST_FILES+=("$2"); shift ;;
        --jobs) [[ "${2:-}" =~ ^([1-9]|[1-4][0-9]|50)$ ]] || die "--jobs 要給 1 到 50"; JOBS="$2"; shift ;;
        --src) [ $# -ge 2 ] || die "--src 要給值"; SRC="$2"; shift ;;
        --yes|-y) ASSUME_YES=1 ;;
        -h|--help) usage 0 ;;
        *) die "不認得的參數:$1(-h 看說明)" ;;
    esac
    shift
done
[ "$CFG_YES" != "1" ] || ASSUME_YES=1

case "$MODE" in
    here)  install_here "$SRC" ;;
    check) check_here ;;
    remote)
        if [ ${#HOST_FILES[@]} -gt 0 ]; then source "$BATCH"; batch_hosts_files HOSTS "${HOST_FILES[@]}"; fi
        if [ ${#HOSTS[@]} -eq 0 ] && [ -n "$CFG_HOSTS" ]; then IFS=, read -ra HOSTS <<<"$CFG_HOSTS"; fi
        [ ${#HOSTS[@]} -gt 0 ] || usage 1
        remote_main
        ;;
esac
