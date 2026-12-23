#!/usr/bin/env bash
set -euo pipefail
variant="${1:-normal}"
userdel -r ubuntu >/dev/null 2>&1 || true
sed -i '/^%admin[[:space:]]/d' /etc/sudoers
mkdir -p /usr/local/bin
cat > /usr/local/bin/systemctl <<'S'
#!/bin/bash
case "$*" in
    *--failed*) [ -f /etc/fleet-failed ] && cat /etc/fleet-failed ;;
    is-active*) echo active ;;
esac
exit 0
S
printf '#!/bin/bash\necho "^* 192.0.2.10 3 6 377 1 +1us[+1us] +/- 1ms"\n' > /usr/local/bin/chronyc
printf '#!/bin/bash\necho "LISTEN 0 4096 *:9100 *:*"\n' > /usr/local/bin/ss
printf '#!/bin/bash\necho /mnt/nas/homes\n' > /usr/local/bin/findmnt
chmod +x /usr/local/bin/systemctl /usr/local/bin/chronyc /usr/local/bin/ss /usr/local/bin/findmnt
bash /repo/onboard/admin-account.sh here --user admin-user --subnet 192.0.2.0/24 --pubkey /keys/admin.pub </dev/null
install -d -m 700 /root/.ssh
install -m 600 /keys/login.pub /root/.ssh/authorized_keys
useradd -m -u 900 -s /bin/bash -G sudo alice
echo 'alice:fleet-test-pw' | chpasswd
install -d -m 700 -o alice -g alice /home/alice/.ssh
install -m 600 -o alice -g alice /keys/login.pub /home/alice/.ssh/authorized_keys
mkdir -p /etc/sssd /etc/rsyslog.d
printf '[domain/x]\nsimple_allow_groups = grp-a,grp-b\n' > /etc/sssd/sssd.conf
printf '*.* action(type="omfwd" target="192.0.2.10" port="514" protocol="tcp")\n' > /etc/rsyslog.d/90-nas-syslog.conf
if [ "$variant" = odd ]; then
    useradd -m -s /bin/bash bob
    printf 'admin-user ALL=(ALL) NOPASSWD: ALL\nghost ALL=(ALL) ALL\n' > /etc/sudoers.d/90-bad
    chmod 440 /etc/sudoers.d/90-bad
    echo 'old-admin:200000:65536' >> /etc/subuid
    mkdir -p /home/old-admin
    cat /keys/other.pub >> /home/admin-user/.ssh/authorized_keys
fi
exec /usr/sbin/sshd -D -e
