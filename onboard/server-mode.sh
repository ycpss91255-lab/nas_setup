#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
切換這台機器的伺服器與桌面模式。

用法:
  sudo bash server-mode.sh here [--dry-run]
  bash server-mode.sh      check
  sudo bash server-mode.sh remove

here 依 server-mode.csv 移除桌面套件,改用文字模式開機。
--dry-run 只預覽變更,不需要 root。
check 檢查開機模式和剩餘的桌面套件。
remove 安裝預設桌面並重裝移除記錄中的套件。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }
run() { if [ "$DRY" -eq 1 ]; then echo "  (dry-run) $*"; else "$@"; fi; }

DRY=0
LIST="$(dirname "${BASH_SOURCE[0]}")/server-mode.csv"
STATE=/var/lib/server-mode
RECORD="$STATE/removed.csv"
APT=(env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120)
KEEP=()
DEFAULTS=()
APTS=()
SNAPS=()
MANUAL=()

kept() {
    local pattern
    for pattern in "${KEEP[@]}"; do
        [[ "${1%%:*}" == @($pattern) ]] && return 0
    done
    return 1
}

read_list() {
    local action name
    {
        read -r _
        while IFS=, read -r action name; do
            case "$action" in
                remove-apt) APTS+=("$name") ;;
                remove-snap) SNAPS+=("$name") ;;
                keep) KEEP+=("$name") ;;
                restore-default) DEFAULTS+=("$name") ;;
                *) die "不認得的動作:$action" ;;
            esac
        done
    } < "$LIST"
}

inspect() {
    local packages snaps name status
    local -A installed=() available=()
    local -a apt_matches=() snap_matches=()
    TARGET="$(systemctl get-default)"
    packages="$(dpkg-query -W -f='${binary:Package} ${Status}\n')"
    while read -r name status; do
        [ "$status" = 'install ok installed' ] || continue
        installed[$name]=1
        installed[${name%%:*}]=1
        if kept "$name"; then MANUAL+=("$name"); fi
    done <<< "$packages"
    if command -v snap >/dev/null 2>&1; then
        snaps="$({ snap list 2>/dev/null || true; } | awk 'NR > 1 && NF {print $1}')"
        while read -r name; do
            [ -n "$name" ] || continue
            available[$name]=1
        done <<< "$snaps"
    fi
    for name in "${APTS[@]}"; do
        if [[ -v installed[$name] ]]; then apt_matches+=("$name"); fi
    done
    for name in "${SNAPS[@]}"; do
        if [[ -v available[$name] ]]; then snap_matches+=("$name"); fi
    done
    APTS=("${apt_matches[@]}")
    SNAPS=("${snap_matches[@]}")
}

simulate() {
    local purge name
    local -a conflicts=()
    purge="$(apt-get -s purge --autoremove "${APTS[@]}" "${MANUAL[@]/%/+}")"
    while read -r name; do
        if kept "$name"; then conflicts+=("$name"); fi
    done < <(awk '/^(Remv|Purg) [^[:space:]]/ && !seen[$2]++ {print $2}' <<< "$purge")
    [ "${#conflicts[@]}" -eq 0 ] || die "模擬會移除保留套件:${conflicts[*]}"
}

record() {
    local name tmp
    local -a rows=()
    for name in "${APTS[@]}"; do rows+=("apt,$name"); done
    for name in "${SNAPS[@]}"; do rows+=("snap,$name"); done
    [ "${#rows[@]}" -gt 0 ] || return 0
    if [ "$DRY" -eq 1 ]; then
        echo "  (dry-run) 追加至 $RECORD 並去重:${rows[*]}"
        return 0
    fi
    mkdir -p "$STATE"
    tmp="$(mktemp "$RECORD.XXXXXX")"
    {
        if [ -f "$RECORD" ]; then cat "$RECORD"; fi
        printf '%s\n' "${rows[@]}"
    } | awk '!seen[$0]++' > "$tmp"
    mv "$tmp" "$RECORD"
}

here() {
    local name
    inspect
    if [ "${#APTS[@]}" -eq 0 ] && [ "${#SNAPS[@]}" -eq 0 ] && [ "$TARGET" = multi-user.target ]; then
        log "已是伺服器模式,不用修改"
        return 0
    fi
    simulate
    if [ "${#MANUAL[@]}" -gt 0 ]; then run apt-mark manual "${MANUAL[@]}"; fi
    record
    for name in "${SNAPS[@]}"; do run snap remove --purge "$name"; done
    if [ "${#APTS[@]}" -gt 0 ]; then run "${APT[@]}" purge -y "${APTS[@]}"; fi
    run "${APT[@]}" autoremove --purge -y
    run systemctl set-default multi-user.target
}

check() {
    local rc=0
    inspect
    if [ "$TARGET" != multi-user.target ]; then echo "預設開機目標為 $TARGET"; rc=1; fi
    if [ "${#APTS[@]}" -gt 0 ]; then echo "仍安裝的 apt 套件:${APTS[*]}"; rc=1; fi
    if [ "${#SNAPS[@]}" -gt 0 ]; then echo "仍安裝的 snap 套件:${SNAPS[*]}"; rc=1; fi
    if [ "$rc" -eq 0 ]; then log "已是伺服器模式"; fi
    return "$rc"
}

remove() {
    local kind name dst
    local -a apts=() snaps=()
    if [ -s "$RECORD" ]; then
        while IFS=, read -r kind name; do
            case "$kind" in
                apt) apts+=("$name") ;;
                snap) snaps+=("$name") ;;
                *) die "不認得的套件類型:$kind" ;;
            esac
        done < "$RECORD"
    fi
    mapfile -t apts < <(printf '%s\n' "${apts[@]}" "${DEFAULTS[@]}" | awk 'NF && !seen[$0]++')
    "${APT[@]}" update
    if [ "${#apts[@]}" -gt 0 ]; then "${APT[@]}" install -y "${apts[@]}"; fi
    for name in "${snaps[@]}"; do snap install "$name"; done
    systemctl set-default graphical.target
    if [ -f "$RECORD" ]; then
        dst="$RECORD.bak-$(date +%Y%m%d)"
        [ ! -e "$dst" ] || dst="$dst-$$"
        log "$RECORD -> $dst"
        mv "$RECORD" "$dst"
    fi
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
    here) if [ "${1:-}" = --dry-run ]; then DRY=1; shift; fi ;;
    check|remove) ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
[ $# -eq 0 ] || die "不認得的參數:$1(請看 --help)"
[ "$cmd" = check ] || [ "$DRY" -eq 1 ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
read_list
"$cmd"
