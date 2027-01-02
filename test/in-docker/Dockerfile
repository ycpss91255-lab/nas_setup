FROM ubuntu:26.04
ARG UID=0
ARG GID=0
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends \
    acl ca-certificates curl docker.io docker-buildx docker-compose-v2 jq openssh-client openssl python3 tzdata unzip zip \
    && rm -rf /var/lib/apt/lists/*
RUN { getent group "$GID" >/dev/null || groupadd -g "$GID" tester; } \
    && { getent passwd "$UID" >/dev/null || useradd -u "$UID" -g "$GID" -M tester; }
