ARG UBUNTU=26.04
FROM ubuntu:${UBUNTU}
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends \
    bats iproute2 nftables procps python3 shellcheck \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /repo
