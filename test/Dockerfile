ARG UBUNTU=24.04
FROM ubuntu:${UBUNTU}
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends \
    acl bats ca-certificates curl fonts-noto-cjk git libnss-extrausers libnss3-tools openssh-client openssh-server openssl pandoc poppler-utils python3 rsync rsyslog shellcheck sudo weasyprint \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /repo
