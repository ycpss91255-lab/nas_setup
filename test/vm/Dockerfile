FROM ubuntu:26.04
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends \
    ca-certificates curl openssh-client python3 qemu-system-x86 qemu-utils rsync \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /repo
