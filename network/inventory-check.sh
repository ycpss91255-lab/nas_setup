#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

usage() {
    cat <<'TXT'
比對三份主機資料有沒有對上(只讀，不改任何東西):
  1. NAS DHCP 的保留(dhcpd 設定)與 NAS DNS(lab.hosts)上的名稱
  2. 批次工具用的主機清單(一行「名稱 ssh 目標」,例如 conf/hosts.list)
  3. 這台電腦的 ssh 設定(ssh 目標實際連到哪個 IP)

用法:
  bash network/inventory-check.sh --hosts-list FILE --nas-ssh HOST [選項]

選項:
  --hosts-list FILE   主機清單，一行「名稱 ssh 目標」;空行與 # 開頭的行略過(必填)
  --nas-ssh HOST      登入 NAS 的 ssh 名稱(必填)
  --dhcpd-conf PATH   NAS 上 dhcpd 的設定檔(預設 /etc/dhcp/dhcpd_eth0.conf)
  --dns-hosts PATH    NAS 上 DNS 的 hosts 檔(預設 /share/Container/dns/lab.hosts)
  --ssh-prefix P      主機清單沒列的保留主機，用 P.<名稱> 當 ssh 目標去查(預設 core_test)
  --ignore LIST       不檢查的名稱，逗號分隔(例如路由器、交換器這類不跑批次工具的設備)
  -h, --help          顯示這段說明

回報(每台一行):
  OK  名稱 IP                     三邊一致
  NG  名稱 ...                    有一邊對不上，後面寫原因：
      - NAS 有保留，主機清單沒有
      - 主機清單有,NAS 沒有保留
      - ssh 設定解析不到 IP,或連到的 IP 和保留不同
      - 保留的 IP 在 DNS 沒有名稱

結束碼:0 全部一致;1 有 NG;2 參數錯誤、主機清單格式錯誤或讀不到 NAS 的設定。
對 NAS 只執行 cat 讀設定檔。
TXT
    exit "${1:-2}"
}

die() { echo "錯誤:$1" >&2; exit 2; }

HOSTS_LIST=""; NAS_SSH=""; DHCPD_CONF="/etc/dhcp/dhcpd_eth0.conf"
DNS_HOSTS="/share/Container/dns/lab.hosts"; SSH_PREFIX="core_test"; IGNORE=""

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage 0 ;;
        --hosts-list|--nas-ssh|--dhcpd-conf|--dns-hosts|--ssh-prefix|--ignore)
            [ $# -ge 2 ] || die "$1 要給值"
            case "$1" in
                --hosts-list) HOSTS_LIST="$2" ;;
                --nas-ssh) NAS_SSH="$2" ;;
                --dhcpd-conf) DHCPD_CONF="$2" ;;
                --dns-hosts) DNS_HOSTS="$2" ;;
                --ssh-prefix) SSH_PREFIX="$2" ;;
                --ignore) IGNORE="$2" ;;
            esac
            shift 2 ;;
        *) die "不認得的參數:$1(看 --help)" ;;
    esac
done
[ -n "$HOSTS_LIST" ] || die "要給 --hosts-list"
[ -n "$NAS_SSH" ] || die "要給 --nas-ssh"
[ -r "$HOSTS_LIST" ] || die "讀不到主機清單 $HOSTS_LIST"

W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT

grep -vE '^[[:space:]]*(#|$)' "$HOSTS_LIST" > "$W/list" || true
awk 'NF!=2 || $1 !~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/ || $2 !~ /^[A-Za-z0-9@][A-Za-z0-9._@-]*$/ {bad=1; print "主機清單格式錯誤(第 " NR " 行有效內容):" $0 > "/dev/stderr"} END{exit bad}' "$W/list" \
    || exit 2

rcat() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$NAS_SSH" "cat $1"; }
rcat "$DHCPD_CONF" > "$W/dhcpd" 2>/dev/null || die "讀不到 NAS 上的 $DHCPD_CONF"
rcat "$DNS_HOSTS" > "$W/dns" 2>/dev/null || die "讀不到 NAS 上的 $DNS_HOSTS"

