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
  --hosts-list FILE   主機清單，一行「名稱 ssh 目標」(目標是「主機」或「帳號@主機」);
                      空行與 # 開頭的行略過(必填)
  --nas-ssh HOST      登入 NAS 的 ssh 名稱(必填)
  --dhcpd-conf PATH   NAS 上 dhcpd 的設定檔(預設 /etc/dhcp/dhcpd_eth0.conf)
  --dns-hosts PATH    NAS 上 DNS 的 hosts 檔(預設 /share/Container/dns/lab.hosts)
  --ssh-prefix P      主機清單沒列的保留主機，用 P.<名稱> 當 ssh 目標去查
                      (沒給就直接用 <名稱> 當 ssh 目標)
  --ignore LIST       不檢查的名稱，逗號分隔(例如路由器、交換器這類不跑批次工具的設備);
                      這些名稱也不做 ssh 設定解析
  -h, --help          顯示這段說明

回報(每台一行):
  OK  名稱 IP                     三邊一致
  NG  名稱 ...                    有一邊對不上，後面寫原因：
      - NAS 有保留，主機清單沒有
      - 主機清單有,NAS 沒有保留
      - ssh 設定解析不到 IP、連到的 IP 和保留不同，或解析到多個 IP
      - 保留的 IP 在 DNS 沒有名稱
      - 同一個 IP 保留兩次以上，或同一個 DNS 名稱對到多個保留 IP

結束碼:0 全部一致;1 有 NG;2 參數錯誤、主機清單格式錯誤(含同名兩筆)、
讀不到主機清單或 NAS 的設定、dhcpd 設定的 host 區塊有問題(fixed-address 不是
單一 IPv4、有兩個以上，或區塊沒有結尾 })、找不到必要的工具(ssh、getent、awk、
python3 等)、建不了暫存檔，或比對時發生非預期的錯誤。
名稱不分大小寫。
對 NAS 只執行 cat 讀設定檔;設定檔路徑只接受 / 開頭、由英數字與 . _ - / 組成。
TXT
    exit "${1:-2}"
}

die() { echo "錯誤:$1" >&2; exit 2; }

HOSTS_LIST=""; NAS_SSH=""; DHCPD_CONF="/etc/dhcp/dhcpd_eth0.conf"
DNS_HOSTS="/share/Container/dns/lab.hosts"; SSH_PREFIX=""; IGNORE=""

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
[ -f "$HOSTS_LIST" ] && [ -r "$HOSTS_LIST" ] || die "讀不到主機清單 $HOSTS_LIST"
TARGET_RE='^([A-Za-z0-9_][A-Za-z0-9._-]*@)?[A-Za-z0-9][A-Za-z0-9._-]*$'
[[ "$NAS_SSH" =~ $TARGET_RE ]] || die "--nas-ssh 要是「主機」或「帳號@主機」,只能用英數字與 . _ -,且不能以 - 開頭:$NAS_SSH"
for p in "$DHCPD_CONF" "$DNS_HOSTS"; do
    [[ "$p" =~ ^/[A-Za-z0-9._/-]+$ ]] || die "設定檔路徑要以 / 開頭，只能用英數字與 . _ - /:$p"
