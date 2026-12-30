ARG UBUNTU=24.04
FROM ubuntu:${UBUNTU}
ARG SUDO_PKG=sudo
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends \
    acl python3-yaml bats ca-certificates openssh-client openssh-server rsyslog shellcheck ${SUDO_PKG} \
    && rm -rf /var/lib/apt/lists/* \
    && ssh-keygen -A \
    && mkdir -p /run/sshd
WORKDIR /repo
