#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
export LC_ALL=C

usage() {
    cat <<'EOF'
用法：bash ldap/restore-ldap.sh
  convert --backup LDAP_Backup.exp --out 資料夾
  here (--backup LDAP_Backup.exp | --ldif 檔案) --target 目標 --root-pw-file 檔案
  check --backup LDAP_Backup.exp --target 目標 --root-pw-file 檔案 [--test-user @帳號檔 --test-pw-file 檔案]
  remove --target 目標
目標只接受容器名稱或 ldaps://主機，連線到後者要加 --ca 憑證。
可用 --root-dn 指定管理員，預設為 cn=admin 加上搜尋基底。密碼檔權限須為 600。
EOF
}

action=${1:-}
started=$SECONDS
case $action in
    -h|--help) usage; exit 0 ;;
    convert|here|check|remove) shift ;;
    *) usage >&2; exit 2 ;;
esac
bad_args=0
invalid() {
    bad_args=1
    if [[ $action == check ]]; then echo NG; else usage >&2; fi
    exit 2
}

backup='' ldif='' out='' target='' ca='' rootpw='' rootdn='' user='' testpw=''
while (( $# )); do
    [[ -n ${2:-} && $2 != --* ]] || invalid
    case "$action/$1" in
        convert/--backup|here/--backup|check/--backup) backup=$2 ;;
        convert/--out) out=$2 ;;
        here/--ldif) ldif=$2 ;;
        here/--target|check/--target|remove/--target) target=$2 ;;
        here/--root-pw-file|check/--root-pw-file) rootpw=$2 ;;
        here/--root-dn|check/--root-dn) rootdn=$2 ;;
        here/--ca|check/--ca) ca=$2 ;;
        check/--test-user) user=$2 ;;
        check/--test-pw-file) testpw=$2 ;;
        *) invalid ;;
    esac
    shift 2
done

if [[ $action == convert ]]; then
    [[ -n $out && ! -L $out && ! -e $out/ldap.ldif && ! -L $out/ldap.ldif ]] || invalid
    [[ ! -e $out || ( -d $out && $(stat -c %a -- "$out") == 700 ) ]] || invalid
