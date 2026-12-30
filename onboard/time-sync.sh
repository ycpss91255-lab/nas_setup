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
  - sources.d 其他 *.sources 改名為 *.bak-<日期>(不會被讀)
  - chrony.conf 裡的 pool/server/peer 與 DHCP 來源目錄(/run/chrony-dhcp)停用,原檔留 .bak-<日期>
  - chrony.conf 與它的 confdir 裡的設定檔都會檢查
  - 都沒有讀 /etc/chrony/sources.d 時停止,不修改
systemd-timesyncd:
  - 寫入排序在最後的 /etc/systemd/timesyncd.conf.d/zz-nas.conf
  - NTP= 與 FallbackNTP= 先寫空值清掉前面設定檔累加的來源,再設成 NAS
    (舊版 systemd 的空白 FallbackNTP= 清不掉內建來源,所以備用來源也設成 NAS)
TXT
    exit "${1:-1}"
}

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }
warn() { echo "警告:$*" >&2; }

BACKUP=/var/lib/onboard/restore/time-sync
SERVER=""; IMPL=""; DRY=0
STAMP="$(date +%Y%m%d)"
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

backup_once() { [ -e "$1.bak-$STAMP" ] || cp -a "$1" "$1.bak-$STAMP"; }

chrony_files() {
    echo "$CHRONY_CONF"
    local d f
    while read -r d; do
        for f in "$d"/*.conf; do [ -f "$f" ] && echo "$f"; done
    done < <(awk '$1=="confdir"{for(i=2;i<=NF;i++) print $i}' "$CHRONY_CONF")
}

save_state() {
    local dir="$BACKUP/$IMPL" service="$1" tmp f target active=stop enabled=disable
    [ -d "$dir" ] && return 0
    shift
    install -d -m0700 "$BACKUP"
    tmp="$(mktemp -d "$dir.XXXXXX")"
    for f in "$@"; do
        [ -f "$f" ] || continue
        mkdir -p "$tmp${f%/*}"
        if [ -L "$f" ]; then
            target="$(readlink -f "$f")"
            mkdir -p "$tmp/content${target%/*}"
            cp -a "$target" "$tmp/content$target"
            printf '%s\0' "$target" >> "$tmp/targets"
        fi
        cp -aP "$f" "$tmp$f"
        printf '%s\0' "$f" >> "$tmp/files"
    done
    if [ "$service" = chrony ] && [ "$(systemctl show -p LoadState --value chrony 2>/dev/null)" = not-found ]; then
        service=chronyd
    fi
    if systemctl is-active --quiet "$service"; then active=restart; fi
    if [ "$IMPL" = timesyncd ]; then
        if systemctl is-enabled --quiet "$service"; then enabled=enable; fi
        echo "$enabled" > "$tmp/enabled"
    fi
    echo "$service" > "$tmp/service"
    echo "$active" > "$tmp/active"
    mv -T "$tmp" "$dir"
}

restore() {
    local dir f service
    [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    [ -f "$BACKUP/chrony/service" ] || [ -f "$BACKUP/timesyncd/service" ] || die "找不到校時備份"
    for dir in "$BACKUP/chrony" "$BACKUP/timesyncd"; do
        [ -f "$dir/service" ] || continue
        service="$(cat "$dir/service")"
        log "還原 $service 設定與服務狀態"
        if [ "$dir" = "$BACKUP/chrony" ]; then f="$CHRONY_DIR/nas.sources"; else f="$TSD_FILE"; fi
        [ -L "$dir$f" ] || [ -f "$dir$f" ] || rm -f "$f"
        if [ -f "$dir/targets" ]; then
            while IFS= read -r -d '' f; do
                cp -a "$dir/content$f" "$f"
            done < "$dir/targets"
        fi
        if [ -f "$dir/files" ]; then
            while IFS= read -r -d '' f; do
                [ ! -L "$dir$f" ] || rm -f "$f"
                cp -aP "$dir$f" "$f"
            done < "$dir/files"
        fi
        [ ! -f "$dir/enabled" ] || systemctl "$(cat "$dir/enabled")" "$service"
        systemctl "$(cat "$dir/active")" "$service"
    done
}

chrony_here() {
    [ -f "$CHRONY_CONF" ] || die "找不到 $CHRONY_CONF"
    mapfile -t confs < <(chrony_files)
    grep -Eqs "^[[:space:]]*sourcedir[[:space:]]+${CHRONY_DIR}/?([[:space:]]|$)" "${confs[@]}" \
        || die "$CHRONY_CONF(含 confdir)沒有讀 ${CHRONY_DIR}(sourcedir),請手動改成只向 NAS 校時"
    [ "$DRY" -eq 1 ] || save_state chrony "${confs[@]}" "$CHRONY_DIR"/*.sources
    local changed=0 f want="server ${SERVER} iburst"
    if [ "$(cat "$CHRONY_DIR/nas.sources" 2>/dev/null)" != "$want" ]; then
        log "寫入 $CHRONY_DIR/nas.sources:$want"
        [ "$DRY" -eq 1 ] || { install -d -m0755 "$CHRONY_DIR"; printf '%s\n' "$want" > "$CHRONY_DIR/nas.sources"; }
        changed=1
    fi
    for f in "$CHRONY_DIR"/*.sources; do
        [ -e "$f" ] || continue
        [ "$f" != "$CHRONY_DIR/nas.sources" ] || continue
        log "停用其他來源:$f -> $f.bak-$STAMP"
        [ "$DRY" -eq 1 ] || mv "$f" "$f.bak-$STAMP"
        changed=1
    done
    for f in "${confs[@]}"; do
        grep -Eq '^[[:space:]]*((pool|server|peer)[[:space:]]|sourcedir[[:space:]]+/run/chrony-dhcp)' "$f" || continue
        log "$f:停用 pool/server/peer 與 DHCP 來源(原檔備份 $f.bak-$STAMP)"
        if [ "$DRY" -eq 0 ]; then
            backup_once "$f"
            sed -i -E 's@^([[:space:]]*((pool|server|peer)[[:space:]]|sourcedir[[:space:]]+/run/chrony-dhcp))@#onboard-off \1@' "$f"
        fi
        changed=1
    done
    if [ "$changed" -eq 1 ]; then
        log "重新啟動 chrony"
        [ "$DRY" -eq 1 ] || systemctl restart chrony 2>/dev/null || systemctl restart chronyd
    else
        log "chrony 已經只向 ${SERVER} 校時,不用改"
    fi
}

timesyncd_here() {
    [ "$DRY" -eq 1 ] || save_state systemd-timesyncd "$TSD_FILE"
    local want; want="$(printf '[Time]\nNTP=\nNTP=%s\nFallbackNTP=\nFallbackNTP=%s' "$SERVER" "$SERVER")"
    if [ "$(cat "$TSD_FILE" 2>/dev/null)" = "$want" ]; then
        log "systemd-timesyncd 已經只向 ${SERVER} 校時,不用改"
        return 0
    fi
    log "寫入 $TSD_FILE(NTP、FallbackNTP 都是 ${SERVER})"
    [ "$DRY" -eq 1 ] && return 0
    install -d -m0755 "$TSD_DIR"
    [ ! -e "$TSD_FILE" ] || backup_once "$TSD_FILE"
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
