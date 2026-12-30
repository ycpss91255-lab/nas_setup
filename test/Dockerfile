ARG UBUNTU=24.04
FROM ubuntu:${UBUNTU}
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends \
    acl bats ca-certificates curl git libnss-extrausers openssh-client openssh-server openssl python3 rsync rsyslog shellcheck sudo \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /repo
