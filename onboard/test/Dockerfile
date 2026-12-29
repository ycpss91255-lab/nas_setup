ARG UBUNTU=24.04
FROM ubuntu:${UBUNTU}
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends \
    acl bats ca-certificates openssh-client openssh-server python3 shellcheck sudo \
    && rm -rf /var/lib/apt/lists/* \
    && ssh-keygen -A \
    && mkdir -p /run/sshd
WORKDIR /repo
