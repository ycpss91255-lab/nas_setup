FROM docker:27-dind
COPY --from=bash:3.2 /usr/local/bin/bash /bin/bash
RUN apk add --no-cache openssh-server openssh-client-default openssh-client-common acl openssl coreutils bind-tools curl tar readline procps net-tools findutils diffutils \
    && /bin/bash -c 'test "${BASH_VERSION:0:3}" = 3.2' \
    && adduser -D -u 1000 -G users -s /bin/bash nas \
    && addgroup nas root && addgroup nas docker \
    && passwd -d nas \
    && mkdir -p /opt/container-station/bin /home/nas/.ssh /run/sshd \
    && mv /usr/local/bin/docker /opt/docker \
    && ln -s /opt/docker /opt/container-station/bin/docker
COPY --chmod=755 getcfg /usr/bin/
COPY --chmod=755 start.sh /usr/local/bin/
ENTRYPOINT ["/usr/local/bin/start.sh"]
