#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

usage() {
    cat <<'TXT'
讓這台主機連 NAS 的 LDAP 時驗證 NAS 的憑證(用實驗室自己的 LDAP CA)。
只改 CA 與驗證相關的設定,sssd.conf 其他內容不動。

用法(在目標機器上,用 root 執行):
  sudo bash install-ldap-ca.sh install --ca FILE [--reqcert hard|demand] [--nas HOST] [--check-user NAME]
  sudo bash install-ldap-ca.sh check
  sudo bash install-ldap-ca.sh remove

install:
  1. 先用這張 CA 檢查 NAS 的憑證(openssl 與 ldapsearch),名稱要和 sssd 的 ldap_uri 相符;
     沒通過就停止,不修改任何東西
  2. CA 放到 /etc/ssl/nas-ldap-ca.pem(只給 LDAP 用,不加進系統的 CA 清單)
  3. 已有 /etc/ldap/ldap.conf 時:TLS_CACERT 指向這張 CA,TLS_REQCERT demand
  4. 有 sssd 時:sssd.conf 設 ldap_tls_cacert 與 ldap_tls_reqcert(預設 hard),清快取、重新啟動,
     確認查得到帳號、sssd 是 Online 而且連著 NAS;沒有、失敗或被中斷就改回原本的設定
  只支援一個 [domain/...] 的 sssd.conf;有多個,或 conf.d 也設了 ldap_uri、ldap_tls_*,就停止
  --ca FILE          LDAP CA 憑證(make-ldap-ca.sh 產生的 ca.pem);換發 CA 期間可以把新舊兩張接在同一個檔案
  --reqcert MODE     hard 或 demand,預設 hard
  --nas HOST         還沒有 sssd.conf 時,用來檢查的 NAS 名稱(有 sssd.conf 時一律用它的 ldap_uri)
  --check-user NAME  改完後查詢這個 LDAP 帳號;沒給就查 simple_allow_groups 的第一個群組

check:  sssd 有設 CA、是 hard/demand、Online、NAS 憑證用這張 CA 驗證通過(openssl 與 ldapsearch)、
        30 天內不會到期
remove: 改回 allow、拿掉 ldap_tls_cacert、ldap.conf 還原成第一次安裝前的內容、刪除 CA(出問題時的退路)
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

DEST="/etc/ssl/nas-ldap-ca.pem"
SSSD_CONF="/etc/sssd/sssd.conf"
SSSD_CONFD="/etc/sssd/conf.d"
LDAP_CONF="/etc/ldap/ldap.conf"
STATE_DIR="/var/lib/install-ldap-ca"
OLD_COMMENT="# allow = encrypted, server certificate not verified (see --tls-reqcert)."
MIN_DAYS=30
LDAP_OK_RC=" 0 32 34 48 49 50 53 "
CA=""; REQCERT="hard"; NAS=""; CHECK_USER=""
HOST=""; PORT=""; DOMAIN=""; WORK=""; BAK=""; BACKUPS=(); CHANGED=0; DONE=0

parse() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --ca)         CA="${2:?}"; shift 2 ;;
            --reqcert)    REQCERT="${2:?}"; shift 2 ;;
            --nas)        NAS="${2:?}"; shift 2 ;;
            --check-user) CHECK_USER="${2:?}"; shift 2 ;;
            --yes|-y)     shift ;;
            -h|--help)    usage 0 ;;
            *)            die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    case "$REQCERT" in hard|demand) ;; *) die "--reqcert 只能是 hard 或 demand:$REQCERT" ;; esac
    [ -z "$NAS" ] || [[ "$NAS" =~ ^[A-Za-z0-9._-]+$ ]] || die "--nas 格式不對:$NAS"
    [ -z "$CHECK_USER" ] || [[ "$CHECK_USER" =~ ^[A-Za-z0-9._-]+$ ]] || die "--check-user 格式不對:$CHECK_USER"
}

need() { local c; for c in "$@"; do command -v "$c" >/dev/null 2>&1 || die "找不到 $c"; done; }

