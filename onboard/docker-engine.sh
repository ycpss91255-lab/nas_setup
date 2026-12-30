#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
用 Docker 官方的 apt 來源(download.docker.com)安裝 docker-ce。
原本是 Ubuntu 的 docker.io 時,在同一次 apt 交易裡換掉(不 purge,/var/lib/docker 保留,docker 重啟一次)。

用法:
  sudo bash docker-engine.sh here     設定官方來源與 apt pin 並安裝(可以重複執行)
  sudo bash docker-engine.sh restore  還原 apt 設定與原本的 Docker 套件
  sudo bash docker-engine.sh upgrade  依現有 apt 來源升級已裝的 Docker 套件與 NVIDIA Container Toolkit
  sudo bash docker-engine.sh check    檢查官方套件、來源與 pin
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

BACKUP=/var/lib/onboard/restore/docker-engine
FPR=9DC858229FC7DD38854AE2D88D81803C0EBFCD88
URL=https://download.docker.com/linux/ubuntu
KEY=/etc/apt/keyrings/docker.asc
SRC=/etc/apt/sources.list.d/docker.sources
PIN=/etc/apt/preferences.d/docker-official
PKGS=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras)
UBUNTU_PKGS=(docker.io docker-compose-v2 docker-buildx docker-compose docker-doc podman-docker containerd runc rootlesskit)

