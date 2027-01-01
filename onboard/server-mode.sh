#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
切換這台機器的伺服器與桌面模式。

用法:
  sudo bash server-mode.sh here
  bash server-mode.sh      check
  sudo bash server-mode.sh remove

here 依 server-mode.csv 和自動偵測結果移除桌面套件,改用文字模式開機。
check 檢查開機模式和剩餘的桌面套件。
remove 安裝 restore-default 和可取得的 restore-available 套件,改用圖形模式開機。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

LIST="$(dirname "${BASH_SOURCE[0]}")/server-mode.csv"
ROOT="${SERVER_MODE_ROOT:-}"
NETPLAN_LIB="$ROOT/usr/lib/netplan/00-network-manager-all.yaml"
NETPLAN_ETC="$ROOT/etc/netplan/00-network-manager-all.yaml"
APT=(env NEEDRESTART_SUSPEND=1 DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120)
KEEP_CONF=/etc/apt/apt.conf.d/90-server-mode-keep
KEEP=()
KEEP_OPTS=()
HELD=()
DEFAULTS=()
OPTIONAL=()
BLOCK=()
BLOCK_ARGS=()
declare -A EXACT=()
APTS=()
SNAPS=()

kept() {
    local pattern
    for pattern in "${KEEP[@]}"; do
        [[ "${1%%:*}" =~ $pattern ]] && return 0
    done
    return 1
}

read_list() {
    local action name regex
    {
        read -r _
        while IFS=, read -r action name; do
            case "$action" in
                remove-apt)
                    APTS+=("$name")
                    if [[ "$name" != *\** ]]; then EXACT[$name]=1; fi
                    ;;
                block-apt) BLOCK+=("$name") ;;
                remove-snap) SNAPS+=("$name") ;;
                keep)
                    regex="${name//./[.]}"
                    regex="^${regex//\*/.*}$"
                    KEEP+=("$regex")
                    KEEP_OPTS+=(-o "APT::NeverAutoRemove::=$regex")
                    ;;
                restore-default) DEFAULTS+=("$name") ;;
                restore-available) OPTIONAL+=("$name") ;;
                *) die "不認得的動作:$action" ;;
            esac
        done
    } < "$LIST"
}

desktop_packages() {
    local file
    local -a paths=()
    for file in "$ROOT"/usr/share/{xsessions,wayland-sessions,applications}/*.desktop; do
        [ -f "$file" ] || continue
        if [[ "$file" == "$ROOT"/usr/share/applications/* ]]; then
            awk '
                /^\[/ {entry = /^\[Desktop Entry\][[:space:]]*$/; if (entry) found=1}
                entry && /^(NoDisplay|Terminal|Hidden)[[:space:]]*=[[:space:]]*true[[:space:]]*$/ {hidden=1}
                END {exit (!found || hidden)}
            ' "$file" || continue
        fi
        paths+=("${file#"$ROOT"}")
    done
    if [ "${#paths[@]}" -gt 0 ]; then
        { LC_ALL=C dpkg -S "${paths[@]}" 2>/dev/null || true; } | awk -F ': ' '
            /^diversion by / {next}
            NF > 1 {
                n=split($1, owners, /, */)
                for (i=1; i<=n; i++) print owners[i]
            }
        '
    fi
    dpkg-query -W -f='${binary:Package}\t${Section}\t${Provides}\n' | awk -F '\t' '
        $2 ~ /(^|\/)games$/ ||
        $3 ~ /(^|,)[[:space:]]*(x-display-manager|x-window-manager|x-session-manager|x-terminal-emulator|notification-daemon|polkit-1-auth-agent)([[:space:]]|,|$)/ {print $1}
    '
}

