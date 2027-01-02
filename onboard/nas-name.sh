#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
把這台主機設定裡的 NAS 名稱換成新名稱(NAS 位址不變,只換名稱)。

用法(在目標機器上,用 root 執行):
  sudo bash nas-name.sh here  --from 舊完整名稱 --to 新完整名稱 [--no-remount]
  sudo bash nas-name.sh check --from 舊完整名稱 --to 新完整名稱

  --no-remount   只改設定檔,不重新掛載

會改(只換整個名稱,LDAP base 等其他內容不動):
  /etc/fstab、/etc/nas-folders.conf、sssd、rsyslog、chrony 或 systemd-timesyncd
有改到的服務會重新啟動。任何一步失敗就還原設定。
有其他人登入、有使用者的服務或容器在跑、掛載裡有檔案開著時,不卸載,等下次重新掛載(例如重新開機)才用新名稱。
要換回來:--from 與 --to 對調再跑一次。

結束碼
  0  全部換好
  1  check 找到舊名稱
  2  失敗(here 已還原設定)
  3  設定已換好,還有掛載在用舊名稱
TXT
    exit "${1:-2}"
}

die() { echo "錯誤:$*" >&2; exit 2; }
log() { echo "==> $*"; }

FROM=""; TO=""; REMOUNT=1; WORK=""; CHANGED=(); RESTART=(); PENDING=0
MNT=/mnt/nas
SSSD=/etc/sssd/sssd.conf