need_root() { [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"; }
installed() { [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)" == *" ok installed" ]]; }
codename() { ( . /etc/os-release; echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}" ); }

sources_text() {
    printf 'Types: deb\nURIs: %s\nSuites: %s\nComponents: stable\nArchitectures: %s\nSigned-By: %s\n' \
        "$URL" "$(codename)" "$(dpkg --print-architecture)" "$KEY"
}

pin_text() {
    printf 'Package: %s\nPin: origin download.docker.com\nPin-Priority: 700\n' "${PKGS[*]}"
}

fetch_key() (
    local home tmp got
    home="$(mktemp -d)"
    trap 'rm -rf "$home"' EXIT
    tmp="$home/docker.asc"
    curl -fsSL "$URL/gpg" -o "$tmp" || die "下載 $URL/gpg 失敗"
    got="$(gpg --homedir "$home" --show-keys --with-colons "$tmp" 2>/dev/null | awk -F: '
        $1 == "pub" { count++ }
        prev == "pub" && $1 == "fpr" { print $10 }
        { prev = $1 }
        END { if (count != 1) exit 1 }
    ')" || die "無法驗證 Docker 金鑰指紋,必須只有一把主金鑰"
    if [ "$got" != "$FPR" ]; then
        die "Docker 金鑰指紋不符(拿到 ${got:-空的},應該是 $FPR)"
    fi
    install -m0755 -d "$(dirname "$KEY")"
    install -m0644 "$tmp" "$KEY"
)

is_legacy_list() {
    [ -f "$1" ] && grep -q 'download\.docker\.com' "$1"
}

move_legacy_lists() {
    local f bak=""
    for f in /etc/apt/sources.list.d/*.list; do
        is_legacy_list "$f" || continue
        [ -n "$bak" ] || { bak="/var/backups/docker-apt-$(date +%Y%m%d-%H%M%S)"; install -m0700 -d "$bak"; }
        mv "$f" "$bak/"
        trap 'echo "警告：舊來源已移走，Docker 來源可能暫時無法使用。排除錯誤後請重跑 sudo bash onboard/docker-engine.sh here。" >&2' EXIT
        log "舊格式的來源 $f 移到 $bak/"
    done
}

save_state() {
    [ -d "$BACKUP" ] && return 0
    local tmp f p unit enabled active
    mkdir -p "${BACKUP%/*}"
    tmp="$(mktemp -d "$BACKUP.XXXXXX")"
    for f in "$KEY" "$SRC" "$PIN"; do
        [ ! -f "$f" ] || cp -aL "$f" "$tmp/"
    done
    for f in /etc/apt/sources.list.d/*.list; do
        is_legacy_list "$f" || continue
        cp -aL "$f" "$tmp/"
    done
    : > "$tmp/ubuntu"
    for p in "${UBUNTU_PKGS[@]}"; do
        if installed "$p"; then echo "$p" >> "$tmp/ubuntu"; fi
    done
    : > "$tmp/packages"
    for p in "${PKGS[@]}"; do
        installed "$p" || echo "$p" >> "$tmp/packages"
    done
    : > "$tmp/helpers"
    for p in ca-certificates curl gpg; do
        installed "$p" || echo "$p" >> "$tmp/helpers"
    done
    for unit in docker.socket docker.service; do
        [ "$(systemctl show -p LoadState --value "$unit")" != not-found ] || continue
        enabled=no active=no
        if systemctl is-enabled --quiet "$unit"; then enabled=yes; fi
        if systemctl is-active --quiet "$unit"; then active=yes; fi
        echo "$enabled $active" > "$tmp/$unit"
    done
    mv -T "$tmp" "$BACKUP"
}

restore_main() {
    need_root
    [ -f "$BACKUP/packages" ] || die "找不到 Docker 備份"
    local f p unit enabled active simulation rm=() args=()
    log "還原 Docker 的 apt 來源、金鑰與 pin"
    for f in "$KEY" "$SRC" "$PIN"; do
        if [ -f "$BACKUP/${f##*/}" ]; then cp -a "$BACKUP/${f##*/}" "$f"
        else rm -f "$f"; fi
    done
    for f in "$BACKUP"/*.list; do
        [ ! -f "$f" ] || cp -a "$f" /etc/apt/sources.list.d/
    done
    for f in "$BACKUP/packages" "$BACKUP/helpers"; do
        [ -f "$f" ] || continue
        while read -r p; do
            if installed "$p"; then rm+=("$p"); fi
        done < "$f"
    done
    if [ -s "$BACKUP/ubuntu" ]; then
        apt-get update -q || die "apt-get update 失敗"
        mapfile -t args < "$BACKUP/ubuntu"
        for p in "${rm[@]}"; do args+=("$p-"); done
        args=(install -y -q "${args[@]}")
    elif [ "${#rm[@]}" -gt 0 ]; then
        args=(remove -y -q "${rm[@]}")
    fi
    if [ "${#args[@]}" -gt 0 ]; then
        simulation="$(apt-get -s "${args[@]}")" || die "模擬還原 Docker 套件失敗"
        while read -r p; do
            [[ " ${rm[*]} " == *" $p "* ]] || die "會連帶移除 $p,停止"
        done < <(awk '/^Remv / {print $2}' <<< "$simulation")
        DEBIAN_FRONTEND=noninteractive apt-get "${args[@]}" </dev/null || die "還原 Docker 套件失敗"
    fi
    for unit in docker.socket docker.service; do
        [ -f "$BACKUP/$unit" ] || continue
        read -r enabled active < "$BACKUP/$unit"
        [ "$enabled" = yes ] || systemctl disable "$unit"
        [ "$active" = yes ] || systemctl stop "$unit"
    done
}

here_main() {
    need_root
    local p rm=()
    save_state
    move_legacy_lists
    if ! installed ca-certificates || ! installed curl || ! installed gpg; then
        apt-get update -q || die "apt-get update 失敗"
        DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends ca-certificates curl gpg </dev/null \
            || die "安裝 ca-certificates、curl、gpg 失敗"
    fi
    fetch_key
    sources_text > "$SRC"
    chmod 0644 "$SRC"
    trap - EXIT
    log "寫入 $KEY、$SRC"
    if ! cmp -s "$PIN" <(pin_text); then
        pin_text > "$PIN"
        chmod 0644 "$PIN"
        log "寫入 $PIN"
    fi
    apt-get update -q || die "apt-get update 失敗"
    for p in "${UBUNTU_PKGS[@]}"; do
        if installed "$p"; then rm+=("$p-"); fi
    done
    if [ ${#rm[@]} -gt 0 ]; then
        log "換掉 Ubuntu 的套件:${rm[*]}(不 purge,/var/lib/docker 保留;docker 會重啟一次)"
        log "目前在跑的 rootful 容器:$(docker ps --format '{{.Names}}' 2>/dev/null | tr '\n' ' ')"
    fi
    local simulation extra=() args=(install -y -q --no-upgrade -o Dpkg::Options::=--force-confold "${PKGS[@]}" "${rm[@]}")
    simulation="$(DEBIAN_FRONTEND=noninteractive apt-get -s "${args[@]}" </dev/null)" || die "模擬安裝 docker-ce 失敗"
    while read -r p; do
        [[ " ${UBUNTU_PKGS[*]} " == *" $p "* ]] || extra+=("$p")
    done < <(awk '/^Remv / {print $2}' <<< "$simulation")
    [ ${#extra[@]} -eq 0 ] || die "模擬安裝會移除 Docker 以外的套件:${extra[*]},停止"
    DEBIAN_FRONTEND=noninteractive apt-get "${args[@]}" </dev/null \
        || die "安裝 docker-ce 失敗"
    systemctl enable --now docker.socket docker.service || die "docker 啟動失敗"
    log "$(hostname) 完成:docker-ce(官方套件)"
}

upgrade_main() {
    need_root
    installed docker-ce || die "沒有 docker-ce,請先執行 sudo bash docker-engine.sh here"
    local p users before after apt_status=0 pkgs=()
    apt-get update -q || die "apt-get update 失敗"
    for p in "${PKGS[@]}" nvidia-container-toolkit nvidia-container-toolkit-base libnvidia-container1 libnvidia-container-tools; do
        if installed "$p"; then pkgs+=("$p"); fi
    done
    before="$(dpkg-query -W -f='${Version}' containerd.io 2>/dev/null || true)"
    log "升級期間 rootful Docker 可能會重啟一次"
    log "目前在跑的 rootful 容器:$(docker ps --format '{{.Names}}' 2>/dev/null | tr '\n' ' ')"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q --only-upgrade --no-remove -o Dpkg::Options::=--force-confold "${pkgs[@]}" </dev/null \
        || apt_status=$?
    after="$(dpkg-query -W -f='${Version}' containerd.io 2>/dev/null || true)"
    if [ "$before" != "$after" ]; then
        users="$(ps -C rootlesskit -o user:32= 2>/dev/null | sort -u || true)"
        if [ -n "$users" ]; then
            log "請以下 rootless Docker 使用者在工作可中斷時各自執行 systemctl --user restart docker"
            echo "$users"
            log "重啟前可能因 containerd shim 版本不相容而無法啟動新容器"
            log "重啟會停止該使用者正在執行的容器"
        fi
    fi
    [ "$apt_status" -eq 0 ] || die "升級 Docker 套件失敗"
    log "docker-ce $(dpkg-query -W -f='${Version}' docker-ce 2>/dev/null || true)"
    log "containerd.io $after"
}

check_main() {
    local p fail=0
    for p in "${PKGS[@]}"; do
        if installed "$p"; then echo "  OK   有 $p"; else echo "  NG   沒有 $p"; fail=1; fi
    done
    for p in "${UBUNTU_PKGS[@]}"; do
        if installed "$p"; then echo "  NG   還有 Ubuntu 的 $p"; fail=1; fi
    done
    local f legacy=0
    for f in /etc/apt/sources.list.d/*.list; do
        is_legacy_list "$f" || continue
        echo "  NG   舊格式 $f，執行 sudo bash onboard/docker-engine.sh here 轉成 docker.sources"
        legacy=1
        fail=1
    done
    if [ "$legacy" -eq 0 ]; then
        if [ -f "$SRC" ] && grep -Fxq "URIs: $URL" "$SRC"; then
            echo "  OK   apt 來源 $SRC"
        else
            echo "  NG   沒有官方 apt 來源 $SRC"
            fail=1
        fi
    fi
    if cmp -s "$PIN" <(pin_text); then echo "  OK   apt pin $PIN"; else echo "  NG   apt pin $PIN"; fail=1; fi
    return "$fail"
}

[ $# -le 1 ] || die "不認得的參數:$2(請看 --help)"

case "${1:-}" in
    here)  here_main ;;
    restore) restore_main ;;
    upgrade) upgrade_main ;;
    check) check_main ;;
    -h|--help) usage 0 ;;
    *) usage ;;
esac
