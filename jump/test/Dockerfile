ARG UBUNTU=24.04
FROM ubuntu:${UBUNTU}
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends \
    network-manager python3-yaml bats dnsmasq-base dnsutils iproute2 iputils-ping nftables openssh-server shellcheck \
    && rm -rf /var/lib/apt/lists/* \
    && ssh-keygen -A \
    && mkdir -p /run/sshd
WORKDIR /repo
