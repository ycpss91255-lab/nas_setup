#!/usr/bin/env bash
set -euo pipefail
umask 077
cd /work
exec 3>&1 >&2
mkdir source db
base=dc=example,dc=com
rootdn=cn=admin,$base
cat > slapd.conf <<EOF
modulepath /usr/lib/ldap
moduleload back_bdb
include /etc/ldap/schema/core.schema
include /etc/ldap/schema/cosine.schema
include /etc/ldap/schema/nis.schema
include /etc/ldap/schema/inetorgperson.schema
database bdb
suffix "$base"
rootdn "$rootdn"
directory /work/source
EOF
cat > db/.ldaps_conf <<EOF
[LDAP Server]
Enable = TRUE
fqdn = example.com
base = $base
rootdn = $rootdn
rootpw = $(slappasswd -T root.pw)
EOF
cat > original.ldif <<EOF
dn: $base
objectClass: domain
dc: example

dn: ou=people,$base
objectClass: organizationalUnit
ou: people

dn: ou=group,$base
objectClass: organizationalUnit
ou: group

EOF
for i in 1 2 3; do
    name=$(cat "$i.name")
    hash=$(slappasswd -T "$i.pw")
    cat >> original.ldif <<EOF
dn: uid=$name,ou=people,$base
objectClass: inetOrgPerson
objectClass: posixAccount
cn: $name
sn: $name
uid: $name
uidNumber: 100000$i
gidNumber: 200000$((1 + i % 2))
homeDirectory: /home/$name
userPassword: $hash

EOF
done
cat >> original.ldif <<EOF
dn: cn=teamone,ou=group,$base
objectClass: posixGroup
cn: teamone
gidNumber: 2000001
memberUid: $(cat 1.name)
memberUid: $(cat 2.name)

dn: cn=teamtwo,ou=group,$base
objectClass: posixGroup
cn: teamtwo
gidNumber: 2000002
memberUid: $(cat 3.name)

EOF
echo 'set_cachesize 0 8388608 1' > source/DB_CONFIG
slapadd -f slapd.conf -l original.ldif
export PATH=/opt/bdb48/bin:$PATH
[[ $(db_load -V) == *'Berkeley DB 4.8.'* ]]
cp source/DB_CONFIG db/
cp source/alock db/
db_recover -c -e -h db
for file in source/*.bdb; do
    db5.3_dump -h source "${file##*/}" | db_load -h db "${file##*/}"
done
db_recover -c -e -h db
db_verify -h db id2entry.bdb dn2id.bdb
compgen -G 'db/log.*' >/dev/null
compgen -G 'db/__db.*' >/dev/null
(cd db && tar czf ../LDAP_Backup.exp .ldaps_conf *)
tar cf - LDAP_Backup.exp original.ldif >&3