done
[ -z "$SSH_PREFIX" ] || [[ "$SSH_PREFIX" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
    || die "--ssh-prefix 只能用英數字與 . _ -,且要以英數字開頭:$SSH_PREFIX"

for c in ssh getent awk python3 mktemp head tr; do
    command -v "$c" > /dev/null 2>&1 || die "找不到必要的工具 $c"
done

W="$(mktemp -d)" || die "建不了暫存目錄"
trap 'rm -rf "$W"' EXIT
trap 'exit 2' ERR

awk -v re="$TARGET_RE" '
    {sub(/\r$/, "")}
    /^[[:space:]]*(#|$)/ {next}
    NF!=2 || $1 !~ /^[A-Za-z0-9][A-Za-z0-9_-]*$/ || $2 !~ re {bad=1; print "主機清單格式錯誤(第 " NR " 行):要是「短名稱 ssh 目標」兩欄，名稱不含 ." > "/dev/stderr"; next}
    seen[tolower($1)]++ {bad=1; print "主機清單格式錯誤(第 " NR " 行):名稱 " $1 " 重複" > "/dev/stderr"; next}
    {print tolower($1), $2}
    END {exit bad}
' < "$HOSTS_LIST" > "$W/list" || exit 2

rcat() {
    if ! ssh -T -n -o BatchMode=yes -o ConnectTimeout=10 -- "$NAS_SSH" "cat $1" > "$2" 2> "$W/err"; then
        die "讀不到 NAS 上的 $1(ssh:$(head -c 300 "$W/err" | tr '\r\n' '  '))"
    fi
}
rcat "$DHCPD_CONF" "$W/dhcpd"
rcat "$DNS_HOSTS" "$W/dns"

python3 -I - "$W/dhcpd" > "$W/res" <<'PY' || exit 2
import re
import sys

text = re.sub(r"#[^\n]*", "", open(sys.argv[1], encoding="utf-8", errors="replace").read())
octet = r"(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])"
ipv4 = re.compile(octet + r"(\." + octet + r"){3}")
host_re = re.compile(r"\bhost\s+(\S+)\s*\{")
for m in host_re.finditer(text):
    close = text.find("}", m.end())
    nxt = host_re.search(text, m.end())
    if close < 0 or (nxt and nxt.start() < close):
        sys.stderr.write("錯誤:dhcpd 設定 host %s 的區塊沒有結尾 }\n" % m.group(1))
        sys.exit(2)
    mac, ip = "", None
    for st in text[m.end():close].split(";"):
        w = st.split()
        if len(w) >= 3 and w[0] == "hardware" and w[1] == "ethernet":
            mac = w[2].lower()
        elif w and w[0] == "fixed-address":
            if len(w) != 2 or not ipv4.fullmatch(w[1]):
                sys.stderr.write("錯誤:dhcpd 設定 host %s 的 fixed-address 不是單一 IPv4\n" % m.group(1))
                sys.exit(2)
            if ip is not None:
                sys.stderr.write("錯誤:dhcpd 設定 host %s 有兩個以上的 fixed-address\n" % m.group(1))
                sys.exit(2)
            ip = w[1]
    if ip:
        print("%s\t%s" % (ip, mac))
PY

awk '
    {sub(/\r$/, ""); sub(/#.*/, "")}
    NF>=2 {
        for (i = 2; i <= NF; i++) {
            n = tolower($i)
            if (n !~ /^[a-z0-9][a-z0-9_-]*(\.[a-z0-9][a-z0-9_-]*)*\.?$/) continue
            sub(/\..*/, "", n)
            if (!seen[$1 "\t" n]++) print $1 "\t" n
        }
    }
' "$W/dns" > "$W/names"

IGNORE="$(awk -F'\t' -v ign="$IGNORE" '
    BEGIN {k = split(tolower(ign), a, ","); for (i = 1; i <= k; i++) {gsub(/^[[:space:]]+|[[:space:]]+$/, "", a[i]); if (a[i] != "") skip[a[i]] = 1}}
    FILENAME == ARGV[1] {rsv[$1] = 1; next}
    $1 in rsv {ip[++m] = $1; nm[m] = $2; tot[$2]++}
    END {
        for (n in skip) if (!(n in tot)) out[n] = 1
        for (i = 1; i <= m; i++) if ((nm[i] in skip) && tot[nm[i]] == 1) hit[ip[i]] = 1
        for (i = 1; i <= m; i++) if ((ip[i] in hit) && tot[nm[i]] == 1) out[nm[i]] = 1
        for (n in out) printf "%s%s", (c++ ? "," : ""), n
    }
' "$W/res" "$W/names")"

awk -v pre="$SSH_PREFIX" -v ign="$IGNORE" '
    BEGIN {k = split(ign, a, ","); for (i = 1; i <= k; i++) {gsub(/^[[:space:]]+|[[:space:]]+$/, "", a[i]); skip[a[i]] = 1}}
    FILENAME == ARGV[1] {listed[$1] = 1; t[$1] = $2; order[++nt] = $1; next}
    FILENAME == ARGV[2] {split($0, c, "\t"); cnt[c[1]]++; nm[c[1], cnt[c[1]]] = c[2]; next}
    {
        split($0, c, "\t"); ip = c[1]
        if (!(ip in cnt)) next
        for (i = 1; i <= cnt[ip]; i++) if ((nm[ip, i] in listed) || (nm[ip, i] in skip)) next
        n = nm[ip, 1]
        if (n in t) next
        t[n] = (pre == "" ? n : pre "." n); order[++nt] = n
    }
    END {for (i = 1; i <= nt; i++) if (!(order[i] in skip)) print order[i] "\t" t[order[i]]}
' "$W/list" "$W/names" "$W/res" > "$W/targets"

: > "$W/resolved"
while IFS=$'\t' read -r name target; do
    h="$(ssh -G -- "$target" < /dev/null 2>/dev/null | awk '$1=="hostname" && !f {print $2; f=1}')" || h=""
    ip=""
    if [[ "$h" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        ip="$h"
    elif [ -n "$h" ]; then
        ip="$(getent ahostsv4 -- "$h" < /dev/null 2>/dev/null | awk '!s[$1]++ {printf "%s%s", (k++ ? "," : ""), $1}')" || ip=""
    fi
    printf '%s\t%s\t%s\n' "$name" "$target" "$ip" >> "$W/resolved"
done < "$W/targets"

rc=0
python3 -I - "$W/res" "$W/names" "$W/list" "$W/resolved" "$IGNORE" <<'PY' || rc=$?
import sys

res_f, names_f, list_f, resolved_f, ignore = sys.argv[1:6]
ignored = {x.strip() for x in ignore.split(",") if x.strip()}

def rows(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return [line.rstrip("\n").split("\t") for line in f if line.strip()]

res_rows = rows(res_f)
reserved = {}
for r in res_rows:
    reserved[r[0]] = reserved.get(r[0], 0) + 1
names = {}
for ip, n in rows(names_f):
    names.setdefault(ip, []).append(n)
listed = {}
with open(list_f, encoding="utf-8", errors="replace") as f:
    for line in f:
        p = line.split()
        if len(p) == 2:
            listed.setdefault(p[0], p[1])
resolved = {r[0]: (r[1], r[2] if len(r) > 2 else "") for r in rows(resolved_f)}
name_ips = {}
picks = set()
for ip in sorted(reserved, key=lambda s: tuple(int(x) for x in s.split("."))):
    if ip in names:
        for n in names[ip]:
            name_ips.setdefault(n, []).append(ip)
        picks.add(next((n for n in names[ip] if n in listed),
                       next((n for n in names[ip] if n in ignored), names[ip][0])))

out = []
ng = 0

def report(ok, name, msg):
    global ng
    if not ok:
        ng += 1
    out.append(("OK " if ok else "NG ") + " " + name + " " + msg)

for ip in sorted(reserved, key=lambda s: tuple(int(x) for x in s.split("."))):
    if reserved[ip] > 1:
        report(False, "-", ip + ":DHCP 保留重複(%d 筆)" % reserved[ip])
    if ip not in names:
        report(False, "-", ip + ":保留的 IP 在 DNS 沒有名稱")

conflicts = {n for n, v in name_ips.items() if len(v) > 1}
for name in sorted(picks | set(listed) | conflicts):
    if name in ignored:
        continue
    ips = name_ips.get(name, [])
    ip = ips[0] if len(ips) == 1 else None
    target, got = resolved.get(name, ("", ""))
    gots = got.split(",") if got else []
    problems = []
    if len(ips) > 1:
        problems.append("同一個 DNS 名稱對到多個保留 IP(%s)" % ",".join(ips))
    elif not ips:
        problems.append("主機清單有,NAS 沒有保留(DNS 名稱對不到保留的 IP)")
    if name in picks and name not in listed:
        problems.append("NAS 有保留(%s),主機清單沒有" % ",".join(ips))
    if name in picks or name in listed:
        if not gots:
            problems.append("ssh 設定解析不到 IP(ssh 目標 %s)" % target)
        elif len(gots) > 1:
            problems.append("ssh 目標 %s 解析到多個 IP(%s)" % (target, got))
        elif ip is not None and gots[0] != ip:
            problems.append("ssh 目標 %s 連到 %s,保留是 %s" % (target, got, ip))
    if problems:
        report(False, name, (",".join(ips) or got or "-") + ":" + ";".join(problems))
    else:
        report(True, name, ip)

print("\n".join(out))
print("共 %d 筆，有問題 %d 筆" % (len(out), ng))
sys.exit(10 if ng else 0)
PY
case "$rc" in
    0) exit 0 ;;
    10) exit 1 ;;
    *) echo "錯誤:比對時發生非預期的錯誤" >&2; exit 2 ;;
esac
