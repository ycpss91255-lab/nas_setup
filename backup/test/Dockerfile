FROM debian:trixie-slim
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends openssl python3 acl busybox \
    && rm -rf /var/lib/apt/lists/*
