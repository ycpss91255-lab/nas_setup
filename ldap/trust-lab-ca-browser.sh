#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

usage() {
    cat <<'TXT'
讓你這台電腦的瀏覽器信任實驗室 CA,開 NAS 網頁時不再出現憑證警告。
只改你自己帳號的瀏覽器設定,不影響系統、其他人和主機的 LDAP 驗證。

用法(在自己的電腦,用自己的帳號執行,不要加 sudo):
  bash trust-lab-ca-browser.sh --ca FILE [--yes]
  bash trust-lab-ca-browser.sh --check
  bash trust-lab-ca-browser.sh --remove

  --ca FILE  匯入這張 CA(make-ldap-ca.sh 產生的 ca.pem)。只能有一張憑證,含私鑰就拒絕
  --check    只看每個瀏覽器有沒有匯入,不修改
  --remove   移除這支腳本匯入的 CA(名稱是「lab CA」)
  --yes      不問,直接執行(指紋要先自己核對過)
  -h, --help 顯示這份說明

自動偵測:
  Chrome、Chromium、Edge  共用 ~/.pki/nssdb;沒有它而有 ~/.local/share/pki/nssdb 時用後者
  snap 版 Chromium        ~/snap/chromium/current/ 底下的同名位置
  Firefox(含 snap 版)     每個開過的設定檔。全新安裝、從沒開過的要先開一次
沒有 certutil 時會問你要不要安裝 libnss3-tools(需要 sudo)。
執行前先關閉瀏覽器。重跑不會重複匯入。不支援 flatpak 版的瀏覽器。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

NICK="lab CA"
CA=""; MODE=""; ASSUME_YES=0; WORK=""; DBS=(); CHANGED=0
PW_HINT="。Firefox 有設主密碼時,要在終端機執行並輸入主密碼"

set_mode() { [ -z "$MODE" ] || die "--ca、--check、--remove 只能選一個"; MODE="$1"; }

confirm() {
    [ "$ASSUME_YES" -eq 0 ] || return 0
    [ -t 0 ] || die "沒有終端機可以確認,要加 --yes"
    local a
    read -rp "$1 [y/N] " a
    [[ "$a" =~ ^[Yy]$ ]] || die "已取消"
}

need_certutil() {
    command -v certutil >/dev/null 2>&1 && return 0
    [ "$MODE" != check ] || die "找不到 certutil,先執行:sudo apt install libnss3-tools"
    command -v apt-get >/dev/null 2>&1 || die "找不到 certutil,請先安裝 NSS 工具"
    confirm "找不到 certutil,要用 sudo 安裝 libnss3-tools 嗎?"
    sudo apt-get install -y libnss3-tools || die "libnss3-tools 安裝失敗"
    command -v certutil >/dev/null 2>&1 || die "裝完還是找不到 certutil"
}

nss_db() {
    local d
    for d in "$1/.pki" "${@:2}"; do
        if [ -d "$d/nssdb" ]; then printf '%s' "$d/nssdb"; return 0; fi
    done
    printf '%s' "$1/.pki/nssdb"
}

find_dbs() {
    local c d db snap="$HOME/snap/chromium/current"
    db="$(nss_db "$HOME" "${XDG_DATA_HOME:-$HOME/.local/share}/pki" "$HOME/.local/share/pki")"
    for c in google-chrome google-chrome-stable chromium chromium-browser microsoft-edge microsoft-edge-stable; do
        command -v "$c" >/dev/null 2>&1 || continue
        case "$(readlink -f "$(command -v "$c")")" in */snap) continue ;; esac
        DBS+=("Chrome/Chromium/Edge|$db")
        break
    done
    if [ "${#DBS[@]}" -eq 0 ] && [ -f "$db/cert9.db" ]; then DBS+=("Chrome/Chromium/Edge|$db"); fi
    if [ -d "$snap" ]; then DBS+=("Chromium(snap)|$(nss_db "$snap" "$snap/.local/share/pki")"); fi
    for d in "$HOME"/.mozilla/firefox/*/ "$HOME"/.config/mozilla/firefox/*/ "$HOME"/snap/firefox/common/.mozilla/firefox/*/; do
        [ -f "${d}cert9.db" ] || continue
        d="${d%/}"
        DBS+=("Firefox(${d##*/})|$d")
    done
}