elif [[ $target =~ ^ldaps://[A-Za-z0-9][A-Za-z0-9.-]*$ ]]; then
    if [[ $action != remove ]]; then
        [[ -s $ca && -f $ca ]] || invalid
        export LDAPTLS_REQCERT=demand
        LDAPTLS_CACERT=$(readlink -f -- "$ca") || invalid
        export LDAPTLS_CACERT
    fi
else
    [[ $target =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ && -z $ca ]] || invalid
fi
label="nas.restore-ldap.target=$target"
if [[ $action == remove ]]; then
    docker ps -a --no-trunc --filter "label=$label" --format '{{.ID}} {{.Names}}' |
        while read -r id name; do
            [[ $name == "$target" || $id == "$target" ]] || docker rm -f "$id" >/dev/null || exit 1
        done
    docker volume ls -q --filter "label=$label" |
        while read -r volume; do docker volume rm "$volume" >/dev/null || exit 1; done
    exit 0
fi
if [[ -n $backup ]]; then
    [[ -z $ldif && -f $backup && -s $backup ]] || invalid
else
    [[ $action == here && -f $ldif && -s $ldif ]] || invalid
fi

work=$(mktemp -d)
pending=0
import_dir=''
import_pid=''
stage=準備資料
cleanup() {
    local rc=$? result=''
    trap '' HUP INT TERM PIPE
    trap - EXIT
    set +e
    if (( pending )) || [[ -n $import_dir ]]; then
        if stop_import && { (( !pending )) || rollback; }; then
            result=已回復原有資料
        else
            rm -f -- "$work/password" "$work/test.pw" "$work/entry"
            if [[ -n $import_dir ]]; then
                rm -f -- "$work/done" "$work/attempted"
                echo "匯入紀錄未取回，請以 $work/input 的預定清單核對"
            fi
            echo "NG 回復失敗，請保護並檢查備份與匯入紀錄 $work"
            exit 1
        fi
    fi
    rm -rf -- "$work"
    if [[ -n $result ]]; then echo "$result"; fi
    if [[ $action == here && $bad_args == 0 ]]; then echo "here 耗時 $((SECONDS - started)) 秒"; fi
    if (( rc && !bad_args )); then
        if [[ $action == check ]]; then echo NG; else echo "NG $stage"; fi
        exit 1
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM PIPE
exec 2>/dev/null

password() {
    [[ -f $1 && $(stat -Lc %a -- "$1") == 600 ]] || invalid
    awk 'NR>1 {exit 1} {sub(/\r$/, ""); printf "%s", $0}' < "$1" > "$2" || invalid
    [[ -s $2 ]] || invalid
}

if [[ $action != convert ]]; then
    password "$rootpw" "$work/password"
    if [[ -n $user$testpw ]]; then
        if [[ $user == @* ]]; then user=$(cat -- "${user#@}") || invalid; fi
        [[ $user =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ ]] || invalid
        password "$testpw" "$work/test.pw"
    fi
fi

normalize() {
    awk '
        {sub(/\r$/, "")}
        /^ / {line = line substr($0,2); next}
        NR > 1 {emit()}
        {line = $0}
        END {emit()}
        function emit() {
            if (tolower(line) !~ /^(structuralobjectclass|entryuuid|creatorsname|createtimestamp|entrycsn|modifiersname|modifytimestamp|contextcsn|entrydn|subschemasubentry|hassubordinates):/) print line
        }
    ' > "$work/source"
}

if [[ -n $backup ]]; then
    stage=轉換備份
    drill=$(cd "$(dirname "$0")/../backup/drill" && pwd)
    image=nas-setup-restore-drill
    docker build -t "$image" "$drill" >/dev/null
    docker run --rm -i --network none --log-driver none --tmpfs /work:size=1500m,mode=700 \
        --label "$label" "$image" import-ldap.sh --ldif < "$backup" | normalize
else
    normalize < "$ldif"
fi

base=$(awk '/^dn: / {print substr($0,5); exit}' "$work/source")
[[ $base =~ ^[dD][cC]=[A-Za-z0-9-]+(,[dD][cC]=[A-Za-z0-9-]+)*$ ]] || exit 1
if [[ $action == convert ]]; then
    stage=寫入檔案
    mkdir -p -- "$out"
    chmod 700 -- "$out"
    install -m 600 -T -- "$work/source" "$out/ldap.ldif"
    echo ok
    exit 0
fi

rootdn=${rootdn:-cn=admin,$base}
[[ $rootdn != *$'\n'* && $rootdn != *$'\r'* ]] || invalid
printf 'BINDDN %s\n' "$rootdn" > "$work/ldaprc"
: > "$work/input"
: > "$work/names"
: > "$work/done"
: > "$work/attempted"

client() {
    local op=$1 uri=$2 suffix=$3 line attr dn uuid found rc failed=0
    local auth=(-x -H "$uri" -y password)
    case $op in
        search) ldapsearch "${auth[@]}" -LLL -o ldif-wrap=no -b "$suffix" '(objectClass=*)' '*' ;;
        overlap) ldapsearch "${auth[@]}" -LLL -b "$suffix" -f input '(entryDN=%s)' 1.1 ;;
        schema) ldapsearch "${auth[@]}" -LLL -o ldif-wrap=no -s base -b cn=subschema '(objectClass=subschema)' objectClasses ;;
        login) ldapwhoami "${auth[@]}" ;;
        undo)
            while IFS=$'\t' read -r uuid line dn; do
                found=$(ldapsearch "${auth[@]}" -LLL -o ldif-wrap=no -s base -b "$dn" "(entryUUID=$uuid)" 1.1) || {
                    rc=$?
                    if [[ $rc != 32 ]]; then failed=1; fi
                    continue
                }
                [[ -n $found ]] || { failed=1; continue; }
                printf '%s\nchangetype: delete\n\n' "$line" > entry || return 1
                ldapmodify "${auth[@]}" -e "!assert=(entryUUID=$uuid)" -f entry >/dev/null || failed=1
            done < input
            return "$failed" ;;
        add)
            : > "done"
            : > attempted
            exec 3< names 4>> "done" 5> attempted
            while IFS= read -r line; do
                [[ -n $line ]] || continue
                IFS= read -r dn <&3 || return 1
                {
                    printf '%s\n' "$line"
                    while IFS= read -r attr && [[ -n $attr ]]; do printf '%s\n' "$attr"; done
                } > entry
                [[ -f active && -f "done" && -f attempted ]] || return 1
                printf '%s\n' "$dn" > /proc/self/fd/5
                found=$(ldapadd "${auth[@]}" -e '!postread=entryUUID' -f entry) || {
                    rc=$?
                    if (( rc < 128 )) && [[ -f attempted ]]; then : > /proc/self/fd/5; fi
                    return 1
                }
                [[ $found == *'entryUUID: '* ]] || return 1
                uuid=${found##*entryUUID: }
                uuid=${uuid%%$'\n'*}
                [[ $uuid =~ ^[0-9a-fA-F-]{36}$ ]] || return 1
                [[ -f "done" && -f attempted ]] || return 1
                printf '%s\t%s\t%s\n' "$uuid" "$line" "$dn" >&4
                : > /proc/self/fd/5
            done < input ;;
    esac
}

