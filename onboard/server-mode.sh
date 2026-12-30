#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
切換這台機器的伺服器與桌面模式。

用法:
  sudo bash server-mode.sh here
  bash server-mode.sh      check
  sudo bash server-mode.sh remove

here 依 server-mode.csv 移除桌面套件,改用文字模式開機。
check 檢查開機模式和剩餘的桌面套件。
remove 安裝 restore-default 清單中的桌面套件,改用圖形模式開機。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

LIST="$(dirname "${BASH_SOURCE[0]}")/server-mode.csv"
APT=(env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120)
KEEP=()
DEFAULTS=()
APTS=()
SNAPS=()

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
    while read -r name _ _ status; do
        [ "$status" = installed ] || continue
        installed[$name]=1
        installed[${name%%:*}]=1
    done <<< "$packages"
    if command -v snap >/dev/null 2>&1; then
        snaps="$(snap list | awk 'NR > 1 && NF {print $1}')" || die "snap list 失敗"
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
    local purge name attempt
    local -a conflicts
    for attempt in 1 2; do
        conflicts=()
        purge="$(apt-get -s purge --autoremove "${APTS[@]}")"
        while read -r name; do
            if kept "$name"; then conflicts+=("$name"); fi
        done < <(awk '/^(Remv|Purg) [^[:space:]]/ && !seen[$2]++ {print $2}' <<< "$purge")
        [ "${#conflicts[@]}" -eq 0 ] && return 0
        [ "$attempt" -eq 1 ] || die "模擬會移除保留套件:${conflicts[*]}"
        APTS+=("${conflicts[@]/%/+}")
    done
}

here() {
    local name
    inspect
    if [ "${#APTS[@]}" -eq 0 ] && [ "${#SNAPS[@]}" -eq 0 ] && [ "$TARGET" = multi-user.target ]; then
        log "已是伺服器模式,不用修改"
        return 0
    fi
    if [ "${#APTS[@]}" -gt 0 ]; then
        simulate
        "${APT[@]}" purge -y --autoremove "${APTS[@]}"
    fi
    for name in "${SNAPS[@]}"; do snap remove "$name"; done
    systemctl set-default multi-user.target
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
    "${APT[@]}" update
    "${APT[@]}" install -y "${DEFAULTS[@]}"
    systemctl set-default graphical.target
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
    here|check|remove) ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
[ $# -eq 0 ] || die "不認得的參數:$1(請看 --help)"
[ "$cmd" = check ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
read_list
"$cmd"
