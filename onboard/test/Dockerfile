ARG UBUNTU=26.04
FROM ubuntu:${UBUNTU}
RUN . /etc/os-release && sudo=sudo && if [ "$VERSION_ID" = 26.04 ]; then sudo="sudo sudo-rs"; fi \
    && apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends \
    acl python3-yaml bats ca-certificates openssh-client openssh-server rsyslog shellcheck $sudo \
    && rm -rf /var/lib/apt/lists/* \
    && ssh-keygen -A \
    && mkdir -p /run/sshd
WORKDIR /repo
