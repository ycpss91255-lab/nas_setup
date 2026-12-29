#!/usr/bin/env bash
set -euo pipefail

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
  2. CA 放到 /usr/local/share/ca-certificates/nas-ldap-ca.crt,更新系統的 CA 清單
  3. /etc/ldap/ldap.conf:TLS_CACERT 用系統的 CA 清單,TLS_REQCERT demand
  4. 有 sssd 時:sssd.conf 設 ldap_tls_cacert 與 ldap_tls_reqcert(預設 hard),清快取、重新啟動,
     確認 sssd 連得上 NAS;連不上就改回原本的設定
  --ca FILE          LDAP CA 憑證(make-ldap-ca.sh 產生的 ca.pem)
  --reqcert MODE     hard 或 demand,預設 hard
  --nas HOST         還沒有 sssd.conf 時,用來檢查的 NAS 名稱(有 sssd.conf 時用它的 ldap_uri)
  --check-user NAME  改完後查詢這個 LDAP 帳號;沒給就查 simple_allow_groups 的第一個群組

check:  sssd 有設 CA、是 hard/demand、NAS 憑證用這張 CA 驗證通過、30 天內不會到期
remove: 改回 allow、拿掉 ldap_tls_cacert 與 TLS_REQCERT、刪除 CA(出問題時的退路)
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

DEST="/usr/local/share/ca-certificates/nas-ldap-ca.crt"
BUNDLE="/etc/ssl/certs/ca-certificates.crt"
SSSD_CONF="/etc/sssd/sssd.conf"
LDAP_CONF="/etc/ldap/ldap.conf"
STAMP="$(date +%Y%m%d-%H%M%S)"
MIN_DAYS=30
CA=""; REQCERT="hard"; NAS=""; CHECK_USER=""
HOST=""; PORT=""; BACKUPS=()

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

conf_val() { [ -r "$2" ] && awk -F= -v k="$1" '{x=$1; gsub(/[[:space:]]/, "", x)} x == k {v=$0; sub(/^[^=]*=[[:space:]]*/, "", v); sub(/[[:space:]]+$/, "", v); print v; exit}' "$2"; }

