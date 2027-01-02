#!/bin/sh
set -eu
for name in Container monitor-data; do
    mkdir -p "/data/$name"
    chown 1000:100 "/data/$name"
    ln -s "/data/$name" "/share/$name"
done
install -m 600 -o nas -g users /run/test.pub /home/nas/.ssh/authorized_keys
chown nas:users /home/nas/.ssh
chmod 700 /home/nas/.ssh
ssh-keygen -A
/usr/sbin/sshd -o AuthenticationMethods=publickey -o PermitRootLogin=no
exec dockerd-entrypoint.sh dockerd --host=unix:///var/run/docker.sock --storage-driver=vfs
