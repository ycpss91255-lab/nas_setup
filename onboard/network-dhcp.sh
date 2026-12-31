#!/usr/bin/env bash
set -euo pipefail
shopt -s nullglob dotglob

usage() {
    cat <<'TXT'
讓新機器的一張實體有線網卡使用 DHCP,移除其他有線及 Wi-Fi 連線設定。

用法(在目標機器上):
  sudo bash network-dhcp.sh here [--iface IF] [--nas HOST] [--dry-run]
  sudo bash network-dhcp.sh check [--iface IF]

  --iface IF    預設使用 IPv4 預設路由的網卡
  --nas HOST    套用後也要能 ping 到這台 NAS
  --dry-run     只列出計畫,不修改
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

ROOT="${NET_ROOT:-}"
SYS="${NET_SYS:-/sys/class/net}"
NP="$ROOT/etc/netplan"
NM="$ROOT/etc/NetworkManager/system-connections"
CLOUD="$ROOT/etc/cloud/cloud.cfg.d"
YAML="$NP/01-nas-dhcp.yaml"
CFG="$CLOUD/99-nas-disable-network.cfg"
LOG="$ROOT/var/log/nas-network-dhcp.log"
COPY="$ROOT/run/nas-network-dhcp/network-dhcp.sh"
IFACE="" NAS="" STAMP="" DRY=0 WAITER=""
RENDERER=networkd

route_iface() {
    awk '!dev {for (i=1;i<NF;i++) if ($i=="dev") {dev=$(i+1); print dev; break}}'
}

dynamic_addr() {
    ip -4 -o addr show dev "$IFACE" scope global | grep -w dynamic >/dev/null
}

ssh_client() {
    local pid=$$ conn="${SSH_CONNECTION:-}"
    while [[ -z "$conn" && "$pid" -gt 1 ]]; do
        conn="$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | sed -n 's/^SSH_CONNECTION=//p')" || true
        pid="$(awk '/^PPid:/ {print $2}' "/proc/$pid/status")" || break
    done
    echo "${conn%% *}"
}

scan_files() {
    local file
    YAMLS=("$NP"/*.yaml)
    CONNECTIONS=()
    SPECIAL=()
    for file in "${YAMLS[@]}"; do
        if grep -Eq "(^|[[:space:]{,])['\"]?(bridges|bonds|vlans|tunnels|vrfs)['\"]?[[:space:]]*:" "$file"; then
            SPECIAL+=("$file")
        elif (( $? != 1 )); then
            die "無法檢查 $file"
        fi
    done
    for file in "$NM"/*; do
        [[ -f "$file" ]] || continue
        if grep -Eq '^[[:space:]]*type[[:space:]]*=[[:space:]]*(bridge|bond|vlan|wireguard|vpn|tun)[[:space:]]*$' "$file"; then
            SPECIAL+=("$file")
        elif grep -Eq '^[[:space:]]*type[[:space:]]*=[[:space:]]*(ethernet|wifi|802-3-ethernet|802-11-wireless)[[:space:]]*$' "$file"; then
            CONNECTIONS+=("$file")
        fi
    done
    ADD_CLOUD=0
    if [[ -d "$CLOUD" ]]; then
        ADD_CLOUD=1
        for file in "$CLOUD"/*; do
            if [[ -f "$file" ]] && grep -Eq 'config:[[:space:]]*disabled' "$file"; then
                ADD_CLOUD=0
                break
            fi
        done
    fi
}

check() {
    local failed=0
    if ! dynamic_addr; then
        log "$IFACE 沒有動態 IPv4 位址"
        failed=1
    fi
    if [[ ${#YAMLS[@]} != 1 || ! -f "$YAML" ]]; then
        log "netplan 應只有 $YAML 一個 YAML 檔"
        failed=1
    fi
    if (( ${#CONNECTIONS[@]} )); then
        log "NetworkManager 仍有有線或無線連線設定 ${CONNECTIONS[*]}"
        failed=1
    fi
    if (( ADD_CLOUD )); then
        log "cloud-init 網路設定尚未停用"
        failed=1
    fi
    return "$failed"
}

backup_dir() {
    local dir="$1"
    [[ -d "$dir" ]] || return 0
    mkdir -m 700 "$dir.bak-$STAMP"
    local files=("$dir"/*)
    if (( ${#files[@]} )); then
        cp -a -- "${files[@]}" "$dir.bak-$STAMP/"
    fi
}

restore_dir() {
    local dir="$1"
    [[ -d "$dir.bak-$STAMP" ]] || return 0
    find "$dir" -mindepth 1 -delete || return 1
    local files=("$dir.bak-$STAMP"/*)
    (( ${#files[@]} == 0 )) || cp -a -- "${files[@]}" "$dir/"
}

rollback() {
    trap - EXIT
    trap '' TERM INT HUP
    set +e
    local failed=0
    if [[ -n "$WAITER" ]]; then
        kill "$WAITER" 2>/dev/null
    fi
    restore_dir "$NP" || failed=1
    restore_dir "$NM" || failed=1
    if [[ -f "$MARKER" ]]; then
        rm -f -- "$CFG" || failed=1
    fi
    if [[ "$ACTION" == apply ]]; then
        if [[ "$RENDERER" == NetworkManager ]]; then
            nmcli connection reload || failed=1
        fi
        netplan apply || failed=1
    fi
    (( failed == 0 )) || die "自動還原未完成,請檢查備份 $STAMP"
    log "已還原 $STAMP 的網路設定"
    exit 1
}

arm_rollback() {
    trap rollback EXIT
    trap 'exit 1' TERM INT HUP
}

connected() {
    local gateway
    dynamic_addr || return 1
    gateway="$(ip -4 route show default | awk -v iface="$IFACE" '
        $1=="default" {
            dev=via=""
            for (i=2;i<NF;i++) {
                if ($i=="dev") dev=$(i+1)
                if ($i=="via") via=$(i+1)
            }
            if (dev==iface && via!="") {print via; exit}
        }')" || return 1
    [[ -n "$gateway" ]] || return 1
    ping -I "$IFACE" -c 1 -W 1 "$gateway" || return 1
    [[ -z "$NAS" ]] || ping -I "$IFACE" -c 1 -W 1 "$NAS"
}

apply() {
    local seconds="${NET_WAIT:-60}"
    [[ -d "$NP.bak-$STAMP" ]] || die "找不到 netplan 備份 $STAMP"
    arm_rollback
    exec >>"$LOG" 2>&1
    if [[ -z "${NET_WAIT:-}" && -f "$COPY.wait-$STAMP" ]]; then
        read -r seconds < "$COPY.wait-$STAMP"
    fi
    log "套用 DHCP ($IFACE, 備份 $STAMP)"
    if [[ "$RENDERER" == NetworkManager ]]; then
        nmcli connection reload
    fi
    netplan apply
    if [[ "$seconds" == 0 ]]; then
        connected || die "DHCP 或連線檢查失敗"
    else
        export IFACE NAS
        export -f dynamic_addr connected
        timeout "$seconds" bash -o pipefail -c 'until connected; do sleep 1; done' &
        WAITER=$!
        wait "$WAITER" || die "等待 DHCP 或連線檢查失敗"
        WAITER=""
    fi
    log "OK $IFACE"
    trap - EXIT TERM INT HUP
}

here() {
    local client dev file
    local args=(apply --iface "$IFACE" --backup "$STAMP")
    client="$(ssh_client)"
    if [[ -n "$client" ]]; then
        dev="$(ip route get "$client" | route_iface)" || die "查不到 SSH 用戶端的路由"
        [[ "$dev" == "$IFACE" ]] || die "SSH 連線經過 $dev,無法切換 $IFACE"
    fi
    [[ -d "$SYS/$IFACE/device" && ! -e "$SYS/$IFACE/wireless" ]] || die "$IFACE 不是實體有線網卡"
    command -v netplan >/dev/null || die "找不到 netplan"
    (( ${#SPECIAL[@]} == 0 )) || die "發現特殊網路設定 ${SPECIAL[*]}"
    if check >/dev/null; then
        log "$IFACE 已符合 DHCP 設定,不用修改"
        return
    fi
    if (( ADD_CLOUD )) && [[ -e "$CFG" || -L "$CFG" ]]; then
        die "已有其他設定,請先確認 $CFG"
    fi
    log "備份 $NP 到 $NP.bak-$STAMP"
    if [[ -d "$NM" ]]; then
        log "備份 $NM 到 $NM.bak-$STAMP"
    fi
    for file in "${YAMLS[@]}" "${CONNECTIONS[@]}"; do
        log "移除 $file"
    done
    log "寫入 $YAML ($RENDERER, $IFACE) 和 $COPY"
    if [[ -n "${NET_WAIT:-}" ]]; then
        log "寫入 $COPY.wait-$STAMP"
    fi
    if (( ADD_CLOUD )); then
        log "寫入 $CFG 和 $MARKER"
    fi
    (( DRY == 0 )) || return 0

    if systemctl is-active --quiet nas-network-dhcp.service >/dev/null; then
        die "已有背景服務正在套用 DHCP"
    fi
    [[ "${NET_WAIT:-60}" =~ ^(0|[1-9][0-9]*)$ ]] || die "NET_WAIT 必須是非負整數"
    log "IP 可能改變,SSH 連線可能中斷。結果請看 $LOG"
    log "套用或連線檢查失敗時會自動還原"
    umask 077
    install -d -m 700 "${COPY%/*}"
    install -m 700 "${BASH_SOURCE[0]}" "$COPY"
    if [[ -n "${NET_WAIT:-}" ]]; then
        echo "$NET_WAIT" > "$COPY.wait-$STAMP"
    fi
    mkdir -p "$NP" "${LOG%/*}"
    backup_dir "$NP"
    backup_dir "$NM"
    arm_rollback
    for file in "${YAMLS[@]}" "${CONNECTIONS[@]}"; do
        rm -- "$file"
    done
    cat > "$YAML" <<EOF
network:
  version: 2
  renderer: $RENDERER
  ethernets:
    "$IFACE":
      dhcp4: true
EOF
    if (( ADD_CLOUD )); then
        touch "$MARKER"
        echo 'network: {config: disabled}' > "$CFG"
    fi
    netplan generate
    [[ -z "$NAS" ]] || args+=(--nas "$NAS")
    systemd-run --unit nas-network-dhcp --collect bash "$COPY" "${args[@]}"
    trap - EXIT TERM INT HUP
    log "已交給背景服務套用,結果請看 $LOG"
}

ACTION="${1:-}"
case "$ACTION" in
    here|check|apply) shift ;;
    -h|--help) usage 0 ;;
    *) usage ;;
esac
while (( $# )); do
    case "$1" in
        --iface) IFACE="${2:?缺少網卡名稱}"; shift 2 ;;
        --nas) [[ "$ACTION" != check ]] || usage; NAS="${2:?缺少 NAS}"; shift 2 ;;
        --backup) [[ "$ACTION" == apply ]] || usage; STAMP="${2:?缺少備份時間}"; shift 2 ;;
        --dry-run) [[ "$ACTION" == here ]] || usage; DRY=1; shift ;;
        -h|--help) usage 0 ;;
        *) usage ;;
    esac
done
[[ -n "$ROOT" || "$EUID" == 0 ]] || die "請用 sudo 執行"
if [[ "$ACTION" == apply ]]; then
    [[ -n "$IFACE" && "$STAMP" =~ ^[0-9]{8}-[0-9]{6}$ ]] || usage
else
    if [[ -z "$IFACE" ]]; then
        IFACE="$(ip -4 route show default | route_iface)" || die "無法查詢預設路由"
        [[ -n "$IFACE" ]] || die "找不到預設路由的網卡,請指定 --iface"
    fi
    scan_files
    if [[ "$ACTION" == check ]]; then
        check
        exit 0
    fi
    STAMP="$(date +%Y%m%d-%H%M%S)"
fi
[[ "$IFACE" =~ ^[[:alnum:]_][[:alnum:]_.-]*$ ]] || die "網卡名稱無效 $IFACE"
MARKER="$ROOT/etc/cloud/nas-network-added-$STAMP"
if systemctl is-active --quiet NetworkManager >/dev/null; then
    RENDERER=NetworkManager
fi
"$ACTION"