fp_of() { openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2; }

entries() {
    certutil -d "sql:$1" -L 2>/dev/null | sed -nE 's/^(.*[^[:space:]])[[:space:]]+([a-zA-Z]*,[a-zA-Z]*,[a-zA-Z]*)[[:space:]]*$/\2|\1/p'
}

flags_of() { entries "$1" | awk -v n="$2" '{i = index($0, "|")} substr($0, i + 1) == n {print substr($0, 1, i - 1); exit}'; }

trusted() { local f; f="$(flags_of "$1" "$2")"; [[ "${f%%,*}" == *C* ]]; }

has_nick() { [ -n "$(flags_of "$1" "$NICK")" ]; }

readable() { certutil -d "sql:$1" -L >/dev/null 2>&1 || { echo "  失敗    $2:讀不到憑證資料庫"; return 1; }; }

certs() {
    local db="$1" e pem one
    while IFS= read -r e; do
        [ "${e#*|}" != "(NULL)" ] || continue
        pem="$(certutil -d "sql:$db" -L -n "${e#*|}" -a 2>/dev/null)" || return 1
        while [[ "$pem" == *"-----END CERTIFICATE-----"* ]]; do
            one="${pem%%-----END CERTIFICATE-----*}-----END CERTIFICATE-----"
            pem="${pem#*-----END CERTIFICATE-----}"
            printf '%s|%s|%s\n' "$(fp_of <<< "$one")" "$(openssl x509 -noout -subject_hash <<< "$one")" "${e#*|}"
        done
    done < <(entries "$db")
}

clean_ca() {
    [ -r "$CA" ] || die "讀不到 $CA"
    ! grep -q 'PRIVATE KEY' "$CA" || die "$CA 含私鑰,只能給 CA 憑證(ca.pem)"
    [ "$(grep -c -- '-----BEGIN CERTIFICATE-----' "$CA" || true)" -eq 1 ] || die "$CA 要剛好一張憑證"
    openssl x509 -in "$CA" -out "$1" 2>/dev/null || die "$CA 不是憑證"
    openssl x509 -in "$1" -noout -ext basicConstraints 2>/dev/null | grep -q 'CA:TRUE' || die "$CA 不是 CA 憑證"
    openssl x509 -in "$1" -noout -checkend 0 >/dev/null || die "$CA 已經過期"
}

import_one() {
    local name="$1" db="$2" pem="$3" want="$4" subj all other nick flags
    if [ ! -f "$db/cert9.db" ]; then
        ( umask 077; mkdir -p "$db" ) && certutil -d "sql:$db" -N --empty-password || { echo "  失敗    $name:無法建立 $db"; return 1; }
    fi
    readable "$db" "$name" || return 1
    subj="$(openssl x509 -in "$pem" -noout -subject_hash)"
    all="$(certs "$db")" || { echo "  失敗    $name:讀不到裡面的憑證"; return 1; }
    other="$(awk -F'|' -v f="$want" -v s="$subj" -v n="$NICK" '$1 != f && ($2 == s || $3 == n) {print "          " $1}' <<< "$all" | sort -u)"
    if [ -n "$other" ]; then
        echo "  失敗    $name:裡面有同名或同主體的另一張憑證,沒有修改。先刪掉再匯入(名稱是「$NICK」的用 --remove,其他的在瀏覽器裡刪)。指紋:"
        echo "$other"
        echo "          同主體的名稱:$(awk -F'|' -v s="$subj" -v n="$NICK" '$2 == s || $3 == n {sub(/^[^|]*[|][^|]*[|]/, ""); print}' <<< "$all" | sort -u | paste -sd,)"
        return 1
    fi
    nick="$(awk -F'|' -v f="$want" '$1 == f {sub(/^[^|]*[|][^|]*[|]/, ""); print; exit}' <<< "$all")"
    if [ -n "$nick" ]; then
        if trusted "$db" "$nick"; then echo "  已經有  $name"; return 0; fi
        flags="$(flags_of "$db" "$nick")"
        certutil -d "sql:$db" -M -t "C,${flags#*,}" -n "$nick" && trusted "$db" "$nick" || { echo "  失敗    $name:無法設成信任$PW_HINT"; return 1; }
        CHANGED=1
        echo "  已信任  $name"
        return 0
    fi
    if ! certutil -d "sql:$db" -A -t "C,," -n "$NICK" -i "$pem" || ! trusted "$db" "$NICK"; then
        ! has_nick "$db" || certutil -d "sql:$db" -D -n "$NICK" || true
        echo "  失敗    $name:匯入失敗$PW_HINT"
        return 1
    fi
    CHANGED=1
    echo "  已匯入  $name"
}

remove_one() {
    local name="$1" db="$2"
    [ ! -f "$db/cert9.db" ] || readable "$db" "$name" || return 1
    [ -f "$db/cert9.db" ] && has_nick "$db" || { echo "  沒有    $name"; return 0; }
    for _ in 1 2 3 4 5; do
        has_nick "$db" || break
        certutil -d "sql:$db" -D -n "$NICK" || break
    done
    if has_nick "$db"; then echo "  失敗    $name:移除失敗"; return 1; fi
    CHANGED=1
    echo "  已移除  $name"
}

check_one() {
    local name="$1" db="$2"
    [ ! -f "$db/cert9.db" ] || readable "$db" "$name" || return 1
    if [ -f "$db/cert9.db" ] && trusted "$db" "$NICK"; then
        echo "  已信任  $name  $(certs "$db" | awk -F'|' -v n="$NICK" '$3 == n {print $1; exit}')"
        return 0
    fi
    echo "  沒有    $name(用網頁或別的名稱匯入的不算)"
    return 1
}

main() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --ca)      [ $# -ge 2 ] || die "--ca 後面要給檔案"; set_mode import; CA="$2"; shift 2 ;;
            --check)   set_mode check; shift ;;
            --remove)  set_mode remove; shift ;;
            --yes|-y)  ASSUME_YES=1; shift ;;
            -h|--help) usage 0 ;;
            *)         die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    [ -n "$MODE" ] || usage 1
    [ "$(id -u)" -ne 0 ] || die "請用自己的帳號執行,不要用 root 或 sudo"
    command -v openssl >/dev/null 2>&1 || die "找不到 openssl"

    local want="" d rc=0
    WORK="$(mktemp -d)"
    trap 'rm -rf "$WORK"' EXIT
    if [ "$MODE" = import ]; then
        clean_ca "$WORK/ca.pem"
        want="$(fp_of < "$WORK/ca.pem")"
    fi
    find_dbs
    [ ${#DBS[@]} -gt 0 ] || die "找不到 Chrome、Chromium、Edge 或開過的 Firefox"
    if [ "$MODE" = import ]; then
        openssl x509 -in "$WORK/ca.pem" -noout -subject -enddate
        echo "SHA-256 指紋:$want"
        echo "會匯入到:"
        for d in "${DBS[@]}"; do echo "  ${d%%|*}"; done
        confirm "指紋和產生 CA 時記下的一致嗎?一致才匯入"
    fi
    need_certutil
    for d in "${DBS[@]}"; do
        case "$MODE" in
            import) import_one "${d%%|*}" "${d#*|}" "$WORK/ca.pem" "$want" || rc=1 ;;
            remove) remove_one "${d%%|*}" "${d#*|}" || rc=1 ;;
            check)  check_one "${d%%|*}" "${d#*|}" || rc=1 ;;
        esac
    done
    [ "$CHANGED" -eq 0 ] || log "重新開啟瀏覽器後生效"
    return "$rc"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
