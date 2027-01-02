#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
讓這台機器只向 NAS 校時,不留其他來源,也不留備用來源。

用法(在目標機器上,用 root 執行):
  sudo bash time-sync.sh here  --server NAS [--impl chrony|timesyncd] [--dry-run]
  sudo bash time-sync.sh restore  還原校時設定與服務狀態
  bash time-sync.sh      check --server NAS

  --server NAS   NAS 的名稱或 IP
  --impl         校時程式,預設自動判斷(有 chrony 用 chrony,否則 systemd-timesyncd)
  --dry-run      只顯示會做什麼,不修改

chrony:
  - 寫入 /etc/chrony/sources.d/nas.sources,只有一行 server <NAS> iburst
  - sources.d 其他 *.sources 記錄後刪除
  - chrony.conf 裡的 pool/server/peer 與 DHCP 來源目錄(/run/chrony-dhcp)停用
  - chrony.conf 與它的 confdir 裡的設定檔都會檢查
  - 都沒有讀 /etc/chrony/sources.d 時停止,不修改
systemd-timesyncd:
  - 寫入排序在最後的 /etc/systemd/timesyncd.conf.d/zz-nas.conf
  - NTP= 與 FallbackNTP= 先寫空值清掉前面設定檔累加的來源,再設成 NAS
    (舊版 systemd 的空白 FallbackNTP= 清不掉內建來源,所以備用來源也設成 NAS)

here 在各項設定第一次修改前記錄原狀。沒有記錄表示尚未修改,restore 會報錯。
restore 成功後刪除記錄,失敗時保留供重試。
TXT
    exit "${1:-1}"
}

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }
warn() { echo "警告:$*" >&2; }

. "$(dirname "${BASH_SOURCE[0]}")/restore-state.sh"
readonly STATE_DIR=/var/lib/onboard/restore/time-sync
SERVER=""; IMPL=""; DRY=0
CHRONY_CONF="/etc/chrony/chrony.conf"
CHRONY_DIR="/etc/chrony/sources.d"
TSD_DIR="/etc/systemd/timesyncd.conf.d"
TSD_FILE="$TSD_DIR/zz-nas.conf"

parse() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --server)  SERVER="${2:?}"; shift 2 ;;
            --impl)    IMPL="${2:?}"; shift 2 ;;
            --dry-run) DRY=1; shift ;;
            -h|--help) usage 0 ;;
            *)         die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    [ -n "$SERVER" ] || die "要給 --server"
    [[ "$SERVER" =~ ^[A-Za-z0-9.:-]+$ ]] || die "--server 不合規則:$SERVER"
    if [ -z "$IMPL" ]; then
        if [ -f "$CHRONY_CONF" ] || command -v chronyd >/dev/null 2>&1; then IMPL=chrony
        elif [ -f /etc/systemd/timesyncd.conf ] || [ -d "$TSD_DIR" ] || command -v timedatectl >/dev/null 2>&1; then IMPL=timesyncd
        else die "找不到 chrony,也找不到 systemd-timesyncd"; fi
    fi
    case "$IMPL" in chrony|timesyncd) ;; *) die "--impl 只能是 chrony 或 timesyncd" ;; esac
}

