ARG UBUNTU=24.04
FROM ubuntu:${UBUNTU}
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends \
    bats dnsmasq-base dnsutils iproute2 iputils-ping nftables shellcheck \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /repo
