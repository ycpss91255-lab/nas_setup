ARG UBUNTU=26.04
FROM public.ecr.aws/docker/library/ubuntu:${UBUNTU}
RUN . /etc/os-release && sudo=sudo && if [ "$VERSION_ID" = 26.04 ]; then sudo="sudo sudo-rs"; fi \
    && apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends \
    acl bats bsdextrautils ca-certificates curl fonts-noto-cjk libnss-extrausers libnss3-tools openssh-client openssh-server openssl pandoc poppler-utils python3 rsync rsyslog shellcheck $sudo weasyprint \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /repo
