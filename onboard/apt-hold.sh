#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
停止 APT 自動安裝更新，保留套件清單更新，並無限期暫停 snap 自動更新。

用法:
  sudo bash apt-hold.sh here    套用設定
  bash apt-hold.sh check        檢查 APT 設定與生效值、升級 timer 和 snap（一般帳號即可）
  sudo bash apt-hold.sh remove  還原原有設定
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

DIR=/etc/apt/apt.conf.d
NAME=99zz-lab-auto-upgrades
FILE="$DIR/$NAME"
STATE=/var/lib/onboard/apt-hold
ORIG="$STATE/$NAME.orig"
ABSENT="$STATE/$NAME.absent"
TIMER=apt-daily-upgrade.timer

expected() {
    cat <<'CONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "0";
CONF
}

timer_state() {
    local enabled active
    enabled="$(systemctl is-enabled "$TIMER" || true)"
    active="$(systemctl is-active "$TIMER" || true)"
    [ -n "$active" ] || die "無法查詢 $TIMER"
    echo "$enabled $active"
}

timer_on() { [[ "$1" == enabled* || "$1" == *" active" ]]; }

snap_hold() {
    local info
    info="$(LC_ALL=C snap refresh --time --abs-time)" || die "無法查詢 snap 更新狀態"
    awk '$1 == "hold:" {print $2}' <<< "$info"
}

effective() { apt-config dump "$1" | grep -Fx "$1 \"$2\";" >/dev/null; }

cmd="${1:-}"
[ "$#" -le 1 ] || die "不認得的參數:$2(請看 --help)"
case "$cmd" in
    here|check|remove) ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
[ "$cmd" = check ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"

case "$cmd" in
    here)
        mkdir -p "$STATE"
        if [ -f "$FILE" ] && cmp -s "$FILE" <(expected); then
            log "$FILE 內容相同,不用改"
        else
            log "寫入 $FILE"
            tmp=
            trap 'rm -f "$tmp"' EXIT
            if [ ! -e "$ORIG" ] && [ ! -L "$ORIG" ] && [ ! -e "$ABSENT" ]; then
                if [ -e "$FILE" ] || [ -L "$FILE" ]; then
                    tmp="$(mktemp "$STATE/.$NAME.XXXXXX")"
                    cp -a "$FILE" "$tmp"
                    mv "$tmp" "$ORIG"
                else
                    : > "$ABSENT"
                fi
            fi
            tmp="$(mktemp "$STATE/.$NAME.XXXXXX")"
            expected > "$tmp"
            chmod 0644 "$tmp"
            mv "$tmp" "$FILE"
        fi
        if command -v systemctl >/dev/null; then
            now="$(timer_state)"
            if timer_on "$now"; then
                [ -e "$STATE/timer" ] || echo "$now" > "$STATE/timer"
                systemctl disable --now "$TIMER" || die "停用 $TIMER 失敗"
            fi
        fi
        if command -v snap >/dev/null; then
            hold="$(snap_hold)"
            if [ "$hold" != forever ]; then
                [ -e "$STATE/snap" ] || echo "$hold" > "$STATE/snap"
                snap refresh --hold || die "暫停 snap 自動更新失敗"
            fi
        fi ;;
    check)
        errors=()
        if [ ! -f "$FILE" ]; then
            errors+=("找不到 $FILE")
        elif ! cmp -s "$FILE" <(expected); then
            errors+=("$FILE 內容不符")
        fi
        effective APT::Periodic::Unattended-Upgrade 0 || errors+=("APT::Periodic::Unattended-Upgrade 生效值不是 0")
        effective APT::Periodic::Update-Package-Lists 1 || errors+=("APT::Periodic::Update-Package-Lists 生效值不是 1")
        if command -v systemctl >/dev/null; then
            now="$(timer_state)"
            if timer_on "$now"; then errors+=("$TIMER 仍啟用或執行中"); fi
        fi
        if command -v snap >/dev/null; then
            hold="$(snap_hold)"
            [ "$hold" = forever ] || errors+=("snap 自動更新未無限期暫停")
        fi
        [ "${#errors[@]}" -eq 0 ] || die "${errors[*]}"
        log "APT 與 snap 自動更新檢查通過" ;;
    remove)
        if [ -e "$ORIG" ] || [ -L "$ORIG" ]; then
            log "還原 $FILE"
            mv "$ORIG" "$FILE"
        elif [ -e "$ABSENT" ]; then
            log "移除 $FILE 與標記"
            rm -f "$FILE" "$ABSENT"
        fi
        if [ -e "$STATE/timer" ]; then
            now="$(cat "$STATE/timer")"
            if [[ "$now" == enabled* ]]; then systemctl enable "$TIMER" || die "啟用 $TIMER 失敗"; fi
            if [[ "$now" == *" active" ]]; then systemctl start "$TIMER" || die "啟動 $TIMER 失敗"; fi
            rm -f "$STATE/timer"
        fi
        if [ -e "$STATE/snap" ]; then
            hold="$(cat "$STATE/snap")"
            if [ -n "$hold" ] && [ "$(date -d "$hold" +%s)" -gt "$(date +%s)" ]; then
                snap set system refresh.hold="$hold" || die "還原 snap 暫停期限失敗"
            else
                snap refresh --unhold || die "解除 snap 自動更新暫停失敗"
            fi
            rm -f "$STATE/snap"
        fi ;;
esac
