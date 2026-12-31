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

inspect_yaml() {
    awk -v iface="$IFACE" '
        /^[[:space:]]*(#|$)/ {next}
        {
            sub(/[[:space:]]+#.*$/, "")
            sub(/[[:space:]]+$/, "")
            indent = match($0, /[^ ]/) - 1
            if (/^ *\t/ || /(^|[{,])[ ]*["\047]?openvswitch["\047]? *:/) exit 1
            if (/(^|[{,])[ ]*["\047]?set-name["\047]? *:/) rename = 1
            if (/(^|[{,])[ ]*["\047]?(addresses|gateway4|routes|wifis)["\047]? *:/) forbidden = 1
            sub(/^ +/, "")
            if (++lines == 1) {
                root = indent
                wrapped = /^(network|"network"|\047network\047) *:/
                if (wrapped) {
                    if (!/^(network|"network"|\047network\047) *:$/) exit 1
                    next
                }
            }
            if (indent < root || (wrapped && indent == root)) exit 1
            if (++started == 1) base = indent
            if (indent < base) exit 1
            if (indent > device && device && /^- /) next
            if (!match($0, /^([[:alnum:]_.-]+|"[^"\\]+"|\047[^\047]+\047) *:( |$)/)) exit 1
            key = substr($0, 1, RLENGTH)
            value = substr($0, RLENGTH + 1)
            sub(/ *: *$/, "", key)
            gsub(/^["\047]|["\047]$/, "", key)
            sub(/^ +/, "", value)
            if (indent == base) {
                if (key !~ /^(version|renderer|ethernets|wifis)$/) exit 1
                if (key ~ /^(ethernets|wifis)$/ && value != "" && value !~ /^\{.*\}$/) exit 1
                if (key ~ /^(version|renderer)$/ && value !~ /^([[:alnum:]]+|"[[:alnum:]]+"|\047[[:alnum:]]+\047)$/) exit 1
                section = key
                inline = value != ""
                device = field = 0
            } else {
                if (inline || section !~ /^(ethernets|wifis)$/) exit 1
                if (!device) device = indent
                if (indent < device) exit 1
                if (indent == device) {
                    selected = section == "ethernets" && key == iface
                    field = 0
                } else {
                    if (!field) field = indent
                    if (indent < field) exit 1
                    if (selected && indent == field && key == "dhcp4" && value == "true") dhcp = 1
                }
            }
        }
        END {
            if (wrapped && !started) exit 1
            if (rename) print "rename"
            if (dhcp && !forbidden) print "dhcp"
        }
    ' "$1"
}

scan_files() {
    local file result
    RENAME=0
    DHCP=0
    YAMLS=("$NP"/*.yaml)
    CONNECTIONS=()
    SPECIAL=()
    for file in "${YAMLS[@]}"; do
        if ! result="$(inspect_yaml "$file")"; then
            SPECIAL+=("$file")
        else
            [[ "$result" != *rename* ]] || RENAME=1
            [[ "$file" != "$YAML" || "$result" != *dhcp* ]] || DHCP=1
        fi
    done
    for file in "$NM"/*; do
        [[ -f "$file" ]] || continue
        if ! result="$(awk '
            BEGIN {connection = 1}
            /^[[:space:]]*\[/ {connection = /^[[:space:]]*\[connection\][[:space:]]*$/}
            connection && /^[[:space:]]*(master|controller|slave-type|port-type)[[:space:]]*=/ {port = 1}
            connection && /^[[:space:]]*type[[:space:]]*=/ {
                sub(/^[^=]*=[[:space:]]*/, "")
                sub(/[[:space:]]+$/, "")
                if ($0 !~ /^(ethernet|wifi|loopback|802-3-ethernet|802-11-wireless)$/) exit 1
                type = $0
            }
            END {
                if (type && port) exit 1
                if (type && type != "loopback") print "remove"
            }
        ' "$file")"; then
            SPECIAL+=("$file")
        elif [[ "$result" == remove ]]; then
            CONNECTIONS+=("$file")
        fi
    done
    ADD_CLOUD=0
    if [[ -d "$CLOUD" ]]; then
        ADD_CLOUD=1
        for file in "$CLOUD"/*.cfg; do
            if [[ -f "$file" ]] && grep -Eq '^[^#]*config:[[:space:]]*disabled' "$file"; then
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
    if (( ${#SPECIAL[@]} )); then
        log "發現特殊網路設定 ${SPECIAL[*]}"
        failed=1
    fi
    if [[ ${#YAMLS[@]} != 1 || ! -f "$YAML" ]]; then
        log "netplan 應只有 $YAML 一個 YAML 檔"
        failed=1
    elif (( ! DHCP )); then
        log "netplan $YAML 不符合 $IFACE 的 DHCP 設定"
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
    local file
    local files=("$dir.bak-$STAMP"/*)
    if (( ${#files[@]} )); then
        cp -a -- "${files[@]}" "$dir/" || return 1
    fi
    for file in "$dir"/*; do
        [[ -e "$dir.bak-$STAMP/${file##*/}" || -L "$dir.bak-$STAMP/${file##*/}" ]] || rm -rf -- "$file" || return 1
    done
}

rollback() {
    trap - EXIT
    trap '' TERM INT HUP
    set +e
    local failed=0 netplan_ok=1
    if [[ -n "$WAITER" ]]; then
        kill "$WAITER" 2>/dev/null
    fi
    if ! restore_dir "$NP"; then
        failed=1
        netplan_ok=0
    fi
    restore_dir "$NM" || failed=1
    if [[ -f "$MARKER" ]]; then
        rm -f -- "$CFG" || failed=1
    fi
    if [[ "$ACTION" == apply ]]; then
        if [[ "$RENDERER" == NetworkManager ]]; then
            timeout -k 5 60 nmcli connection reload || failed=1
        fi
        if (( netplan_ok )); then
            timeout -k 5 60 netplan apply || failed=1
        fi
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
        timeout -k 5 60 nmcli connection reload
    fi
    timeout -k 5 60 netplan apply
    if [[ "$seconds" == 0 ]]; then
        connected || die "DHCP 或連線檢查失敗"
    else
        export IFACE NAS
        export -f dynamic_addr connected
        timeout "$seconds" bash -o pipefail -c '
            successes=0
            while :; do
                if connected; then
                    (( ++successes == 3 )) && exit 0
                else
                    successes=0
                fi
                sleep 1
            done' &
        WAITER=$!
        wait "$WAITER" || die "等待 DHCP 或連線檢查失敗"
        WAITER=""
    fi
    log "OK $IFACE"
    trap - EXIT TERM INT HUP
}

here() {
    local client dev file mac tmp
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
    if (( RENAME )); then
        mac="$(cat "$SYS/$IFACE/address")" && [[ "$mac" =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] || die "無法讀取 $IFACE 的 MAC"
    fi
    if (( ADD_CLOUD )) && [[ -e "$CFG" || -L "$CFG" ]]; then
        die "已有其他設定,請先確認 $CFG"
    fi
    log "備份 $NP 到 $NP.bak-$STAMP"
    if [[ -d "$NM" ]]; then
        log "備份 $NM 到 $NM.bak-$STAMP"
    fi
    for file in "${YAMLS[@]}" "${CONNECTIONS[@]}"; do
        [[ "$file" != "$YAML" ]] || continue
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
    tmp="$(mktemp "$YAML.XXXXXX")"
    cat > "$tmp" <<EOF
network:
  version: 2
  renderer: $RENDERER
  ethernets:
    "$IFACE":
EOF
    if (( RENAME )); then
        printf '      match: {macaddress: "%s"}\n      set-name: "%s"\n' "$mac" "$IFACE" >> "$tmp"
    fi
    echo '      dhcp4: true' >> "$tmp"
    mv -- "$tmp" "$YAML"
    for file in "${YAMLS[@]}" "${CONNECTIONS[@]}"; do
        [[ "$file" == "$YAML" ]] || rm -- "$file"
    done
    if (( ADD_CLOUD )); then
        touch "$MARKER"
        echo 'network: {config: disabled}' > "$CFG"
    fi
    netplan generate
    [[ -z "$NAS" ]] || args+=(--nas "$NAS")
    trap '' HUP INT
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
        --nas)
            [[ "$ACTION" != check ]] || usage
            NAS="${2:?缺少 NAS}"
            [[ "$NAS" =~ ^[a-zA-Z0-9.:][a-zA-Z0-9.:-]*$ ]] || die "NAS 名稱無效 $NAS"
            shift 2 ;;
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
