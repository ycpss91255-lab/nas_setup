#!/bin/sh
set -eu
cd /tmp
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=ldap -keyout ldap.key -out ldap.pem 2>/dev/null
mkdir -p db
cat > slapd.conf <<'EOF'
include /etc/ldap/schema/core.schema
include /etc/ldap/schema/cosine.schema
include /etc/ldap/schema/nis.schema
modulepath /usr/lib/ldap
moduleload back_mdb
TLSCertificateFile /tmp/ldap.pem
TLSCertificateKeyFile /tmp/ldap.key
allow bind_anon_cred bind_anon_dn
access to attrs=userPassword by anonymous auth by * none
access to * by users read by * none
database mdb
suffix "dc=example,dc=com"
rootdn "cn=admin,dc=example,dc=com"
directory /tmp/db
EOF
user() {
    printf 'dn: uid=%s,ou=people,dc=example,dc=com\nobjectClass: account\nobjectClass: simpleSecurityObject\nuid: %s\nuserPassword:: %s\n\n' \
        "$1" "$1" "$(printf %s "$2" | base64 -w0)"
}
{
    printf 'dn: dc=example,dc=com\nobjectClass: dcObject\nobjectClass: organization\no: test\ndc: example\n\n'
    printf 'dn: ou=people,dc=example,dc=com\nobjectClass: organizationalUnit\nou: people\n\n'
    printf 'dn: ou=group,dc=example,dc=com\nobjectClass: organizationalUnit\nou: group\n\n'
    user ldap-reader "$READER_PW"
    user member member-pw
    user outsider outsider-pw
    user quoted "$QUOTED_PW"
    user spaced "$SPACED_PW"
    printf 'dn: cn=lab-wifi,ou=group,dc=example,dc=com\nobjectClass: posixGroup\ncn: lab-wifi\ngidNumber: 5000\nmemberUid: member\nmemberUid: quoted\nmemberUid: spaced\nmemberUid: mem*\nmemberUid: member)(uid=member\n'
} > data.ldif
[ -e db/data.mdb ] || slapadd -f slapd.conf -l data.ldif
exec slapd -d 0 -f slapd.conf -h "ldaps:///"
