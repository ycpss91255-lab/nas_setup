#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
用本機短主機名作為 mDNS 名稱。

用法:
  sudo bash mdns.sh here  安裝套件並啟用 mDNS(可以重複執行)
  bash mdns.sh check      檢查套件與服務
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

PKGS=(avahi-daemon libnss-mdns)
installed() { [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)" == *" ok installed" ]]; }

cmd="${1:-}"
[ "$#" -le 1 ] || die "不認得的參數:$2(請看 --help)"
case "$cmd" in
    here) [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)" ;;
    check) ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac

missing=()
for p in "${PKGS[@]}"; do
    installed "$p" || missing+=("$p")
done
if [ "${#missing[@]}" -gt 0 ]; then
    [ "$cmd" = here ] || die "未安裝:${missing[*]}"
    apt-get update -q || die "apt-get update 失敗"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-upgrade -o Dpkg::Options::=--force-confold "${missing[@]}" </dev/null \
        || die "安裝 ${missing[*]} 失敗"
fi

if ! systemctl is-enabled --quiet avahi-daemon || ! systemctl is-active --quiet avahi-daemon; then
    [ "$cmd" = here ] || die "avahi-daemon 未啟用或未執行"
    systemctl enable --now avahi-daemon || die "啟用 avahi-daemon 失敗"
fi

host="$(hostname)" || die "無法取得主機名"
host="${host%%.*}"
log "mDNS 已就緒:$host.local"
