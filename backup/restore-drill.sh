#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
用法：bash restore-drill.sh --restored DIR [正式 LDAP 選項]
  --restored DIR       QuDedup 還原資料夾，內含 nas-backup 和 Container
  --nas HOST           NAS 的 IP 或名稱
  --domain DOMAIN      LDAP 網域
  --ca FILE            CA 憑證
  --bind-pw-file FILE  查詢帳號密碼檔（權限 600）
  --bind-user NAME     查詢帳號，預設 ldap-reader
  -h, --help           顯示說明

比對正式 LDAP 時須同時提供 --nas、--domain、--ca 和 --bind-pw-file。
EOF
}

die() { echo "錯誤：$*" >&2; exit 1; }
fail() { echo "$*" >&2; FAILED=1; }

RESTORED="" NAS="" DOMAIN="" CA="" PW_FILE="" BIND_USER=ldap-reader
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --restored)     RESTORED="${2:?--restored 要給值}" ;;
        --nas)          NAS="${2:?--nas 要給值}" ;;
        --domain)       DOMAIN="${2:?--domain 要給值}" ;;
        --ca)           CA="${2:?--ca 要給值}" ;;
        --bind-pw-file) PW_FILE="${2:?--bind-pw-file 要給值}" ;;
        --bind-user)    BIND_USER="${2:?--bind-user 要給值}" ;;
        *) die "不認得的參數（看 --help）" ;;
    esac
    shift 2
