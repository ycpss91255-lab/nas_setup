FROM debian:trixie-slim
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends \
    eapoltest freeradius-utils iproute2 ldap-utils openssl slapd socat \
    && rm -rf /var/lib/apt/lists/*
