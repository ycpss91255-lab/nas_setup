#!/usr/bin/env bash
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
P="${PROJECT:-zbxrevoke}"
WORK="$(realpath "${WORK:-$(mktemp -d)}")"
Z="$WORK/share/Container/monitor/zabbix"
phase="檢查測試目錄"
trap 'echo "FAIL - $phase" >&2; exit 1' ERR
[ -d "$WORK" ] && [ -z "$(ls -A "$WORK")" ] || { echo "FAIL - WORK 必須是空目錄"; exit 1; }

compose() {
    docker compose -p "$P" -f "$WORK/compose.yaml" -f "$WORK/test.yaml" "$@"
}

cleanup() {
    local rc=$?
    trap - ERR
    set +e
    if [ -f "$WORK/test.yaml" ]; then
        compose down -v --remove-orphans --rmi local || rc=1
    fi
    if [ -d "$WORK/share/monitor-data/zabbix/postgres" ]; then
        docker run --rm --network none -v "$WORK/share/monitor-data/zabbix:/data" python:3.13.18-alpine rm -rf /data/postgres || rc=1
    fi
    rm -rf "$WORK/share" "$WORK/ldap" "$WORK/compose.yaml" "$WORK/test.yaml" || rc=1
    rmdir "$WORK" || rc=1
    if [ "$rc" != 0 ]; then echo "FAIL - $phase 或清理環境" >&2; exit 1; fi
}
trap cleanup EXIT
trap 'exit 1' INT TERM
phase="準備 Zabbix 與 LDAP"
mkdir -p "$Z/secrets/provision" "$Z/alertscripts" "$WORK/share/monitor-data/zabbix" "$WORK/ldap"
cp "$REPO"/monitor/zabbix/{ldap.conf,zabbix-setup.py,zabbix-provision.py,zabbix-revoke.py,zabbix-lockdown.sh} "$Z/"
printf 'admins example-admins super\nlab example-users node-.*\n' > "$Z/access"
printf -- "- targets: ['192.0.2.21:9100']\n  labels: {host: node-example}\n" > "$Z/nodes.yml"
printf 'example-db-password' > "$Z/secrets/db_password"
printf 'Example-Long-Pw-98765' > "$Z/secrets/admin_password"
printf 'example-bind-password' > "$Z/secrets/ldap_bind_password"
chmod 644 "$Z"/secrets/*_password

cat > "$WORK/ldap/Dockerfile" <<'DOCKER'
FROM debian:trixie-slim
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends slapd ldap-utils openssl python3 && rm -rf /var/lib/apt/lists/*
COPY start.sh /start.sh
CMD ["sh", "/start.sh"]
DOCKER
cat > "$WORK/ldap/start.sh" <<'LDAP'
set -eu
cd /tmp
mkdir -p db
cat > slapd.conf <<'CONF'
include /etc/ldap/schema/core.schema
include /etc/ldap/schema/cosine.schema
include /etc/ldap/schema/nis.schema
modulepath /usr/lib/ldap
moduleload back_mdb
TLSCertificateFile /certs/server.pem
TLSCertificateKeyFile /certs/server.key
access to attrs=userPassword by anonymous auth by * none
access to * by users read by * none
database mdb
suffix "dc=example,dc=com"
rootdn "cn=admin,dc=example,dc=com"
rootpw example-root
directory /tmp/db
CONF
{
    printf 'dn: dc=example,dc=com\nobjectClass: dcObject\nobjectClass: organization\no: example\ndc: example\n\n'
    for ou in people group; do
        printf 'dn: ou=%s,dc=example,dc=com\nobjectClass: organizationalUnit\nou: %s\n\n' "$ou" "$ou"
    done
    for name in ldap-reader cat example unseen regular; do
        password="pw-$name"
        if [ "$name" = ldap-reader ]; then password=example-bind-password; fi
        printf 'dn: uid=%s,ou=people,dc=example,dc=com\nobjectClass: account\nobjectClass: simpleSecurityObject\nuid: %s\nuserPassword: %s\n\n' "$name" "$name" "$password"
    done
    printf 'dn: cn=example-admins,ou=group,dc=example,dc=com\nobjectClass: posixGroup\ncn: example-admins\ngidNumber: 5001\nmemberUid: cat\nmemberUid: example\nmemberUid: unseen\n\n'
    printf 'dn: cn=example-users,ou=group,dc=example,dc=com\nobjectClass: posixGroup\ncn: example-users\ngidNumber: 5002\nmemberUid: cat\nmemberUid: regular\n'
} > data.ldif
[ -f db/data.mdb ] || slapadd -f slapd.conf -l data.ldif
exec slapd -d 0 -f slapd.conf -h "ldaps:/// ldap:///"
LDAP
(
    cd "$WORK/ldap"
    mkdir certs
    openssl req -x509 -newkey rsa:2048 -nodes -days 7 -subj /CN=ExampleCA \
        -addext 'basicConstraints=critical,CA:TRUE' -keyout ca.key -out ca.pem
    openssl req -new -newkey rsa:2048 -nodes -subj /CN=ldap.example.test -keyout certs/server.key -out server.csr
    printf 'subjectAltName=DNS:ldap.example.test\n' > server.ext
    openssl x509 -req -in server.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 2 -extfile server.ext -out certs/server.pem
    install -m 644 ca.pem "$Z/ldap-ca.pem"
) 2>/dev/null
sed -e "s#/share/#$WORK/share/#g" -e "s#container_name: zabbix-#container_name: $P-#" \
    -e '/8081:8080/d' -e '/^    ports:$/d' -e 's#LDAP_HOST: ""#LDAP_HOST: "ldap.example.test"#' \
    "$REPO/monitor/zabbix/compose.yaml" > "$WORK/compose.yaml"
cat > "$WORK/test.yaml" <<YAML
services:
  outer:
    extends: {file: compose.yaml, service: web}
    container_name: $P-outer
  inner:
    extends: {file: compose.yaml, service: web}
    container_name: $P-inner
  ldap:
    build: ./ldap
    volumes:
      - ./ldap/certs:/certs:ro
    networks:
      default:
        aliases: [ldap.example.test]
YAML
compose build ldap
compose up -d db server web ldap setup outer inner
phase="首次執行 zabbix-setup"
for i in {1..100}; do
    if [ "$(docker inspect -f '{{.State.Status}}' "$P-setup")" = exited ]; then break; fi
    sleep 3
done
docker logs "$P-setup" 2>&1 | grep 'setup done'
echo "ok   - $phase"
run_check() {
    compose run --name "$P-check" --rm --no-deps -T -v "$Z:/z" -v "$REPO/monitor/test/zabbix-revoke-check.py:/check.py:ro" \
        ldap python3 -u /check.py "$@"
}
phase="LDAP 登入名精確比對"
run_check login
phase="Zabbix 緊急撤權"
coproc CHECK { run_check; }
pid=$CHECK_PID
exec 5<&"${CHECK[0]}" 6>&"${CHECK[1]}"
while IFS= read -r line <&5; do
    echo "$line"
    if [ "$line" = lockdown ]; then
        phase="超級管理者鎖定"
        DOCKER=docker ENTRY="$P-outer $P-inner" SETUP="$P-setup" DB="$P-db" NETWORK="${P}_default" SYSLOG_HOST="$P-check" \
            sh "$Z/zabbix-lockdown.sh" --yes cat
        for entry in "$P-outer" "$P-inner"; do
            [ "$(docker inspect -f '{{.State.Running}}' "$entry")" = true ]
        done
        echo done >&6
    fi
done
wait "$pid"
exec 5<&- 6>&-
phase="LDAP 停機時部分移除"
compose stop ldap
run_check offline