parse() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --from)       FROM="${2:?}"; shift 2 ;;
            --to)         TO="${2:?}"; shift 2 ;;
            --no-remount) REMOUNT=0; shift ;;
            -h|--help)    usage 0 ;;
            *)            die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    local v
    for v in "$FROM" "$TO"; do
        [[ "$v" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || die "--from、--to 要給完整名稱(含網域):$v"
    done
    [ "$FROM" != "$TO" ] || die "新舊名稱相同"
    [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
}

files() {
    local f
    for f in /etc/fstab /etc/nas-folders.conf "$SSSD" /etc/sssd/conf.d/*.conf /etc/rsyslog.d/*.conf \
        /etc/chrony/chrony.conf /etc/chrony/conf.d/*.conf /etc/chrony/sources.d/*.sources \
        /etc/systemd/timesyncd.conf /etc/systemd/timesyncd.conf.d/*.conf; do
        [ ! -f "$f" ] || echo "$f"
    done
}

swap() { NAS_FILE="$1" LC_ALL=C perl -pe 'BEGIN{$f=shift;$t=shift} next if $ENV{NAS_FILE} =~ m{^/etc/sssd/} && !/^\s*(#|ldap_uri\s*=)/; next if $ENV{NAS_FILE} eq "/etc/nas-folders.conf" && !/^\s*(#|nas\s)/; if ($ENV{NAS_FILE} eq "/etc/fstab" && !/^\s*#/) { s{^\s*(?://)?\K\Q$f\E(?=[:/])}{$t}; next } s/(?<![A-Za-z0-9._-])\Q$f\E(?![A-Za-z0-9_-]|\.[A-Za-z0-9])/$t/g' "$FROM" "$TO" < "$1"; }
has_old() { ! swap "$1" | cmp -s - "$1"; }

ips() { { getent ahosts "$1" 2>/dev/null || true; } | awk '{print $1}' | sort -u; }

precheck() {
    local a b ca p
    a="$(ips "$FROM")"; b="$(ips "$TO")"
    [ -n "$b" ] || die "查不到 $TO"
    [ "$a" = "$b" ] || die "$FROM 和 $TO 不是同一個位址"
    for p in "$@"; do
        timeout 5 bash -c "</dev/tcp/$TO/$p" 2>/dev/null || die "連不到 $TO 的 $p 埠"
    done
    if [ -f "$SSSD" ] && has_old "$SSSD"; then
        ca="$(sed -nE 's/^[[:space:]]*ldap_tls_cacert[[:space:]]*=[[:space:]]*(.*[^[:space:]])[[:space:]]*$/\1/p;T;q' "$SSSD")"
        [ -n "$ca" ] || return 0
        timeout 20 openssl s_client -connect "$TO:636" -servername "$TO" -CAfile "$ca" -verify_return_error \
            -verify_hostname "$TO" </dev/null 2>/dev/null | grep 'Verify return code: 0 (ok)' >/dev/null \
            || die "NAS 的憑證驗證不過(沒有 $TO 這個名稱,或 CA 不對)"
    fi
}

mounts() { { findmnt -rn -t nfs,nfs4 -o TARGET,SOURCE 2>/dev/null || true; } | awk -v b="$MNT/" 'index($1,b)==1'; }
old_mounts() { mounts | awk -v s="$FROM:/" 'index($2,s)==1{print $1}'; }

in_use() {
    local id ids info own p
    ids="$(loginctl list-sessions --no-legend 2>/dev/null)" || { echo "查不到登入狀態"; return 0; }
    own="$(cat /proc/self/sessionid 2>/dev/null || true)"
    for id in $(awk '{print $1}' <<< "$ids"); do
        [ "$id" != "$own" ] || continue
        info="$(loginctl show-session "$id" -p Class 2>/dev/null)" || info="Class=user"
        ! grep -Eq '^Class=(user|background)' <<< "$info" || { echo "有人登入"; return 0; }
    done
    ids="$(systemctl list-units 'user@*.service' --state=active --no-legend --plain 2>/dev/null)" || { echo "查不到使用者服務"; return 0; }
    for id in $(sed -nE 's/^user@([0-9]+)\.service.*/\1/p' <<< "$ids"); do
        [ "$id" -ge 1000 ] && [ "$id" != "${SUDO_UID:-}" ] || continue
        [ "$id" -lt 60513 ] || [ "$id" -gt 65533 ] || continue
        echo "有使用者的服務在跑(uid $id)"; return 0
    done
    if { cat /proc/[0-9]*/mountinfo 2>/dev/null || true; } | awk -v s="$FROM:/" -v m="$MNT/" '{own=1; for(i=7;i<=NF;i++) {if($i ~ /^(shared|master):/) own=0; if($i=="-") {if(index($(i+2),s)==1 && (own || index($5,m)==0)) f=1; break}}} END{exit !f}'; then
        echo "有容器掛著 NAS 資料夾"; return 0
    fi
    for p in /proc/[0-9]*; do
        if { readlink "$p/cwd" "$p/root" "$p"/fd/* 2>/dev/null || true; awk '{print $6}' "$p/maps" 2>/dev/null || true; } | grep "^$MNT/" >/dev/null; then
            echo "有程式正在使用($(cat "$p/comm" 2>/dev/null || true))"; return 0
        fi
    done
    return 1
}

unit() { systemd-escape -p --suffix="$1" "$2"; }
source_of() { mounts | awk -v m="$1" '$1==m{print $2}'; }
touch_mount() { timeout -s KILL 20 stat "$1/." >/dev/null 2>&1 || true; }

restart_services() {
    local s rc=0
    for s in "${RESTART[@]}"; do systemctl restart "$s" || rc=1; done
    return "$rc"
}

sssd_online() {
    local d _ out
    d="$(sed -nE 's/^\[domain\/([^]]+)\].*/\1/p;T;q' "$SSSD")"
    for _ in $(seq 15); do
        getent -s sss passwd "nas-name-check-$$-$_" >/dev/null 2>&1 || true
        out="$(LC_ALL=C sssctl domain-status "$d" 2>/dev/null || true)"
        ! { grep -q 'Online status: Online' <<< "$out" && grep -qxF "LDAP: $TO" <<< "$out"; } || return 0
        sleep 2
    done
    return 1
}

finish() {
    local rc=$? f m
    trap - EXIT
    trap '' HUP INT TERM
    set +e
    if [ "$PENDING" -eq 0 ] && [ "$rc" -ne 0 ]; then
        rc=2
        echo "失敗,還原設定" >&2
        for f in "${CHANGED[@]}"; do
            cat "$WORK$f" > "$f" || { echo "還原 $f 失敗,備份留在 $WORK" >&2; exit "$rc"; }
        done
        [ ! -f "$WORK/fstab.old" ] || cat "$WORK/fstab.old" > /etc/fstab
        systemctl daemon-reload
        restart_services || echo "還原後服務重新啟動失敗:${RESTART[*]}" >&2
        while read -r m; do
            [[ "$(source_of "$m")" != "$TO:/"* ]] || systemctl stop "$(unit mount "$m")" >/dev/null 2>&1
            touch_mount "$m"
            [[ "$(source_of "$m")" == "$FROM:/"* ]] || echo "$m 沒有換回舊名稱,請檢查" >&2
        done < "$WORK/mounts"
        if [ -f "$WORK/fstab.old" ]; then
            cat "$WORK/fstab.new" > /etc/fstab || { echo "還原 /etc/fstab 失敗,備份留在 $WORK" >&2; exit "$rc"; }
            systemctl daemon-reload
        fi
    fi
    rm -rf "$WORK"
    exit "$rc"
}

want_restart() { local s; systemctl is-active --quiet "$1" || return 0; for s in "${RESTART[@]}"; do [ "$s" != "$1" ] || return 0; done; RESTART+=("$1"); }

here() {
    local f todo=() m why="" left ports=()
    while read -r f; do if has_old "$f"; then todo+=("$f"); fi; done < <(files)
    if [ ${#todo[@]} -eq 0 ] && [ -z "$(old_mounts)" ]; then log "已經都是 $TO,不用改"; return 0; fi
    for f in "${todo[@]}"; do
        [ ! -L "$f" ] || die "$f 是符號連結,請手動處理"
        case "$f" in
            /etc/fstab)       ports+=(2049) ;;
            "$SSSD")          ports+=(636); want_restart sssd ;;
            /etc/sssd/*)      want_restart sssd ;;
            /etc/rsyslog.d/*) ports+=(514); want_restart rsyslog ;;
            /etc/chrony/*)    want_restart chrony ;;
            /etc/systemd/*)   want_restart systemd-timesyncd ;;
        esac
    done
    [ -z "$(old_mounts)" ] || ports+=(2049)
    precheck "${ports[@]}"

    WORK="$(mktemp -d /run/nas-name.XXXXXX)"
    trap finish EXIT
    trap 'exit 143' TERM; trap 'exit 130' INT; trap 'exit 129' HUP
    old_mounts > "$WORK/mounts"
    if ! has_old /etc/fstab; then
        cp -aL /etc/fstab "$WORK/fstab.new"
        ( v="$FROM"; FROM="$TO"; TO="$v"; swap /etc/fstab ) > "$WORK/fstab.tmp"
        mv "$WORK/fstab.tmp" "$WORK/fstab.old"
    fi
    for f in "${todo[@]}"; do
        mkdir -p "$WORK$(dirname "$f")"; cp -a "$f" "$WORK$f"
        ( umask 077; swap "$f" > "$WORK/new" )
        CHANGED+=("$f")
        cat "$WORK/new" > "$f"
        log "已改 $f"
    done
    if [ ${#todo[@]} -gt 0 ]; then
        findmnt --verify --tab-file /etc/fstab >/dev/null 2>&1 || die "fstab 檢查沒過"
        [[ " ${RESTART[*]} " != *" rsyslog "* ]] || rsyslogd -N1 >/dev/null 2>&1 || die "rsyslog 設定檢查沒過"
        systemctl daemon-reload
        restart_services || die "服務重新啟動失敗"
        for f in "${RESTART[@]}"; do
            [ "$f" != sssd ] || sssd_online || die "sssd 用新名稱連不上 LDAP"
        done
    fi

    if [ "$REMOUNT" -eq 0 ]; then why="指定 --no-remount"; else why="$(in_use)" || why=""; fi
    if [ -z "$why" ]; then
        while read -r m; do
            systemctl is-active --quiet "$(unit automount "$m")" || continue
            systemctl stop "$(unit mount "$m")" >/dev/null 2>&1 || continue
            touch_mount "$m"
            [ "$(source_of "$m")" = "$TO:/${m##*/}" ] || die "$m 用新名稱掛不起來"
            log "已重新掛載 $m"
        done < <(old_mounts)
    fi
    left="$(old_mounts)"
    [ -z "$left" ] || { log "設定已換好,還沒重新掛載(${why:-卸載時使用中或沒有自動掛載}):${left//$'\n'/ }"; PENDING=1; exit 3; }
    log "全部換成 $TO"
}

check() {
    local f rc=0 left
    while read -r f; do
        if has_old "$f"; then echo "還有舊名稱:$f"; rc=1; fi
    done < <(find /etc -type f -size -1024k ! -name '*.bak*' ! -name '*~' -exec grep -IlF -- "$FROM" {} + 2>/dev/null || true)
    [ "$rc" -eq 0 ] || return 1
    left="$(old_mounts)"
    if [ -n "$left" ]; then echo "還沒重新掛載:${left//$'\n'/ }"; return 3; fi
    echo "沒有舊名稱"
}

cmd="${1:-}"; [ $# -eq 0 ] || shift
case "$cmd" in
    here)  parse "$@"; here ;;
    check) parse "$@"; check ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