request() {
    if [[ -n $ca ]]; then
        (cd "$work" && client "$1" "$target" "$base")
    else
        tar --owner=0 --group=0 --numeric-owner -cf - -C "$work" ldaprc password input names |
            docker exec -i "$target" bash -ec "$(declare -f client)"'
                umask 077
                if [[ $1 == add ]]; then
                    dir=$4
                else
                    dir=$(mktemp -d /dev/shm/restore-ldap.XXXXXXXX)
                    trap "rm -rf -- \"$dir\"" EXIT
                fi
                cd "$dir"
                tar xf -
                client "$@"
            ' bash "$1" ldapi:/// "$base" "$import_dir"
    fi
}

stop_import() {
    if [[ -n $import_dir ]]; then
        docker exec "$target" bash -ec '
            [[ -d $1 ]] || exit 1
            rm -f -- "$1/active"
            for ((i=0; i<200; i++)); do
                busy=0
                for cwd in /proc/[0-9]*/cwd; do
                    [[ $cwd -ef $1 ]] || continue
                    busy=1
                    if (( i == 20 )); then
                        pid=${cwd#/proc/}
                        kill -TERM "${pid%/cwd}" || :
                    fi
                done
                if (( !busy )); then
                    lost=0
                    for name in done attempted; do
                        if [[ -f $1/$name ]]; then sed "s/^/$name /" "$1/$name" || lost=1; else lost=$2; fi
                    done
                    rm -rf -- "$1"
                    exit "$lost"
                fi
                sleep 0.05
            done
            exit 1
        ' bash "$import_dir" "$pending" > "$work/record" || return 1
        sed -n 's/^done //p' "$work/record" > "$work/done"
        sed -n 's/^attempted //p' "$work/record" > "$work/attempted"
        import_dir=''
    else
        rm -f -- "$work/active" || return 1
    fi
    if [[ -n $import_pid ]]; then
        wait "$import_pid" || :
        import_pid=''
    fi
}

check_schema() {
    local value
    request schema > "$work/schema" || return 1
    awk 'tolower($0) ~ /^(objectclass|2\.5\.4\.0)(;[^:]*)?:/ {sub(/^[^:]+: */, ""); if (!seen[$0]++) print}' "$work/source" > "$work/classes"
    while IFS= read -r value; do
        if [[ $value == :* ]]; then
            value=$(printf %s "${value#:}" | tr -d " " | base64 -d) || return 1
        fi
        [[ $value =~ ^([a-zA-Z][a-zA-Z0-9-]*|[0-9]+(\.[0-9]+)+)$ ]] || return 1
        printf '%s\n' "$value"
    done < "$work/classes" > "$work/names"
    awk '
        FILENAME==ARGV[1] {
            if (tolower($1)!="objectclasses:") next
            known[$3]=1
            if (toupper($4)!="NAME") next
            for (i=5; i<=NF; i++) {
                if ($i=="(") continue
                if ($i !~ /^\047/) break
                gsub(/\047/, "", $i)
                known[tolower($i)]=1
            }
            next
        }
        !(tolower($0) in known) && !seen[tolower($0)]++ {print; missing=1}
        END {exit missing}
    ' "$work/schema" "$work/names"
}

snapshot() {
    local rc
    request search > "$1" || {
        rc=$?
        [[ $rc == 32 && ! -s $1 ]]
    }
}

prepare() {
    local line decoded
    sed -n 's/^dn:: //p' "$work/source" > "$work/encoded"
    while IFS= read -r line; do
        decoded=$(printf %s "$line" | base64 -d) || return 1
        [[ $decoded == *,"$base" && $decoded != *$'\n'* && $decoded != *$'\r'* ]] || return 1
        printf 'dn:: %s\ndn: %s\n\n' "$line" "$decoded"
    done < "$work/encoded" > "$work/decoded"
    awk -v base="$base" -v filters="$work/input" -v names="$work/names" '
        BEGIN {RS=""; FS="\n"; ORS="\n\n"}
        FILENAME==ARGV[1] {decoded[$1]=$2; next}
        FILENAME==ARGV[2] {
            if (tolower($1)!="dn: " tolower(base) && tolower($1)!~/^dn: ou=[^,]+,/) exit 1
            if (tolower($0) ~ /\n(uid|userpassword|uidnumber|gidnumber):/ ||
                tolower($0) ~ /\nobjectclass: (posixaccount|posixgroup|person|inetorgperson|sambasamaccount)(\n|$)/) exit 1
            exists[tolower($1)]=1
            haveBase=1
            next
        }
        {
            name=($1 in decoded) ? decoded[$1] : $1
            key=tolower(name)
            if (key !~ /^dn: / || key ~ /\t/) exit 1
            if (key!="dn: " tolower(base)) {
                suffix="," tolower(base)
                head=length(key)-length(suffix)
                if (head<5 || substr(key,head+1)!=suffix) exit 1
                slashes=0
                while (substr(key,head-slashes,1)=="\\") slashes++
                if (slashes%2) exit 1
            }
            if (seen[key]++) exit 1
            for (i=2; i<=NF; i++)
                if ($i !~ /^[a-zA-Z0-9.;-]+:/ || tolower($i) ~ /^(changetype|control|dn|version):/ || $i ~ /^[^:]+:</) exit 1
            if (!(key in exists)) {
                print
                printf "%s\n", substr(name,5) > names
                if (haveBase) {
                    value=substr(name,5)
                    gsub(/\\/, "\\\\5c", value)
                    gsub(/\*/, "\\\\2a", value)
                    gsub(/\(/, "\\\\28", value)
                    gsub(/\)/, "\\\\29", value)
                    printf "%s\n", value > filters
                }
            }
        }
    ' "$work/decoded" "$work/before" "$work/source" > "$work/planned"
    if [[ -s $work/before && -s $work/input ]]; then
        request overlap > "$work/overlap" || return 1
        if grep -q '^dn:' "$work/overlap"; then return 1; fi
    fi
    mv "$work/planned" "$work/input"
}

rollback() {
    local failed=0
    awk '{line[NR]=$0} END {for (i=NR;i;i--) print line[i]}' "$work/done" > "$work/input" || return 1
    if [[ -s $work/attempted ]]; then failed=1; fi
    if [[ -s $work/input ]]; then request undo || failed=1; fi
    snapshot "$work/restored" && cmp -s "$work/before" "$work/restored" && (( !failed ))
}

index_entries() {
    awk '
        BEGIN {RS=""; FS="\n"}
        {
            u=g=0
            for (i=2; i<=NF; i++) {
                if (tolower($i)=="objectclass: posixaccount") u=1
                if (tolower($i)=="objectclass: posixgroup") g=1
            }
            if (!u && !g) next
            if (u) users++
            if (g) groups++
            print $1, u, g
            for (i=2; i<=NF; i++) {
                k=tolower(substr($i,1,index($i,":")-1))
                if (k~/^(uid|cn|uidnumber|gidnumber|memberuid|member|uniquemember|userpassword|sambantpassword|sambalmpassword)$/)
                    print $1, k substr($i,length(k)+1)
            }
        }
        END {printf "帳號 %d，群組 %d\n", users, groups > counts}
    ' counts="$2.counts" "$1" | sort -T "$work" > "$2"
}

if [[ $action == here ]]; then
    stage=檢查目標物件類別
    check_schema
    stage=讀取目標
    snapshot "$work/before"
    stage=目標已有資料或匯入格式不符
    prepare
    stage=匯入資料
    if [[ -n $ca ]]; then
        : > "$work/active"
    else
        import_dir=$(docker exec "$target" mktemp -d /dev/shm/restore-ldap.XXXXXXXX)
        docker exec "$target" touch "$import_dir/done" "$import_dir/attempted" "$import_dir/active"
    fi
    pending=1
    request add &
    import_pid=$!
    wait "$import_pid" || exit 1
    import_pid=''
    stop_import
    : > "$work/input"
fi
stage=核對資料
request search > "$work/live" || exit 1
index_entries "$work/source" "$work/expected"
index_entries "$work/live" "$work/actual"
cat "$work/actual.counts"
cmp -s "$work/expected" "$work/actual"
if [[ -n $user ]]; then
    printf 'BINDDN uid=%s,ou=people,%s\n' "$user" "$base" > "$work/ldaprc"
    cp "$work/test.pw" "$work/password"
    request login > "$work/identity" || exit 1
    [[ $(cat "$work/identity") == "dn:uid=$user,ou=people,$base" ]] || exit 1
fi
pending=0
echo ok
