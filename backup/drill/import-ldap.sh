#!/usr/bin/env bash
set -euo pipefail

exec 3>&1 4>&2 >/dev/null 2>&1
step=讀取備份
trap 'echo "匯入失敗：$step" >&4; exit 1' ERR
export TZ=UTC LC_ALL=C
cd /work
cat > b.exp

step=取得備份時間
latest=$(tar --full-time -tzvf b.exp | awk '{print $4, $5}' | sort | tail -1)
[ -n "$latest" ]
epoch=$(date -d "$latest" +%s)

step=解開備份
mkdir db
tar xzf b.exp -C db
step=讀取搜尋基底
base=$(sed -n 's/^base *= *//p' db/.ldaps_conf | tr -d '\r"')
[[ -n "$base" && "$base" != *$'\n'* ]]

step=清除資料庫鎖定檔
rm -f db/__db.* db/alock
step=移走DB_CONFIG
mv db/DB_CONFIG /work/DBC
step=db_recover
/opt/bdb48/bin/db_recover -c -h db
step=db_verify
/opt/bdb48/bin/db_verify -h db id2entry.bdb dn2id.bdb
step=清除資料庫日誌
rm -f db/__db.* db/log.*
step=db5.3_load
for f in db/*.bdb; do
    db5.3_load -r lsn "$f"
done

step=寫入LDAP設定
cat > s.conf <<EOF
pidfile /work/slapd.pid
argsfile /work/slapd.args
modulepath /usr/lib/ldap
moduleload back_bdb
include /etc/ldap/schema/core.schema
include /etc/ldap/schema/cosine.schema
include /etc/ldap/schema/nis.schema
include /etc/ldap/schema/inetorgperson.schema
include /schema/samba.schema
database bdb
suffix "$base"
directory /work/db
sizelimit unlimited
EOF
step=slapcat
slapcat -f s.conf -l dump.ldif
step=統計備份項目
awk '
    BEGIN { RS=""; FS="\n" }
    {
        user = group = 0
        uid = gid = ""
        for (i=1; i<=NF; i++) {
            line = tolower($i)
            if (line ~ /^dn:/) entries++
            if (line == "objectclass: posixaccount") user = 1
            if (line == "objectclass: posixgroup") group = 1
            if (line ~ /^uidnumber: /) uid = substr(line,12)
            if (line ~ /^gidnumber: /) gid = substr(line,12)
        }
        if (user && uid !~ /^[0-9]+$/ || group && gid !~ /^[0-9]+$/) exit 1
        if (user) print "U", uid
        if (group) print "G", gid
    }
    END { print "E", entries+0 }
' dump.ldif > counts

step=啟動slapd
uri=ldapi://%2Fwork%2Fldapi
slapd -f s.conf -h "$uri"
for class in posixAccount posixGroup; do
    kind=U
    if [ "$class" = posixGroup ]; then kind=G; fi
    step="ldapsearch $class"
    actual=$(ldapsearch -x -LLL -H "$uri" -b "$base" "(objectClass=$class)" 1.1 |
        awk '/^dn:/ {n++} END {print n+0}')
    step="比對 $class 數量"
    expected=$(awk -v k="$kind" '$1==k {n++} END {print n+0}' counts)
    [ "$actual" = "$expected" ]
done

if [[ ${1:-} == --ldif ]]; then
    step=輸出LDIF
    cat dump.ldif >&3
    exit 0
fi
step=輸出統計
echo "T $epoch" >&3
tail -1 counts >&3
sed '$d' counts >&3
