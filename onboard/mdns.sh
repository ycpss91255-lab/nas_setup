#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
用本機短主機名作為 mDNS 名稱。

用法:
  sudo bash mdns.sh here  安裝套件並啟用 mDNS(可以重複執行)
  bash mdns.sh check      檢查套件、服務與廣播名稱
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

read_avahi_name() {
    local reply i
    for i in $(seq 30); do
        reply="$(busctl call org.freedesktop.Avahi / org.freedesktop.Avahi.Server GetState)" || die "無法取得 Avahi 廣播名稱"
        [ "$reply" != "i 2" ] || break
        [ "$i" -lt 30 ] || die "Avahi 30 秒內沒有完成名稱註冊:$reply"
        sleep 1
    done
    reply="$(busctl call org.freedesktop.Avahi / org.freedesktop.Avahi.Server GetHostName)" || die "無法取得 Avahi 廣播名稱"
    [[ "$reply" =~ ^s\ \"([^\"]+)\"$ ]] || die "無法解析 Avahi 廣播名稱:$reply"
    name="${BASH_REMATCH[1]}"
}

host="$(hostname)" || die "無法取得主機名"
host="${host%%.*}"
read_avahi_name
if [ "$name" != "$host" ] && [ "$cmd" = here ]; then
    systemctl restart avahi-daemon || die "重啟 avahi-daemon 失敗"
    read_avahi_name
fi
[ "$name" = "$host" ] || die "Avahi 廣播名稱 $name 與短主機名 $host 不符"
log "mDNS 已就緒:$host.local"