set_target() {
    local uri
    uri="$(conf_val ldap_uri "$SSSD_CONF" 2>/dev/null || true)"
    uri="${uri%%[ ,]*}"
    if [ -z "$uri" ]; then
        [ -n "$NAS" ] || die "沒有 $SSSD_CONF 的 ldap_uri,要給 --nas"
        uri="ldaps://${NAS}:636"
    fi
    [[ "$uri" =~ ^ldaps://([A-Za-z0-9._-]+)(:([0-9]+))?/?$ ]] || die "只支援 ldaps:// 的 ldap_uri:$uri"
    HOST="${BASH_REMATCH[1]}"; PORT="${BASH_REMATCH[3]:-636}"
}

is_ca() {
    [ -r "$1" ] || return 1
    openssl x509 -in "$1" -noout >/dev/null 2>&1 || return 1
    openssl x509 -in "$1" -noout -ext basicConstraints 2>/dev/null | grep -q 'CA:TRUE'
}

verify_opt() { if [[ "$HOST" =~ ^[0-9.]+$ ]]; then echo -verify_ip; else echo -verify_hostname; fi; }

tls_cert() {
    local ca="$1" out
    out="$(openssl s_client -connect "${HOST}:${PORT}" -servername "$HOST" -CAfile "$ca" -verify_return_error \
        "$(verify_opt)" "$HOST" </dev/null 2>/dev/null)" || return 1
    grep -q 'Verify return code: 0 (ok)' <<< "$out" || return 1
    printf '%s\n' "$out" | sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p' | sed '/-----END CERTIFICATE-----/q'
}

ldap_tls_ok() {
    command -v ldapsearch >/dev/null 2>&1 || return 0
    local rc=0
    LDAPTLS_CACERT="$1" LDAPTLS_REQCERT=demand timeout 15 ldapsearch -x -LLL -o nettimeout=10 \
        -H "ldaps://${HOST}:${PORT}" -b "" -s base 1.1 >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 255 ] && [ "$rc" -ne 124 ]
}

precheck() {
    log "用這張 CA 檢查 ldaps://${HOST}:${PORT} 的憑證"
    tls_cert "$1" >/dev/null || die "${HOST}:${PORT} 的憑證用這張 CA 驗證不過(名稱、CA 或時間不對),沒有修改任何東西"
    ldap_tls_ok "$1" || die "ldapsearch 用這張 CA 連不上 ldaps://${HOST}:${PORT},沒有修改任何東西"
}

backup() {
    [ -e "$1" ] || { BACKUPS+=("$1:"); return 0; }
    cp -a "$1" "$1.bak-ldap-ca-${STAMP}"
    BACKUPS+=("$1:$1.bak-ldap-ca-${STAMP}")
}

restore() {
    local b f k
    for b in "${BACKUPS[@]}"; do
        f="${b%%:*}"; k="${b#*:}"
        if [ -n "$k" ]; then cat "$k" > "$f"; else rm -f "$f"; fi
    done
    update-ca-certificates >/dev/null 2>&1 || true
}

set_key() {
    local file="$1" key="$2" line="$3" after="$4" tmp
    tmp="$(mktemp)"
    if grep -qE "^[[:space:]]*${key}([[:space:]]|=|$)" "$file" 2>/dev/null; then
        awk -v k="$key" -v l="$line" '
            { x=$0; sub(/^[[:space:]]+/, "", x); split(x, w, /[[:space:]=]/) }
            w[1] == k { if (!d) { print l; d=1 }; next }
            { print }' "$file" > "$tmp"
    elif [ -n "$after" ]; then
        awk -v a="$after" -v l="$line" '
            { print; x=$0; sub(/^[[:space:]]+/, "", x); split(x, w, /[[:space:]=]/) }
            !d && w[1] == a { print l; d=1 }
            END { if (!d) exit 3 }' "$file" > "$tmp" || { rm -f "$tmp"; die "$file 沒有 $after"; }
    else
        { cat "$file" 2>/dev/null || true; echo "$line"; } > "$tmp"
    fi
    cat "$tmp" > "$file"
    rm -f "$tmp"
}

del_key() {
    local file="$1" key="$2" tmp
    [ -e "$file" ] || return 0
    tmp="$(mktemp)"
    awk -v k="$key" '{ x=$0; sub(/^[[:space:]]+/, "", x); split(x, w, /[[:space:]=]/) } w[1] != k { print }' "$file" > "$tmp"
    cat "$tmp" > "$file"
    rm -f "$tmp"
}

domain_name() {
    local d
    d="$(sssctl domain-list 2>/dev/null | head -1 || true)"
    [ -n "$d" ] || d="$(conf_val domains "$SSSD_CONF" | cut -d, -f1 | tr -d ' ')"
    printf '%s' "$d"
}

lookup() {
    local g
    if [ -n "$CHECK_USER" ]; then getent passwd "$CHECK_USER" >/dev/null 2>&1 || true; return; fi
    g="$(conf_val simple_allow_groups "$SSSD_CONF" | cut -d, -f1 | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    [ -z "$g" ] || getent group "$g" >/dev/null 2>&1 || true
}

online() {
    local d st
    d="$(domain_name)"
    for _ in $(seq 1 15); do
        lookup
        st="$(sssctl domain-status -o "$d" 2>/dev/null || true)"
        if grep -q 'Online status: Online' <<< "$st"; then
            ss -tnpH state established "( dport = :${PORT} )" 2>/dev/null | grep -q sssd_be && return 0
        fi
        sleep 2
    done
    return 1
}

restart_sssd() {
    sss_cache -E >/dev/null 2>&1 || true
    systemctl restart sssd
}

install_ca() {
    [ -n "$CA" ] || die "要給 --ca"
    is_ca "$CA" || die "$CA 不是 CA 憑證"
    set_target
    precheck "$CA"
    trap 'restore; [ ! -e "$SSSD_CONF" ] || systemctl restart sssd >/dev/null 2>&1 || true' ERR
    backup "$DEST"
    log "安裝 CA 到 $DEST"
    install -d -m0755 "$(dirname "$DEST")"
    install -m0644 -o root -g root "$CA" "$DEST"
    update-ca-certificates >/dev/null
    log "設定 $LDAP_CONF"
    install -d -m0755 "$(dirname "$LDAP_CONF")"
    backup "$LDAP_CONF"
    [ -e "$LDAP_CONF" ] || install -m0644 /dev/null "$LDAP_CONF"
    set_key "$LDAP_CONF" TLS_CACERT "TLS_CACERT	${BUNDLE}" ""
    set_key "$LDAP_CONF" TLS_REQCERT "TLS_REQCERT	demand" ""
    trap - ERR
    if [ ! -e "$SSSD_CONF" ]; then
        log "還沒有 $SSSD_CONF,之後 install-sssd-ldap.sh 要加 --tls-cacert $DEST --tls-reqcert $REQCERT"
        return 0
    fi
    log "設定 $SSSD_CONF:ldap_tls_reqcert = ${REQCERT}、ldap_tls_cacert = $DEST"
    backup "$SSSD_CONF"
    set_key "$SSSD_CONF" ldap_tls_reqcert "ldap_tls_reqcert = ${REQCERT}" ldap_uri
    set_key "$SSSD_CONF" ldap_tls_cacert "ldap_tls_cacert = ${DEST}" ldap_tls_reqcert
    log "清除 sssd 快取並重新啟動"
    restart_sssd
    if online; then
        log "完成:sssd 用 CA 驗證後連上 ${HOST}:${PORT}"
        return 0
    fi
    echo "錯誤:改完後 sssd 連不上 ${HOST}:${PORT},改回原本的設定" >&2
    restore
    restart_sssd
    exit 1
}

check_ca() {
    local mode cafile pem end left
    [ -r "$SSSD_CONF" ] || { echo "沒有 $SSSD_CONF"; return 1; }
    mode="$(conf_val ldap_tls_reqcert "$SSSD_CONF" || true)"
    cafile="$(conf_val ldap_tls_cacert "$SSSD_CONF" || true)"
    case "$mode" in hard|demand) ;; *) echo "LDAP 憑證沒有驗證:ldap_tls_reqcert = ${mode:-<沒有設定>}(要是 hard 或 demand)"; return 1 ;; esac
    [ -n "$cafile" ] && [ -r "$cafile" ] || { echo "LDAP 憑證:ldap_tls_cacert 讀不到:${cafile:-<沒有設定>}"; return 1; }
    set_target
    pem="$(tls_cert "$cafile")" || { echo "LDAP 憑證:${HOST}:${PORT} 用 ${cafile} 驗證不過"; return 1; }
    end="$(openssl x509 -noout -enddate <<< "$pem" | cut -d= -f2)"
    left=$(( ($(date -d "$end" +%s) - $(date +%s)) / 86400 ))
    if ! openssl x509 -noout -checkend $((MIN_DAYS*86400)) <<< "$pem" >/dev/null || \
       ! openssl x509 -in "$cafile" -noout -checkend $((MIN_DAYS*86400)) >/dev/null; then
        echo "LDAP 憑證 ${MIN_DAYS} 天內到期(NAS 憑證剩 ${left} 天),要換發"; return 1
    fi
    echo "LDAP 憑證驗證通過:${HOST}:${PORT}(${mode},NAS 憑證剩 ${left} 天)"
}

remove_ca() {
    log "改回 allow、拿掉 LDAP CA"
    if [ -e "$SSSD_CONF" ]; then
        backup "$SSSD_CONF"
        set_key "$SSSD_CONF" ldap_tls_reqcert "ldap_tls_reqcert = allow" ldap_uri
        del_key "$SSSD_CONF" ldap_tls_cacert
    fi
    [ ! -e "$LDAP_CONF" ] || { backup "$LDAP_CONF"; del_key "$LDAP_CONF" TLS_REQCERT; }
    rm -f "$DEST"
    update-ca-certificates --fresh >/dev/null 2>&1 || true
    [ ! -e "$SSSD_CONF" ] || restart_sssd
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
