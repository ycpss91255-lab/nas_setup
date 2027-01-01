#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
在 NAS 新增或移除 Zabbix 的 HTTPS 入口。它有自己的實驗室 IP,網址不用帶 port。
不改原本的 Zabbix 應用程式，也不用 sudo。

用法:
  bash deploy.sh install --config <設定檔> [--dry-run]
  bash deploy.sh remove  --config <設定檔>
  bash deploy.sh check   --config <設定檔>

設定檔的欄位見 site.conf.example。
  install  確認映像檔、IP 沒人用、CA 讀得到，再上傳並啟動。第一次安裝失敗會自動移除。
           重跑只更新有改的部分。
  remove   停掉並刪除容器、網路、憑證和上傳的檔案。原本的 Zabbix 不受影響，但是其他電腦會打不開網頁。
  check    從這台電腦連新入口，確認憑證與網頁。
TXT
    exit "${1:-2}"
}
die() { echo "錯誤:$*" >&2; exit 1; }

ACTION="${1:-}"; [ $# -eq 0 ] || shift
CONFIG=""; DRY=0
while [ $# -gt 0 ]; do
    case "$1" in
        --config) [ $# -ge 2 ] || usage; CONFIG="$2"; shift 2 ;;
        --dry-run) DRY=1; shift ;;
        -h|--help) usage 0 ;;
        *) usage ;;
    esac
done
case "$ACTION" in install|remove|check) ;; -h|--help) usage 0 ;; *) usage ;; esac
[ -f "$CONFIG" ] || die "找不到設定檔:$CONFIG"

NAS_SSH=""; SITE_NAME=""; SITE_IP=""; LAN_SUBNET=""; LAN_PARENT=""; CA_DIR=""; CA_FILE=""
ZABBIX_DIR=/share/Container/monitor/zabbix
REMOTE_DIR=/share/Container/monitor/zabbix-https
ZABBIX_NETWORK=zabbix_default
while IFS='=' read -r k v; do
    case "$k" in
        ''|'#'*) ;;
        NAS_SSH|SITE_NAME|SITE_IP|LAN_SUBNET|LAN_PARENT|CA_DIR|CA_FILE|ZABBIX_DIR|REMOTE_DIR|ZABBIX_NETWORK)
            [[ "$v" =~ ^[A-Za-z0-9_./~@:-]+$ ]] || die "$k 的值不對:$v"
            printf -v "$k" %s "$v" ;;
        *) die "不認得的設定:$k" ;;
    esac