chrony_files() {
    echo "$CHRONY_CONF"
    local d f
    while read -r d; do
        for f in "$d"/*.conf; do [ -f "$f" ] && echo "$f"; done
    done < <(awk '$1=="confdir"{for(i=2;i<=NF;i++) print $i}' "$CHRONY_CONF")
}

probe_service() {
    local rc=0 state load
    SVC="$1"; SVC_ACTIVE=restart; SVC_ENABLED=enable
    [ ! -f "$STATE_DIR/values/$IMPL-service" ] || return 0
    if [ "$SVC" = chrony ]; then
        load="$(systemctl show -p LoadState --value chrony 2>/dev/null)" || die "查不到 chrony 服務"
        [ "$load" != not-found ] || SVC=chronyd
    fi
    systemctl is-active --quiet "$SVC" || rc=$?
    case "$rc" in
        0) ;;
        3) SVC_ACTIVE=stop ;;
        *) die "查不到 $SVC 是否在執行(systemctl 結束碼 $rc)" ;;
    esac
    if [ "$IMPL" = timesyncd ]; then
        rc=0
        state="$(systemctl is-enabled "$SVC" 2>/dev/null)" || rc=$?
        case "$rc:$state" in
            0:*) ;;
            1:?*) SVC_ENABLED=disable ;;
            *) die "查不到 $SVC 是否啟用(systemctl 結束碼 $rc)" ;;
        esac
    fi
}

keep_service() {
    [ ! -f "$STATE_DIR/values/$IMPL-service" ] || return 0
    [ "$IMPL" != timesyncd ] || state_put "$IMPL-enabled" "$SVC_ENABLED"
    state_put "$IMPL-active" "$SVC_ACTIVE"
    state_put "$IMPL-service" "$SVC"
}

restore() {
    local impl service active enabled load_state
    [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    state_has || die "找不到校時記錄"
    state_restore_files
    for impl in chrony timesyncd; do
        [ -f "$STATE_DIR/values/$impl-service" ] || continue
        service="$(state_get "$impl-service")"
        load_state="$(systemctl show -p LoadState --value "$service")"
        if [ "$load_state" = not-found ]; then
            warn "$service 服務不存在,跳過服務狀態還原"
            continue
        fi
        active="$(state_get "$impl-active")"
        log "還原 $service 的服務狀態"
        if [ "$impl" = timesyncd ]; then
            enabled="$(state_get "$impl-enabled")"
            systemctl "$enabled" "$service"
        fi
        systemctl "$active" "$service"
    done
    state_clear
}

chrony_here() {
    [ -f "$CHRONY_CONF" ] || die "找不到 $CHRONY_CONF"
    mapfile -t confs < <(chrony_files)
    grep -Eqs "^[[:space:]]*sourcedir[[:space:]]+${CHRONY_DIR}/?([[:space:]]|$)" "${confs[@]}" \
        || die "$CHRONY_CONF(含 confdir)沒有讀 ${CHRONY_DIR}(sourcedir),請手動改成只向 NAS 校時"
    local changed=0 f want="server ${SERVER} iburst"
    [ "$DRY" -eq 1 ] || probe_service chrony
    if [ "$(cat "$CHRONY_DIR/nas.sources" 2>/dev/null)" != "$want" ]; then
        log "寫入 $CHRONY_DIR/nas.sources:$want"
        if [ "$DRY" -eq 0 ]; then
            state_keep "$CHRONY_DIR/nas.sources"
            install -d -m0755 "$CHRONY_DIR"
            printf '%s\n' "$want" > "$CHRONY_DIR/nas.sources"
        fi
        changed=1
    fi
    for f in "$CHRONY_DIR"/*.sources; do
        [ -e "$f" ] || continue
        [ "$f" != "$CHRONY_DIR/nas.sources" ] || continue
        log "停用其他來源:$f"
        if [ "$DRY" -eq 0 ]; then
            state_keep "$f"
            rm -f "$f"
        fi
        changed=1
    done
    for f in "${confs[@]}"; do
        grep -Eq '^[[:space:]]*((pool|server|peer)[[:space:]]|sourcedir[[:space:]]+/run/chrony-dhcp)' "$f" || continue
        log "$f:停用 pool/server/peer 與 DHCP 來源"
        if [ "$DRY" -eq 0 ]; then
            state_keep "$f"
            sed -i -E 's@^([[:space:]]*((pool|server|peer)[[:space:]]|sourcedir[[:space:]]+/run/chrony-dhcp))@#onboard-off \1@' "$f"
        fi
        changed=1
    done
    if [ "$changed" -eq 1 ]; then
        log "重新啟動 chrony"
        if [ "$DRY" -eq 0 ]; then
            keep_service
            systemctl restart chrony 2>/dev/null || systemctl restart chronyd
        fi
    else
        log "chrony 已經只向 ${SERVER} 校時,不用改"
    fi
}

timesyncd_here() {
    local want; want="$(printf '[Time]\nNTP=\nNTP=%s\nFallbackNTP=\nFallbackNTP=%s' "$SERVER" "$SERVER")"
    if [ "$(cat "$TSD_FILE" 2>/dev/null)" = "$want" ]; then
        log "systemd-timesyncd 已經只向 ${SERVER} 校時,不用改"
        return 0
    fi
    log "寫入 $TSD_FILE(NTP、FallbackNTP 都是 ${SERVER})"
    [ "$DRY" -eq 1 ] && return 0
    probe_service systemd-timesyncd
    keep_service
    state_keep "$TSD_FILE"
    install -d -m0755 "$TSD_DIR"
    printf '%s\n' "$want" > "$TSD_FILE"
    timedatectl set-ntp true 2>/dev/null || true
    log "重新啟動 systemd-timesyncd"
    systemctl restart systemd-timesyncd
}

server_ips() {
    if [[ "$SERVER" =~ ^[0-9.]+$|: ]]; then echo "$SERVER"; return; fi
    getent ahosts "$SERVER" 2>/dev/null | awk '{print $1}' | sort -u
}

chrony_check() {
    local out sel n
    out="$(chronyc -n sources 2>/dev/null)" || { echo "chronyc 讀不到來源"; return 1; }
    n="$(grep -cE '^[\^=#][*+?x~ -]' <<< "$out" || true)"
    sel="$(awk '/^\^\*/{print $2; exit}' <<< "$out")"
    [ -n "$sel" ] || { echo "chrony 還沒有選定來源"; return 1; }
    grep -qxF "$sel" <(server_ips) || { echo "chrony 的來源是 ${sel},不是 ${SERVER}"; return 1; }
    [ "$n" -eq 1 ] || { echo "chrony 有 ${n} 個來源,應該只有 ${SERVER}"; return 1; }
    echo "chrony 已向 ${SERVER}(${sel})同步,沒有其他來源"
}