inspect() {
    local packages snaps name want status pattern detected file
    local -A installed=() held=() available=()
    local -a apt_matches=() snap_matches=()
    TARGET="$(systemctl get-default)"
    packages="$(dpkg-query -W -f='${binary:Package} ${Status}\n')"
    while read -r name want _ status; do
        [ "$status" = installed ] || continue
        name="${name%%:*}"
        installed[$name]=1
        if [ "$want" = hold ]; then
            held[$name]=1
        fi
    done <<< "$packages"
    if command -v snap >/dev/null 2>&1; then
        snaps="$(snap list | awk 'NR > 1 && NF {print $1}')" || die "snap list 失敗"
        while read -r name; do
            [ -n "$name" ] || continue
            available[$name]=1
        done <<< "$snaps"
    fi
    detected="$(desktop_packages)"
    while read -r name; do
        [ -n "$name" ] || continue
        APTS+=("${name%%:*}")
    done <<< "$detected"
    for name in "${BLOCK[@]}"; do
        if [ "$cmd" = here ] && [[ ! -v installed[$name] ]] && apt-cache show "$name" 2>/dev/null | grep '^Package: ' >/dev/null; then
            BLOCK_ARGS+=("$name-")
        fi
    done
    for pattern in "${APTS[@]}"; do
        if [[ "$pattern" == *\** ]]; then
            for name in "${!installed[@]}"; do
                [[ "$name" == @($pattern) ]] || continue
                kept "$name" && continue
                apt_matches+=("$name")
                unset 'installed[$name]'
            done
        elif [[ -v installed[$pattern] ]] && { [[ -v EXACT[$pattern] ]] || ! kept "$pattern"; }; then
            apt_matches+=("$pattern")
            unset 'installed[$pattern]'
        fi
    done
    for name in "${apt_matches[@]}"; do
        if [[ -v held[$name] ]]; then HELD+=("$name"); fi
    done
    for file in "$ROOT"/var/lib/snapd/desktop/applications/*_*.desktop; do
        [ -f "$file" ] || continue
        name="${file##*/}"
        name="${name%%_*}"
        if [[ -n "$name" && -v available[$name] ]] && ! kept "$name"; then
            snap_matches+=("$name")
            unset 'available[$name]'
        fi
    done
    for pattern in "${SNAPS[@]}"; do
        for name in "${!available[@]}"; do
            [[ "$name" == @($pattern) ]] || continue
            kept "$name" && continue
            snap_matches+=("$name")
            unset 'available[$name]'
        done
    done
    APTS=("${apt_matches[@]}")
    SNAPS=("${snap_matches[@]}")
}

simulate() {
    local plan verb name details blocked
    local -A removed=()
    plan="$(apt-get "${KEEP_OPTS[@]}" -s -y purge --autoremove "${APTS[@]}" "${BLOCK_ARGS[@]}")" || die "模擬失敗"
    while read -r verb name details; do
        case "$verb" in
            Remv|Purg)
                [ -n "${name%%:*}" ] || die "無法解析模擬結果"
                if [[ ! -v EXACT[${name%%:*}] ]] && kept "$name"; then die "模擬會移除保留套件:$name"; fi
                removed[${name%%:*}]=1
                ;;
            Inst)
                for blocked in "${BLOCK[@]}"; do
                    if [ "${name%%:*}" = "$blocked" ]; then die "模擬會安裝桌面套件:$name"; fi
                done
                [[ ! -v EXACT[${name%%:*}] ]] || die "模擬會安裝桌面套件:$name"
                [[ "$details" == "["* ]] && die "模擬會變更已安裝套件版本:$name"
                [[ -n "$name" && "$details" == "("* ]] || die "無法解析模擬結果"
                ;;
        esac
    done <<< "$plan"
    for name in "${APTS[@]}"; do
        [[ -v removed[$name] ]] || die "模擬未移除套件:$name"
    done
}

here() {
    local name pattern load
    inspect
    if [ "${#APTS[@]}" -eq 0 ] && [ "${#SNAPS[@]}" -eq 0 ] && [ "$TARGET" = multi-user.target ]; then
        log "已是伺服器模式,不用修改"
        return 0
    fi
    if [ "${#APTS[@]}" -gt 0 ]; then
        [ "${#HELD[@]}" -eq 0 ] || die "套件被 hold,請先執行 apt-mark unhold ${HELD[*]}"
        simulate
        if [[ -f "$NETPLAN_LIB" && ! -e "$NETPLAN_ETC" && ! -L "$NETPLAN_ETC" ]]; then
            install -D -m 600 "$NETPLAN_LIB" "$NETPLAN_ETC"
        fi
        for pattern in "${KEEP[@]}"; do
            [[ "$pattern" == '^linux-'* ]] && continue
            printf 'APT::NeverAutoRemove:: "%s";\n' "$pattern"
        done > "$KEEP_CONF"
        "${APT[@]}" "${KEEP_OPTS[@]}" purge -y --autoremove "${APTS[@]}" "${BLOCK_ARGS[@]}"
        systemctl list-units --all --state=failed --plain --no-legend |
            while read -r name load _; do
                [ "$load" = not-found ] || continue
                systemctl reset-failed "$name" || true
            done || true
    fi
    for name in "${SNAPS[@]}"; do snap remove "$name"; done
    systemctl set-default multi-user.target
    [ "$TARGET" != multi-user.target ] || return 0
    mkdir -p "$ROOT/run"
    touch "$ROOT/run/reboot-required"
    grep -qxF server-mode "$ROOT/run/reboot-required.pkgs" 2>/dev/null || echo server-mode >> "$ROOT/run/reboot-required.pkgs"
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
    local name
    rm -f "$KEEP_CONF"
    "${APT[@]}" update
    for name in "${OPTIONAL[@]}"; do
        if LC_ALL=C apt-cache policy "$name" 2>/dev/null | awk '$1 == "Candidate:" && NF > 1 && $2 != "(none)" {found=1} END {exit !found}'; then
            DEFAULTS+=("$name")
        fi
    done
    "${APT[@]}" install -y "${DEFAULTS[@]}"
    if cmp -s "$NETPLAN_LIB" "$NETPLAN_ETC"; then
        rm "$NETPLAN_ETC"
    fi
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