done < "$CONFIG"
for k in NAS_SSH SITE_NAME SITE_IP LAN_SUBNET LAN_PARENT CA_DIR CA_FILE; do [ -n "${!k}" ] || die "設定檔缺少 $k"; done
[[ "$SITE_NAME" =~ ^[a-z0-9-]+(\.[a-z0-9-]+)+$ ]] || die "SITE_NAME 要是完整名稱:$SITE_NAME"
[[ "$SITE_IP" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || die "SITE_IP 不是 IPv4:$SITE_IP"
printf -v SITE_MAC '02:42:%02x:%02x:%02x:%02x' "$((10#${BASH_REMATCH[1]}))" "$((10#${BASH_REMATCH[2]}))" "$((10#${BASH_REMATCH[3]}))" "$((10#${BASH_REMATCH[4]}))"
[[ "$REMOTE_DIR" == /*/zabbix-https ]] || die "REMOTE_DIR 要是絕對路徑，最後一段是 zabbix-https"
CA_FILE="${CA_FILE/#\~/$HOME}"
[ -s "$CA_FILE" ] || die "找不到 CA_FILE:$CA_FILE"
CA_FILE="$(realpath "$CA_FILE")"

read -r -a SSH_CMD <<<"${SSH:-ssh -o BatchMode=yes -o ConnectTimeout=10}"
remote() { "${SSH_CMD[@]}" "$NAS_SSH" "$@"; }
FILES=(compose.yaml nginx.conf proxy.sh cert.sh)

check_site() {
    local body
    body="$(curl -q -fsS --noproxy '*' --max-time 15 --cacert "$CA_FILE" --resolve "$SITE_NAME:443:$SITE_IP" "https://$SITE_NAME/index.php")" || return 1
    grep -q 'name="password"' <<<"$body"
}
if [ "$ACTION" = check ]; then
    check_site || die "https://$SITE_NAME 連不上、憑證不對，或不是 Zabbix 登入頁"
    echo "https://$SITE_NAME 正常，憑證正確"
    exit 0
fi

DOCKER="$(remote 'p="$(getcfg container-station Install_Path -f /etc/config/qpkg.conf)"; [ -x "$p/bin/docker" ] && echo "$p/bin/docker"' </dev/null)" || true
[ -n "$DOCKER" ] || die "NAS 上找不到 Container Station 的 docker"

OURS=label=com.docker.compose.project=zabbix-https
remove_all() {
    remote "ids=\"\$('$DOCKER' ps -aq --filter '$OURS')\" || exit 1
        [ -z \"\$ids\" ] || '$DOCKER' rm -f \$ids >/dev/null || exit 1
        nets=\"\$('$DOCKER' network ls -q --filter '$OURS')\" || exit 1
        [ -z \"\$nets\" ] || '$DOCKER' network rm \$nets >/dev/null || exit 1
        rm -rf '$REMOTE_DIR'" </dev/null
}
if [ "$ACTION" = remove ]; then
    remove_all || die "移除沒有完成"
    echo "已移除。DNS 名稱與 IP 保留要用 network/add-host.sh remove 移除"
    exit 0
fi

cd "$(dirname "$0")"
SSH="${SSH_CMD[*]}" DOCKER="$DOCKER" bash ../../tools/check-images.sh --nas "$NAS_SSH" images.lock || exit 1
state="$(remote "if '$DOCKER' inspect zabbix-https >/dev/null 2>&1; then echo installed; elif [ -e '$REMOTE_DIR' ]; then echo leftover; else echo new; fi
    '$DOCKER' network inspect '$ZABBIX_NETWORK' >/dev/null 2>&1 || echo no-network
    [ -r '$CA_DIR/ca.key' ] && [ -r '$CA_DIR/ca.pem' ] || echo no-ca
    for f in ldap.conf ldap-ca.pem secrets/db_password; do [ -f '$ZABBIX_DIR/'\$f ] || echo no-zabbix; done
    [ -d '/sys/class/net/$LAN_PARENT' ] || echo no-parent
    echo \"id=\$(id -u):\$(id -g)\"
    echo \"ip=\$(sed -n 's/^SITE_IP=//p' '$REMOTE_DIR/.env' 2>/dev/null)\"
    echo \"ca=\$(sha256sum < '$CA_DIR/ca.pem' | cut -d' ' -f1)\"" </dev/null)" || die "讀不到 NAS 的狀態"
case "$state" in
    *no-network*) die "NAS 上沒有 $ZABBIX_NETWORK 網路，請先啟動 Zabbix" ;;
    *no-ca*) die "NAS 的 SSH 帳號讀不到 $CA_DIR 的 ca.key、ca.pem" ;;
    *no-zabbix*) die "$ZABBIX_DIR 少了 ldap.conf、ldap-ca.pem 或 secrets/db_password" ;;
    *no-parent*) die "NAS 上沒有網路介面 $LAN_PARENT" ;;
esac
CA_ID="$(sha256sum < "$CA_FILE" | cut -d' ' -f1)"
RUN_AS="$(sed -n 's/^id=//p' <<<"$state")"
[ "$(sed -n 's/^ca=//p' <<<"$state")" = "$CA_ID" ] || die "CA_FILE 和 NAS 上的 ca.pem 不是同一張"
MODE="${state%%$'\n'*}"
[ "$MODE" != leftover ] || die "NAS 上已經有 $REMOTE_DIR,但沒有容器。確認裡面的檔案不要了，先執行 remove 再安裝"
if [ "$MODE" != installed ] || [ "$(sed -n 's/^ip=//p' <<<"$state")" != "$SITE_IP" ]; then
    if ping -c 2 -W 1 "$SITE_IP" >/dev/null 2>&1; then die "$SITE_IP 已經有人用(ping 有回應)"; fi
    seen="$(remote "ping -c 2 -W 1 '$SITE_IP' >/dev/null 2>&1 && echo ping; awk -v ip='$SITE_IP' '\$1 == ip && \$3 != \"0x0\" {print \"arp \" \$4}' /proc/net/arp; true" </dev/null)"
    [ -z "$seen" ] || die "$SITE_IP 已經有人用($seen)"
fi
echo "狀態:$MODE;入口 https://$SITE_NAME;IP $SITE_IP;MAC $SITE_MAC;介面 $LAN_PARENT"
if [ "$DRY" = 1 ]; then echo "(--dry-run,沒有改 NAS)"; exit 0; fi

STARTED=1
finish() {
    local rc=$?
    trap - EXIT
    if [ "$rc" != 0 ] && [ "$STARTED" = 1 ] && [ "$MODE" != installed ]; then
        echo "安裝失敗，移除這次新增的東西" >&2
        remove_all || echo "移除沒有完成，請再執行一次 remove" >&2
    fi
    exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT TERM HUP
ENV_FILE="$(printf '%s\n' "SITE_NAME=$SITE_NAME" "SITE_IP=$SITE_IP" "SITE_MAC=$SITE_MAC" "LAN_SUBNET=$LAN_SUBNET" "LAN_PARENT=$LAN_PARENT" "CA_DIR=$CA_DIR" "ZABBIX_DIR=$ZABBIX_DIR" "ZABBIX_NETWORK=$ZABBIX_NETWORK" "RUN_AS=$RUN_AS" "CA_ID=$CA_ID")"
remote "umask 077; mkdir -p '$REMOTE_DIR/certs' && chmod 755 '$REMOTE_DIR' && chmod 700 '$REMOTE_DIR/certs' && ! [ -L '$REMOTE_DIR' ]" </dev/null
put() { remote "cd '$REMOTE_DIR' && cat > '.$1.new' && chmod 644 '.$1.new' && mv -f '.$1.new' '$1'"; }
for f in "${FILES[@]}"; do put "$f" < "$f"; done
put .env <<<"$ENV_FILE"
WANT="$({ cat "${FILES[@]}"; echo "$ENV_FILE"; } | sha256sum | cut -d' ' -f1)"
remote "cd '$REMOTE_DIR' || exit 1
    force=; [ \"\$(cat .applied 2>/dev/null)\" = '$WANT' ] || force=--force-recreate
    rm -f .applied
    '$DOCKER' compose up -d --wait --wait-timeout 180 \$force && echo '$WANT' > .applied" </dev/null || die "容器沒有正常啟動"
ok=0
for _ in $(seq 20); do if check_site 2>/dev/null; then ok=1; break; fi; sleep 3; done
[ "$ok" = 1 ] || die "容器已啟動，但從這台電腦打不開 https://$SITE_NAME"
echo "完成:https://$SITE_NAME 正常，憑證正確"
