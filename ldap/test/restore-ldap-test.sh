#!/usr/bin/env bash
set -euo pipefail
umask 077
export LC_ALL=C
dir=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$dir/../.." && pwd)
script=$repo/ldap/restore-ldap.sh
work=$(mktemp -d)
suffix=$(openssl rand -hex 8)
target=ldap-target-$suffix
generator=ldap-bdb-$suffix
probe=ldap-drill-$suffix
owned=ldap-temp-$suffix
foreign=ldap-other-$suffix
image=ldap-restore-test:$suffix
drill=nas-setup-restore-drill
base=dc=example,dc=com
rootdn=cn=admin,$base
failed=0
stage=準備測試
cleanup() {
    local rc=$?
    trap - EXIT
    set +e
    docker rm -fv "$generator" "$probe" "$target" "$owned" "$foreign" >/dev/null 2>&1
    docker volume rm "$owned" "$foreign" >/dev/null 2>&1
    docker image rm "$image" >/dev/null 2>&1
    rm -rf -- "$work"
    if (( rc )); then
        echo "not ok $stage"
        exit 1
    fi
    exit "$failed"
}
trap cleanup EXIT
trap 'exit 1' INT HUP TERM
exec 2>"$work/errors"

check() {
    local title=$1
    shift
    if "$@" >/dev/null 2>&1; then
        echo "ok $title"
    else
        echo "not ok $title"
        failed=1
    fi
}

stage='取得 backup/drill 映像檔'
if [[ -f $repo/backup/drill/Dockerfile ]]; then
    docker build -t "$drill" "$repo/backup/drill" >&2
else
    docker image inspect "$drill" >/dev/null
fi

stage='產生 BDB 4.8 備份並用原演練工具匯入'
for i in root 1 2 3 wrong; do
    openssl rand -hex 24 | tr -d '\n' > "$work/$i.pw"
done
for i in 1 2 3; do
    printf 'u%s\n' "$(openssl rand -hex 6)" > "$work/$i.name"
done
backup=$work/LDAP_Backup.exp
tar --owner=0 --group=0 --numeric-owner -cf - -C "$work" root.pw {1,2,3}.{name,pw} -C "$dir" make-ldap-backup.sh |
    docker run --rm --name "$generator" --network none --tmpfs /work:mode=700 -i "$drill" \
        bash -c 'cd /work && tar xf - && bash make-ldap-backup.sh' |
    tar xf - --no-same-owner -C "$work"
docker run --rm --name "$probe" --network none --tmpfs /work:mode=700 -i "$drill" \
    import-ldap.sh < "$backup" > "$work/counts"
grep -qx 'E 8' "$work/counts"
echo "ok $stage"