only_server() {
    local x
    for x in $1; do grep -qxF "$x" <(server_ips; echo "$SERVER") || return 1; done
}

timesyncd_check() {
    local addr="" sync="" lists sys fb link
    grep -qx "NTP=${SERVER}" "$TSD_FILE" 2>/dev/null || { echo "$TSD_FILE 沒有設定 NTP=${SERVER}"; return 1; }
    lists="$(timedatectl show-timesync -p SystemNTPServers -p FallbackNTPServers -p LinkNTPServers -p ServerAddress 2>/dev/null || true)"
    if [ -n "$lists" ]; then
        sys="$(sed -n 's/^SystemNTPServers=//p' <<< "$lists")"
        fb="$(sed -n 's/^FallbackNTPServers=//p' <<< "$lists")"
        link="$(sed -n 's/^LinkNTPServers=//p' <<< "$lists")"
        addr="$(sed -n 's/^ServerAddress=//p' <<< "$lists")"
        [ -n "$sys" ] && only_server "$sys" || { echo "systemd-timesyncd 的來源是 ${sys:-<空白>},應該只有 ${SERVER}"; return 1; }
        only_server "$fb" || { echo "systemd-timesyncd 的備用來源有 ${fb}"; return 1; }
        only_server "$link" || { echo "systemd-timesyncd 有網卡(DHCP)給的來源 ${link}"; return 1; }
    else
        addr="$(timedatectl timesync-status 2>/dev/null | awk '$1=="Server:"{print $2; exit}' || true)"
    fi
    sync="$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)"
    [ -n "$sync" ] || { timedatectl status 2>/dev/null | grep -q 'synchronized: yes' && sync=yes; }
    [ "$sync" = yes ] || { echo "systemd-timesyncd 還沒有同步"; return 1; }
    if [ -n "$addr" ] && ! grep -qxF "$addr" <(server_ips); then echo "systemd-timesyncd 的來源是 ${addr},不是 ${SERVER}"; return 1; fi
    echo "systemd-timesyncd 已同步,來源 ${addr:-${SERVER}}"
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
[ "$cmd" != restore ] || [ $# -eq 0 ] || die "不認得的參數:$1(請看 --help)"
case "$cmd" in
    here)
        parse "$@"
        [ "$DRY" -eq 1 ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
        "${IMPL}_here" ;;
    restore) restore ;;
    check) parse "$@"; "${IMPL}_check" ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
