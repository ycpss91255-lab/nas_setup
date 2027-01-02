#!/usr/bin/env bats

load helper

setup() {
    common_setup
    stub systemctl 'case "$*" in *ActiveState*) echo active ;; *is-enabled*) echo static ;; esac'
    stub systemd-escape 'echo "unit-$*"'
    stub pam-auth-update
    stub findmnt 'echo "/ ext4"'
    stub umount
    cp -a /etc/fstab "$T/fstab.orig"
    printf 'nas 192.0.2.10\npersonal homes nas-home\nshared lab-share nas-lab-share\nshared public-share nas-public-share\nretired nas-share\nlink public-share nas-compat\n' > /etc/nas-folders.conf
    { echo '# BEGIN nas-folders (managed by install-nas-folders.sh)'
      for f in homes lab-share public-share; do echo "192.0.2.10:/$f /mnt/nas/$f nfs4 vers=4.1 0 0"; mkdir -p "/mnt/nas/$f"; done
      echo '# END nas-folders'; } >> /etc/fstab
    mkdir -p /home/u1 /home/u1/keep
    ln -s /mnt/nas/homes/u1 /home/u1/nas-home
    ln -s /mnt/nas/lab-share /home/u1/nas-lab-share
    ln -s /mnt/nas/public-share /home/u1/nas-public-share
    ln -s /mnt/nas/share /home/u1/nas-share
    ln -s /mnt/nas/public-share /home/u1/nas-compat
}
teardown() {
    cp -a "$T/fstab.orig" /etc/fstab
    rm -rf /etc/nas-folders.conf /mnt/nas /home/u1
    common_teardown
}

@test "remove-nas-folders:多個共用資料夾都卸載、連結都刪掉" {
    run bash /repo/ldap/remove-nas-folders.sh here
    echo "$output"
    [ "$status" -eq 0 ]
    ! grep -q 'nas-folders' /etc/fstab || false
    for l in nas-home nas-lab-share nas-public-share nas-compat; do [ ! -L "/home/u1/$l" ]; done
    [ -d /home/u1/keep ]
    [ ! -e /etc/nas-folders.conf ]
    for f in homes lab-share public-share; do calls | grep -q "systemctl stop unit--p --suffix=automount /mnt/nas/$f"; done
}

@test "remove-nas-folders:retired 的舊連結也刪掉" {
    run bash /repo/ldap/remove-nas-folders.sh here
    [ "$status" -eq 0 ]
    [ ! -L /home/u1/nas-share ]
}

@test "remove-nas-folders:retired 的連結指向 NAS 以外時保留原目標" {
    ln -sfn /srv/other /home/u1/nas-share
    run bash /repo/ldap/remove-nas-folders.sh here
    [ "$status" -eq 0 ]
    [ -L /home/u1/nas-share ]
    [ "$(readlink /home/u1/nas-share)" = /srv/other ]
}

@test "remove-nas-folders:群組對照檔一併刪除" {
    echo "lab-share grp-a" > /etc/nas-folders-groups.conf
    run bash /repo/ldap/remove-nas-folders.sh here
    [ "$status" -eq 0 ]
    [ ! -e /etc/nas-folders-groups.conf ]
}