stage='啟動全新的 OpenLDAP'
docker build -t "$image" - >&2 <<'EOF'
FROM ubuntu:26.04
RUN apt-get update && echo 'slapd slapd/no_configuration boolean true' | debconf-set-selections && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends slapd ldap-utils && rm -rf /var/lib/apt/lists/*
EOF
docker run -d --name "$target" --network none --tmpfs /work:mode=700 "$image" sleep infinity >/dev/null
tar --owner=0 --group=0 --numeric-owner -cf - -C "$work" root.pw 1.pw 1.name wrong.pw |
    docker exec -i "$target" tar xf - -C /work
docker exec -i "$target" bash -es <<'SETUP'
umask 077
cd /work
mkdir data
slappasswd -T root.pw > root.hash
cat > slapd.conf <<EOF
modulepath /usr/lib/ldap
moduleload back_mdb
include /etc/ldap/schema/core.schema
include /etc/ldap/schema/cosine.schema
include /etc/ldap/schema/nis.schema
include /etc/ldap/schema/inetorgperson.schema
database mdb
suffix "dc=example,dc=com"
directory /work/data
rootdn "cn=admin,dc=example,dc=com"
rootpw $(cat root.hash)
EOF
printf 'BINDDN uid=%s,ou=people,dc=example,dc=com\n' "$(cat 1.name)" > ldaprc
mkdir -p /run/slapd
SETUP
docker exec -d "$target" sh -c 'exec slapd -f /work/slapd.conf -h ldapi:/// -d 256 > /work/stats 2>&1'
auth=(-x -H ldapi:/// -D "$rootdn" -y /work/root.pw)
for ((i=0; i<100; i++)); do
    if docker exec "$target" ldapwhoami "${auth[@]}" >/dev/null; then break; fi
    sleep 0.1
done
awk 'BEGIN {RS=""} NR==1 {print}' "$work/original.ldif" |
    docker exec -i "$target" ldapadd "${auth[@]}" >/dev/null
echo "ok $stage"

stage='準備檢查輸出與參數'
{
    cat "$work"/*.name
    for file in "$work"/*.pw; do cat "$file"; echo; done
    awk '/^userPassword: / {print $2}' "$work/original.ldif"
    tar xOzf "$backup" .ldaps_conf | awk '/^rootpw / {print $3}'
    docker exec "$target" cat /work/root.hash
} > "$work/patterns"
while IFS= read -r value; do
    printf %s "$value" | base64
done < "$work/patterns" > "$work/encoded"
cat "$work/encoded" >> "$work/patterns"
ps -ww -eo args= >/dev/null
mkdir "$work/bin"
REAL_DOCKER=$(command -v docker)
export REAL_DOCKER
export ARG_LOG=$work/args
cat > "$work/bin/docker" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$ARG_LOG"
exec "$REAL_DOCKER" "$@"
EOF
chmod 700 "$work/bin/docker"
run_restore() {
    local pid
    status=0
    PATH="$work/bin:$PATH" bash "$script" "$@" </dev/null > "$work/output" 2>&1 &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if ps -ww -eo args= | grep -Ff "$work/patterns" >/dev/null; then
            touch "$work/leaked"
        fi
        sleep 0.05
    done
    wait "$pid" || status=$?
    cat "$work/output" >> "$work/all-output"
}

check_privacy() {
    check '輸出沒有密碼、雜湊與帳號名稱' test "$(grep -Fc -f "$work/patterns" "$work/all-output")" = 0
    check 'Docker 參數沒有密碼、雜湊與帳號名稱' test "$(grep -Fc -f "$work/patterns" "$work/args")" = 0
    check '程序參數沒有密碼、雜湊與帳號名稱' test ! -e "$work/leaked"
}

snapshot() {
    docker exec "$target" ldapsearch "${auth[@]}" -LLL -o ldif-wrap=no -b "$base" \
        '(objectClass=*)' '*' entryUUID entryCSN createTimestamp modifyTimestamp |
        awk '/^dn: / {dn=$0} NF {print dn, $0}' | sort
}

same_as() {
    snapshot > "$work/current" && cmp -s "$1" "$work/current"
}

records() {
    while IFS= read -r line; do
        case $line in
            'userPassword: '*) printf 'userPassword:: '; printf %s "${line#* }" | base64 ;;
            *) printf '%s\n' "$line" ;;
        esac
    done | awk '
        /^dn: / {dn=$2}
        /^objectClass: posix(Account|Group)$/ || /^(cn|uid|uidNumber|gidNumber|memberUid): / {print dn, $0}
        /^userPassword:: / {print dn, "hash", $2}
    ' | sort
}

stage='執行 convert'
run_restore convert --backup "$backup" --out "$work/out"
check 'convert 成功' test "$status" = 0
check '輸出資料夾權限 700' test "$(stat -c %a "$work/out")" = 700
set -- "$work/out"/*.ldif
ldif=$1
check '只有一份非空 LDIF' bash -c '[[ $# = 1 && -s $1 && ! -L $1 ]]' _ "$@"
check 'LDIF 權限 600' test "$(stat -c %a "$ldif")" = 600
if [[ ! -s $ldif || -L $ldif ]]; then
    check_privacy
    exit 0
fi
records < "$work/original.ldif" > "$work/expected"
records < "$ldif" > "$work/converted"
check '轉出的帳號、群組、編號、成員與雜湊相同' cmp -s "$work/expected" "$work/converted"

target_args=(--target "$target" --root-pw-file "$work/root.pw")
stage='建立中途失敗的匯入資料'
snapshot > "$work/empty"
awk 'BEGIN {RS=""; ORS="\n\n"} {print} /^dn: uid=/ && !bad++ {
    print "dn: cn=broken,ou=group,dc=example,dc=com\nobjectClass: posixGroup\ncn: broken\ngidNumber: invalid"
}' "$ldif" > "$work/bad.ldif"
run_restore here --ldif "$work/bad.ldif" "${target_args[@]}"
check '壞資料使 here 失敗' test "$status" = 1
docker exec "$target" cat /work/stats > "$work/stats"
check '壞資料前確實已新增帳號，之後 LDAP 拒絕壞資料' awk '
    !match($0,/conn=[0-9]+ op=[0-9]+/) {next}
    {key=substr($0,RSTART,RLENGTH)}
    / ADD dn="uid=/ {user[key]=1}
    / ADD dn="cn=broken,/ {bad[key]=1}
    / RESULT tag=105 err=0 / && user[key] {added=1}
    / RESULT tag=105 err=[1-9]/ && bad[key] && added {rejected=1}
    END {exit !rejected}
' "$work/stats"
check '壞資料時說明失敗步驟與已回復' bash -c 'grep -q "NG 匯入" "$1" && grep -q 已回復 "$1"' _ "$work/output"
check '回滾後只剩原有的搜尋基底' same_as "$work/empty"

stage='從備份還原'
start=$SECONDS
run_restore here --backup "$backup" "${target_args[@]}"
echo "here 耗時 $((SECONDS - start)) 秒"
check '從備份還原成功' test "$status" = 0
docker exec "$target" ldapsearch "${auth[@]}" -LLL -o ldif-wrap=no -b "$base" > "$work/live"
check '帳號數為 3' test "$(grep -cx 'objectClass: posixAccount' "$work/live")" = 3
check '群組數為 2' test "$(grep -cx 'objectClass: posixGroup' "$work/live")" = 2
records < "$work/live" > "$work/actual"
check '逐筆核對 uid、gid、成員和密碼雜湊' cmp -s "$work/expected" "$work/actual"

login() {
    docker exec -w /work "$target" ldapwhoami -x -H ldapi:/// -y "/work/$1.pw"
}
login_status=0
login 1 > "$work/identity" || login_status=$?
printf 'dn:uid=%s,ou=people,%s\n' "$(cat "$work/1.name")" "$base" > "$work/dn"
check '原密碼登入成功' test "$login_status" = 0
check '登入身分正確' cmp -s "$work/dn" "$work/identity"
login_status=0
login wrong >/dev/null || login_status=$?
check '錯密碼回傳 LDAP 49' test "$login_status" = 49

stage='確認非空目標與重跑檢查'
snapshot > "$work/full"
docker exec "$target" cat /work/stats > "$work/before"
run_restore here --ldif "$ldif" "${target_args[@]}"
check '拒絕還原到非空目標' test "$status" = 1
check '拒絕後所有項目與版本不變' same_as "$work/full"
docker exec "$target" cat /work/stats > "$work/after"
check '非空目標沒有收到寫入請求' awk '
    NR==FNR {before=NR; next}
    FNR>before && / op=[0-9]+ (ADD|DEL|MOD|MODRDN) / {exit 1}
' "$work/before" "$work/after"
verify=(check --backup "$backup" "${target_args[@]}" --test-user "@$work/1.name" --test-pw-file)
for i in 1 2; do
    run_restore "${verify[@]}" "$work/1.pw"
    check "第 $i 次 check 成功" test "$status" = 0
    check "第 $i 次 check 顯示 ok" grep -qw ok "$work/output"
    check "第 $i 次 check 顯示帳號數" grep -Eq '帳號[ ：:]*3([^0-9]|$)' "$work/output"
    check "第 $i 次 check 顯示群組數" grep -Eq '群組[ ：:]*2([^0-9]|$)' "$work/output"
    check "第 $i 次 check 唯讀" same_as "$work/full"
done
run_restore "${verify[@]}" "$work/wrong.pw"
check 'check 實際驗證登入密碼' test "$status" = 1
check '登入失敗時顯示 NG' grep -q NG "$work/output"
check '登入失敗時資料不變' same_as "$work/full"

replace_value() {
    printf 'dn: %s\nchangetype: modify\nreplace: %s\n%s: %s\n\n' "$1" "$2" "$2" "$3" |
        docker exec -i "$target" ldapmodify "${auth[@]}" >/dev/null
}

detect_change() {
    stage="核對 $2 差異"
    replace_value "$1" "$2" "$3"
    snapshot > "$work/changed"
    run_restore check --backup "$backup" "${target_args[@]}"
    check "$2 不同時 check 失敗" test "$status" = 1
    check "$2 不同時顯示 NG" grep -q NG "$work/output"
    check "$2 不同時仍然唯讀" same_as "$work/changed"
    replace_value "$1" "$2" "$4"
}

run_restore check --backup "$backup" "${target_args[@]}"
check '未要求登入時 check 也能核對資料' test "$status" = 0
userdn="uid=$(cat "$work/2.name"),ou=people,$base"
detect_change "$userdn" uidNumber 1000099 1000002
detect_change "$userdn" gidNumber 2000002 2000001
detect_change "cn=teamtwo,ou=group,$base" memberUid "$(cat "$work/2.name")" "$(cat "$work/3.name")"
detect_change "$userdn" userPassword "$(awk '/^userPassword: / {print $2; exit}' "$work/original.ldif")" \
    "$(awk '/^userPassword: / && ++n==2 {print $2}' "$work/original.ldif")"
snapshot > "$work/full"

stage='確認 remove 的清理範圍'
label="nas.restore-ldap.target=$target"
docker volume create --label "$label" "$owned" >/dev/null
docker volume create --label "nas.restore-ldap.target=$foreign" "$foreign" >/dev/null
docker create --name "$owned" --network none --label "$label" "$image" true >/dev/null
docker create --name "$foreign" --network none --label "nas.restore-ldap.target=$foreign" "$image" true >/dev/null
run_restore remove --target "$target"
check 'remove 成功' test "$status" = 0
docker ps -a --format '{{.Names}}' > "$work/containers"
docker volume ls -q > "$work/volumes"
for kind in containers volumes; do
    check "清掉本目標的暫時資源 $kind" test "$(grep -Fxc "$owned" "$work/$kind")" = 0
    check "保留其他目標的資源 $kind" grep -Fxq "$foreign" "$work/$kind"
done
check '保留目標與完整資料' same_as "$work/full"
check_privacy