conf_val() { [ -r "$2" ] && awk -F= -v k="$1" '{x=$1; gsub(/[[:space:]]/, "", x)} x == k {v=$0; sub(/^[^=]*=[[:space:]]*/, "", v); sub(/[[:space:]]+$/, "", v); print v; exit}' "$2"; }

check_single_domain() {
    [ -e "$SSSD_CONF" ] || return 0
    [ -r "$SSSD_CONF" ] || die "讀不到 $SSSD_CONF(要用 root 執行)"
    local n f
    n="$(grep -cE '^[[:space:]]*\[domain/[^]]+\]' "$SSSD_CONF" || true)"
    [ "$n" -eq 1 ] || die "$SSSD_CONF 有 ${n} 個 [domain/...],這個腳本只處理一個"
    DOMAIN="$(sed -nE 's/^[[:space:]]*\[domain\/([^]]+)\].*/\1/p' "$SSSD_CONF" | head -1)"
    grep -qE '^[[:space:]]*ldap_uri[[:space:]]*=' "$SSSD_CONF" || die "$SSSD_CONF 沒有 ldap_uri"
    for f in "$SSSD_CONFD"/*.conf; do
        [ -e "$f" ] || continue
        ! grep -qE '^[[:space:]]*(ldap_uri|ldap_tls_[a-z_]+)[[:space:]]*=' "$f" || die "$f 也設了 ldap_uri 或 ldap_tls_*,請先合併到 $SSSD_CONF"
    done
}

set_target() {
    local uri=""
    if [ -e "$SSSD_CONF" ]; then
        uri="$(conf_val ldap_uri "$SSSD_CONF" || true)"
        uri="${uri%%[ ,]*}"
    else
        [ -n "$NAS" ] || die "沒有 $SSSD_CONF,要給 --nas"
        uri="ldaps://${NAS}:636"
    fi
    [[ "$uri" =~ ^ldaps://([A-Za-z0-9._-]+)(:([0-9]+))?/?$ ]] || die "只支援 ldaps:// 的 ldap_uri:$uri"
    HOST="${BASH_REMATCH[1]}"; PORT="${BASH_REMATCH[3]:-636}"
}

clean_ca() {
    [ -r "$1" ] || die "讀不到 $1"
    ! grep -q 'PRIVATE KEY' "$1" || die "$1 含私鑰,只能給 CA 憑證(ca.pem)"
    local n i
    n="$(grep -c -- '-----BEGIN CERTIFICATE-----' "$1" || true)"
    [ "$n" -ge 1 ] && [ "$n" -le 2 ] || die "$1 要是一張 CA 憑證,或換發期間的新舊兩張"
    : > "$2"
    for i in $(seq 1 "$n"); do
        nth_cert "$1" "$i" | openssl x509 -out "$2.one" 2>/dev/null || die "$1 不是憑證"
        openssl x509 -in "$2.one" -noout -ext basicConstraints 2>/dev/null | grep -q 'CA:TRUE' || die "$1 不是 CA 憑證"
        cat "$2.one" >> "$2"
    done
    rm -f "$2.one"
}

nth_cert() { awk -v n="$2" '/-----BEGIN CERTIFICATE-----/ {c++} c == n {print} c == n && /-----END CERTIFICATE-----/ {exit}' "$1"; }

cas_valid_for() {
    local i
    for i in $(seq 1 "$(grep -c -- '-----BEGIN CERTIFICATE-----' "$1")"); do
        nth_cert "$1" "$i" | openssl x509 -noout -checkend "$2" >/dev/null || return 1
    done
}

verify_opt() { if [[ "$HOST" =~ ^[0-9.]+$ ]]; then echo -verify_ip; else echo -verify_hostname; fi; }

tls_cert() {
    local ca="$1" out
    out="$(timeout 20 openssl s_client -connect "${HOST}:${PORT}" -servername "$HOST" -CAfile "$ca" -verify_return_error \
        "$(verify_opt)" "$HOST" </dev/null 2>/dev/null)" || return 1
    grep -q 'Verify return code: 0 (ok)' <<< "$out" || return 1
    printf '%s\n' "$out" | sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p' | sed '/-----END CERTIFICATE-----/q'
}

ldap_tls_ok() {
    local rc=0
    env -i PATH="$PATH" HOME=/nonexistent LC_ALL=C LDAPTLS_CACERT="$1" LDAPTLS_REQCERT=demand \
        timeout 20 ldapsearch -x -LLL -o nettimeout=10 -H "ldaps://${HOST}:${PORT}" -b "" -s base 1.1 >/dev/null 2>&1 || rc=$?
    [[ "$LDAP_OK_RC" == *" $rc "* ]]
}

precheck() {
    log "用這張 CA 檢查 ldaps://${HOST}:${PORT} 的憑證"
    tls_cert "$1" >/dev/null || die "${HOST}:${PORT} 的憑證用這張 CA 驗證不過(名稱、CA 或時間不對),沒有修改任何東西"
    if command -v ldapsearch >/dev/null 2>&1; then
        ldap_tls_ok "$1" || die "ldapsearch 用這張 CA 連不上 ldaps://${HOST}:${PORT},沒有修改任何東西"
    elif [ -e "$SSSD_CONF" ]; then
        die "找不到 ldapsearch(ldap-utils),無法確認 sssd 用的 libldap 能驗證,沒有修改任何東西"
    else
        echo "警告:還沒有 ldapsearch,只用 openssl 檢查(之後的 ldap 步驟會再用 ldapsearch 檢查)" >&2
    fi
}

backup() {
    local f="$1" k
    k="$BAK/$(printf '%s' "$f" | tr / _)"
    if [ -e "$f" ]; then cp -a "$f" "$k"; BACKUPS+=("$f:$k"); else BACKUPS+=("$f:"); fi
}

restore() {
    set +e
    local b f k bad=0
    for b in "${BACKUPS[@]}"; do
        f="${b%%:*}"; k="${b#*:}"
        if [ -n "$k" ]; then cp -a "$k" "$f" || bad=1; else rm -f "$f" || bad=1; fi
    done
    if [ -e "$SSSD_CONF" ]; then
        sss_cache -E >/dev/null 2>&1
        systemctl restart sssd || bad=1
    fi
    if [ "$bad" -eq 0 ]; then echo "已改回原本的設定(備份在 $BAK)" >&2
    else echo "錯誤:改回時有步驟失敗,備份在 $BAK,請手動檢查" >&2; fi
    set -e
}

on_exit() {
    local rc=$?
    trap - EXIT INT TERM HUP
    if [ "$CHANGED" -eq 1 ] && [ "$DONE" -eq 0 ]; then
        echo "錯誤:沒有完成,改回原本的設定" >&2
        restore
        [ "$rc" -ne 0 ] || rc=1
    fi
    [ -z "$WORK" ] || rm -rf "$WORK"
    exit "$rc"
}

set_key() {
    local file="$1" key="$2" line="$3" after="$4" tmp
    tmp="$(mktemp "$WORK/edit.XXXXXX")"
    if grep -qE "^[[:space:]]*${key}([[:space:]]|=|$)" "$file"; then
        awk -v k="$key" -v l="$line" '
            { x=$0; sub(/^[[:space:]]+/, "", x); split(x, w, /[[:space:]=]/) }
            w[1] == k { if (!d) { print l; d=1 }; next }
            { print }' "$file" > "$tmp"
    elif [ -n "$after" ]; then
        awk -v a="$after" -v l="$line" '
            { print; x=$0; sub(/^[[:space:]]+/, "", x); split(x, w, /[[:space:]=]/) }
            !d && w[1] == a { print l; d=1 }
            END { if (!d) exit 3 }' "$file" > "$tmp" || die "$file 沒有 $after"
    else
        awk -v l="$line" '{ print } END { print l }' "$file" > "$tmp"
    fi
    cat "$tmp" > "$file"
}

del_line() {
    local file="$1" key="$2" exact="${3:-}" tmp
    [ -e "$file" ] || return 0
    tmp="$(mktemp "$WORK/edit.XXXXXX")"
    if [ -n "$exact" ]; then
        awk -v l="$exact" '$0 != l { print }' "$file" > "$tmp"
    else
        awk -v k="$key" '{ x=$0; sub(/^[[:space:]]+/, "", x); split(x, w, /[[:space:]=]/) } w[1] != k { print }' "$file" > "$tmp"
    fi
    cat "$tmp" > "$file"
}

lookup() {
    local g
    if [ -n "$CHECK_USER" ]; then getent passwd "$CHECK_USER" >/dev/null 2>&1; return; fi
    g="$(conf_val simple_allow_groups "$SSSD_CONF" | cut -d, -f1 | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    [ -n "$g" ] || return 0
    getent group "$g" >/dev/null 2>&1
}

nas_addrs() {
    if [[ "$HOST" =~ ^[0-9.]+$ ]]; then echo "$HOST"; return; fi
    getent ahosts "$HOST" 2>/dev/null | awk '{print $1}' | sort -u
}

connected() {
    local a lines
    lines="$(ss -tnpH state established "( dport = :${PORT} )" 2>/dev/null | grep sssd_be || true)"
    [ -n "$lines" ] || return 1
    while IFS= read -r a; do
        [ -n "$a" ] || continue
        grep -qE "[[:space:]]\[?(::ffff:)?${a//./\\.}\]?:${PORT}([[:space:]]|$)" <<< "$lines" && return 0
    done < <(nas_addrs)
    return 1
}

is_online() { sssctl domain-status -o "$DOMAIN" 2>/dev/null | grep -q 'Online status: Online'; }

online() {
    local _ ok=0
    for _ in $(seq 1 15); do
        if lookup && is_online && connected; then
            ok=$((ok+1))
            [ "$ok" -ge 2 ] && return 0
        else
            ok=0
        fi
        sleep 2
    done
    return 1
}

install_ca() {
    [ -n "$CA" ] || die "要給 --ca"
    need openssl timeout
    check_single_domain
    [ ! -e "$SSSD_CONF" ] || need sssctl ss systemctl sss_cache getent
    WORK="$(mktemp -d)"
    trap on_exit EXIT
    trap 'exit 130' INT TERM HUP
    clean_ca "$CA" "$WORK/ca.pem"
    set_target
    precheck "$WORK/ca.pem"
    install -d -m0700 "$STATE_DIR"
    BAK="$(mktemp -d "$STATE_DIR/backup-$(date +%Y%m%d-%H%M%S)-XXXXXX")"
    [ ! -e "$LDAP_CONF" ] || [ -e "$STATE_DIR/ldap.conf.orig" ] || cp -a "$LDAP_CONF" "$STATE_DIR/ldap.conf.orig"
    backup "$DEST"
    [ ! -e "$LDAP_CONF" ] || backup "$LDAP_CONF"
    [ ! -e "$SSSD_CONF" ] || backup "$SSSD_CONF"
    CHANGED=1
    log "安裝 CA 到 $DEST"
    install -m0644 -o root -g root "$WORK/ca.pem" "$DEST"
    if [ -e "$LDAP_CONF" ]; then
        log "設定 $LDAP_CONF"
        set_key "$LDAP_CONF" TLS_CACERT "TLS_CACERT	${DEST}" ""
        set_key "$LDAP_CONF" TLS_REQCERT "TLS_REQCERT	demand" ""
    else
        log "沒有 $LDAP_CONF(還沒裝 libldap),不設定"
    fi
    if [ ! -e "$SSSD_CONF" ]; then
        DONE=1
        log "還沒有 $SSSD_CONF,之後 install-sssd-ldap.sh 要加 --tls-cacert $DEST --tls-reqcert $REQCERT"
        return 0
    fi
    log "設定 $SSSD_CONF:ldap_tls_reqcert = ${REQCERT}、ldap_tls_cacert = $DEST"
    del_line "$SSSD_CONF" "" "$OLD_COMMENT"
    set_key "$SSSD_CONF" ldap_tls_reqcert "ldap_tls_reqcert = ${REQCERT}" ldap_uri
    set_key "$SSSD_CONF" ldap_tls_cacert "ldap_tls_cacert = ${DEST}" ldap_tls_reqcert
    log "清除 sssd 快取並重新啟動"
    sss_cache -E >/dev/null 2>&1 || true
    systemctl restart sssd || die "sssd 重新啟動失敗"
    online || die "改完後 sssd 沒有連上 ${HOST}:${PORT}(查不到帳號、不是 Online,或沒有連著 NAS)"
    DONE=1
    log "完成:sssd 用 CA 驗證後連上 ${HOST}:${PORT}(備份在 $BAK)"
}

check_ca() {
    local mode cafile pem end left
    [ -e "$SSSD_CONF" ] || { echo "沒有 $SSSD_CONF"; return 1; }
    [ -r "$SSSD_CONF" ] || { echo "讀不到 $SSSD_CONF(要用 root 執行)"; return 1; }
    mode="$(conf_val ldap_tls_reqcert "$SSSD_CONF" || true)"
    cafile="$(conf_val ldap_tls_cacert "$SSSD_CONF" || true)"
    case "$mode" in hard|demand) ;; *) echo "LDAP 憑證沒有驗證:ldap_tls_reqcert = ${mode:-<沒有設定>}(要是 hard 或 demand)"; return 1 ;; esac
    [ -n "$cafile" ] && [ -r "$cafile" ] || { echo "LDAP 憑證:ldap_tls_cacert 讀不到:${cafile:-<沒有設定>}"; return 1; }
    check_single_domain
    set_target
    pem="$(tls_cert "$cafile")" || { echo "LDAP 憑證:${HOST}:${PORT} 用 ${cafile} 驗證不過"; return 1; }
    if command -v ldapsearch >/dev/null 2>&1 && ! ldap_tls_ok "$cafile"; then
        echo "LDAP 憑證:ldapsearch 用 ${cafile} 連不上 ${HOST}:${PORT}"; return 1
    fi
    end="$(openssl x509 -noout -enddate <<< "$pem" | cut -d= -f2)"
    left=$(( ($(date -d "$end" +%s) - $(date +%s)) / 86400 ))
    if ! openssl x509 -noout -checkend $((MIN_DAYS*86400)) <<< "$pem" >/dev/null || \
       ! cas_valid_for "$cafile" $((MIN_DAYS*86400)); then
        echo "LDAP 憑證 ${MIN_DAYS} 天內到期(NAS 憑證剩 ${left} 天),要換發"; return 1
    fi
    if command -v sssctl >/dev/null 2>&1 && ! is_online; then
        echo "LDAP:sssd 的 ${DOMAIN} 不是 Online(可能是憑證驗證失敗,看 journalctl -u sssd)"; return 1
    fi
    echo "LDAP 憑證驗證通過:${HOST}:${PORT}(${mode},NAS 憑證剩 ${left} 天)"
}

remove_ca() {
    check_single_domain
    WORK="$(mktemp -d)"
    trap '[ -z "$WORK" ] || rm -rf "$WORK"' EXIT
    install -d -m0700 "$STATE_DIR"
    BAK="$(mktemp -d "$STATE_DIR/remove-$(date +%Y%m%d-%H%M%S)-XXXXXX")"
    log "改回 allow、拿掉 LDAP CA(目前的設定備份在 $BAK)"
    if [ -e "$SSSD_CONF" ]; then
        backup "$SSSD_CONF"
        set_key "$SSSD_CONF" ldap_tls_reqcert "ldap_tls_reqcert = allow" ldap_uri
        del_line "$SSSD_CONF" ldap_tls_cacert
    fi
    if [ -e "$LDAP_CONF" ]; then
        backup "$LDAP_CONF"
        if [ -e "$STATE_DIR/ldap.conf.orig" ]; then cp -a "$STATE_DIR/ldap.conf.orig" "$LDAP_CONF"; else del_line "$LDAP_CONF" TLS_REQCERT; fi
    fi
    rm -f "$DEST"
    if [ -e "$SSSD_CONF" ]; then
        sss_cache -E >/dev/null 2>&1 || true
        systemctl restart sssd
    fi
    log "完成"
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
    install) parse "$@"; [ "$(id -u)" -eq 0 ] || die "要用 root 執行"; install_ca ;;
    check)   parse "$@"; check_ca ;;
    remove)  parse "$@"; [ "$(id -u)" -eq 0 ] || die "要用 root 執行"; remove_ca ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