awk '
    /^[[:space:]]*host[[:space:]]/ {mac=""; ip=""}
    /hardware ethernet/ {gsub(/;/,""); mac=tolower($3)}
    /fixed-address/ {gsub(/;/,""); ip=$2; if (ip != "") print ip "\t" mac}
' "$W/dhcpd" > "$W/res"

awk '!/^[[:space:]]*#/ && NF>=2 {n=$2; sub(/\..*/,"",n); print $1 "\t" n}' "$W/dns" > "$W/names"

{
    awk '{print $1 "\t" $2}' "$W/list"
    while IFS=$'\t' read -r ip _; do
        n="$(awk -F'\t' -v ip="$ip" '$1==ip{print $2; exit}' "$W/names")"
        if [ -n "$n" ]; then printf '%s\t%s.%s\n' "$n" "$SSH_PREFIX" "$n"; fi
    done < "$W/res"
} | awk -F'\t' '!seen[$1]++' > "$W/targets"

: > "$W/resolved"
while IFS=$'\t' read -r name target; do
    h="$(ssh -G "$target" 2>/dev/null | awk '$1=="hostname"{print $2; exit}')" || h=""
    ip=""
    if [[ "$h" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        ip="$h"
    elif [ -n "$h" ]; then
        ip="$(getent ahostsv4 "$h" 2>/dev/null | awk '{print $1; exit}')" || ip=""
    fi
    printf '%s\t%s\t%s\n' "$name" "$target" "$ip" >> "$W/resolved"
done < "$W/targets"

exec python3 -I - "$W/res" "$W/names" "$W/list" "$W/resolved" "$IGNORE" <<'PY'
import sys

res_f, names_f, list_f, resolved_f, ignore = sys.argv[1:6]
ignored = {x.strip() for x in ignore.split(",") if x.strip()}

def rows(path):
    with open(path) as f:
        return [line.rstrip("\n").split("\t") for line in f if line.strip()]

reserved = {r[0]: r[1] for r in rows(res_f)}
names = {}
for ip, n in rows(names_f):
    names.setdefault(ip, n)
listed = {}
with open(list_f) as f:
    for line in f:
        p = line.split()
        if len(p) == 2:
            listed.setdefault(p[0], p[1])
resolved = {r[0]: (r[1], r[2] if len(r) > 2 else "") for r in rows(resolved_f)}
by_name = {}
for ip in reserved:
    if ip in names:
        by_name.setdefault(names[ip], ip)

out = []
ng = 0

def report(ok, name, msg):
    global ng
    if not ok:
        ng += 1
    out.append(("OK " if ok else "NG ") + " " + name + " " + msg)

for ip in sorted(reserved, key=lambda s: tuple(int(x) for x in s.split("."))):
    if ip not in names:
        report(False, "-", ip + ":保留的 IP 在 DNS 沒有名稱")

for name in sorted(set(by_name) | set(listed)):
    if name in ignored:
        continue
    ip = by_name.get(name)
    target, got = resolved.get(name, ("", ""))
    problems = []
    if ip is None:
        problems.append("主機清單有,NAS 沒有保留(DNS 名稱對不到保留的 IP)")
    if name not in listed:
        problems.append("NAS 有保留(%s),主機清單沒有" % ip)
    if not got:
        problems.append("ssh 設定解析不到 IP(ssh 目標 %s)" % target)
    elif ip is not None and got != ip:
        problems.append("ssh 目標 %s 連到 %s,保留是 %s" % (target, got, ip))
    if problems:
        report(False, name, (ip or got or "-") + ":" + ";".join(problems))
    else:
        report(True, name, ip)

print("\n".join(out))
print("共 %d 筆，有問題 %d 筆" % (len(out), ng))
sys.exit(1 if ng else 0)
PY