done
[ -d "$RESTORED" ] || die "要給有效的 --restored 資料夾"
WORK=""
cleanup() {
    [ -z "$WORK" ] || rm -rf -- "$WORK"
    echo "還原資料夾含有機密，請在演練後自行刪除。"
}
trap cleanup EXIT
if [ -n "$NAS$DOMAIN$CA$PW_FILE" ]; then
    [[ -n "$NAS" && -n "$DOMAIN" && -n "$CA" && -n "$PW_FILE" ]] ||
        die "須同時提供 --nas、--domain、--ca 和 --bind-pw-file"
    [[ -f "$PW_FILE" && -r "$PW_FILE" ]] || die "無法讀取密碼檔"
    mode=$(stat -Lc %a -- "$PW_FILE")
    (( (8#$mode & 077) == 0 )) || die "密碼檔不可開放給群組或其他人"
fi

SELF_DIR=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)
IMAGE=nas-setup-restore-drill
BACKUP="$RESTORED/nas-backup"
LDAP="$BACKUP/ldap/LDAP_Backup.exp"
FAILED=0
IMPORTED=0
MAX_DAYS=8
OLDEST=$(date -d "$MAX_DAYS days ago" +%s)
umask 077
WORK=$(mktemp -d)

check_backup() {
    awk '
        NF != 2 || $2 !~ /^[0-9]+$/ || $1 !~ /^[TEUG]$/ {exit 1}
        $1=="T" {times++}
        $1=="E" {entries++; total=$2}
        $1=="U" {users++}
        $1=="G" {groups++}
        END {
            if (times!=1 || entries!=1 || !users || !groups || total<users || total<groups) exit 1
            printf "LDAP 項目 %d，帳號 %d，群組 %d\n", total, users, groups
        }
    ' "$WORK/backup"
}

compare_live() {
    local base="dc=${DOMAIN//./,dc=}" password
    password=$(cat -- "$PW_FILE") || return 1
    password=${password%$'\r'}
    [ -n "$password" ] || return 1
    printf %s "$password" > "$WORK/password" || return 1
    LDAPTLS_CACERT="$CA" LDAPTLS_REQCERT=demand ldapsearch -x -LLL -o ldif-wrap=no \
        -H "ldaps://$NAS" -D "uid=$BIND_USER,ou=people,$base" -y "$WORK/password" \
        -b "$base" '(|(objectClass=posixAccount)(objectClass=posixGroup))' \
        objectClass uidNumber gidNumber createTimestamp > "$WORK/live" || { echo "讀不到正式 LDAP"; return 1; }
    python3 -c '
import sys
from datetime import datetime, timezone

backup = set()
with open(sys.argv[1]) as data:
    for line in data:
        kind, value = line.split()
        if kind == "T":
            cutoff = datetime.fromtimestamp(int(value), timezone.utc).strftime("%Y%m%d%H%M%SZ")
        elif kind in ("U", "G"):
            backup.add((kind, value))

live = set()
added = missing = 0
for record in sys.stdin.read().lower().split("\n\n"):
    fields = {}
    for line in record.splitlines():
        key, _, value = line.partition(": ")
        fields.setdefault(key, []).append(value)
    for kind, cls, attr in [("U", "posixaccount", "uidnumber"), ("G", "posixgroup", "gidnumber")]:
        if cls not in fields.get("objectclass", []):
            continue
        key = kind, fields[attr][0]
        live.add(key)
        if key not in backup:
            if fields.get("createtimestamp", [""])[0].upper() > cutoff:
                added += 1
            else:
                missing += 1

if not live:
    print("正式 LDAP 查無帳號或群組")
    sys.exit(1)
print("備份後新增", added)
print("備份缺少", missing)
print("正式環境已刪除", len(backup - live))
sys.exit(int(missing > 0))
' "$WORK/backup" < "$WORK/live"
}

if [[ ! -f "$LDAP" || ! -s "$LDAP" ]]; then
    fail "缺少 nas-backup/ldap/LDAP_Backup.exp"
elif ! docker build -t "$IMAGE" "$SELF_DIR/drill" >/dev/null 2>&1; then
    fail "建立演練映像檔失敗"
elif ! docker run --rm -i --network none --tmpfs /work:size=1500m,mode=700 \
    "$IMAGE" import-ldap.sh < "$LDAP" > "$WORK/backup"; then
    fail "LDAP 匯入失敗"
elif ! check_backup; then
    fail "LDAP 備份沒有帳號或統計格式錯誤"
else
    IMPORTED=1
    taken=$(awk '$1=="T" {print $2}' "$WORK/backup")
    echo "LDAP 備份日期 $(date -d "@$taken" +%F)"
    (( taken >= OLDEST )) || fail "LDAP 備份超過 $MAX_DAYS 天"
fi

latest=""
for file in "$BACKUP"/nas-config/*.bin; do
    [[ -f "$file" && -s "$file" ]] || continue
    if [[ -z "$latest" || "$file" -nt "$latest" ]]; then latest=$file; fi
done
if [ -n "$latest" ]; then
    echo "最新 NAS 系統設定檔 $(date -r "$latest" +%F)"
    (( $(date -r "$latest" +%s) >= OLDEST )) || fail "系統設定檔超過 $MAX_DAYS 天"
else
    fail "缺少 nas-backup/nas-config/*.bin"
fi

for item in vault/secrets/mail-app-pw vault/secrets/mail-sender; do
    file="$BACKUP/$item"
    [[ -f "$file" && -s "$file" ]] || fail "缺少 nas-backup/$item"
done
for item in dns/Corefile dns/lab.hosts log-forwarder/.env monitor/zabbix/ldap.conf \
    monitor/zabbix/nodes.yml wifi-radius/clients.conf wifi-radius/certs/server.key \
    welcome-mail/.env monitor/zabbix-https/.env syslog-watch/.env login-watch/.env; do
    file="$RESTORED/Container/$item"
    [[ -f "$file" && -s "$file" ]] || fail "缺少 $item"
done
for item in monitor/zabbix/secrets wifi-radius/secrets; do
    dir="$RESTORED/Container/$item"
    [[ -d "$dir" && -n "$(find "$dir" -type f -size +0 -printf x -quit 2>/dev/null)" ]] || fail "缺少 $item"
done

if [[ -n "$NAS" && "$IMPORTED" = 1 ]]; then
    compare_live 2>/dev/null || fail "正式 LDAP 比對未通過"
fi

if (( FAILED )); then
    echo "演練不通過"
    exit 1
fi
if [ -n "$NAS" ]; then
    echo "演練通過"
else
    echo "演練通過，沒有和正式 LDAP 比對"
fi
