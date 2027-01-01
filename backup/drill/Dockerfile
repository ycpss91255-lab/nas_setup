FROM ubuntu:20.04 AS bdb
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends gcc make libc6-dev curl ca-certificates
RUN curl -fsSLo /db.tgz https://download.oracle.com/berkeley-db/db-4.8.30.NC.tar.gz && echo '12edc0df75bf9abd7f82f821795bcee50f42cb2e5f76a6a281b85732798364ef  /db.tgz' | sha256sum -c && tar xzf /db.tgz && cd /db-4.8.30.NC/build_unix && ../dist/configure --prefix=/opt/bdb48 --disable-shared --disable-replication >/dev/null && make -j4 >/dev/null 2>&1 && make install_utilities >/dev/null 2>&1; ls /opt/bdb48/bin
FROM ubuntu:20.04
RUN apt-get update && echo 'slapd slapd/no_configuration boolean true' | debconf-set-selections && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends slapd ldap-utils db5.3-util && cd /tmp && apt-get download samba && dpkg-deb -x samba_*.deb s && mkdir -p /schema && zcat -f $(find s -name samba.schema -o -name samba.schema.gz | head -1) > /schema/samba.schema && test -s /schema/samba.schema && rm -rf /tmp/* /var/lib/apt/lists/*
COPY --from=bdb /opt/bdb48/bin /opt/bdb48/bin
COPY import-ldap.sh /usr/local/bin/import-ldap.sh
